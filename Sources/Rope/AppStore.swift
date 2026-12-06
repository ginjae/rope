import AppKit
import Foundation
import Observation
import SwiftUI

@Observable @MainActor
final class AppStore {
    static let shared = AppStore()
    private(set) var preferences: AppPreferences
    var selectedServerID: UUID?
    let local = LocalBrowser()
    let remote: RemoteBrowser
    var showHiddenFiles = false {
        didSet { local.listing.showHidden = showHiddenFiles; remote.listing.showHidden = showHiddenFiles }
    }
    var showAddServer = false
    var editingServer: ServerProfile?
    var showSettings = false
    var errorMessage: String?
    var quickSend: QuickSendSelection?
    var confirmation: TransferConfirmation?
    var prompt: NamePrompt?
    /// Remote items waiting for the user to confirm a permanent delete.
    var pendingDeletion: [FileEntry]?
    /// The pane whose path bar is open for typing.
    var editingPath: PaneSide?
    /// The pane whose file list has keyboard focus. File commands act on it; while a text field has focus
    /// it is nil, so shortcuts such as ⌘⌫ keep their text-editing meaning.
    var focusedPane: PaneSide?
    private(set) var preparing = false
    private(set) var transfers: [TransferItem] = []
    var transfersExpanded = true

    @ObservationIgnored private let preferencesURL: URL
    @ObservationIgnored private var preflightSession: SFTPClient?
    @ObservationIgnored private var preparation = UUID()
    @ObservationIgnored private var transferTask: Task<Void, Never>?
    @ObservationIgnored private var transferCancellation: CancellationToken?

    /// Tests pass a browser backed by a local sftp-server.
    init(preferencesURL: URL? = nil, remote: RemoteBrowser? = nil) {
        self.remote = remote ?? RemoteBrowser()
        let stateDirectory = ProcessInfo.processInfo.environment["ROPE_STATE_DIRECTORY"].map { URL(fileURLWithPath: $0) }
        self.preferencesURL = preferencesURL ?? (stateDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Rope")).appendingPathComponent("servers.json")
        if FileManager.default.fileExists(atPath: self.preferencesURL.path) {
            do { preferences = try JSONDecoder().decode(AppPreferences.self, from: Data(contentsOf: self.preferencesURL)) }
            catch { preferences = AppPreferences(); errorMessage = "Rope could not read your saved servers. Your file has been kept at \(self.preferencesURL.path).\n\n\(error.localizedDescription)" }
        } else { preferences = AppPreferences() }
    }

    var selectedServer: ServerProfile? { preferences.servers.first { $0.id == selectedServerID } }
    var isConnected: Bool { remote.isConnected }
    var activeTransferCount: Int { transfers.filter(\.state.isActive).count }
    func browser(_ side: PaneSide) -> any FileBrowser { side == .local ? local : remote }

    // MARK: Servers

    func saveServer(_ server: ServerProfile) throws {
        _ = try server.parsed()
        guard !server.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RopeError("Give this server a name.") }
        var updated = preferences
        if let index = updated.servers.firstIndex(where: { $0.id == server.id }) { updated.servers[index] = server }
        else { updated.servers.append(server) }
        try persist(updated)
        preferences = updated
        if selectedServerID == server.id { Task { await connectSelected() } }
        else { selectedServerID = server.id }
    }

    func removeServer(_ server: ServerProfile) {
        do {
            var updated = preferences
            updated.servers.removeAll { $0.id == server.id }
            try persist(updated)
            preferences = updated
            if selectedServerID == server.id { selectedServerID = nil; remote.disconnect() }
        } catch { errorMessage = error.localizedDescription }
    }

    func moveServer(_ id: UUID, to insertionIndex: Int) {
        guard let index = preferences.servers.firstIndex(where: { $0.id == id }),
              (0...preferences.servers.count).contains(insertionIndex) else { return }
        moveServer(from: index, to: insertionIndex)
    }

    func moveServer(_ id: UUID, by offset: Int) {
        guard let index = preferences.servers.firstIndex(where: { $0.id == id }),
              preferences.servers.indices.contains(index + offset) else { return }
        let destination = index + offset
        moveServer(from: index, to: destination > index ? destination + 1 : destination)
    }

    private func moveServer(from index: Int, to insertionIndex: Int) {
        guard insertionIndex != index, insertionIndex != index + 1 else { return }
        var updated = preferences
        updated.servers.move(fromOffsets: IndexSet(integer: index), toOffset: insertionIndex)
        do {
            try persist(updated)
            preferences = updated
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

    /// Reconnecting to the same server resumes in the folder that was open.
    func connectSelected() async {
        let resume = remote.serverID == selectedServerID ? remote.path : nil
        await remote.connect(to: selectedServer, at: resume)
    }

    // MARK: Browsing and file operations

    func open(_ entries: [FileEntry], on side: PaneSide) {
        guard !entries.isEmpty else { return }
        Task {
            if side == .local {
                if entries.count == 1 { await local.open(entries[0]) }
                else { for entry in entries where !entry.isDirectory { NSWorkspace.shared.open(URL(fileURLWithPath: entry.path)) } }
            } else if entries.count == 1, await remote.opensAsFolder(entries[0]) {
                await remote.navigate(to: entries[0].path)
            } else { download(entries.map(\.path), to: local.path) }
        }
    }

    func goUp(on side: PaneSide) {
        let browser = browser(side)
        Task { await browser.navigate(to: RemotePath.parent(browser.path)) }
    }

    func goHome(on side: PaneSide) {
        let browser = browser(side)
        Task { await browser.navigate(to: side == .local ? NSHomeDirectory() : "~") }
    }

    func refresh() {
        Task { await local.reload() }
        Task { await remote.reload() }
    }

    func newFolder(on side: PaneSide) {
        let browser = browser(side)
        guard browser.isReady else { return }
        prompt = NamePrompt(side: side, purpose: .newFolder, initial: FileName.untitledFolder(avoiding: browser.listing.names))
    }

    func rename(_ entry: FileEntry, on side: PaneSide) {
        prompt = NamePrompt(side: side, purpose: .rename(entry), initial: entry.name)
    }

    func move(_ entries: [FileEntry]) {
        guard !entries.isEmpty, remote.isConnected else { return }
        prompt = NamePrompt(side: .remote, purpose: .moveTo(entries), initial: remote.displayPath)
    }

    func submit(_ prompt: NamePrompt, text: String) {
        let browser = browser(prompt.side)
        Task {
            switch prompt.purpose {
            case .newFolder: await browser.createFolder(named: text)
            case .rename(let entry): await browser.rename(entry, to: text)
            case .moveTo(let entries): await browser.move(entries.map(\.path), into: text)
            }
        }
    }

    /// Local items go to the Trash; remote deletes are permanent, so they are confirmed first.
    func delete(_ entries: [FileEntry], on side: PaneSide) {
        guard !entries.isEmpty else { return }
        if side == .local { Task { await local.trash(entries) } } else { pendingDeletion = entries }
    }

    func confirmDeletion(_ entries: [FileEntry]) {
        pendingDeletion = nil
        Task { await remote.delete(entries) }
    }

    // MARK: Drag and drop

    enum DropAction {
        case upload, download(ServerProfile), moveLocal, moveRemote
        var operation: NSDragOperation {
            switch self {
            case .upload, .download: return .copy
            case .moveLocal, .moveRemote: return .move
            }
        }
    }

    /// What dropping items into a folder would do: between the panes they transfer, within a pane they move.
    /// nil when the drop would do nothing, such as items already in that folder or a folder into itself.
    func dropAction(_ items: [DragItem], into folder: String, on side: PaneSide) -> DropAction? {
        guard let first = items.first, folder.hasPrefix("/") else { return nil }
        let moving = items.map(\.path).filter { RemotePath.parent($0) != folder }
        let canMove = !moving.isEmpty && !moving.contains { RemotePath.contains($0, folder) }
        switch (side, first.serverID) {
        case (.local, nil): return canMove ? .moveLocal : nil
        case (.local, let id?): return preferences.servers.first { $0.id == id }.map(DropAction.download)
        case (.remote, nil): return remote.isConnected ? .upload : nil
        case (.remote, let id?): return id == remote.serverID && remote.isConnected && canMove ? .moveRemote : nil
        }
    }

    @discardableResult
    func drop(_ items: [DragItem], into folder: String, on side: PaneSide) -> Bool {
        guard let action = dropAction(items, into: folder, on: side) else { return false }
        let paths = items.map(\.path)
        switch action {
        case .upload: upload(paths, to: folder)
        case .download(let server): download(paths, from: server, to: folder)
        case .moveLocal: Task { await local.move(paths, into: folder) }
        case .moveRemote: Task { await remote.move(paths, into: folder) }
        }
        return true
    }

    // MARK: Transfers

    func chooseUploadFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.prompt = "Upload"; panel.message = "Choose files or folders to upload to the current remote folder."
        panel.directoryURL = local.url
        if panel.runModal() == .OK { upload(panel.urls.map(\.path), to: remote.path) }
    }

    func uploadSelection() {
        let paths = local.listing.selected.map(\.path)
        if !paths.isEmpty, remote.isConnected, !preparing { upload(paths, to: remote.path) }
    }
    func downloadSelection(choosingFolder: Bool = false) {
        if !preparing { download(remote.listing.selected.map(\.path), choosingFolder: choosingFolder) }
    }

    func upload(_ paths: [String], to folder: String) {
        guard let server = remote.server, remote.isConnected else { errorMessage = "Connect to a server before uploading."; return }
        prepareUpload(paths.map { URL(fileURLWithPath: $0) }, server: server, path: folder, quick: false)
    }

    /// Downloads to the open local folder, or asks for a folder.
    func download(_ paths: [String], choosingFolder: Bool) {
        guard !paths.isEmpty, remote.isConnected else { return }
        guard choosingFolder else { download(paths, to: local.path); return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "Download Here"; panel.message = "Choose where to save the selected remote items."
        panel.directoryURL = local.url
        if panel.runModal() == .OK, let destination = panel.url { download(paths, to: destination.path) }
    }

    func download(_ paths: [String], from server: ServerProfile? = nil, to folder: String) {
        guard let server = server ?? remote.server else { return }
        guard !preparing, confirmation == nil else { errorMessage = "Finish the current transfer confirmation first."; return }
        do {
            try TransferEngine.validateSources(paths)
            let collisions = paths.map(RemotePath.name).filter { (try? LocalFiles.entry((folder as NSString).appendingPathComponent($0))) != nil }
            offer(TransferRequest(server: server, direction: .download, sources: paths, destination: folder, quickSend: false), collisions: collisions)
        } catch { errorMessage = error.localizedDescription }
    }

    func prepareUpload(_ urls: [URL], server: ServerProfile, path: String, quick: Bool) {
        guard !preparing, confirmation == nil else { errorMessage = "Finish the current transfer confirmation first."; return }
        preparing = true
        let current = UUID(); preparation = current
        Task {
            defer { if preparation == current { preflightSession?.close(); preflightSession = nil; preparing = false } }
            do {
                let sources = urls.map { $0.standardizedFileURL.path }
                try TransferEngine.validateSources(sources)
                for source in sources where try LocalFiles.entry(source) == nil { throw RopeError("The source is no longer available: \(source)") }
                let (destination, entries) = try await listDestination(path, on: server)
                guard preparation == current else { return }
                let existing = Set(entries.map { $0.name.lowercased() })
                let collisions = sources.map(RemotePath.name).filter { existing.contains($0.lowercased()) }
                offer(TransferRequest(server: server, direction: .upload, sources: sources, destination: destination, quickSend: quick), collisions: collisions)
            } catch is CancellationError {
            } catch { if preparation == current { errorMessage = error.localizedDescription } }
        }
    }

    /// The browser's session answers for its own server; anything else gets a short-lived session.
    private func listDestination(_ path: String, on server: ServerProfile) async throws -> (String, [FileEntry]) {
        if server.id == remote.serverID, remote.isConnected { return try await remote.list(path) }
        let client = SFTPClient(connection: try server.parsed()); preflightSession = client
        let home = try await client.connect()
        return try await client.list(try RemotePath.expand(path, home: home))
    }

    private func offer(_ request: TransferRequest, collisions: [String]) {
        if collisions.isEmpty { enqueue(request) }
        else { confirmation = TransferConfirmation(request: request, collisions: collisions) }
    }

    func cancelPreparation() {
        preparation = UUID()
        preflightSession?.close(); preflightSession = nil
        preparing = false
    }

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
        guard let request = transfers.first(where: { $0.id == id })?.request else { return }
        // Re-run preflight so files created since the original attempt get the same conflict protection.
        if request.direction == .upload {
            prepareUpload(request.sources.map { URL(fileURLWithPath: $0) }, server: request.server, path: request.destination, quick: request.quickSend)
        } else { download(request.sources, from: request.server, to: request.destination) }
    }

    func clearFinishedTransfers() { transfers.removeAll { !$0.state.isActive } }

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
            if request.direction == .upload, remote.serverID == request.server.id { Task { await remote.reload() } }
            if request.direction == .download { Task { await local.reload() } }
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
