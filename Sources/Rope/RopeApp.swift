import AppKit
import SwiftUI

struct RopeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = AppStore.shared

    var body: some Scene {
        Window("Rope", id: "browser") {
            BrowserView(store: store)
                .tint(Color(red: 0.69, green: 0.35, blue: 0.22))
                .environment(\.locale, Locale(identifier: "en_US"))
        }
        .defaultSize(width: 1220, height: 780)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Server…") { store.showAddServer = true }.keyboardShortcut("n")
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { store.showSettings = true }.keyboardShortcut(",")
            }
            CommandMenu("Transfer") {
                Button("Upload Files…") { store.chooseUploadFiles() }.keyboardShortcut("u")
                    .disabled(!store.isConnected || store.preparing)
                Button("Download Selected…") { store.downloadSelected() }.keyboardShortcut("d")
                    .disabled(!store.isConnected || store.remoteSelection.isEmpty || store.preparing)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let services = FinderServices()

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
        let store = AppStore.shared
        guard store.activeTransferCount > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Transfers are in progress"
        alert.informativeText = "Keep Rope open to finish, or quit and cancel the remaining transfers. Completed files are kept. Retrying starts unfinished files from the beginning."
        alert.addButton(withTitle: "Keep Rope Open")
        alert.addButton(withTitle: "Quit and Cancel")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        for item in store.transfers where item.state == .queued || item.state == .running { store.cancelTransfer(item.id) }
        store.disconnect(); store.cancelPreparation()
        Task {
            for _ in 0..<80 {
                if store.activeTransferCount == 0 { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppStore.shared.disconnect(); AppStore.shared.cancelPreparation()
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
