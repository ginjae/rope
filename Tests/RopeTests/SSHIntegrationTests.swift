import Darwin
import Foundation
import XCTest
@testable import Rope

/// Opt in with ROPE_RUN_SSH_TESTS=1. Uses a disposable localhost SSH server and generated keys only.
final class SSHIntegrationTests: XCTestCase {
    func testShutdownClosesOnlyOwnedSSHConnections() async throws {
        guard ProcessInfo.processInfo.environment["ROPE_RUN_SSH_TESTS"] == "1" else { throw XCTSkip("Requires the disposable localhost SSH fixture.") }
        let fixture = try SSHFixture()
        let owner = SSHProcesses(), other = SSHProcesses()
        defer {
            owner.shutdown()
            other.shutdown()
            fixture.close()
        }
        let connection = try SSHConnection.parse(fixture.command)
        let ownerClient = SFTPClient(connection: connection, sshProcesses: owner)
        let otherClient = SFTPClient(connection: connection, sshProcesses: other)
        let ownerDirectory = try owner.socketDirectory(), otherDirectory = try other.socketDirectory()
        let home = try await ownerClient.connect()
        _ = try await otherClient.connect()

        func checkMaster(in directory: String) throws -> String {
            try CommandRunner.run("/usr/bin/ssh", connection.arguments(socketDirectory: directory) + ["-O", "check", connection.destination],
                                  timeout: 2).checked()
        }
        XCTAssertNotEqual(try checkMaster(in: ownerDirectory), try checkMaster(in: otherDirectory))
        await Task.detached { owner.shutdown() }.value

        XCTAssertFalse(FileManager.default.fileExists(atPath: ownerDirectory))
        XCTAssertThrowsError(try checkMaster(in: ownerDirectory))
        let lateClient = SFTPClient(connection: connection, sshProcesses: owner)
        do {
            _ = try await lateClient.connect()
            XCTFail("Shutdown should prevent a new session.")
        } catch is CancellationError { }
        let (otherPath, _) = try await otherClient.list(home)
        XCTAssertEqual(otherPath, home)
        XCTAssertNoThrow(try checkMaster(in: otherDirectory))
    }

    func testRealSSHTransfersAndChosenDestination() async throws {
        guard ProcessInfo.processInfo.environment["ROPE_RUN_SSH_TESTS"] == "1" else {
            throw XCTSkip("Set ROPE_RUN_SSH_TESTS=1 to run the disposable localhost SSH integration test.")
        }
        let fixture = try SSHFixture()
        defer { fixture.close() }
        let server = ServerProfile(name: "Local Fixture", source: .command, connection: fixture.command)
        let client = SFTPClient(connection: try server.parsed())
        defer { client.close() }
        let home = try await client.connect()
        XCTAssertEqual(URL(fileURLWithPath: home).resolvingSymlinksInPath(), fixture.remote.resolvingSymlinksInPath())
        let names = ["plain.txt", "한글 ' $[x]*?.txt", "line\nbreak.txt", "back\\slash.txt", "braces{a,b}.txt"]
        for name in names { try Data(("content: " + name).utf8).write(to: fixture.source.appendingPathComponent(name)) }
        try FileManager.default.createDirectory(at: fixture.source.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: fixture.source.appendingPathComponent("folder/nested.txt"))
        try FileManager.default.createSymbolicLink(atPath: fixture.source.appendingPathComponent("folder/link").path, withDestinationPath: "nested.txt")
        let sources = (names + ["folder"]).map { fixture.source.appendingPathComponent($0).path }
        let quickDirectory = RemotePath.join(home, "Chosen Folder")
        try await client.ensureDirectory(quickDirectory)
        let upload = TransferRequest(server: server, direction: .upload, sources: sources, destination: quickDirectory, quickSend: true)
        _ = try await TransferEngine.run(upload, parallelTransfers: 3, cancellation: CancellationToken()) { _ in }
        let (_, uploaded) = try await client.list(quickDirectory)
        XCTAssertEqual(Set(uploaded.map(\.name)), Set(names + ["folder"]))
        let download = TransferRequest(server: server, direction: .download, sources: uploaded.map(\.path), destination: fixture.download.path, quickSend: false)
        _ = try await TransferEngine.run(download, parallelTransfers: 3, cancellation: CancellationToken()) { _ in }
        for name in names {
            XCTAssertEqual(try Data(contentsOf: fixture.source.appendingPathComponent(name)), try Data(contentsOf: fixture.download.appendingPathComponent(name)))
        }
        XCTAssertEqual(try String(contentsOf: fixture.download.appendingPathComponent("folder/nested.txt"), encoding: .utf8), "nested")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.download.appendingPathComponent("folder/link").path), "nested.txt")
        try Data("updated".utf8).write(to: fixture.source.appendingPathComponent("plain.txt"))
        try Data("new nested file".utf8).write(to: fixture.source.appendingPathComponent("folder/new.txt"))
        let skip = try await TransferEngine.run(upload, cancellation: CancellationToken()) { _ in }
        XCTAssertTrue(skip.contains("skipped"))
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: quickDirectory).appendingPathComponent("plain.txt"), encoding: .utf8), "content: plain.txt")
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: quickDirectory).appendingPathComponent("folder/new.txt"), encoding: .utf8), "new nested file")
        var replace = upload; replace.policy = .replace
        _ = try await TransferEngine.run(replace, cancellation: CancellationToken()) { _ in }
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: quickDirectory).appendingPathComponent("plain.txt"), encoding: .utf8), "updated")
        var replaceDownload = download; replaceDownload.policy = .replace
        _ = try await TransferEngine.run(replaceDownload, cancellation: CancellationToken()) { _ in }
        XCTAssertEqual(try String(contentsOf: fixture.download.appendingPathComponent("plain.txt"), encoding: .utf8), "updated")
        let (_, rootEntries) = try await client.list(quickDirectory)
        XCTAssertFalse(rootEntries.contains { $0.name.hasPrefix(".rope-transfer-") })
        let (_, nestedEntries) = try await client.list(quickDirectory + "/folder")
        XCTAssertFalse(nestedEntries.contains { $0.name.hasPrefix(".rope-transfer-") })
    }

    func testCancelledSCPKeepsOriginalCleansStagingAndRestartsOnRetry() async throws {
        guard ProcessInfo.processInfo.environment["ROPE_RUN_SSH_TESTS"] == "1" else { throw XCTSkip("Requires the disposable localhost SSH fixture.") }
        let fixture = try SSHFixture()
        defer { fixture.close() }
        let source = fixture.source.appendingPathComponent("large.bin")
        let original = Data("original contents".utf8), replacement = Data(repeating: 42, count: 2 * 1024 * 1024)
        try replacement.write(to: source)
        try original.write(to: fixture.remote.appendingPathComponent("large.bin"))
        let server = ServerProfile(name: "Local Fixture", source: .command, connection: fixture.command)
        var request = TransferRequest(server: server, direction: .upload, sources: [source.path], destination: fixture.remote.path, quickSend: false)
        request.policy = .replace
        let token = CancellationToken(), started = CopyStarted()
        let job = Task {
            try await TransferEngine.run(request, cancellation: token, execute: { plan, worker in
                await started.mark()
                return try await TransferEngine.executeSCP(SCPPlan(arguments: ["-l", "128"] + plan.arguments), worker)
            }) { _ in }
        }
        for _ in 0..<200 {
            if await started.value { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(500))
        token.cancel()
        do { _ = try await job.value; XCTFail("Expected cancellation") } catch is CancellationError { }
        XCTAssertEqual(try Data(contentsOf: fixture.remote.appendingPathComponent("large.bin")), original)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: fixture.remote.path).contains { $0.hasPrefix(".rope-transfer-") })
        _ = try await TransferEngine.run(request, cancellation: CancellationToken()) { _ in }
        XCTAssertEqual(try Data(contentsOf: fixture.remote.appendingPathComponent("large.bin")), replacement)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: fixture.remote.path).contains { $0.hasPrefix(".rope-transfer-") })
    }

    func testSkipProtectsAFileCreatedAfterPlanning() async throws {
        guard ProcessInfo.processInfo.environment["ROPE_RUN_SSH_TESTS"] == "1" else { throw XCTSkip("Requires the disposable localhost SSH fixture.") }
        let fixture = try SSHFixture()
        defer { fixture.close() }
        let source = fixture.source.appendingPathComponent("race.txt"), target = fixture.remote.appendingPathComponent("race.txt")
        try Data("source".utf8).write(to: source)
        let server = ServerProfile(name: "Local Fixture", source: .command, connection: fixture.command)
        let request = TransferRequest(server: server, direction: .upload, sources: [source.path], destination: fixture.remote.path, quickSend: false)
        let summary = try await TransferEngine.run(request, cancellation: CancellationToken(), execute: { plan, worker in
            let result = try await TransferEngine.executeSCP(plan, worker)
            try Data("created after planning".utf8).write(to: target)
            return result
        }) { _ in }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "created after planning")
        XCTAssertEqual(summary, "0 transferred · 1 skipped")
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: fixture.remote.path).contains { $0.hasPrefix(".rope-transfer-") })
    }

    @MainActor func testQuickSendUsesHomeOrChosenFolderAndRetryKeepsTheDestination() async throws {
        guard ProcessInfo.processInfo.environment["ROPE_RUN_SSH_TESTS"] == "1" else { throw XCTSkip("Requires the disposable localhost SSH fixture.") }
        let fixture = try SSHFixture()
        defer { fixture.close() }
        let server = ServerProfile(name: "Local Fixture", source: .command, connection: fixture.command)
        let source = fixture.source.appendingPathComponent("selected.txt")
        try Data("source".utf8).write(to: source)
        let chosen = fixture.remote.appendingPathComponent("Chosen Folder")
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        for directory in [fixture.remote, chosen] { try Data("existing".utf8).write(to: directory.appendingPathComponent("selected.txt")) }
        let store = AppStore(preferencesURL: fixture.root.appendingPathComponent("preferences.json"))
        for path in ["~", "~/Chosen Folder"] {
            store.prepareUpload([source], server: server, path: path, quick: true)
            let deadline = Date().addingTimeInterval(5)
            while store.preparing, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(store.errorMessage)
            let expected = path == "~" ? fixture.remote : chosen
            XCTAssertEqual((store.confirmation?.request.destination).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }, expected.resolvingSymlinksInPath())
            if path == "~" { store.confirmation = nil }
        }
        let request = try XCTUnwrap(store.confirmation?.request)
        store.confirmation = nil
        store.enqueue(request)
        let deadline = Date().addingTimeInterval(5)
        while store.activeTransferCount > 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.transfers.first?.state, .completed)
        store.retryTransfer(request.id)
        while store.preparing, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual((store.confirmation?.request.destination).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }, chosen.resolvingSymlinksInPath())
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.remote.appendingPathComponent("rope").path))
        XCTAssertNil(store.selectedServerID)
    }
}

private final class SSHFixture {
    let root: URL
    let remote: URL
    let source: URL
    let download: URL
    let command: String
    private let daemon: Process

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("rope-ssh-\(UUID().uuidString)")
        remote = root.appendingPathComponent("remote"); source = root.appendingPathComponent("source"); download = root.appendingPathComponent("download")
        for url in [remote, source, download] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let hostKey = root.appendingPathComponent("host_key"), userKey = root.appendingPathComponent("user key's file")
        for key in [hostKey, userKey] {
            _ = try CommandRunner.run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", key.path], timeout: 10).checked()
        }
        let port = try Self.port()
        let publicKey = try String(contentsOf: hostKey.appendingPathExtension("pub"), encoding: .utf8).split(separator: " ").prefix(2).joined(separator: " ")
        let knownHosts = root.appendingPathComponent("known_hosts")
        try "[127.0.0.1]:\(port) \(publicKey)\n".write(to: knownHosts, atomically: true, encoding: .utf8)
        let config = root.appendingPathComponent("sshd_config")
        try """
        ListenAddress 127.0.0.1
        Port \(port)
        HostKey \(hostKey.path)
        PidFile \(root.path)/sshd.pid
        AuthorizedKeysFile "\(userKey.path).pub"
        StrictModes no
        UsePAM no
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        AuthenticationMethods publickey
        AllowUsers \(NSUserName())
        LogLevel ERROR
        ForceCommand internal-sftp -d \(remote.path)
        Subsystem sftp /usr/libexec/sftp-server -d \(remote.path)
        """.write(to: config, atomically: true, encoding: .utf8)
        command = (["ssh", "-F", "/dev/null", "-p", "\(port)", "-i", userKey.path,
                    "-o", "UserKnownHostsFile=\(knownHosts.path)", "-o", "StrictHostKeyChecking=yes", "-o", "IdentitiesOnly=yes",
                    "\(NSUserName())@127.0.0.1"]).map(Shell.quote).joined(separator: " ")
        daemon = Process(); daemon.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        daemon.arguments = ["-D", "-e", "-f", config.path]
        let log = root.appendingPathComponent("sshd.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        daemon.standardError = try FileHandle(forWritingTo: log); daemon.standardOutput = FileHandle.nullDevice
        try daemon.run()
        usleep(250_000)
        guard daemon.isRunning else { throw RopeError(try String(contentsOf: log, encoding: .utf8)) }
    }

    func close() {
        if let connection = try? SSHConnection.parse(command), let sockets = try? SSHProcesses.shared.socketDirectory() {
            _ = try? CommandRunner.run("/usr/bin/ssh", connection.arguments(socketDirectory: sockets) + ["-O", "exit", connection.destination], timeout: 5)
        }
        CommandRunner.terminate(daemon)
        // waitUntilExit can wait forever on the main thread inside an async test; terminate already waited.
        try? FileManager.default.removeItem(at: root)
    }

    private static func port() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RopeError("Could not open a test socket.") }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0 else { throw RopeError("Could not bind a test socket.") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        return UInt16(bigEndian: address.sin_port)
    }
}

private actor CopyStarted {
    private(set) var value = false
    func mark() { value = true }
}
