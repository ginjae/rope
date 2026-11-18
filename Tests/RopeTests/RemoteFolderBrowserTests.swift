import Foundation
import XCTest
@testable import Rope

@MainActor
final class RemoteFolderBrowserTests: XCTestCase {
    func testStartsAtHomeAndResolvesTypedDestinationWithoutReturn() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = RemoteFolderBrowser { _ in SFTPClient(executable: "/usr/libexec/sftp-server", arguments: ["-d", root.path]) }
        defer { browser.disconnect() }
        await browser.connect(to: ServerProfile(name: "Fixture", source: .sshConfig, connection: "fixture"))
        XCTAssertTrue(browser.isConnected)
        XCTAssertEqual(browser.displayPath, "~")
        XCTAssertEqual(browser.pathText, "~")
        XCTAssertEqual(browser.folders.map(\.name), ["Downloads", "folder with a trailing space "])
        browser.showHidden = true
        XCTAssertTrue(browser.folders.contains { $0.name == ".hidden" })
        browser.pathText = "~/Downloads/Archive"
        let selected = await browser.resolveDestination()
        XCTAssertEqual(selected.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }, root.appendingPathComponent("Downloads/Archive").resolvingSymlinksInPath())
        XCTAssertEqual(browser.displayPath, "~/Downloads/Archive")
    }

    func testInvalidOrFilePathsCannotBeSentAndLiteralFolderNamesWork() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = RemoteFolderBrowser { _ in SFTPClient(executable: "/usr/libexec/sftp-server", arguments: ["-d", root.path]) }
        defer { browser.disconnect() }
        await browser.connect(to: ServerProfile(name: "Fixture", source: .sshConfig, connection: "fixture"))
        let home = browser.path
        browser.pathText = "~/note.txt"
        let fileDestination = await browser.resolveDestination()
        XCTAssertNil(fileDestination)
        XCTAssertNotNil(browser.errorMessage)
        XCTAssertEqual(browser.path, home)
        browser.pathText = ""
        let emptyDestination = await browser.resolveDestination()
        XCTAssertNil(emptyDestination)
        let opened = await browser.navigate(to: root.appendingPathComponent("folder with a trailing space ").path)
        XCTAssertTrue(opened)
        XCTAssertEqual(browser.pathText, "~/folder with a trailing space ")
    }

    func testSwitchingServersResetsTheDestinationAndClosesOldRequests() async throws {
        let first = try fixture(), second = try fixture()
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let a = ServerProfile(name: "First", source: .sshConfig, connection: "first")
        let b = ServerProfile(name: "Second", source: .sshConfig, connection: "second")
        let browser = RemoteFolderBrowser { server in
            SFTPClient(executable: "/usr/libexec/sftp-server", arguments: ["-d", server.id == a.id ? first.path : second.path])
        }
        defer { browser.disconnect() }
        await browser.connect(to: a)
        _ = await browser.navigate(to: "~/Downloads")
        let oldNavigation = Task { await browser.navigate(to: "~/Downloads/Archive", serverID: a.id) }
        await browser.connect(to: b)
        _ = await oldNavigation.value
        XCTAssertEqual(browser.serverID, b.id)
        XCTAssertEqual(URL(fileURLWithPath: browser.home).resolvingSymlinksInPath(), second.resolvingSymlinksInPath())
        XCTAssertEqual(browser.pathText, "~")
        let staleRequest = await browser.navigate(to: "~/Downloads", serverID: a.id)
        XCTAssertFalse(staleRequest)
        XCTAssertEqual(browser.pathText, "~")
        await browser.connect(to: nil)
        XCTAssertNil(browser.serverID)
        XCTAssertFalse(browser.isConnected)
        XCTAssertTrue(browser.folders.isEmpty)
    }

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rope-picker-\(UUID().uuidString)")
        for path in ["Downloads/Archive", ".hidden", "folder with a trailing space "] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try Data("file".utf8).write(to: root.appendingPathComponent("note.txt"))
        return root
    }
}
