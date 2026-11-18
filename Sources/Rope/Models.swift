import Foundation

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

    var subtitle: String { connection }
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

enum EntryKind: String { case directory, file, symbolicLink, other }

struct FileEntry: Identifiable, Equatable {
    var id: String { path }
    let name: String
    let path: String
    let kind: EntryKind
    let size: UInt64?
    let modified: Date?
    var isDirectory: Bool { kind == .directory }
    var isHidden: Bool { name.hasPrefix(".") }
    var icon: String {
        switch kind {
        case .directory: return "folder.fill"
        case .symbolicLink: return "link"
        case .file: return "doc"
        case .other: return "doc.badge.gearshape"
        }
    }
    var sizeLabel: String {
        guard !isDirectory, let size else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file)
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
    var title: String {
        sources.count == 1 ? (sources[0] as NSString).lastPathComponent : "\(sources.count) items"
    }
}

enum TransferState: String {
    case queued = "Queued", running = "Transferring", completed = "Completed"
    case failed = "Failed", cancelled = "Cancelled"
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

enum Shell {
    static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
