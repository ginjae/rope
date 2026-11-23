import Foundation
import Observation

struct FileSort: Equatable {
    enum Key: String { case name, size, date }
    var key = Key.name
    var ascending = true

    /// Compares directly: going through KeyPathComparator made sorting a 20,000-item folder about six times slower.
    /// Equal sizes or dates fall back to ascending names, as in Finder.
    func inOrder(_ a: FileEntry, _ b: FileEntry) -> Bool {
        let primary: ComparisonResult
        switch key {
        case .name: primary = a.name.localizedStandardCompare(b.name)
        case .size: primary = a.sortSize == b.sortSize ? .orderedSame : a.sortSize < b.sortSize ? .orderedAscending : .orderedDescending
        case .date: primary = a.sortDate == b.sortDate ? .orderedSame : a.sortDate < b.sortDate ? .orderedAscending : .orderedDescending
        }
        if primary == .orderedSame { return key != .name && a.name.localizedStandardCompare(b.name) == .orderedAscending }
        return primary == (ascending ? .orderedAscending : .orderedDescending)
    }
}

/// Filter, sort order, and selection for one pane. Rows are rebuilt only when their inputs change,
/// so selection changes and transfer progress never re-sort a folder.
@Observable @MainActor
final class FileListing {
    private(set) var entries: [FileEntry] = []
    var query = "" { didSet { if query != oldValue { rebuild() } } }
    var showHidden = false { didSet { if showHidden != oldValue { rebuild() } } }
    var sort = FileSort() { didSet { if sort != oldValue { rebuild() } } }
    var selection = Set<String>()
    /// Visible rows: folders first, then everything else, each in the chosen order.
    private(set) var rows: [FileEntry] = []
    var selected: [FileEntry] { selection.isEmpty ? [] : rows.filter { selection.contains($0.id) } }
    var names: Set<String> { Set(entries.map(\.name)) }

    var summary: String {
        let count = rows.count, noun = count == 1 ? "item" : "items"
        return selection.isEmpty ? "\(count) \(noun)" : "\(selection.count) of \(count) selected"
    }

    /// Replaces the folder contents. Reloading keeps the selection; opening another folder clears it.
    func show(_ entries: [FileEntry], keepSelection: Bool) {
        if !keepSelection { selection = [] }
        self.entries = entries
        rebuild()
    }

    func select(_ paths: some Sequence<String>) { selection = Set(paths).intersection(rows.map(\.id)) }

    private func rebuild() {
        var folders: [FileEntry] = [], others: [FileEntry] = []
        for entry in entries where (showHidden || !entry.isHidden) && (query.isEmpty || entry.name.localizedCaseInsensitiveContains(query)) {
            if entry.isDirectory { folders.append(entry) } else { others.append(entry) }
        }
        folders.sort(by: sort.inOrder); others.sort(by: sort.inOrder)
        rows = folders + others
        let visible = Set(rows.map(\.id))
        if !selection.isSubset(of: visible) { selection.formIntersection(visible) }
    }
}
