import AppKit
import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import Rope

@MainActor
final class BrowserModelTests: XCTestCase {
    func testListingKeepsFoldersFirstAndRebuildsOnlyFromItsInputs() {
        let listing = FileListing()
        listing.show([
            entry("b.txt", size: 30), entry("A folder", kind: .directory), entry(".env", size: 5),
            entry("a10.txt", size: 10), entry("a9.txt", size: 20), entry("z folder", kind: .directory),
        ], keepSelection: false)
        XCTAssertEqual(listing.rows.map(\.name), ["A folder", "z folder", "a9.txt", "a10.txt", "b.txt"])
        listing.sort = FileSort(key: .size, ascending: false)
        XCTAssertEqual(listing.rows.map(\.name), ["A folder", "z folder", "b.txt", "a9.txt", "a10.txt"], "Folders stay first in any order")
        listing.showHidden = true
        XCTAssertTrue(listing.rows.contains { $0.name == ".env" })

        listing.selection = ["/x/b.txt", "/x/a9.txt"]
        listing.query = "b"
        XCTAssertEqual(listing.rows.map(\.name), ["b.txt"])
        XCTAssertEqual(listing.selection, ["/x/b.txt"], "Filtered-out items leave the selection")
        XCTAssertEqual(listing.summary, "1 of 1 selected")
        listing.query = ""
        listing.show(listing.entries.filter { $0.name != "b.txt" }, keepSelection: true)
        XCTAssertTrue(listing.selection.isEmpty)
    }

    func testPathHelpers() throws {
        let crumbs = RemotePath.crumbs("/home/test/projects/rope", home: "/home/test")
        XCTAssertEqual(crumbs.map(\.name), ["~", "projects", "rope"])
        XCTAssertEqual(crumbs.map(\.path), ["/home/test", "/home/test/projects", "/home/test/projects/rope"])
        XCTAssertEqual(RemotePath.crumbs("/var/log", home: "/home/test").map(\.path), ["/", "/var", "/var/log"])
        XCTAssertEqual(RemotePath.crumbs("/home/tester", home: "/home/test").map(\.name), ["/", "home", "tester"])
        XCTAssertEqual(RemotePath.crumbs("/", home: "/home/test").map(\.name), ["/"])
        XCTAssertTrue(RemotePath.contains("/a/b", "/a/b/c"))
        XCTAssertFalse(RemotePath.contains("/a/b", "/a/bc"))
        XCTAssertThrowsError(try FileName.validate("a/b"))
        XCTAssertThrowsError(try FileName.validate(" "))
        XCTAssertThrowsError(try FileName.validate(".."))
        XCTAssertEqual(try FileName.validate("name with trailing space "), "name with trailing space ")
        XCTAssertEqual(FileName.untitledFolder(avoiding: ["untitled folder", "untitled folder 2"]), "untitled folder 3")
    }

    func testDragTypesMatchBundleDeclarations() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Info.plist"))
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let bundleID = try XCTUnwrap(info["CFBundleIdentifier"] as? String)
        XCTAssertEqual(bundleID, "io.github.ginjae.rope")
        let declarations = try XCTUnwrap(info["UTExportedTypeDeclarations"] as? [[String: Any]])
        let types = Set(declarations.compactMap { $0["UTTypeIdentifier"] as? String })
        XCTAssertEqual(types, [UTType.ropeItem.identifier, UTType.ropeServer.identifier])
        XCTAssertEqual(DragItem.pasteboardType.rawValue, "\(bundleID).item")
        XCTAssertEqual(UTType.ropeServer.identifier, "\(bundleID).server")
    }

    func testDragPasteboardsCarryFileURLsForLocalItemsAndRopeItemsForRemoteOnes() async throws {
        let local = NSPasteboard(name: NSPasteboard.Name("rope-test-\(UUID().uuidString)")), remote = NSPasteboard(name: NSPasteboard.Name("rope-test-\(UUID().uuidString)"))
        defer { local.releaseGlobally(); remote.releaseGlobally() }
        local.clearContents()
        local.writeObjects([NSURL(fileURLWithPath: "/tmp/a b.txt"), NSURL(fileURLWithPath: "/tmp/c")])
        XCTAssertEqual(DragItem.read(from: local), [DragItem(path: "/tmp/a b.txt"), DragItem(path: "/tmp/c")])
        let server = UUID()
        remote.clearContents()
        remote.writeObjects([DragItem(serverID: server, path: "/srv/data").pasteboardItem, DragItem(serverID: server, path: "/srv/b").pasteboardItem])
        XCTAssertEqual(DragItem.read(from: remote).map(\.path), ["/srv/data", "/srv/b"])
        XCTAssertFalse(remote.types?.contains(.fileURL) ?? true, "Remote items are not files on this Mac, so Finder refuses them")
        XCTAssertFalse(remote.types?.contains { $0.rawValue.contains("promise") } ?? true, "No promised files for other apps")

        // SwiftUI drop targets (the path bar) read the same payloads.
        let fromFinder = try await load(try XCTUnwrap(NSItemProvider(contentsOf: URL(fileURLWithPath: NSTemporaryDirectory()))))
        XCTAssertNil(fromFinder.serverID)
        XCTAssertEqual(fromFinder.path, URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.path)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.ropeItem.identifier, visibility: .all) { done in
            done(try? JSONEncoder().encode(DragItem(serverID: server, path: "/srv/data")), nil); return nil
        }
        let fromRope = try await load(provider)
        XCTAssertEqual(fromRope.serverID, server)
    }

    func testDropsTransferBetweenPanesAndMoveWithinOne() throws {
        let store = AppStore(preferencesURL: FileManager.default.temporaryDirectory.appendingPathComponent("rope-\(UUID().uuidString)/servers.json"))
        let local = [DragItem(path: "/Users/me/a.txt"), DragItem(path: "/Users/me/Folder")]
        XCTAssertEqual(store.dropAction(local, into: "/Users/me/Other", on: .local)?.operation, .move)
        XCTAssertNil(store.dropAction(local, into: "/Users/me", on: .local), "Already there")
        XCTAssertNil(store.dropAction(local, into: "/Users/me/Folder/Inner", on: .local), "A folder cannot move into itself")
        XCTAssertNil(store.dropAction(local, into: "/srv", on: .remote), "Uploads need a connection")
        XCTAssertNil(store.dropAction([DragItem(serverID: UUID(), path: "/srv/x")], into: "/Users/me", on: .local), "Unknown servers are refused")
        XCTAssertNil(store.dropAction([], into: "/Users/me", on: .local))
    }

    func testLocalCreateRenameAndMoveNeverReplace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rope-local-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Folder/Inner"), withIntermediateDirectories: true)
        try Data("one".utf8).write(to: root.appendingPathComponent("one.txt"))
        try Data("inside".utf8).write(to: root.appendingPathComponent("Folder/one.txt"))
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = LocalBrowser(path: root.path)
        await browser.reload()

        await browser.createFolder(named: "Made")
        XCTAssertEqual(browser.listing.selected.map(\.name), ["Made"])
        let one = try XCTUnwrap(browser.listing.rows.first { $0.name == "one.txt" })
        await browser.rename(one, to: "ONE.txt")
        XCTAssertNil(browser.errorMessage, "Case-only renames work on case-insensitive volumes")
        XCTAssertEqual(browser.listing.selected.map(\.name), ["ONE.txt"])
        let made = try XCTUnwrap(browser.listing.rows.first { $0.name == "Made" })
        await browser.rename(made, to: "Folder")
        XCTAssertNotNil(browser.errorMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Made").path))
        browser.errorMessage = nil

        await browser.move([root.appendingPathComponent("ONE.txt").path], into: root.appendingPathComponent("Folder").path)
        XCTAssertNotNil(browser.errorMessage, "one.txt already exists in Folder")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Folder/one.txt"), encoding: .utf8), "inside")
        browser.errorMessage = nil
        await browser.move([root.appendingPathComponent("Folder").path], into: root.appendingPathComponent("Folder/Inner").path)
        XCTAssertNotNil(browser.errorMessage, "A folder cannot move into itself")
        browser.errorMessage = nil
        await browser.move([root.appendingPathComponent("Made").path], into: root.appendingPathComponent("Folder").path)
        XCTAssertNil(browser.errorMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Folder/Made").path))
    }

    func testLocalFolderChangesAppearWithoutRefreshing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rope-watch-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("child"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = LocalBrowser(path: root.path)
        await browser.reload()
        try Data().write(to: root.appendingPathComponent("arrived.txt"))
        try await waitUntil { browser.listing.rows.contains { $0.name == "arrived.txt" } }
        await browser.navigate(to: root.appendingPathComponent("child").path)
        try FileManager.default.removeItem(at: root.appendingPathComponent("child"))
        try await waitUntil { browser.path == root.path }
    }

    private func load(_ provider: NSItemProvider) async throws -> DragItem {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: DragItem.self) { continuation.resume(with: $0) }
        }
    }

    private func entry(_ name: String, kind: EntryKind = .file, size: UInt64? = nil) -> FileEntry {
        FileEntry(name: name, path: "/x/" + name, kind: kind, size: size, modified: nil)
    }
}
