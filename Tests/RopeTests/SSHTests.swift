import Foundation
import XCTest
@testable import Rope

final class SSHTests: XCTestCase {
    func testDirectConnectionKeepsArgumentsLiteral() throws {
        let connection = try SSHConnection.parse(#"ssh -p2222 -i '~/keys/key with spaces' -J gateway -o 'ProxyCommand=nc %h %p' user@example.com"#)
        XCTAssertEqual(connection.destination, "user@example.com")
        XCTAssertEqual(connection.options, ["-p", "2222", "-i", NSHomeDirectory() + "/keys/key with spaces", "-J", "gateway", "-o", "ProxyCommand=nc %h %p"])
    }

    func testRejectsRemoteCommandsAndBrokenInput() {
        for command in ["", "ssh host rm -rf /", "ssh host;touch /tmp/unwanted", "ssh -p 99999 host", "ssh -R 9000:host:9 host", "ssh -i 'unclosed host", "ssh -o RemoteCommand=whoami host"] {
            XCTAssertThrowsError(try SSHConnection.parse(command), command)
        }
    }

    func testLexerDoesNotEvaluateShellSyntax() throws {
        XCTAssertEqual(try ArgumentLexer.split(#"-i "$(not-executed)" -o 'key=#value' host # comment"#, comments: true),
                       ["-i", "$(not-executed)", "-o", "key=#value", "host"])
    }

    func testConfigIncludesAndWildcardHosts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let included = directory.appendingPathComponent("extra.conf")
        let config = directory.appendingPathComponent("config")
        try "Host second third\nHost *.example.com !ignored\nInclude \(config.path)\n".write(to: included, atomically: true, encoding: .utf8)
        try "Host=first # comment\nHost *\nInclude \(directory.path)/*.conf\nhOsT \"fourth\"\n".write(to: config, atomically: true, encoding: .utf8)
        XCTAssertEqual(SSHConfigReader.aliases(at: config), ["first", "fourth", "second", "third"])
    }

    func testRemotePaths() throws {
        XCTAssertEqual(RemotePath.join("/", "file"), "/file")
        XCTAssertEqual(try RemotePath.expand("~/rope", home: "/home/test"), "/home/test/rope")
        XCTAssertEqual(try RemotePath.expand("~", home: "/home/test"), "/home/test")
        XCTAssertEqual(RemotePath.display("/home/test2/file", home: "/home/test"), "/home/test2/file")
        XCTAssertEqual(RemotePath.parent("/home"), "/")
    }

    @MainActor func testInitialServerListIsEmptyAndSaveDoesNotChangeSSHConfig() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("servers.json")
        let store = AppStore(preferencesURL: url)
        XCTAssertTrue(store.preferences.servers.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let server = ServerProfile(name: "Example", source: .sshConfig, connection: "example")
        try store.saveServer(server)
        let restored = AppStore(preferencesURL: url)
        XCTAssertEqual(restored.preferences.servers, [server])
        XCTAssertNil(restored.selectedServerID)
        XCTAssertEqual(restored.remote.status, .idle)
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
    }

    @MainActor func testServerOrderPersistsWithoutChangingSelection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("servers.json")
        let first = ServerProfile(name: "First", source: .sshConfig, connection: "first")
        let second = ServerProfile(name: "Second", source: .sshConfig, connection: "second")
        let third = ServerProfile(name: "Third", source: .sshConfig, connection: "third")
        let original = AppStore(preferencesURL: url)
        for server in [first, second, third] { try original.saveServer(server) }
        try original.saveParallelTransfers(5)

        let store = AppStore(preferencesURL: url)
        store.selectedServerID = first.id
        store.moveServer(first.id, to: 3)
        XCTAssertEqual(store.preferences.servers, [second, third, first])
        store.moveServer(first.id, by: 1)
        XCTAssertEqual(store.preferences.servers, [second, third, first])
        store.moveServer(first.id, by: -1)
        XCTAssertEqual(store.preferences.servers, [second, first, third])
        XCTAssertEqual(store.selectedServer, first)

        let restored = AppStore(preferencesURL: url)
        XCTAssertEqual(restored.preferences.servers, [second, first, third])
        XCTAssertEqual(restored.preferences.parallelTransfers, 5)
    }
}
