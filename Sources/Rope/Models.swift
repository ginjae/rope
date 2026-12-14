import AppKit
import CoreTransferable
import Foundation
import UniformTypeIdentifiers

struct RopeError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ServerProfile: Codable, Identifiable, Equatable {
    enum Source: String, Codable, CaseIterable { case sshConfig, command }
    var id = UUID()
    var name: String
    var source: Source
    var connection: String
    var compressTransfers = false

    var subtitle: String { source == .sshConfig ? connection : "Custom SSH" }
    func parsed() throws -> SSHConnection { try SSHConnection.parse(connection) }
}

struct AppPreferences: Codable {
    var servers: [ServerProfile] = []
    var parallelTransfers = 3

    init() {}
    enum CodingKeys: String, CodingKey { case servers, parallelTransfers }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        servers = try values.decodeIfPresent([ServerProfile].self, forKey: .servers) ?? []
        parallelTransfers = min(8, max(1, try values.decodeIfPresent(Int.self, forKey: .parallelTransfers) ?? 3))
    }
}

enum PaneSide: Hashable { case local, remote }

enum EntryKind: String, Codable { case directory, file, symbolicLink, other }

struct FileEntry: Identifiable, Hashable {
    var id: String { path }
    let name: String
    let path: String
    let kind: EntryKind
    let size: UInt64?
    let modified: Date?
    var isDirectory: Bool { kind == .directory }
    var isHidden: Bool { name.hasPrefix(".") }
    var sortSize: UInt64 { isDirectory ? 0 : size ?? 0 }
    var sortDate: Date { modified ?? .distantPast }

    var sizeLabel: String {
        guard !isDirectory, let size else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file)
    }

    private static let time = Date.FormatStyle(date: .omitted, time: .shortened, locale: Locale(identifier: "en_US"))
    private static let day = Date.FormatStyle(locale: Locale(identifier: "en_US")).month(.abbreviated).day().year()
    /// Today shows the time, as Mail does; older dates show the day.
    var modifiedLabel: String {
        guard let modified else { return "—" }
        if Calendar.current.isDateInToday(modified) { return modified.formatted(Self.time) }
        if Calendar.current.isDateInYesterday(modified) { return "Yesterday" }
        return modified.formatted(Self.day)
    }
}

enum FileName {
    /// A single path component for a new or renamed item.
    static func validate(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .newlines)
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw RopeError("Enter a name.") }
        guard name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw RopeError("“\(name)” can't be used as a name. Names can't contain “/”.")
        }
        return name
    }

    /// The first unused "untitled folder", "untitled folder 2", … among existing names.
    static func untitledFolder(avoiding names: Set<String>) -> String {
        let base = "untitled folder"
        if !names.contains(base) { return base }
        return (2...).lazy.map { "\(base) \($0)" }.first { !names.contains($0) }!
    }
}

enum RemotePath {
    static func join(_ directory: String, _ name: String) -> String {
        let base = directory == "/" ? "" : directory.replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
        return base + "/" + name
    }
    static func parent(_ path: String) -> String {
        let result = (path as NSString).deletingLastPathComponent
        return result.isEmpty ? "/" : result
    }
    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }
    static func expand(_ path: String, home: String) throws -> String {
        guard !path.contains("\0") else { throw RopeError("A path cannot contain a null character.") }
        if path == "~" || path.isEmpty { return home }
        if path.hasPrefix("~/") { return join(home, String(path.dropFirst(2))) }
        if path.hasPrefix("~") { throw RopeError("Use ~ for your home, or enter an absolute path.") }
        return path.hasPrefix("/") ? path : join(home, path)
    }
    static func display(_ path: String, home: String) -> String {
        if path == home { return "~" }
        let prefix = home.hasSuffix("/") ? home : home + "/"
        return path.hasPrefix(prefix) ? "~/" + path.dropFirst(prefix.count) : path
    }
    /// True when `path` is `folder` itself or lies inside it.
    static func contains(_ folder: String, _ path: String) -> Bool {
        path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }
    /// Clickable path components, starting at ~ when the path is inside home.
    static func crumbs(_ path: String, home: String) -> [(name: String, path: String)] {
        guard path.hasPrefix("/") else { return [] }
        var base = "", result: [(name: String, path: String)]
        if home.count > 1, contains(home, path) { base = home; result = [("~", home)] } else { result = [("/", "/")] }
        for part in path.dropFirst(base.count).split(separator: "/") {
            base += "/" + part
            result.append((String(part), base))
        }
        return result
    }
}

extension UTType {
    static let ropeItem = UTType(exportedAs: "io.github.ginjae.rope.item")
    static let ropeServer = UTType(exportedAs: "io.github.ginjae.rope.server")
}

/// A dragged file or folder. Items on this Mac travel as file URLs, so Finder and other apps accept them;
/// items on a server travel as this type, which only Rope reads.
struct DragItem: Codable, Hashable, Transferable {
    /// nil for items on this Mac.
    var serverID: UUID?
    var path: String

    static let pasteboardType = NSPasteboard.PasteboardType(UTType.ropeItem.identifier)

    var pasteboardItem: NSPasteboardItem {
        let item = NSPasteboardItem()
        if let data = try? JSONEncoder().encode(self) { item.setData(data, forType: Self.pasteboardType) }
        return item
    }

    static func read(from pasteboard: NSPasteboard) -> [DragItem] {
        let remote = (pasteboard.pasteboardItems ?? []).compactMap { $0.data(forType: pasteboardType) }
            .compactMap { try? JSONDecoder().decode(DragItem.self, from: $0) }
        if !remote.isEmpty { return remote }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.map { DragItem(path: $0.standardizedFileURL.path) }
    }

    /// For SwiftUI drop targets, such as the path bar.
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .ropeItem)
        ProxyRepresentation(importing: { (url: URL) in
            guard url.isFileURL else { throw RopeError("Only files and folders can be dropped here.") }
            return DragItem(path: url.standardizedFileURL.path)
        })
    }
}

enum TransferDirection: String { case upload = "Upload", download = "Download" }
enum CollisionPolicy: String, CaseIterable, Identifiable {
    case skip = "Skip Existing", replace = "Replace & Merge"
    var id: Self { self }
}

struct TransferRequest: Identifiable {
    let id = UUID()
    let server: ServerProfile
    let direction: TransferDirection
    let sources: [String]
    let destination: String
    let quickSend: Bool
    var policy: CollisionPolicy = .skip
    var title: String { sources.count == 1 ? RemotePath.name(sources[0]) : "\(sources.count) items" }
}

enum TransferState: String {
    case queued = "Queued", running = "Transferring", completed = "Completed"
    case failed = "Failed", cancelled = "Cancelled"
    var isActive: Bool { self == .queued || self == .running }
}

struct TransferItem: Identifiable {
    var id: UUID { request.id }
    let request: TransferRequest
    var state: TransferState = .queued
    var detail = "Waiting to transfer"
    var fileProgress: Double?
    var output = ""
    var completedAt: Date?
}

struct TransferConfirmation: Identifiable {
    var id: UUID { request.id }
    var request: TransferRequest
    let collisions: [String]
}

struct QuickSendSelection: Identifiable {
    let id = UUID()
    let urls: [URL]
}

/// A name the user types for a new folder, a rename, or a destination path.
struct NamePrompt: Identifiable {
    enum Purpose { case newFolder, rename(FileEntry), moveTo([FileEntry]) }
    let id = UUID()
    let side: PaneSide
    let purpose: Purpose
    let initial: String

    var title: String {
        switch purpose {
        case .newFolder: return "New Folder"
        case .rename(let entry): return "Rename “\(entry.name)”"
        case .moveTo(let entries): return entries.count == 1 ? "Move “\(entries[0].name)”" : "Move \(entries.count) Items"
        }
    }
    var confirm: String {
        switch purpose {
        case .newFolder: return "Create"
        case .rename: return "Rename"
        case .moveTo: return "Move"
        }
    }
    var message: String {
        switch purpose {
        case .moveTo: return "Enter a folder path on the server, such as ~/archive."
        default: return "Enter a name."
        }
    }
}

enum Shell {
    static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
