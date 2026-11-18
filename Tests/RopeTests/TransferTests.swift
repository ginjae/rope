import Foundation
import XCTest
@testable import Rope

final class TransferTests: XCTestCase {
    func testSourceCollisionPrevention() throws {
        XCTAssertThrowsError(try TransferEngine.validateSources(["/one/file", "/two/file"]))
        XCTAssertThrowsError(try TransferEngine.validateSources(["/one/File", "/two/file"]))
        XCTAssertThrowsError(try TransferEngine.validateSources(["relative"]))
        XCTAssertThrowsError(try TransferEngine.validateSources(["/"]))
        XCTAssertNoThrow(try TransferEngine.validateSources(["/home/a space", "/home/한글's file"]))
    }

    func testSCPOptionsKeepSSHArgumentsLiteralAndUseCorrectPortAndUserFlags() throws {
        let connection = try SSHConnection.parse(#"ssh -p2222 -l test -a -i "~/key with a quote's name" host"#)
        let plan = SCPPlan.make(connection: connection, socketDirectory: "/tmp/private", source: "/tmp/file",
                                destination: "/home/test/stage", direction: .upload, compress: false)
        let args = plan.arguments
        XCTAssertEqual(plan.executable, "/usr/bin/scp")
        XCTAssertFalse(args.contains("-T"))
        XCTAssertFalse(args.contains("-O"))
        XCTAssertFalse(args.contains("-r"))
        XCTAssertFalse(args.contains("-l")) // scp -l means bandwidth, not user.
        XCTAssertTrue(args.contains("User=test"))
        XCTAssertTrue(args.contains("ForwardAgent=no"))
        XCTAssertTrue(args.contains(NSHomeDirectory() + "/key with a quote's name"))
        XCTAssertEqual(args[args.firstIndex(of: "-P")! + 1], "2222")
        XCTAssertEqual(Array(args.suffix(3)), ["--", "/tmp/file", "host:/home/test/stage"])
    }

    func testRemoteDownloadEscapesOnlySFTPGlobs() throws {
        let plan = SCPPlan.make(connection: try SSHConnection.parse("host"), socketDirectory: "/tmp/private",
                                source: "/home/한글 ' $[x]*?\\file\n.txt", destination: "/tmp/stage", direction: .download, compress: true)
        XCTAssertEqual(plan.arguments[plan.arguments.count - 2], "host:/home/한글 ' $\\[x\\]\\*\\?\\\\file\n.txt")
        XCTAssertTrue(plan.arguments.contains("-C"))
    }

    func testLocalCommitDoesNotOverwriteInSkipModeAndDoesNotFollowSymlinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target"), stage = root.appendingPathComponent("stage")
        try Data("original".utf8).write(to: target)
        try Data("new".utf8).write(to: stage)
        XCTAssertFalse(try LocalFiles.commit(stage.path, to: target.path, policy: .skip))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "original")
        XCTAssertTrue(try LocalFiles.commit(stage.path, to: target.path, policy: .replace))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "new")
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "missing")
        XCTAssertEqual(try LocalFiles.entry(link.path)?.kind, .symbolicLink)
    }

    func testParallelExecutorRunsConcurrentlyWithinTheLimit() async throws {
        let probe = WorkerProbe()
        try await ParallelExecutor.run(count: 12, limit: 3, cancellation: CancellationToken()) { _, token in
            try token.check()
            await probe.start()
            try await Task.sleep(for: .milliseconds(80))
            await probe.finish()
        }
        let values = await probe.values()
        XCTAssertEqual(values.peak, 3)
        XCTAssertEqual(values.finished, 12)
        XCTAssertEqual(values.active, 0)
    }

    func testCancellationStopsAllRunningWorkersWithoutLaunchingTheRest() async throws {
        let probe = WorkerProbe(), token = CancellationToken()
        let job = Task {
            try await ParallelExecutor.run(count: 20, limit: 3, cancellation: token) { _, worker in
                await probe.start()
                do {
                    _ = try await Task.detached { try CommandRunner.run("/bin/sleep", ["30"], cancellation: worker) }.value
                    await probe.finish()
                } catch { await probe.finish(); throw error }
            }
        }
        while await probe.values().started < 3 { try await Task.sleep(for: .milliseconds(10)) }
        let start = Date()
        token.cancel()
        do { try await job.value; XCTFail("Expected cancellation") } catch is CancellationError { }
        let values = await probe.values()
        XCTAssertEqual(values.started, 3)
        XCTAssertEqual(values.active, 0)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testWorkerFailureCancelsSiblingProcesses() async throws {
        let start = Date()
        do {
            try await ParallelExecutor.run(count: 10, limit: 3, cancellation: CancellationToken()) { index, worker in
                if index == 0 { try await Task.sleep(for: .milliseconds(100)); throw RopeError("fixture failure") }
                _ = try await Task.detached { try CommandRunner.run("/bin/sleep", ["30"], cancellation: worker) }.value
            }
            XCTFail("Expected failure")
        } catch let error as RopeError { XCTAssertEqual(error.message, "fixture failure") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testOldPreferencesKeepServersAndUseDefaultParallelism() throws {
        let old = Data(#"{"servers":[],"rsyncPath":"/custom/unused"}"#.utf8)
        let preferences = try JSONDecoder().decode(AppPreferences.self, from: old)
        XCTAssertEqual(preferences.parallelTransfers, 3)
        XCTAssertTrue(preferences.servers.isEmpty)
        let encoded = String(decoding: try JSONEncoder().encode(preferences), as: UTF8.self)
        XCTAssertFalse(encoded.contains("rsyncPath"))
    }
}

private actor WorkerProbe {
    private var active = 0, peak = 0, started = 0, finished = 0
    func start() { active += 1; started += 1; peak = max(peak, active) }
    func finish() { active -= 1; finished += 1 }
    func values() -> (active: Int, peak: Int, started: Int, finished: Int) { (active, peak, started, finished) }
}
