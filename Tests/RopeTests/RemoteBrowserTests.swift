import Foundation
import XCTest
@testable import Rope

/// Runs against /usr/libexec/sftp-server rooted in a temporary folder: the real protocol, no SSH or network.
@MainActor
final class RemoteBrowserTests: XCTestCase {
    func testStartsAtHomeAndResolvesTypedDestinationWithoutReturn() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = Self.browser(root)
        defer { browser.disconnect() }
        await browser.connect(to: Self.server)
        XCTAssertTrue(browser.isConnected)
        XCTAssertEqual(browser.displayPath, "~")
        XCTAssertEqual(folders(browser), ["Downloads", "folder with a trailing space "])
        browser.listing.showHidden = true
        XCTAssertTrue(folders(browser).contains(".hidden"))
        let selected = await browser.resolveDestination("~/Downloads/Archive")
        XCTAssertEqual(selected.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }, root.appendingPathComponent("Downloads/Archive").resolvingSymlinksInPath())
        XCTAssertEqual(browser.displayPath, "~/Downloads/Archive")
    }

    func testInvalidOrFilePathsCannotBeSentAndLiteralFolderNamesWork() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = Self.browser(root)
        defer { browser.disconnect() }
        await browser.connect(to: Self.server)
        let home = browser.path
        let fileDestination = await browser.resolveDestination("~/note.txt")
        XCTAssertNil(fileDestination)
        XCTAssertNotNil(browser.errorMessage)
        XCTAssertEqual(browser.path, home)
        let emptyDestination = await browser.resolveDestination("")
        XCTAssertNil(emptyDestination)
        let opened = await browser.navigate(to: root.appendingPathComponent("folder with a trailing space ").path)
        XCTAssertTrue(opened)
        XCTAssertEqual(browser.displayPath, "~/folder with a trailing space ")
        XCTAssertNil(browser.errorMessage, "Opening another folder clears an old error")
    }

    func testSwitchingServersResetsTheDestinationAndClosesOldRequests() async throws {
        let first = try fixture(), second = try fixture()
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let a = ServerProfile(name: "First", source: .sshConfig, connection: "first")
        let b = ServerProfile(name: "Second", source: .sshConfig, connection: "second")
        let browser = RemoteBrowser { server in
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
        XCTAssertEqual(browser.displayPath, "~")
        let staleRequest = await browser.navigate(to: "~/Downloads", serverID: a.id)
        XCTAssertFalse(staleRequest)
        XCTAssertEqual(browser.displayPath, "~")
        await browser.connect(to: nil)
        XCTAssertNil(browser.serverID)
        XCTAssertFalse(browser.isConnected)
        XCTAssertTrue(browser.listing.rows.isEmpty)
    }

    func testReconnectResumesTheOpenFolderOrFallsBackToHome() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = Self.browser(root)
        defer { browser.disconnect() }
        await browser.connect(to: Self.server)
        await browser.navigate(to: "~/Downloads")
        let open = browser.path
        await browser.connect(to: Self.server, at: open)
        XCTAssertEqual(browser.displayPath, "~/Downloads")
        await browser.connect(to: Self.server, at: open + "/missing")
        XCTAssertEqual(browser.displayPath, "~")
    }

    func testCreateRenameAndRejectNamesThatExistOrContainSlashes() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = Self.browser(root)
        defer { browser.disconnect() }
        await browser.connect(to: Self.server)
        await browser.createFolder(named: "New Things")
        XCTAssertTrue(isDirectory(root.appendingPathComponent("New Things")))
        XCTAssertEqual(browser.listing.selected.map(\.name), ["New Things"], "A new folder is selected")
        await browser.createFolder(named: "Downloads")
        XCTAssertNotNil(browser.errorMessage)
        browser.errorMessage = nil
        await browser.createFolder(named: "a/b")
        XCTAssertNotNil(browser.errorMessage)
        browser.errorMessage = nil

        let note = try XCTUnwrap(browser.listing.rows.first { $0.name == "note.txt" })
        await browser.rename(note, to: "renamed ' $[x].txt")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("renamed ' $[x].txt"), encoding: .utf8), "file")
        XCTAssertEqual(browser.listing.selected.map(\.name), ["renamed ' $[x].txt"])
        let renamed = try XCTUnwrap(browser.listing.rows.first { $0.name == "renamed ' $[x].txt" })
        await browser.rename(renamed, to: "Downloads")
        XCTAssertNotNil(browser.errorMessage, "Renaming never replaces an existing item")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("renamed ' $[x].txt").path))
    }

    func testMoveIntoFoldersAndTypedPathsWithoutReplacing() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = Self.browser(root)
        defer { browser.disconnect() }
        await browser.connect(to: Self.server)
        let home = browser.path
        // More items than the 64-request pipeline window.
        let names = (0..<150).map { "item \($0).txt" }
        for name in names { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        await browser.reload()
        await browser.move(names.map { RemotePath.join(home, $0) }, into: RemotePath.join(home, "Downloads"))
        XCTAssertNil(browser.errorMessage)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Downloads").path)), Set(names + ["Archive"]))
        XCTAssertFalse(browser.listing.rows.contains { $0.name == "item 0.txt" }, "The listing reloads after a move")

        await browser.move([RemotePath.join(home, "note.txt")], into: "~/Downloads/Archive")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Downloads/Archive/note.txt").path))

        try Data("other".utf8).write(to: root.appendingPathComponent("item 0.txt"))
        await browser.reload()
        await browser.move([RemotePath.join(home, "item 0.txt")], into: "~/Downloads")
        XCTAssertNotNil(browser.errorMessage)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Downloads/item 0.txt"), encoding: .utf8), "item 0.txt")
        browser.errorMessage = nil

        await browser.move([RemotePath.join(home, "Downloads")], into: "~/Downloads/Archive")
        XCTAssertNotNil(browser.errorMessage, "A folder cannot move into itself")
        XCTAssertTrue(isDirectory(root.appendingPathComponent("Downloads/Archive")))
    }

    func testDeleteRemovesFolderContentsWithoutFollowingLinks() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent(".hidden/keep.txt")
        try Data("keep".utf8).write(to: outside)
        let tree = root.appendingPathComponent("tree")
        for index in 0..<80 {
            let folder = tree.appendingPathComponent("level \(index % 4)/nested")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("file \(index)"))
        }
        try FileManager.default.createSymbolicLink(atPath: tree.appendingPathComponent("link to hidden").path, withDestinationPath: "../.hidden")
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("dangling").path, withDestinationPath: "missing")
        let browser = Self.browser(root)
        defer { browser.disconnect() }
        await browser.connect(to: Self.server)
        let doomed = browser.listing.rows.filter { ["tree", "dangling", "note.txt"].contains($0.name) }
        XCTAssertEqual(doomed.count, 3)
        await browser.delete(doomed)
        XCTAssertNil(browser.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.path))
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent("dangling").path))
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "keep", "Links are removed, not followed")
        XCTAssertEqual(Set(browser.listing.rows.map(\.name)), ["Downloads", "folder with a trailing space "])
    }

    func testStoreRoutesDropsByOriginAndDestination() async throws {
        let root = try fixture(), local = try fixture()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: local) }
        let store = AppStore(preferencesURL: root.appendingPathComponent("prefs/servers.json"), remote: Self.browser(root))
        defer { store.remote.disconnect() }
        await store.remote.connect(to: Self.server)
        let home = store.remote.path

        // Server to server folder: a move on the server.
        let remoteNote = DragItem(serverID: Self.server.id, path: RemotePath.join(home, "note.txt"))
        XCTAssertTrue(store.drop([remoteNote], into: RemotePath.join(home, "Downloads"), on: .remote))
        try await waitUntil { FileManager.default.fileExists(atPath: root.appendingPathComponent("Downloads/note.txt").path) }

        // Another server's items, and items already in the folder, are refused.
        XCTAssertFalse(store.drop([DragItem(serverID: UUID(), path: "/elsewhere")], into: home, on: .remote))
        XCTAssertNil(store.dropAction([DragItem(serverID: Self.server.id, path: RemotePath.join(home, "Downloads"))], into: home, on: .remote))
        // Items from this Mac upload, and server items dropped on the Mac download.
        XCTAssertEqual(store.dropAction([DragItem(path: "/tmp/x")], into: home, on: .remote)?.operation, .copy)

        // Mac to Mac folder: a move.
        await store.local.navigate(to: local.path)
        let first = store.local.path + "/note.txt", second = store.local.path + "/folder with a trailing space "
        XCTAssertEqual(store.dropAction([DragItem(path: first)], into: store.local.path + "/Downloads", on: .local)?.operation, .move)
        XCTAssertTrue(store.drop([DragItem(path: first), DragItem(path: second)], into: store.local.path + "/Downloads", on: .local))
        try await waitUntil { FileManager.default.fileExists(atPath: local.appendingPathComponent("Downloads/folder with a trailing space ").path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: local.appendingPathComponent("Downloads/note.txt").path))
    }

    static let server = ServerProfile(name: "Fixture", source: .sshConfig, connection: "fixture")

    static func browser(_ root: URL) -> RemoteBrowser {
        RemoteBrowser { _ in SFTPClient(executable: "/usr/libexec/sftp-server", arguments: ["-d", root.path]) }
    }

    private func folders(_ browser: RemoteBrowser) -> [String] { browser.listing.rows.filter(\.isDirectory).map(\.name) }

    private func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rope-browser-\(UUID().uuidString)")
        for path in ["Downloads/Archive", ".hidden", "folder with a trailing space "] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try Data("file".utf8).write(to: root.appendingPathComponent("note.txt"))
        return root
    }
}

@MainActor
func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else { XCTFail("Timed out waiting for a condition"); return }
        try await Task.sleep(for: .milliseconds(20))
    }
}
