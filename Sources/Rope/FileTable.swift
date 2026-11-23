import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The file list is an AppKit table because SwiftUI's Table offers every dragged row to other apps as a
/// promised file of the row's payload type, which would leave stray files in Finder. Here local rows carry
/// plain file URLs, so Finder copies the real files, and remote rows carry a type only Rope reads.
/// Dropping on a folder row targets that folder; anywhere else targets the open folder.
struct FileTable: NSViewRepresentable {
    let store: AppStore
    let side: PaneSide
    let rows: [FileEntry]
    let selection: Set<String>
    let folder: String

    func makeCoordinator() -> FileTableCoordinator { FileTableCoordinator(store: store, side: side) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = context.coordinator.makeTable()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(rows: rows, selection: selection, folder: folder)
    }
}

final class FileTableView: NSTableView {
    enum Shortcut { case open, enclosingFolder, home, newFolder, delete, upload, download, downloadTo }
    var onFocus: ((Bool) -> Void)?
    var onShortcut: ((Shortcut) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocus?(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { onFocus?(false) }
        return accepted
    }

    override func keyDown(with event: NSEvent) {
        // Return and Enter open the selection, as double-clicking does.
        if [36, 76].contains(event.keyCode), event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty { onShortcut?(.open) }
        else { super.keyDown(with: event) }
    }

    /// The menus list these too, but SwiftUI refreshes menu items lazily, so a shortcut pressed right after
    /// the selection changes could reach a stale, disabled item. Views see key equivalents before the menu
    /// bar, so the focused list answers the selection-dependent ones itself.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, let onShortcut else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let shortcut: Shortcut
        switch (flags, event.keyCode) {
        case (.command, 51): shortcut = .delete
        case (.command, 125): shortcut = .open
        case (.command, 126): shortcut = .enclosingFolder
        case (.command, _) where key == "u": shortcut = .upload
        case (.command, _) where key == "d": shortcut = .download
        case ([.command, .shift], _) where key == "d": shortcut = .downloadTo
        case ([.command, .shift], _) where key == "h": shortcut = .home
        case ([.command, .shift], _) where key == "n": shortcut = .newFolder
        default: return super.performKeyEquivalent(with: event)
        }
        onShortcut(shortcut)
        return true
    }
}

@MainActor
final class FileTableCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private let store: AppStore
    private let side: PaneSide
    private weak var table: FileTableView?
    private var rows: [FileEntry] = []
    private var folder = ""
    private var applyingSelection = false

    /// Raw values double as FileSort keys.
    private enum Column: String, CaseIterable {
        case name, size, date
        var title: String { ["Name", "Size", "Modified"][Self.allCases.firstIndex(of: self)!] }
    }

    init(store: AppStore, side: PaneSide) { self.store = store; self.side = side }

    private var listing: FileListing { store.browser(side).listing }

    func makeTable() -> FileTableView {
        let table = FileTableView()
        for column in Column.allCases {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            tableColumn.title = column.title
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: true)
            switch column {
            case .name: tableColumn.width = 240; tableColumn.minWidth = 120
            case .size: tableColumn.width = 72; tableColumn.minWidth = 50; tableColumn.maxWidth = 120; tableColumn.headerCell.alignment = .right
            case .date: tableColumn.width = 118; tableColumn.minWidth = 80; tableColumn.maxWidth = 190
            }
            table.addTableColumn(tableColumn)
        }
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.autosaveName = side == .local ? "LocalFiles" : "RemoteFiles"
        table.autosaveTableColumns = true
        table.sortDescriptors = [NSSortDescriptor(key: Column.name.rawValue, ascending: true)]
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked)
        table.onShortcut = { [weak self] shortcut in
            guard let self else { return }
            switch shortcut {
            case .open: self.open(self.listing.selected)
            case .enclosingFolder: self.store.goUp(on: self.side)
            case .home: self.store.goHome(on: self.side)
            case .newFolder: self.store.newFolder(on: self.side)
            case .delete: self.store.delete(self.listing.selected, on: self.side)
            case .upload: self.store.uploadSelection()
            case .download: self.store.downloadSelection()
            case .downloadTo: self.store.downloadSelection(choosingFolder: true)
            }
        }
        table.onFocus = { [weak self] focused in
            guard let self else { return }
            if focused { self.store.focusedPane = self.side } else if self.store.focusedPane == self.side { self.store.focusedPane = nil }
        }
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        table.menu = menu
        table.registerForDraggedTypes([.fileURL, DragItem.pasteboardType])
        table.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
        table.setDraggingSourceOperationMask(side == .local ? .copy : [], forLocal: false)
        self.table = table
        return table
    }

    func update(rows: [FileEntry], selection: Set<String>, folder: String) {
        guard let table else { return }
        let newFolder = folder != self.folder
        if rows != self.rows || newFolder {
            self.rows = rows; self.folder = folder
            table.reloadData()
            if newFolder, !rows.isEmpty { table.scrollRowToVisible(0) }
        }
        let wanted = IndexSet(rows.indices.filter { selection.contains(rows[$0].id) })
        if table.selectedRowIndexes != wanted {
            applyingSelection = true
            table.selectRowIndexes(wanted, byExtendingSelection: false)
            applyingSelection = false
        }
    }

    // MARK: Rows

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier, let column = Column(rawValue: identifier.rawValue) else { return nil }
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView ?? makeCell(column)
        let entry = rows[row]
        switch column {
        case .name: cell.imageView?.image = FileIcons.icon(for: entry); cell.textField?.stringValue = entry.name
        case .size: cell.textField?.stringValue = entry.sizeLabel
        case .date: cell.textField?.stringValue = entry.modifiedLabel
        }
        return cell
    }

    private func makeCell(_ column: Column) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = NSUserInterfaceItemIdentifier(column.rawValue)
        let text = NSTextField(labelWithString: "")
        text.translatesAutoresizingMaskIntoConstraints = false
        text.lineBreakMode = column == .name ? .byTruncatingMiddle : .byTruncatingTail
        if column != .name {
            text.textColor = .secondaryLabelColor
            text.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            text.alignment = column == .size ? .right : .left
        }
        cell.addSubview(text); cell.textField = text
        var constraints = [text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                           text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2)]
        if column == .name {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image); cell.imageView = image
            constraints += [image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                            image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                            image.widthAnchor.constraint(equalToConstant: 16), image.heightAnchor.constraint(equalToConstant: 16),
                            text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6)]
        } else { constraints.append(text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2)) }
        NSLayoutConstraint.activate(constraints)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applyingSelection, let table else { return }
        listing.selection = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let descriptor = tableView.sortDescriptors.first, let key = FileSort.Key(rawValue: descriptor.key ?? "") else { return }
        listing.sort = FileSort(key: key, ascending: descriptor.ascending)
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        tableColumn?.identifier.rawValue == Column.name.rawValue ? rows[row].name : nil
    }

    /// The rows a click or menu acts on: the clicked row's whole selection, or just the clicked row.
    private var clickedEntries: [FileEntry] {
        guard let table, rows.indices.contains(table.clickedRow) else { return [] }
        return table.selectedRowIndexes.contains(table.clickedRow) ? listing.selected : [rows[table.clickedRow]]
    }

    @objc private func openClicked() { open(clickedEntries) }
    private func open(_ entries: [FileEntry]) { store.open(entries, on: side) }

    // MARK: Drag and drop

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        let entry = rows[row]
        if side == .local { return NSURL(fileURLWithPath: entry.path) }
        guard let serverID = store.remote.serverID else { return nil }
        return DragItem(serverID: serverID, path: entry.path).pasteboardItem
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        let items = DragItem.read(from: info.draggingPasteboard)
        let target = folder(for: row, operation: dropOperation, excluding: items)
        if target == nil { tableView.setDropRow(-1, dropOperation: .on) }
        let operation = store.dropAction(items, into: target ?? folder, on: side)?.operation ?? []
        return info.draggingSourceOperationMask.contains(operation) ? operation : []
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let items = DragItem.read(from: info.draggingPasteboard)
        return store.drop(items, into: folder(for: row, operation: dropOperation, excluding: items) ?? folder, on: side)
    }

    /// A folder row under the pointer, unless it is one of the dragged items.
    private func folder(for row: Int, operation: NSTableView.DropOperation, excluding items: [DragItem]) -> String? {
        guard operation == .on, rows.indices.contains(row), rows[row].isDirectory, !items.contains(where: { $0.path == rows[row].path }) else { return nil }
        return rows[row].path
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let entries = clickedEntries, browser = store.browser(side)
        guard browser.isReady else { return }
        func add(_ title: String, enabled: Bool = true, _ action: @escaping () -> Void) { menu.addItem(ActionMenuItem(title, enabled: enabled, action)) }
        if entries.isEmpty {
            add("New Folder…") { self.store.newFolder(on: self.side) }
            add("Refresh") { Task { await browser.reload() } }
            menu.addItem(.separator())
            if side == .local { add("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([self.store.local.url]) } }
            add("Copy Folder Path") { Self.copy([browser.path]) }
            return
        }
        let paths = entries.map(\.path)
        if side == .local {
            add("Open") { self.open(entries) }
            add(store.selectedServer.map { "Upload to “\($0.name)”" } ?? "Upload", enabled: store.isConnected) {
                self.store.upload(paths, to: self.store.remote.path)
            }
            add("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) }) }
        } else {
            if entries.count == 1, entries[0].isDirectory { add("Open") { self.open(entries) } }
            add("Download to “\(RemotePath.name(store.local.path))”") { self.store.download(paths, to: self.store.local.path) }
            add("Download To…") { self.store.download(paths, choosingFolder: true) }
        }
        menu.addItem(.separator())
        if entries.count == 1 { add("Rename…") { self.store.rename(entries[0], on: self.side) } }
        if side == .remote { add("Move To…") { self.store.move(entries) } }
        add(entries.count == 1 ? "Copy Path" : "Copy Paths") { Self.copy(paths) }
        menu.addItem(.separator())
        add(side == .local ? "Move to Trash" : "Delete…") { self.store.delete(entries, on: self.side) }
    }

    private static func copy(_ paths: [String]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }
}

private final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, enabled: Bool, _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        isEnabled = enabled
    }
    required init(coder: NSCoder) { fatalError("not used") }
    @objc private func run() { handler() }
}

/// System icons by file type, looked up once per extension.
@MainActor enum FileIcons {
    private static var cache: [String: NSImage] = [:]
    static func icon(for entry: FileEntry) -> NSImage {
        let ext = (entry.name as NSString).pathExtension.lowercased()
        let key = entry.isDirectory ? "/folder" : entry.kind == .symbolicLink ? "/link" : ext
        if let image = cache[key] { return image }
        let type: UTType = entry.isDirectory ? .folder : entry.kind == .symbolicLink ? .symbolicLink : UTType(filenameExtension: ext) ?? .data
        let image = NSWorkspace.shared.icon(for: type)
        cache[key] = image
        return image
    }
}
