import Foundation
import XCTest
@testable import Rope

final class SFTPTests: XCTestCase {
    func testRealSFTPServerBrowsingAndDirectoryCreation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rope-sftp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let filename = "space ' 한글\nsecond line.txt"
        try Data("hello".utf8).write(to: root.appendingPathComponent(filename))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "folder")
        let client = SFTPClient(executable: "/usr/libexec/sftp-server", arguments: ["-d", root.path])
        defer { client.close() }
        let home = try await client.connect()
        XCTAssertEqual(URL(fileURLWithPath: home).resolvingSymlinksInPath(), root.resolvingSymlinksInPath())
        let (_, files) = try await client.list(home)
        XCTAssertEqual(Set(files.map(\.name)), Set([filename, "folder", "link"]))
        XCTAssertEqual(files.first(where: { $0.name == filename })?.size, 5)
        XCTAssertEqual(files.first(where: { $0.name == "link" })?.kind, .symbolicLink)
        let followed = try await client.stat(home + "/link")
        XCTAssertTrue(followed?.isDirectory == true)
        let missing = try await client.stat(home + "/missing")
        XCTAssertNil(missing)
        try await client.ensureDirectory(home + "/rope")
        try await client.ensureDirectory(home + "/rope")
        let directory = try await client.stat(home + "/rope")
        XCTAssertTrue(directory?.isDirectory == true)
    }

    func testMalformedPacketsAreRejected() throws {
        var reader = WireReader(data: Data([0, 0, 0, 255]))
        XCTAssertThrowsError(try reader.string())
        var attrs = WireReader(data: Wire.uint32(0x100))
        XCTAssertThrowsError(try attrs.attributes())
    }
}
