import Foundation
import Darwin

final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let parent: CancellationToken?
    init(parent: CancellationToken? = nil) { self.parent = parent }
    var isCancelled: Bool {
        lock.lock(); let own = cancelled; lock.unlock()
        return own || parent?.isCancelled == true
    }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func check() throws { if isCancelled { throw CancellationError() } }
}

struct CommandResult {
    let status: Int32
    let output: String
    func checked() throws -> String {
        guard status == 0 else { throw RopeError(output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "The command exited with status \(status)." : output) }
        return output
    }
}

enum ToolEnvironment {
    static func make() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["USER"] = NSUserName()
        environment["LC_ALL"] = "C"
        // OpenSSH keeps key handling, Keychain integration, and known_hosts verification.
        if let askpass = Bundle.main.url(forResource: "ssh-askpass", withExtension: nil) {
            environment["SSH_ASKPASS"] = askpass.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["DISPLAY"] = environment["DISPLAY"] ?? "rope:0"
        }
        return environment
    }

    static func socketDirectory() throws -> String {
        let path = "/tmp/rope-\(getuid())"
        if mkdir(path, 0o700) != 0, errno != EEXIST { throw RopeError("Could not create the SSH connection directory.") }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw RopeError("The SSH connection directory is not private: \(path)")
        }
        return path
    }
}

/// A blocking worker, always called off the main thread. Polling drains output and keeps cancellation bounded.
enum CommandRunner {
    static func run(_ executable: String, _ arguments: [String], cancellation: CancellationToken = CancellationToken(),
                    timeout: TimeInterval? = nil, environment: [String: String] = [:],
                    output: ((String) -> Void)? = nil) throws -> CommandResult {
        try cancellation.check()
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ToolEnvironment.make().merging(environment) { _, new in new }
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        let fd = pipe.fileHandleForReading.fileDescriptor
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        try process.run()
        try? pipe.fileHandleForWriting.close()
        defer {
            if process.isRunning { terminate(process) }
            process.waitUntilExit()
            try? pipe.fileHandleForReading.close()
        }
        var tail = Data(), buffer = [UInt8](repeating: 0, count: 16_384), eof = false
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        while !eof {
            try cancellation.check()
            if let deadline, Date() > deadline { throw RopeError("The command timed out.") }
            var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollFD, 1, 100)
            if ready < 0 { if errno == EINTR { continue }; throw RopeError("Could not read command output.") }
            if ready > 0 {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count > 0 {
                    let data = Data(buffer.prefix(count))
                    tail.append(data)
                    if tail.count > 524_288 { tail.removeFirst(tail.count - 524_288) }
                    output?(String(decoding: data, as: UTF8.self))
                } else if count == 0 { eof = true
                } else if errno != EAGAIN && errno != EINTR { throw RopeError("The command output closed unexpectedly.") }
            } else if !process.isRunning { eof = true }
        }
        process.waitUntilExit()
        try cancellation.check()
        return CommandResult(status: process.terminationStatus, output: String(decoding: tail, as: UTF8.self))
    }

    static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        // Foundation gives spawned processes their own process group; only signal a group we can verify.
        let pid = process.processIdentifier
        let target = getpgid(pid) == pid ? -pid : pid
        kill(target, SIGTERM)
        let deadline = Date().addingTimeInterval(1)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning { kill(target, SIGKILL) }
    }
}
