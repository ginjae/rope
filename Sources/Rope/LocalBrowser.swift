import AppKit
import Observation

/// The Mac side. The open folder is watched, so changes from Finder or finished downloads appear on their own.
@Observable @MainActor
final class LocalBrowser: FileBrowser {
    private(set) var path: String
    private(set) var isLoading = false
    private(set) var activity: String?
    var errorMessage: String?
    let listing = FileListing()
    let home = NSHomeDirectory()
    var isReady: Bool { true }
    var url: URL { URL(fileURLWithPath: path) }

    @ObservationIgnored private var request = UUID()
    @ObservationIgnored private var watcher: DispatchSourceFileSystemObject?
    @ObservationIgnored private var pendingReload: Task<Void, Never>?

    init(path: String = NSHomeDirectory()) { self.path = path }
    deinit { watcher?.cancel() }

    /// Accepts ~ paths and paths relative to the open folder.
    @discardableResult
    func navigate(to requested: String) async -> Bool {
        let expanded = (requested as NSString).expandingTildeInPath
        let target = URL(fileURLWithPath: expanded.hasPrefix("/") ? expanded : (path as NSString).appendingPathComponent(expanded)).standardizedFileURL.path
        let current = UUID(); request = current
        isLoading = true
        do {
            let entries = try await Self.read(target)
            guard request == current else { return false }
            let reloading = target == path
            if !reloading || watcher == nil { watch(target); errorMessage = nil }
            path = target
            listing.show(entries, keepSelection: reloading)
            isLoading = false
            return true
        } catch {
            guard request == current else { return false }
            isLoading = false; errorMessage = error.localizedDescription
            return false
        }
    }

    /// Reloads in place, or moves up when the open folder was deleted or renamed.
    func reload() async {
        var target = path
        while target != "/", !FileManager.default.fileExists(atPath: target) { target = (target as NSString).deletingLastPathComponent }
        await navigate(to: target)
    }

    func open(_ entry: FileEntry) async {
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: entry.path, isDirectory: &directory), directory.boolValue {
            await navigate(to: entry.path)
        } else { NSWorkspace.shared.open(URL(fileURLWithPath: entry.path)) }
    }

    // MARK: File operations

    func createFolder(named name: String) async {
        do {
            let target = (path as NSString).appendingPathComponent(try FileName.validate(name))
            await perform("Creating folder…", select: [target]) {
                try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false)
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func rename(_ entry: FileEntry, to newName: String) async {
        do {
            let name = try FileName.validate(newName)
            guard name != entry.name else { return }
            let target = ((entry.path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name)
            await perform("Renaming…", select: [target]) { try LocalFiles.rename(entry.path, to: target) }
        } catch { errorMessage = error.localizedDescription }
    }

    /// Moves items to the Trash, where Finder can put them back.
    func trash(_ entries: [FileEntry]) async {
        guard !entries.isEmpty else { return }
        let paths = entries.map(\.path)
        await perform("Moving to Trash…") {
            for path in paths { try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil) }
        }
    }

    /// Moves items into a folder, copying instead when it is on another volume, as Finder does.
    /// Nothing is replaced.
    func move(_ paths: [String], into folder: String) async {
        let moves = paths.filter { $0 != folder && ($0 as NSString).deletingLastPathComponent != folder }
        if let loop = moves.first(where: { RemotePath.contains($0, folder) }) {
            errorMessage = "“\(RemotePath.name(loop))” can't be moved into itself."; return
        }
        guard !moves.isEmpty else { return }
        let targets = moves.map { (folder as NSString).appendingPathComponent(RemotePath.name($0)) }
        await perform(moves.count == 1 ? "Moving “\(RemotePath.name(moves[0]))”…" : "Moving \(moves.count) items…", select: targets) {
            let device = LocalFiles.device(folder)
            for (source, target) in zip(moves, targets) {
                if LocalFiles.device(source) == device { try LocalFiles.rename(source, to: target) }
                else if try LocalFiles.entry(target) != nil { throw LocalFiles.exists(target) }
                else { try FileManager.default.copyItem(atPath: source, toPath: target) }
            }
        }
    }

    /// File work runs off the main thread; errors are shown after the reload so it cannot clear them.
    private func perform(_ label: String, select: [String] = [], _ work: @escaping @Sendable () throws -> Void) async {
        activity = label
        let result = await Task.detached(priority: .userInitiated) { Result { try work() } }.value
        activity = nil
        await reload()
        switch result {
        case .failure(let error): errorMessage = error.localizedDescription
        case .success: if !select.isEmpty { listing.select(select) }
        }
    }

    private func watch(_ folder: String) {
        watcher?.cancel(); watcher = nil
        let descriptor = Darwin.open(folder, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .delete, .rename], queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.scheduleReload() } }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
        watcher = source
    }

    /// Bursts of changes, such as a folder of downloads landing, coalesce into one reload.
    private func scheduleReload() {
        pendingReload?.cancel()
        pendingReload = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await self?.reload()
        }
    }

    nonisolated private static func read(_ folder: String) async throws -> [FileEntry] {
        try await Task.detached(priority: .userInitiated) {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
            return try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: Array(keys)).map { item in
                let values = try item.resourceValues(forKeys: keys)
                return FileEntry(name: item.lastPathComponent, path: (folder as NSString).appendingPathComponent(item.lastPathComponent),
                                 kind: values.isSymbolicLink == true ? .symbolicLink : (values.isDirectory == true ? .directory : .file),
                                 size: values.fileSize.map { UInt64(max(0, $0)) }, modified: values.contentModificationDate)
            }
        }.value
    }
}
