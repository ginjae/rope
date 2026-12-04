import Foundation
import Darwin

struct SFTPStatus: LocalizedError {
    let code: UInt32
    let message: String
    var errorDescription: String? {
        switch code {
        case 2: return "No such file or folder."
        case 3: return "Permission denied."
        default: return "SFTP: \(message) (\(code))"
        }
    }
}

/// The SSH process ended or stopped answering. The session must be reopened.
struct SFTPConnectionLost: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct WireReader {
    let data: Data
    var offset = 0
    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, offset <= data.count, count <= data.count - offset else {
            throw RopeError("The server sent an incomplete SFTP packet.")
        }
        defer { offset += count }
        return data.subdata(in: offset..<(offset + count))
    }
    mutating func byte() throws -> UInt8 { try bytes(1).first! }
    mutating func uint32() throws -> UInt32 { try bytes(4).reduce(0) { ($0 << 8) | UInt32($1) } }
    mutating func uint64() throws -> UInt64 { try bytes(8).reduce(0) { ($0 << 8) | UInt64($1) } }
    mutating func blob() throws -> Data { let length = try uint32(); return try bytes(Int(length)) }
    mutating func string() throws -> String {
        guard let result = String(data: try blob(), encoding: .utf8) else {
            throw RopeError("This server uses a filename that is not UTF-8. Rope cannot display it safely.")
        }
        return result
    }
    mutating func attributes() throws -> (EntryKind, UInt64?, Date?) {
        let flags = try uint32()
        guard flags & ~UInt32(0x8000000F) == 0 else { throw RopeError("Unsupported SFTP file attributes.") }
        let size: UInt64? = flags & 1 != 0 ? try uint64() : nil
        if flags & 2 != 0 { _ = try uint32(); _ = try uint32() }
        let permissions: UInt32 = flags & 4 != 0 ? try uint32() : 0
        var modified: Date?
        if flags & 8 != 0 { _ = try uint32(); modified = Date(timeIntervalSince1970: Double(try uint32())) }
        if flags & 0x80000000 != 0 {
            let count = try uint32()
            guard count < 65_536 else { throw RopeError("Too many SFTP extended attributes.") }
            for _ in 0..<count { _ = try blob(); _ = try blob() }
        }
        let kind: EntryKind
        switch permissions & 0o170000 {
        case 0o040000: kind = .directory
        case 0o100000: kind = .file
        case 0o120000: kind = .symbolicLink
        default: kind = .other
        }
        return (kind, size, modified)
    }
}

enum Wire {
    static func uint32(_ value: UInt32) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
              UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
    }
    static func blob(_ data: Data) -> Data { uint32(UInt32(data.count)) + data }
    static func string(_ text: String) -> Data { blob(Data(text.utf8)) }
}

/// A small SFTP v3 directory client over the system SSH transport. No remote Python, shell listing, or name parsing.
final class SFTPClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.rope.sftp", qos: .userInitiated)
    private let executable: String
    private let arguments: () throws -> [String]
    private let sshProcesses: SSHProcesses?
    private let cancellation: CancellationToken
    private let timeout: TimeInterval
    private var transport: SFTPTransport?
    private var home = ""

    init(connection: SSHConnection, cancellation: CancellationToken? = nil, timeout: TimeInterval = 120,
         sshProcesses: SSHProcesses = .shared) {
        self.cancellation = CancellationToken(parent: cancellation)
        self.timeout = timeout
        self.sshProcesses = sshProcesses
        executable = "/usr/bin/ssh"
        arguments = { try connection.arguments(socketDirectory: sshProcesses.socketDirectory()) + ["-s", connection.destination, "sftp"] }
    }

    /// Also exercises the real protocol against a local sftp-server in integration tests.
    init(executable: String, arguments: [String]) {
        cancellation = CancellationToken()
        timeout = 120
        sshProcesses = nil
        self.executable = executable
        self.arguments = { arguments }
    }

    func connect() async throws -> String {
        try await perform {
            if self.transport != nil { return self.home }
            let transport = try SFTPTransport(executable: self.executable, arguments: self.arguments(),
                cancellation: self.cancellation, timeout: self.timeout, sshProcesses: self.sshProcesses)
            do {
                try transport.initialize()
                let home = try transport.realpath(".")
                guard home.hasPrefix("/"), !home.contains("\0") else { throw RopeError("The server did not return an absolute home directory.") }
                self.home = home
                self.transport = transport
                return home
            } catch { transport.close(); throw error }
        }
    }

    func list(_ path: String) async throws -> (String, [FileEntry]) {
        try await perform {
            let transport = try self.connected()
            let canonical = try transport.realpath(path)
            return (canonical, try transport.list(canonical))
        }
    }

    func stat(_ path: String) async throws -> FileEntry? {
        try await perform { try self.connected().stat(path) }
    }

    func lstat(_ path: String) async throws -> FileEntry? {
        try await perform { try self.connected().stat(path, followLinks: false) }
    }

    func readlink(_ path: String) async throws -> String {
        try await perform {
            let transport = try self.connected()
            var packet = try transport.request(19, Wire.string(path))
            let type = try packet.byte()
            if type == 101 { packet.offset = 0; try transport.requireStatus(&packet) }
            guard type == 104, try packet.uint32() > 0 else { throw RopeError("The server could not read this symbolic link.") }
            return try packet.string()
        }
    }

    func symlink(target: String, path: String) async throws {
        try await perform {
            let transport = try self.connected()
            // OpenSSH's deployed v3 protocol uses target first, then link path.
            var response = try transport.request(20, Wire.string(target) + Wire.string(path))
            try transport.requireStatus(&response)
        }
    }

    func makeDirectory(_ path: String, permissions: UInt32? = nil) async throws {
        try await perform {
            let transport = try self.connected()
            let attributes = permissions.map { Wire.uint32(4) + Wire.uint32($0) } ?? Wire.uint32(0)
            var response = try transport.request(14, Wire.string(path) + attributes)
            try transport.requireStatus(&response)
        }
    }

    func removeFile(_ path: String) async throws {
        try await perform {
            let transport = try self.connected()
            var response = try transport.request(13, Wire.string(path))
            do { try transport.requireStatus(&response) }
            catch let error as SFTPStatus where error.code == 2 { }
        }
    }

    func removeDirectory(_ path: String) async throws {
        try await perform {
            let transport = try self.connected()
            var response = try transport.request(15, Wire.string(path))
            try transport.requireStatus(&response)
        }
    }

    /// Deletes files, links, and folders with everything inside them. Links are removed, never followed.
    func remove(_ entries: [FileEntry]) async throws {
        try await perform { try self.connected().remove(entries) }
    }

    /// Standard v3 rename refuses an existing target; OpenSSH's extension replaces it atomically.
    func rename(_ source: String, to target: String, replacing: Bool) async throws {
        try await perform {
            let transport = try self.connected()
            var response = try transport.request(replacing ? 200 : 18,
                (replacing ? Wire.string("posix-rename@openssh.com") : Data()) + Wire.string(source) + Wire.string(target))
            try transport.requireStatus(&response)
        }
    }

    /// Renames several items in one pipelined batch without replacing anything. Every move is attempted;
    /// the first failure is reported afterwards.
    func move(_ moves: [(from: String, to: String)]) async throws {
        try await perform {
            let transport = try self.connected()
            let failures = try transport.statuses(moves.map { (18, Wire.string($0.from) + Wire.string($0.to)) })
            if let (index, error) = failures.first {
                throw RopeError("Couldn't move “\(RemotePath.name(moves[index].from))”: \(error.localizedDescription)")
            }
        }
    }

    func ensureDirectory(_ path: String) async throws {
        try await perform {
            let transport = try self.connected()
            if let entry = try transport.stat(path) {
                guard entry.isDirectory else { throw RopeError("The destination already exists as a file: \(path)") }
                return
            }
            var response = try transport.request(14, Wire.string(path) + Wire.uint32(0))
            try transport.requireStatus(&response)
        }
    }

    func close() {
        cancellation.cancel()
        queue.async { self.transport?.close(); self.transport = nil }
    }

    private func connected() throws -> SFTPTransport {
        try cancellation.check()
        guard let transport else { throw RopeError("Connect to a server first.") }
        return transport
    }

    private func perform<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try self.cancellation.check(); return try work() }) }
        }
    }
}

private final class SFTPTransport {
    private let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private let cancellation: CancellationToken
    private let timeout: TimeInterval
    private var sequence: UInt32 = 0
    private var errorTail = Data()
    private var closed = false

    init(executable: String, arguments: [String], cancellation: CancellationToken, timeout: TimeInterval,
         sshProcesses: SSHProcesses?) throws {
        self.cancellation = cancellation
        self.timeout = timeout
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ToolEnvironment.make()
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        for fd in [input.fileHandleForWriting.fileDescriptor, output.fileHandleForReading.fileDescriptor, errors.fileHandleForReading.fileDescriptor] {
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        }
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        if let sshProcesses { try sshProcesses.start(process) }
        else { try process.run() }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()
    }

    deinit { close() }
    func close() {
        guard !closed else { return }; closed = true
        try? input.fileHandleForWriting.close()
        CommandRunner.terminate(process)
        process.waitUntilExit()
        try? output.fileHandleForReading.close()
        try? errors.fileHandleForReading.close()
    }

    func initialize() throws {
        try send(Data([1]) + Wire.uint32(3))
        var packet = WireReader(data: try receive())
        guard try packet.byte() == 2, try packet.uint32() == 3 else { throw RopeError("This server does not support SFTP version 3.") }
    }

    func request(_ type: UInt8, _ data: Data) throws -> WireReader { try requests([(type, data)])[0] }

    /// Sends requests without waiting for each answer, keeping at most 64 in flight, and returns the
    /// responses in request order. Each response keeps its type as the first byte, without its request ID.
    func requests(_ payloads: [(UInt8, Data)]) throws -> [WireReader] {
        var responses = [WireReader?](repeating: nil, count: payloads.count), pending: [UInt32: Int] = [:]
        var sent = 0
        while sent < payloads.count || !pending.isEmpty {
            while sent < payloads.count, pending.count < 64 {
                sequence &+= 1
                pending[sequence] = sent
                try send(Data([payloads[sent].0]) + Wire.uint32(sequence) + payloads[sent].1)
                sent += 1
            }
            var packet = WireReader(data: try receive())
            let type = try packet.byte(), id = try packet.uint32()
            guard let index = pending.removeValue(forKey: id) else { throw RopeError("The SFTP response did not match its request.") }
            responses[index] = WireReader(data: Data([type]) + (try packet.bytes(packet.data.count - packet.offset)))
        }
        return responses.map { $0! }
    }

    /// Pipelined requests that answer with a status. Returns the failures with their request index.
    func statuses(_ payloads: [(UInt8, Data)], ignoringMissing: Bool = false) throws -> [(Int, Error)] {
        try requests(payloads).enumerated().compactMap { index, response in
            var response = response
            do { try requireStatus(&response); return nil }
            catch let status as SFTPStatus where ignoringMissing && status.code == 2 { return nil }
            catch { return (index, error) }
        }
    }

    /// Depth-first removal. Each folder's files are unlinked in one batch before the folder itself.
    func remove(_ entries: [FileEntry]) throws {
        let files = entries.filter { !$0.isDirectory }
        if let (index, error) = try statuses(files.map { (13, Wire.string($0.path)) }, ignoringMissing: true).first {
            throw RopeError("Couldn't delete “\(files[index].name)”: \(error.localizedDescription)")
        }
        for folder in entries where folder.isDirectory {
            // Name the folder in protocol errors; a lost connection stays typed so the browser can reconnect.
            let contents: [FileEntry]
            do { contents = try list(folder.path) }
            catch let error where !(error is SFTPConnectionLost) { throw RopeError("Couldn't delete “\(folder.name)”: \(error.localizedDescription)") }
            try remove(contents)
            var response = try request(15, Wire.string(folder.path))
            do { try requireStatus(&response) }
            catch { throw RopeError("Couldn't delete “\(folder.name)”: \(error.localizedDescription)") }
        }
    }

    func requireStatus(_ packet: inout WireReader) throws {
        guard try packet.byte() == 101 else { throw RopeError("Unexpected SFTP response.") }
        let code = try packet.uint32(), message = try packet.string()
        guard code == 0 else { throw SFTPStatus(code: code, message: message) }
    }

    func realpath(_ path: String) throws -> String {
        var packet = try request(16, Wire.string(path))
        let type = try packet.byte()
        if type == 101 { packet.offset = 0; try requireStatus(&packet) }
        guard type == 104, try packet.uint32() > 0 else { throw RopeError("The server could not resolve this directory.") }
        return try packet.string()
    }

    func stat(_ path: String, followLinks: Bool = true) throws -> FileEntry? {
        var packet = try request(followLinks ? 17 : 7, Wire.string(path))
        let type = try packet.byte()
        if type == 101 {
            packet.offset = 0
            do { try requireStatus(&packet) } catch let status as SFTPStatus where status.code == 2 { return nil }
        }
        guard type == 105 else { throw RopeError("Unexpected SFTP file attributes.") }
        let (kind, size, modified) = try packet.attributes()
        return FileEntry(name: (path as NSString).lastPathComponent, path: path, kind: kind, size: size, modified: modified)
    }

    func list(_ path: String) throws -> [FileEntry] {
        var open = try request(11, Wire.string(path))
        let type = try open.byte()
        if type == 101 { open.offset = 0; try requireStatus(&open) }
        guard type == 102 else { throw RopeError("The server could not open this directory.") }
        let handle = try open.blob()
        defer { _ = try? request(4, Wire.blob(handle)) }
        var result: [FileEntry] = []
        while true {
            var packet = try request(12, Wire.blob(handle))
            let type = try packet.byte()
            if type == 101 {
                packet.offset = 0
                do { try requireStatus(&packet) }
                catch let status as SFTPStatus where status.code == 1 { break }
                throw RopeError("The server ended a directory listing unexpectedly.")
            }
            guard type == 104 else { throw RopeError("Unexpected SFTP directory listing.") }
            let count = try packet.uint32()
            guard count < 100_000, result.count + Int(count) <= 200_000 else { throw RopeError("This directory has too many entries to display.") }
            for _ in 0..<count {
                let name = try packet.string()
                _ = try packet.blob() // Long listing text is never parsed.
                let (kind, size, modified) = try packet.attributes()
                guard name != ".", name != ".." else { continue }
                guard !name.isEmpty, !name.contains("/"), !name.contains("\0") else { throw RopeError("The server returned an invalid filename.") }
                result.append(FileEntry(name: name, path: RemotePath.join(path, name), kind: kind, size: size, modified: modified))
            }
        }
        return result
    }

    private func send(_ payload: Data) throws {
        let data = Wire.uint32(UInt32(payload.count)) + payload
        var offset = 0
        let deadline = Date().addingTimeInterval(timeout)
        while offset < data.count {
            try wait(input.fileHandleForWriting.fileDescriptor, event: Int16(POLLOUT), deadline: deadline)
            let count = data.withUnsafeBytes { Darwin.write(input.fileHandleForWriting.fileDescriptor, $0.baseAddress!.advanced(by: offset), data.count - offset) }
            if count > 0 { offset += count }
            else if count < 0, errno != EAGAIN && errno != EINTR { throw connectionError() }
        }
    }

    private func receive() throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        var header = WireReader(data: try read(4, deadline: deadline))
        let length = try header.uint32()
        guard length > 0, length <= 16 * 1024 * 1024 else { throw RopeError("The server sent an invalid SFTP packet size.") }
        return try read(Int(length), deadline: deadline)
    }

    private func read(_ length: Int, deadline: Date) throws -> Data {
        var result = Data(), buffer = [UInt8](repeating: 0, count: min(length, 65_536))
        while result.count < length {
            try wait(output.fileHandleForReading.fileDescriptor, event: Int16(POLLIN), deadline: deadline)
            let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &buffer, min(buffer.count, length - result.count))
            if count > 0 { result.append(contentsOf: buffer.prefix(count)) }
            else if count == 0 { throw connectionError() }
            else if errno != EAGAIN && errno != EINTR { throw connectionError() }
        }
        return result
    }

    private func wait(_ fd: Int32, event: Int16, deadline: Date) throws {
        while true {
            try cancellation.check()
            guard Date() < deadline else { throw SFTPConnectionLost(message: "The server did not respond. Try connecting again.") }
            var descriptors = [pollfd(fd: fd, events: event, revents: 0),
                               pollfd(fd: errors.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)]
            let ready = poll(&descriptors, 2, 100)
            drainErrors()
            if ready < 0 { if errno == EINTR { continue }; throw connectionError() }
            if descriptors[0].revents & (event | Int16(POLLHUP | POLLERR)) != 0 { return }
            if descriptors[0].revents & Int16(POLLNVAL) != 0 { throw connectionError() }
        }
    }

    private func drainErrors() {
        var bytes = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(errors.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
            guard count > 0 else { break }
            errorTail.append(contentsOf: bytes.prefix(count))
            if errorTail.count > 16_384 { errorTail.removeFirst(errorTail.count - 16_384) }
        }
    }

    private func connectionError() -> SFTPConnectionLost {
        drainErrors()
        let detail = String(decoding: errorTail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return SFTPConnectionLost(message: detail.isEmpty ? "The SSH connection closed. Check the server and your SSH authentication." : detail)
    }
}
