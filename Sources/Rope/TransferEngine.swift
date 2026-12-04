import Darwin
import Foundation

struct TransferUpdate {
    var detail: String
    var fileProgress: Double? = nil
    var output = ""
}

struct SCPPlan {
    let executable = "/usr/bin/scp"
    let arguments: [String]

    static func make(connection: SSHConnection, socketDirectory: String, source: String,
                     destination: String, direction: TransferDirection, compress: Bool) -> SCPPlan {
        var arguments = ["-p", "-S", "/usr/bin/ssh"]
        let ssh = connection.arguments(socketDirectory: socketDirectory)
        var index = 0
        while index < ssh.count {
            let flag = ssh[index]
            if flag == "-T" { index += 1; continue } // scp -T would disable filename verification.
            if ["-p", "-l", "-i", "-J", "-F", "-o", "-c"].contains(flag) {
                let value = ssh[index + 1]
                if flag == "-p" { arguments += ["-P", value] }
                else if flag == "-l" { arguments += ["-o", "User=\(value)"] }
                else { arguments += [flag, value] }
                index += 2
            } else {
                arguments += flag == "-a" ? ["-o", "ForwardAgent=no"] : [flag]
                index += 1
            }
        }
        if compress, !arguments.contains("-C") { arguments.append("-C") }
        arguments.append("--")
        if direction == .upload { arguments += [source, connection.destination + ":" + destination] }
        else { arguments += [connection.destination + ":" + escapeSource(source), destination] }
        return SCPPlan(arguments: arguments)
    }

    /// scp's SFTP source uses globbing. Escape it without involving a shell or weakening filename checks.
    static func escapeSource(_ source: String) -> String {
        source.reduce(into: "") { result, character in
            if "\\*?[]{}".contains(character) { result.append("\\") }
            result.append(character)
        }
    }
}

enum ParallelExecutor {
    static func run(count: Int, limit: Int, cancellation: CancellationToken,
                    operation: @escaping (Int, CancellationToken) async throws -> Void) async throws {
        let workers = CancellationToken(parent: cancellation)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            for _ in 0..<min(count, max(1, limit)) {
                let index = next; next += 1
                group.addTask { try workers.check(); try await operation(index, workers) }
            }
            do {
                while try await group.next() != nil {
                    try cancellation.check()
                    if next < count {
                        let index = next; next += 1
                        group.addTask { try workers.check(); try await operation(index, workers) }
                    }
                }
            } catch {
                workers.cancel(); group.cancelAll()
                throw error
            }
        }
    }
}

enum LocalFiles {
    static func entry(_ path: String) throws -> FileEntry? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw RopeError("Could not inspect \(path): \(String(cString: strerror(errno)))")
        }
        let kind: EntryKind
        switch info.st_mode & S_IFMT {
        case S_IFDIR: kind = .directory
        case S_IFREG: kind = .file
        case S_IFLNK: kind = .symbolicLink
        default: kind = .other
        }
        return FileEntry(name: (path as NSString).lastPathComponent, path: path, kind: kind,
                         size: UInt64(max(0, info.st_size)), modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)))
    }

    static func device(_ path: String) -> dev_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_dev : nil
    }

    static func exists(_ target: String) -> RopeError {
        RopeError("An item named “\(RemotePath.name(target))” already exists in “\(RemotePath.name(RemotePath.parent(target)))”.")
    }

    /// Renames without replacing anything. A case-only rename on a case-insensitive volume finds the same
    /// file at the target, so it is allowed.
    static func rename(_ source: String, to target: String) throws {
        var from = stat(), to = stat()
        let sameFile = lstat(source, &from) == 0 && lstat(target, &to) == 0 && from.st_dev == to.st_dev && from.st_ino == to.st_ino
        guard (sameFile ? Darwin.rename(source, target) : renamex_np(source, target, UInt32(RENAME_EXCL))) == 0 else {
            if errno == EEXIST { throw exists(target) }
            throw RopeError("Couldn't move “\(RemotePath.name(source))”: \(String(cString: strerror(errno)))")
        }
    }

    static func commit(_ source: String, to target: String, policy: CollisionPolicy) throws -> Bool {
        let result = policy == .skip ? renamex_np(source, target, UInt32(RENAME_EXCL)) : Darwin.rename(source, target)
        if result == 0 { return true }
        if policy == .skip, errno == EEXIST { return false }
        throw RopeError("Could not finish \(target): \(String(cString: strerror(errno)))")
    }
}

private struct PlannedEntry {
    let source: String
    let target: String
    let kind: EntryKind
    let linkTarget: String?
}

private actor StagingRegistry {
    private var directories: [String] = []
    private var files = Set<String>()
    func directory(_ path: String) { directories.append(path) }
    func started(_ path: String) { files.insert(path) }
    func finished(_ path: String) { files.remove(path) }
    func snapshot() -> ([String], [String]) { (Array(files), directories) }
}

private actor TransferProgress {
    private let total: Int
    private let update: (TransferUpdate) -> Void
    private var copied = 0
    private var skipped: Int
    private var active = 0
    private var lastEmission = Date.distantPast

    init(total: Int, skipped: Int, update: @escaping (TransferUpdate) -> Void) {
        self.total = total; self.skipped = skipped; self.update = update
    }
    func started(_ name: String) {
        active += 1
        emit(name)
    }
    func finished(_ name: String, copied: Bool) {
        active -= 1
        if copied { self.copied += 1 } else { skipped += 1 }
        emit(name, force: self.copied + skipped == total)
    }
    private func emit(_ name: String, force: Bool = false) {
        guard force || Date().timeIntervalSince(lastEmission) >= 0.1 else { return }
        lastEmission = Date()
        let done = copied + skipped
        // scp disables its byte meter without a terminal. Report completed files honestly.
        update(TransferUpdate(detail: "\(done) of \(total) files · \(active) active · \(name)",
                              fileProgress: done == 0 ? nil : Double(done) / Double(max(1, total))))
    }
    func summary() -> String { total == 0 ? "Folder transfer complete" : "\(copied) transferred · \(skipped) skipped" }
}

enum TransferEngine {
    static func validateSources(_ sources: [String]) throws {
        guard !sources.isEmpty else { throw RopeError("Choose at least one file or folder.") }
        var names = Set<String>()
        for source in sources {
            let name = (source as NSString).lastPathComponent
            guard source.hasPrefix("/"), source != "/", !source.contains("\0"), !name.isEmpty else {
                throw RopeError("Choose a file or folder with an absolute path.")
            }
            guard names.insert(name.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                throw RopeError("Two selected items have the same name: \(name). Send them separately to avoid overwriting one another.")
            }
        }
    }

    static func run(_ request: TransferRequest, parallelTransfers: Int = 3, cancellation: CancellationToken,
                    execute: @escaping (SCPPlan, CancellationToken) async throws -> CommandResult = executeSCP,
                    update: @escaping (TransferUpdate) -> Void) async throws -> String {
        try validateSources(request.sources)
        try cancellation.check()
        let connection = try request.server.parsed()
        let client = SFTPClient(connection: connection, cancellation: cancellation)
        let staging = StagingRegistry()
        defer { client.close() }
        do {
            update(TransferUpdate(detail: "Preparing files…"))
            _ = try await client.connect() // Authenticate once before launching parallel SSH channels.
            guard request.destination.hasPrefix("/"), !request.destination.contains("\0") else { throw RopeError("Choose an absolute destination folder.") }
            let destination = request.direction == .download
                ? URL(fileURLWithPath: request.destination).resolvingSymlinksInPath().path : request.destination
            let plan = try await enumerate(request, destination: destination, client: client, cancellation: cancellation)
            var work: [PlannedEntry] = [], blocked: [String] = [], skipped = 0
            var destinationCache: [String: [String: FileEntry]] = [:]
            for entry in plan {
                try cancellation.check()
                if blocked.contains(where: { entry.target.hasPrefix($0 + "/") }) {
                    if entry.kind != .directory { skipped += 1 }; continue
                }
                let existing: FileEntry?
                if request.direction == .upload {
                    let parent = RemotePath.parent(entry.target)
                    if destinationCache[parent] == nil {
                        destinationCache[parent] = Dictionary(uniqueKeysWithValues: try await client.list(parent).1.map { ($0.name, $0) })
                    }
                    existing = destinationCache[parent]?[(entry.target as NSString).lastPathComponent]
                } else { existing = try LocalFiles.entry(entry.target) }
                if entry.kind == .directory {
                    if let existing {
                        if existing.isDirectory { continue }
                        if request.policy == .skip { blocked.append(entry.target); continue }
                        throw RopeError("A folder cannot be merged into a file or symbolic link: \(entry.target)")
                    }
                    if request.direction == .upload {
                        try await client.makeDirectory(entry.target)
                        destinationCache[entry.target] = [:]
                    }
                    else { try FileManager.default.createDirectory(atPath: entry.target, withIntermediateDirectories: false) }
                } else if existing != nil, request.policy == .skip { skipped += 1
                } else {
                    if existing?.isDirectory == true { throw RopeError("A file cannot replace a folder: \(entry.target)") }
                    work.append(entry)
                }
            }

            var stagingByParent: [String: String] = [:]
            for parent in Set(work.map { ($0.target as NSString).deletingLastPathComponent }).sorted() {
                try cancellation.check()
                let path = RemotePath.join(parent, ".rope-transfer-\(UUID().uuidString)")
                if request.direction == .upload { try await client.makeDirectory(path, permissions: 0o700) }
                else { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
                await staging.directory(path); stagingByParent[parent] = path
            }
            let files = work, directories = stagingByParent
            let progress = TransferProgress(total: files.count + skipped, skipped: skipped, update: update)
            let socket = try SSHProcesses.shared.socketDirectory()
            try await ParallelExecutor.run(count: files.count, limit: min(8, max(1, parallelTransfers)), cancellation: cancellation) { index, worker in
                let entry = files[index], parent = (files[index].target as NSString).deletingLastPathComponent
                let temporary = RemotePath.join(directories[parent]!, UUID().uuidString)
                try worker.check()
                await staging.started(temporary)
                await progress.started((entry.source as NSString).lastPathComponent)
                if let linkTarget = entry.linkTarget {
                    if request.direction == .upload { try await client.symlink(target: linkTarget, path: temporary) }
                    else { try FileManager.default.createSymbolicLink(atPath: temporary, withDestinationPath: linkTarget) }
                } else {
                    let scp = SCPPlan.make(connection: connection, socketDirectory: socket,
                        source: entry.source, destination: temporary, direction: request.direction, compress: request.server.compressTransfers)
                    let result = try await execute(scp, worker)
                    guard result.status == 0 else { throw RopeError("scp could not transfer \(entry.source). Retry starts this file again.\n\n\(result.output)") }
                }
                try worker.check()
                let copied: Bool
                if request.direction == .upload {
                    copied = try await commitRemote(temporary, to: entry.target, policy: request.policy, client: client)
                    if !copied { try await client.removeFile(temporary) }
                } else {
                    copied = try LocalFiles.commit(temporary, to: entry.target, policy: request.policy)
                    if !copied { try FileManager.default.removeItem(atPath: temporary) }
                }
                await staging.finished(temporary)
                await progress.finished((entry.source as NSString).lastPathComponent, copied: copied)
            }
            await cleanup(staging, request: request, client: client, connection: connection, reconnect: false)
            return await progress.summary()
        } catch {
            await cleanup(staging, request: request, client: client, connection: connection, reconnect: cancellation.isCancelled)
            if cancellation.isCancelled { throw CancellationError() }
            throw error
        }
    }

    static func executeSCP(_ plan: SCPPlan, _ cancellation: CancellationToken) async throws -> CommandResult {
        try await Task.detached(priority: .userInitiated) {
            try CommandRunner.run(plan.executable, plan.arguments, cancellation: cancellation, sshProcesses: .shared)
        }.value
    }

    private static func enumerate(_ request: TransferRequest, destination: String, client: SFTPClient,
                                  cancellation: CancellationToken) async throws -> [PlannedEntry] {
        var pending: [(String, String, FileEntry?)] = request.sources.reversed().map {
            ($0, RemotePath.join(destination, ($0 as NSString).lastPathComponent), nil)
        }
        var result: [PlannedEntry] = [], targets = Set<String>()
        while let (source, target, listedEntry) = pending.popLast() {
            try cancellation.check()
            guard targets.insert(target.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                throw RopeError("Two source paths map to the same destination: \(target)")
            }
            guard result.count < 200_000 else { throw RopeError("This selection has too many entries. Send smaller groups.") }
            let entry: FileEntry?
            if request.direction == .upload { entry = try LocalFiles.entry(source) }
            else if let listedEntry { entry = listedEntry }
            else { entry = try await client.lstat(source) }
            guard let entry else { throw RopeError("The source is no longer available: \(source)") }
            guard entry.kind != .other else { throw RopeError("Only regular files, folders, and symbolic links can be transferred: \(source)") }
            var linkTarget: String?
            if entry.kind == .symbolicLink {
                if request.direction == .upload { linkTarget = try FileManager.default.destinationOfSymbolicLink(atPath: source) }
                else { linkTarget = try await client.readlink(source) }
            }
            result.append(PlannedEntry(source: source, target: target, kind: entry.kind, linkTarget: linkTarget))
            if entry.isDirectory {
                if request.direction == .upload {
                    for name in try FileManager.default.contentsOfDirectory(atPath: source).sorted().reversed() {
                        pending.append((RemotePath.join(source, name), RemotePath.join(target, name), nil))
                    }
                } else {
                    for child in try await client.list(source).1.sorted(by: { $0.name < $1.name }).reversed() {
                        pending.append((child.path, RemotePath.join(target, child.name), child))
                    }
                }
            }
        }
        return result
    }

    private static func commitRemote(_ source: String, to target: String, policy: CollisionPolicy, client: SFTPClient) async throws -> Bool {
        if policy == .skip {
            do { try await client.rename(source, to: target, replacing: false); return true }
            catch { if try await client.lstat(target) != nil { return false }; throw error }
        }
        do { try await client.rename(source, to: target, replacing: true); return true }
        catch let error as SFTPStatus where error.code == 8 {
            guard try await client.lstat(target) == nil else {
                throw RopeError("This server cannot replace files atomically. The existing file has been kept: \(target)")
            }
            try await client.rename(source, to: target, replacing: false); return true
        }
    }

    private static func cleanup(_ staging: StagingRegistry, request: TransferRequest, client: SFTPClient,
                                connection: SSHConnection, reconnect: Bool) async {
        let (files, directories) = await staging.snapshot()
        guard !directories.isEmpty else { return }
        if request.direction == .download {
            for path in files { try? FileManager.default.removeItem(atPath: path) }
            for path in directories { _ = rmdir(path) } // Never recursively remove a directory that gained unknown files.
            return
        }
        let deadline = reconnect ? Date().addingTimeInterval(5) : Date.distantFuture
        let cleanupClient = reconnect ? SFTPClient(connection: SSHConnection(destination: connection.destination,
            options: ["-o", "BatchMode=yes"] + connection.options), timeout: 5) : client
        defer { if reconnect { cleanupClient.close() } }
        if reconnect, (try? await cleanupClient.connect()) == nil { return }
        for path in files where Date() < deadline {
            do { try await cleanupClient.removeFile(path) } catch { break }
        }
        for path in directories where Date() < deadline {
            do { try await cleanupClient.removeDirectory(path) }
            catch is SFTPStatus { continue }
            catch { break }
        }
    }
}
