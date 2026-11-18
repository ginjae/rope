import AppKit
import Combine
import Foundation

enum ConnectionState: Equatable {
    case disconnected, connecting, connected, failed(String)
    var label: String {
        switch self {
        case .disconnected: return "Not connected"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .failed: return "Connection failed"
        }
    }
}

@MainActor
final class AppStore: ObservableObject {
    static let shared = AppStore()
    @Published var preferences: AppPreferences
    @Published var selectedServerID: UUID?
    @Published private(set) var connectionState: ConnectionState = .disconnected
    @Published private(set) var remoteHome = ""
    @Published private(set) var remotePath = ""
    @Published private(set) var remoteEntries: [FileEntry] = []
    @Published private(set) var remoteLoading = false
    @Published private(set) var localFolder = URL(fileURLWithPath: NSHomeDirectory())
    @Published private(set) var localEntries: [FileEntry] = []
    @Published private(set) var localLoading = false
    @Published var localSelection = Set<String>()
    @Published var remoteSelection = Set<String>()
    @Published var showHiddenFiles = false
    @Published var showAddServer = false
    @Published var editingServer: ServerProfile?
    @Published var showSettings = false
    @Published var errorMessage: String?
    @Published var quickSend: QuickSendSelection?
    @Published var confirmation: TransferConfirmation?
    @Published private(set) var preparing = false
    @Published private(set) var transfers: [TransferItem] = []
    @Published var transfersExpanded = true

    private let preferencesURL: URL
    private var session: SFTPClient?
    private var preflightSession: SFTPClient?
    private var connectionGeneration = UUID()
    private var navigationGeneration = UUID()
    private var localGeneration = UUID()
    private var transferTask: Task<Void, Never>?
    private var transferCancellation: CancellationToken?

    init(preferencesURL: URL? = nil) {
        let stateDirectory = ProcessInfo.processInfo.environment["ROPE_STATE_DIRECTORY"].map { URL(fileURLWithPath: $0) }
        self.preferencesURL = preferencesURL ?? (stateDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Rope")).appendingPathComponent("servers.json")
        if FileManager.default.fileExists(atPath: self.preferencesURL.path) {
            do { preferences = try JSONDecoder().decode(AppPreferences.self, from: Data(contentsOf: self.preferencesURL)) }
            catch { preferences = AppPreferences(); errorMessage = "Rope could not read your saved servers. Your file has been kept at \(self.preferencesURL.path).\n\n\(error.localizedDescription)" }
        } else { preferences = AppPreferences() }
    }

    var selectedServer: ServerProfile? { preferences.servers.first { $0.id == selectedServerID } }
    var isConnected: Bool { connectionState == .connected }
    var activeTransferCount: Int { transfers.filter { $0.state == .running || $0.state == .queued }.count }

    func saveServer(_ server: ServerProfile) throws {
        _ = try server.parsed()
        guard !server.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RopeError("Give this server a name.") }
        var updated = preferences
        if let index = updated.servers.firstIndex(where: { $0.id == server.id }) { updated.servers[index] = server }
        else { updated.servers.append(server) }
        try persist(updated)
        let reconnect = selectedServerID == server.id
        preferences = updated
        if reconnect { Task { await connect(server.id) } }
        else { selectedServerID = server.id }
    }

    func removeServer(_ server: ServerProfile) {
        do {
            var updated = preferences
            updated.servers.removeAll { $0.id == server.id }
            try persist(updated)
            preferences = updated
            if selectedServerID == server.id { selectedServerID = nil; disconnect() }
        } catch { errorMessage = error.localizedDescription }
    }

    func saveParallelTransfers(_ count: Int) throws {
        var updated = preferences
        updated.parallelTransfers = min(8, max(1, count))
        try persist(updated)
        preferences = updated
    }

    private func persist(_ updated: AppPreferences) throws {
        let directory = preferencesURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(updated)
        // Preserve an unreadable previous file before an explicit user edit replaces it.
        if let previous = try? Data(contentsOf: preferencesURL), (try? JSONDecoder().decode(AppPreferences.self, from: previous)) == nil {
            try previous.write(to: directory.appendingPathComponent("servers-unreadable-\(UUID().uuidString).json"), options: .atomic)
        }
        try data.write(to: preferencesURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: preferencesURL.path)
    }

    func connect(_ id: UUID) async {
        guard let server = preferences.servers.first(where: { $0.id == id }) else { disconnect(); return }
        disconnect()
        selectedServerID = id
        let generation = connectionGeneration
        connectionState = .connecting
        remoteLoading = true
        do {
            let client = SFTPClient(connection: try server.parsed())
            session = client
            let home = try await client.connect()
            let (path, entries) = try await client.list(home)
            guard connectionGeneration == generation else { return }
            remoteHome = home; remotePath = path; remoteEntries = entries
            connectionState = .connected
            remoteLoading = false
        } catch {
            guard connectionGeneration == generation else { return }
            session?.close(); session = nil
            connectionState = .failed(error.localizedDescription)
            remoteLoading = false
        }
    }

    func disconnect() {
        connectionGeneration = UUID(); navigationGeneration = UUID()
        session?.close(); session = nil
        connectionState = .disconnected; remoteHome = ""; remotePath = ""; remoteEntries = []
        remoteSelection = []; remoteLoading = false
    }

    func navigateRemote(_ path: String) async {
        guard let session, isConnected else { return }
        let generation = UUID(); navigationGeneration = generation
        remoteLoading = true
        do {
            let expanded = try RemotePath.expand(path, home: remoteHome)
            let (canonical, entries) = try await session.list(expanded)
            guard navigationGeneration == generation else { return }
            remotePath = canonical; remoteEntries = entries; remoteSelection = []
            remoteLoading = false
        } catch {
            guard navigationGeneration == generation else { return }
            remoteLoading = false
            errorMessage = error.localizedDescription
        }
    }

    func openRemote(_ entry: FileEntry) {
        Task {
            if entry.isDirectory { await navigateRemote(entry.path) }
            else if entry.kind == .symbolicLink, let target = try? await session?.stat(entry.path), target.isDirectory {
                await navigateRemote(entry.path)
            } else { chooseDownloadFolder(entries: [entry]) }
        }
    }

    func navigateLocal(_ url: URL) async {
        let generation = UUID(); localGeneration = generation
        localLoading = true
        do {
            let entries = try await Task.detached(priority: .userInitiated) {
                let urls = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys:
                    [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey], options: [])
                return try urls.map { item -> FileEntry in
                    let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
                    return FileEntry(name: item.lastPathComponent, path: item.path,
                                     kind: values.isSymbolicLink == true ? .symbolicLink : (values.isDirectory == true ? .directory : .file),
                                     size: values.fileSize.map { UInt64(max(0, $0)) }, modified: values.contentModificationDate)
                }
            }.value
            guard localGeneration == generation else { return }
            localFolder = url; localEntries = entries; localSelection = []; localLoading = false
        } catch {
            guard localGeneration == generation else { return }
            localLoading = false; errorMessage = error.localizedDescription
        }
    }

    func openLocal(_ entry: FileEntry) {
        let url = URL(fileURLWithPath: entry.path)
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: entry.path, isDirectory: &directory), directory.boolValue {
            Task { await navigateLocal(url) }
        } else { NSWorkspace.shared.open(url) }
    }

    func chooseUploadFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.prompt = "Upload"; panel.message = "Choose files or folders to upload to the current remote folder."
        panel.directoryURL = localFolder
        if panel.runModal() == .OK { upload(panel.urls) }
    }

    func upload(_ urls: [URL]) {
        guard let server = selectedServer, isConnected else { errorMessage = "Connect to a server before uploading."; return }
        prepareUpload(urls, server: server, path: remotePath, quick: false)
    }

    func uploadSelected() { upload(localSelection.sorted().map { URL(fileURLWithPath: $0) }) }

    func prepareUpload(_ urls: [URL], server: ServerProfile, path: String, quick: Bool) {
        guard !preparing, confirmation == nil else { errorMessage = "Finish the current transfer confirmation first."; return }
        preparing = true
        Task {
            defer { preflightSession?.close(); preflightSession = nil; preparing = false }
            do {
                let sources = urls.map { $0.standardizedFileURL.path }
                try TransferEngine.validateSources(sources)
                for source in sources where !FileManager.default.fileExists(atPath: source) && (try? FileManager.default.destinationOfSymbolicLink(atPath: source)) == nil {
                    throw RopeError("The source is no longer available: \(source)")
                }
                let client = SFTPClient(connection: try server.parsed()); preflightSession = client
                let home = try await client.connect()
                let destination = try RemotePath.expand(path, home: home)
                let (canonical, entries) = try await client.list(destination)
                let existing = Set(entries.map { $0.name.lowercased() })
                let collisions = sources.map { ($0 as NSString).lastPathComponent }.filter { existing.contains($0.lowercased()) }
                let request = TransferRequest(server: server, direction: .upload, sources: sources, destination: canonical, quickSend: quick)
                offer(request, collisions: collisions)
            } catch is CancellationError { }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func downloadSelected() {
        chooseDownloadFolder(entries: remoteEntries.filter { remoteSelection.contains($0.id) })
    }

    func chooseDownloadFolder(entries: [FileEntry]) {
        guard let server = selectedServer, isConnected, !entries.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "Download Here"; panel.message = "Choose where to save the selected remote items."
        panel.directoryURL = localFolder
        if panel.runModal() == .OK, let destination = panel.url {
            prepareDownload(entries, server: server, directory: destination)
        }
    }

    func downloadToCurrentFolder() {
        guard let server = selectedServer, isConnected else { return }
        prepareDownload(remoteEntries.filter { remoteSelection.contains($0.id) }, server: server, directory: localFolder)
    }

    private func prepareDownload(_ entries: [FileEntry], server: ServerProfile, directory: URL) {
        guard !preparing, confirmation == nil else { errorMessage = "Finish the current transfer confirmation first."; return }
        do {
            let paths = entries.map(\.path)
            try TransferEngine.validateSources(paths)
            let collisions = entries.filter {
                let target = directory.appendingPathComponent($0.name).path
                return FileManager.default.fileExists(atPath: target) || (try? FileManager.default.destinationOfSymbolicLink(atPath: target)) != nil
            }.map(\.name)
            offer(TransferRequest(server: server, direction: .download, sources: paths, destination: directory.path, quickSend: false), collisions: collisions)
        } catch { errorMessage = error.localizedDescription }
    }

    private func offer(_ request: TransferRequest, collisions: [String]) {
        if collisions.isEmpty {
            var request = request; request.policy = .skip
            enqueue(request)
        } else { confirmation = TransferConfirmation(request: request, collisions: collisions) }
    }

    func cancelPreparation() { preflightSession?.close() }

    func enqueue(_ request: TransferRequest) {
        transfers.append(TransferItem(request: request)); transfersExpanded = true
        startNextTransfer()
    }

    func cancelTransfer(_ id: UUID) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        if transfers[index].state == .running { transferCancellation?.cancel() }
        else if transfers[index].state == .queued { transfers[index].state = .cancelled; transfers[index].detail = "Cancelled before starting" }
    }

    func retryTransfer(_ id: UUID) {
        guard let item = transfers.first(where: { $0.id == id }) else { return }
        // Re-run preflight so files created since the original attempt get the same conflict protection.
        if item.request.direction == .upload {
            prepareUpload(item.request.sources.map { URL(fileURLWithPath: $0) }, server: item.request.server,
                          path: item.request.destination, quick: item.request.quickSend)
        } else {
            let entries = item.request.sources.map { FileEntry(name: ($0 as NSString).lastPathComponent, path: $0, kind: .file, size: nil, modified: nil) }
            prepareDownload(entries, server: item.request.server, directory: URL(fileURLWithPath: item.request.destination))
        }
    }

    func clearFinishedTransfers() { transfers.removeAll { $0.state != .running && $0.state != .queued } }

    private func startNextTransfer() {
        guard transferTask == nil, let index = transfers.firstIndex(where: { $0.state == .queued }) else { return }
        let request = transfers[index].request, token = CancellationToken(), parallel = preferences.parallelTransfers
        transferCancellation = token
        transfers[index].state = .running; transfers[index].detail = "Preparing transfer…"
        transferTask = Task {
            do {
                let summary = try await TransferEngine.run(request, parallelTransfers: parallel, cancellation: token) { update in
                    Task { @MainActor in self.applyUpdate(update, to: request.id) }
                }
                finish(request.id, state: .completed, detail: summary)
            } catch is CancellationError {
                finish(request.id, state: .cancelled, detail: "Cancelled · unfinished files restart on retry")
            } catch { finish(request.id, state: .failed, detail: error.localizedDescription) }
            transferTask = nil; transferCancellation = nil
            if selectedServerID == request.server.id, isConnected { Task { await navigateRemote(remotePath) } }
            if request.direction == .download { Task { await navigateLocal(localFolder) } }
            startNextTransfer()
        }
    }

    private func applyUpdate(_ update: TransferUpdate, to id: UUID) {
        guard let index = transfers.firstIndex(where: { $0.id == id }), transfers[index].state == .running else { return }
        if !update.detail.isEmpty { transfers[index].detail = update.detail; transfers[index].fileProgress = update.fileProgress }
        if !update.output.isEmpty {
            transfers[index].output += update.output
            if transfers[index].output.count > 100_000 { transfers[index].output = String(transfers[index].output.suffix(100_000)) }
        }
    }

    private func finish(_ id: UUID, state: TransferState, detail: String) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        transfers[index].state = state; transfers[index].detail = detail
        transfers[index].fileProgress = state == .completed ? 1 : nil
        transfers[index].completedAt = Date()
    }

    func receiveFiles(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        quickSend = QuickSendSelection(urls: files)
        NSApp.activate(ignoringOtherApps: true)
    }
}
