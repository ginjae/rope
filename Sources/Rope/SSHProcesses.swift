import Darwin
import Foundation

/// Tracks the SSH/SCP processes and multiplexed connections owned by one Rope instance.
final class SSHProcesses: @unchecked Sendable {
    static let shared = SSHProcesses()

    private let lock = NSLock()
    private var directory: String?
    private var processes: [ObjectIdentifier: Process] = [:]
    private var shuttingDown = false

    func socketDirectory() throws -> String {
        try lock.withLock {
            guard !shuttingDown else { throw CancellationError() }
            if let directory { return directory }
            // OpenSSH also appends a temporary suffix to its socket path, so keep the directory short.
            var template = "/tmp/rope-\(getuid())-XXXXXX".utf8CString
            guard let path = template.withUnsafeMutableBufferPointer({ buffer in
                mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
            }) else {
                throw RopeError("Could not create the SSH connection directory.")
            }
            directory = path
            return path
        }
    }

    func start(_ process: Process) throws {
        try lock.withLock {
            guard !shuttingDown else { throw CancellationError() }
            process.terminationHandler = { [weak self] process in self?.remove(process) }
            try process.run()
            processes[ObjectIdentifier(process)] = process
        }
    }

    private func remove(_ process: Process) {
        lock.withLock { _ = processes.removeValue(forKey: ObjectIdentifier(process)) }
    }

    /// Call off the main thread after transfer cancellation has had a chance to clean up.
    func shutdown() {
        let (directory, running) = lock.withLock {
            shuttingDown = true
            return (directory, Array(processes.values))
        }
        // Stop clients first so they cannot create a new master after we list the sockets.
        DispatchQueue.concurrentPerform(iterations: running.count) { index in
            let process = running[index]
            CommandRunner.terminate(process)
            process.waitUntilExit()
        }
        guard let directory, let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return }
        DispatchQueue.concurrentPerform(iterations: names.count) { index in
            let socket = directory + "/" + names[index]
            var info = stat()
            guard lstat(socket, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { return }
            // The explicit socket is sufficient. Ignore user config, and never open a new connection.
            let result = try? CommandRunner.run("/usr/bin/ssh", ["-F", "/dev/null", "-S", socket, "-O", "exit", "localhost"], timeout: 1)
            guard result?.status == 0 else { return }
            // The master acknowledges the request before it removes the socket on exit.
            let deadline = DispatchTime.now() + .milliseconds(250)
            while DispatchTime.now() < deadline, lstat(socket, &info) == 0 { usleep(5_000) }
        }
        _ = rmdir(directory)
    }
}
