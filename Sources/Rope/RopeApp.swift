import AppKit
import SwiftUI

struct RopeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private let store = AppStore.shared

    var body: some Scene {
        Window("Rope", id: "browser") {
            BrowserView(store: store)
                .tint(Color(red: 0.69, green: 0.35, blue: 0.22))
                .environment(\.locale, Locale(identifier: "en_US"))
        }
        .defaultSize(width: 1240, height: 800)
        .windowToolbarStyle(.unified)
        .commands { RopeCommands(store: store) }
    }
}

/// File, View, Go, and Transfer commands. File and Go commands act on the pane whose list has focus.
struct RopeCommands: Commands {
    let store: AppStore
    private var pane: PaneSide? { store.focusedPane }

    private var selection: [FileEntry] { pane.map { store.browser($0).listing.selected } ?? [] }
    private var ready: Bool { pane.map { store.browser($0).isReady } ?? false }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Add Server…") { store.showAddServer = true }.keyboardShortcut("n")
            Button("New Folder") { if let pane { store.newFolder(on: pane) } }
                .keyboardShortcut("n", modifiers: [.command, .shift]).disabled(!ready)
        }
        CommandGroup(after: .newItem) {
            Divider()
            Button("Open") { if let pane { store.open(selection, on: pane) } }
                .keyboardShortcut(.downArrow).disabled(selection.isEmpty)
            Button("Rename…") { if let pane, let entry = selection.first { store.rename(entry, on: pane) } }
                .disabled(selection.count != 1)
            Button("Move To…") { store.move(selection) }
                .disabled(pane != .remote || selection.isEmpty)
            Divider()
            Button(pane == .remote ? "Delete…" : "Move to Trash") { if let pane { store.delete(selection, on: pane) } }
                .keyboardShortcut(.delete).disabled(selection.isEmpty)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { store.showSettings = true }.keyboardShortcut(",")
        }
        CommandGroup(after: .toolbar) {
            Button("Refresh") { store.refresh() }.keyboardShortcut("r")
            Button(store.showHiddenFiles ? "Hide Hidden Files" : "Show Hidden Files") { store.showHiddenFiles.toggle() }
                .keyboardShortcut(".", modifiers: [.command, .shift])
            Divider()
        }
        CommandMenu("Go") {
            Button("Enclosing Folder") { if let pane { store.goUp(on: pane) } }
                .keyboardShortcut(.upArrow).disabled(!ready)
            Button("Home") { if let pane { store.goHome(on: pane) } }
                .keyboardShortcut("h", modifiers: [.command, .shift]).disabled(!ready)
            Button("Go to Folder…") { store.editingPath = pane ?? .local }
                .keyboardShortcut("g", modifiers: [.command, .shift])
        }
        CommandMenu("Transfer") {
            Button("Upload Selected") { store.uploadSelection() }.keyboardShortcut("u")
                .disabled(!store.isConnected || store.local.listing.selection.isEmpty || store.preparing)
            Button("Upload Files…") { store.chooseUploadFiles() }.keyboardShortcut("u", modifiers: [.command, .shift])
                .disabled(!store.isConnected || store.preparing)
            Divider()
            Button("Download Selected") { store.downloadSelection() }.keyboardShortcut("d")
                .disabled(!store.isConnected || store.remote.listing.selection.isEmpty || store.preparing)
            Button("Download To…") { store.downloadSelection(choosingFolder: true) }.keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(!store.isConnected || store.remote.listing.selection.isEmpty || store.preparing)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let services = FinderServices()
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()
        NSApp.activate(ignoringOtherApps: true)
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        AppStore.shared.receiveFiles(urls)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { sender.windows.first(where: { !$0.isSheet })?.makeKeyAndOrderFront(nil) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        AppStore.shared.activeTransferCount == 0
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        let store = AppStore.shared
        if store.activeTransferCount > 0 {
            let alert = NSAlert()
            alert.messageText = "Transfers are in progress"
            alert.informativeText = "Keep Rope open to finish, or quit and cancel the remaining transfers. Completed files are kept. Retrying starts unfinished files from the beginning."
            alert.addButton(withTitle: "Keep Rope Open")
            alert.addButton(withTitle: "Quit and Cancel")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            for item in store.transfers where item.state.isActive { store.cancelTransfer(item.id) }
        }
        isTerminating = true
        store.remote.disconnect()
        store.cancelPreparation()
        Task {
            for _ in 0..<80 {
                if store.activeTransferCount == 0 { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            await Task.detached { SSHProcesses.shared.shutdown() }.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@MainActor
final class FinderServices: NSObject {
    @objc func quickSend(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        var urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if urls.isEmpty, let paths = pasteboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String] {
            urls = paths.map { URL(fileURLWithPath: $0) }
        }
        guard !urls.isEmpty else { error.pointee = "Select files or folders in Finder first."; return }
        AppStore.shared.receiveFiles(urls)
        NSApp.windows.first(where: { !$0.isSheet })?.makeKeyAndOrderFront(nil)
    }
}
