import Combine
import Foundation

/// Quick Send has its own browsing session, so choosing a destination never moves the main browser.
@MainActor
final class RemoteFolderBrowser: ObservableObject {
    @Published private(set) var serverID: UUID?
    @Published private(set) var home = ""
    @Published private(set) var path = ""
    @Published private(set) var entries: [FileEntry] = []
    @Published private(set) var isConnected = false
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published var pathText = "~"
    @Published var showHidden = false

    private let makeClient: (ServerProfile) throws -> SFTPClient
    private var client: SFTPClient?
    private var generation = UUID()
    private var navigation = UUID()

    init(makeClient: @escaping (ServerProfile) throws -> SFTPClient = { SFTPClient(connection: try $0.parsed()) }) {
        self.makeClient = makeClient
    }

    var displayPath: String { path.isEmpty ? "~" : RemotePath.display(path, home: home) }
    var folders: [FileEntry] {
        entries.filter { ($0.isDirectory || $0.kind == .symbolicLink) && (showHidden || !$0.isHidden) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func connect(to server: ServerProfile?) async {
        disconnect()
        guard let server else { return }
        serverID = server.id
        let current = generation
        isLoading = true
        do {
            let session = try makeClient(server)
            client = session
            let remoteHome = try await session.connect()
            let (canonical, entries) = try await session.list(remoteHome)
            guard generation == current else { return }
            home = remoteHome; path = canonical; self.entries = entries
            pathText = displayPath
            isConnected = true; isLoading = false
        } catch {
            guard generation == current else { return }
            client?.close(); client = nil
            isLoading = false; errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func navigate(to requested: String, serverID expected: UUID? = nil) async -> Bool {
        if let expected, expected != serverID { return false }
        guard let client, isConnected else { return false }
        let current = generation, request = UUID()
        navigation = request; isLoading = true; errorMessage = nil
        do {
            let input = requested
            guard !input.isEmpty else { throw RopeError("Enter a folder path.") }
            let expanded = try RemotePath.expand(input, home: home)
            let (canonical, entries) = try await client.list(expanded)
            guard generation == current, navigation == request else { return false }
            path = canonical; self.entries = entries; pathText = displayPath
            isLoading = false
            return true
        } catch {
            guard generation == current, navigation == request else { return false }
            isLoading = false; errorMessage = error.localizedDescription
            return false
        }
    }

    /// A typed path is resolved before Send, even when the user has not pressed Return.
    func resolveDestination() async -> String? {
        guard isConnected, !isLoading else { return nil }
        let current = generation
        let input = pathText
        if input != displayPath, input != path {
            guard await navigate(to: input) else { return nil }
        }
        guard generation == current, isConnected else { return nil }
        return path
    }

    func disconnect() {
        generation = UUID(); navigation = UUID()
        client?.close(); client = nil
        serverID = nil; home = ""; path = ""; entries = []
        pathText = "~"; isConnected = false; isLoading = false; errorMessage = nil
    }
}
