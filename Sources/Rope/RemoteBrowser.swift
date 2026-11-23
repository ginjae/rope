import Foundation
import Observation

/// What the shared pane UI and the menu commands need from either side.
@MainActor protocol FileBrowser: AnyObject {
    var listing: FileListing { get }
    var path: String { get }
    var home: String { get }
    var isReady: Bool { get }
    var isLoading: Bool { get }
    var activity: String? { get }
    var errorMessage: String? { get set }
    @discardableResult func navigate(to path: String) async -> Bool
    func reload() async
    func createFolder(named name: String) async
    func rename(_ entry: FileEntry, to name: String) async
    func move(_ paths: [String], into folder: String) async
}

/// One SFTP browsing session. The main window and Quick Send each own one, so choosing a Quick Send
/// destination never moves the main browser. File operations use the same session, one at a time.
@Observable @MainActor
final class RemoteBrowser: FileBrowser {
    enum Status: Equatable {
        case idle, connecting, connected, failed(String)
        var label: String {
            switch self {
            case .idle: return "Not connected"
            case .connecting: return "Connecting…"
            case .connected: return "Connected"
            case .failed: return "Connection failed"
            }
        }
    }

    private(set) var server: ServerProfile?
    private(set) var status = Status.idle
    private(set) var home = ""
    private(set) var path = ""
    private(set) var isLoading = false
    private(set) var activity: String?
    var errorMessage: String?
    let listing = FileListing()

    @ObservationIgnored private let makeClient: (ServerProfile) throws -> SFTPClient
    @ObservationIgnored private var client: SFTPClient?
    @ObservationIgnored private var session = UUID()
    @ObservationIgnored private var navigation = UUID()

    init(makeClient: @escaping (ServerProfile) throws -> SFTPClient = { SFTPClient(connection: try $0.parsed()) }) {
        self.makeClient = makeClient
    }

    var serverID: UUID? { server?.id }
    var isConnected: Bool { status == .connected }
    var isReady: Bool { isConnected }
    var displayPath: String { path.isEmpty ? "~" : RemotePath.display(path, home: home) }

    /// Opens a session at `startPath` when it can still be listed, otherwise at home.
    func connect(to server: ServerProfile?, at startPath: String? = nil) async {
        disconnect()
        guard let server else { return }
        self.server = server
        let current = session
        status = .connecting; isLoading = true
        do {
            let client = try makeClient(server)
            self.client = client
            let home = try await client.connect()
            let listed: (String, [FileEntry])
            if let startPath, !startPath.isEmpty, let resumed = try? await client.list(startPath) { listed = resumed }
            else { listed = try await client.list(home) }
            let (canonical, entries) = listed
            guard session == current else { return }
            self.home = home; path = canonical
            listing.show(entries, keepSelection: false)
            status = .connected; isLoading = false
        } catch {
            guard session == current else { return }
            client?.close(); client = nil
            status = .failed(error.localizedDescription); isLoading = false
        }
    }

    func disconnect() {
        session = UUID(); navigation = UUID()
        client?.close(); client = nil
        server = nil; status = .idle; home = ""; path = ""
        listing.show([], keepSelection: false)
        isLoading = false; activity = nil; errorMessage = nil
    }

    @discardableResult
    func navigate(to requested: String) async -> Bool { await navigate(to: requested, serverID: nil) }

    /// `serverID` drops requests made for a server that has since been switched away from.
    @discardableResult
    func navigate(to requested: String, serverID expected: UUID?) async -> Bool {
        if let expected, expected != serverID { return false }
        guard let client, isConnected else { return false }
        let current = session, request = UUID()
        navigation = request; isLoading = true
        do {
            guard !requested.isEmpty else { throw RopeError("Enter a folder path.") }
            let (canonical, entries) = try await client.list(try RemotePath.expand(requested, home: home))
            guard session == current, navigation == request else { return false }
            let reloading = canonical == path
            if !reloading { errorMessage = nil }
            path = canonical
            listing.show(entries, keepSelection: reloading)
            isLoading = false
            return true
        } catch {
            guard session == current, navigation == request else { return false }
            isLoading = false
            fail(error)
            return false
        }
    }

    func reload() async { if isConnected { await navigate(to: path) } }

    /// Lists a folder on this session without moving the browser.
    func list(_ folder: String) async throws -> (String, [FileEntry]) {
        guard let client, isConnected else { throw RopeError("Connect to a server first.") }
        return try await client.list(try RemotePath.expand(folder, home: home))
    }

    /// Folders and links to folders open in place.
    func opensAsFolder(_ entry: FileEntry) async -> Bool {
        if entry.isDirectory { return true }
        guard entry.kind == .symbolicLink, let client else { return false }
        return (try? await client.stat(entry.path))?.isDirectory == true
    }

    /// Quick Send resolves a typed path before sending, even when Return was never pressed.
    func resolveDestination(_ text: String) async -> String? {
        guard isConnected, !isLoading else { return nil }
        let current = session
        if text != displayPath, text != path { guard await navigate(to: text) else { return nil } }
        return session == current && isConnected ? path : nil
    }

    // MARK: File operations

    func createFolder(named name: String) async {
        do {
            let name = try FileName.validate(name)
            guard !listing.names.contains(name) else { throw RopeError("An item named “\(name)” already exists.") }
            let target = RemotePath.join(path, name)
            await perform("Creating folder…", select: [target]) { try await $0.makeDirectory(target) }
        } catch { errorMessage = error.localizedDescription }
    }

    func rename(_ entry: FileEntry, to newName: String) async {
        do {
            let name = try FileName.validate(newName)
            guard name != entry.name else { return }
            guard !listing.names.contains(name) else { throw RopeError("An item named “\(name)” already exists.") }
            let target = RemotePath.join(RemotePath.parent(entry.path), name)
            await perform("Renaming…", select: [target]) { try await $0.rename(entry.path, to: target, replacing: false) }
        } catch { errorMessage = error.localizedDescription }
    }

    /// Permanently deletes items, including folder contents. Links are removed, never followed.
    func delete(_ entries: [FileEntry]) async {
        guard !entries.isEmpty else { return }
        await perform(entries.count == 1 ? "Deleting “\(entries[0].name)”…" : "Deleting \(entries.count) items…") {
            try await $0.remove(entries)
        }
    }

    /// Moves items into a folder on this server. `destination` may be typed, such as ~/archive.
    /// Nothing is replaced: a name already in the destination stops the whole move.
    func move(_ paths: [String], into destination: String) async {
        guard !paths.isEmpty else { return }
        let home = home
        await perform(paths.count == 1 ? "Moving “\(RemotePath.name(paths[0]))”…" : "Moving \(paths.count) items…") { client in
            let (folder, existing) = try await client.list(try RemotePath.expand(destination, home: home))
            let moves = paths.filter { $0 != folder && RemotePath.parent($0) != folder }
            if let loop = moves.first(where: { RemotePath.contains($0, folder) }) {
                throw RopeError("“\(RemotePath.name(loop))” can't be moved into itself.")
            }
            let names = Set(existing.map(\.name))
            if let clash = moves.first(where: { names.contains(RemotePath.name($0)) }) {
                throw RopeError("An item named “\(RemotePath.name(clash))” already exists in “\(RemotePath.name(folder))”.")
            }
            try await client.move(moves.map { ($0, RemotePath.join(folder, RemotePath.name($0))) })
        }
    }

    /// Runs one operation, then reloads. Errors are shown after the reload so it cannot clear them.
    private func perform(_ label: String, select: [String] = [], _ work: (SFTPClient) async throws -> Void) async {
        guard let client, isConnected else { return }
        let current = session
        activity = label
        var failure: Error?
        do { try await work(client) } catch { failure = error }
        guard session == current else { return }
        activity = nil
        if let failure, failure is SFTPConnectionLost { fail(failure); return }
        await reload()
        if let failure { fail(failure) } else if !select.isEmpty { listing.select(select) }
    }

    private func fail(_ error: Error) {
        if error is CancellationError { return }
        if error is SFTPConnectionLost {
            client?.close(); client = nil
            status = .failed(error.localizedDescription)
        } else { errorMessage = error.localizedDescription }
    }
}
