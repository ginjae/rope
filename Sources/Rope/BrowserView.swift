import AppKit
import SwiftUI

// Keep property wrappers unambiguous with the macOS 27 SDK, as in Usage Overlay.
typealias ViewState<Value> = SwiftUI.State<Value>

struct BrowserView: View {
    @ObservedObject var store: AppStore
    @ViewState private var serverToRemove: ServerProfile?

    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 280)
        } detail: {
            VStack(spacing: 0) {
                HSplitView {
                    LocalBrowserPane(store: store).frame(minWidth: 330)
                    RemoteBrowserPane(store: store).frame(minWidth: 350)
                }
                if store.preparing {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Checking destination…").font(.callout)
                        Spacer()
                        Button("Cancel") { store.cancelPreparation() }.buttonStyle(.borderless)
                    }.padding(.horizontal, 18).padding(.vertical, 10)
                    Divider()
                }
                TransferShelf(store: store)
            }
            .navigationTitle("Rope")
            .toolbar { mainToolbar }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 980, minHeight: 620)
        .task { await store.navigateLocal(store.localFolder) }
        .onChange(of: store.selectedServerID) { _, id in
            if let id { Task { await store.connect(id) } } else { store.disconnect() }
        }
        .sheet(isPresented: $store.showAddServer) { ServerEditor(store: store, existing: nil) }
        .sheet(item: $store.editingServer) { server in ServerEditor(store: store, existing: server) }
        .sheet(isPresented: $store.showSettings) { RopeSettingsView(store: store) }
        .sheet(item: $store.quickSend) { selection in QuickSendView(store: store, selection: selection) }
        .sheet(item: $store.confirmation) { confirmation in CollisionView(store: store, confirmation: confirmation) }
        .alert("Rope", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK", role: .cancel) { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
        .confirmationDialog("Remove \(serverToRemove?.name ?? "server")?", isPresented: Binding(
            get: { serverToRemove != nil }, set: { if !$0 { serverToRemove = nil } })) {
            Button("Remove Server", role: .destructive) {
                if let serverToRemove { store.removeServer(serverToRemove) }
                serverToRemove = nil
            }
        } message: { Text("This removes the server from Rope. Its SSH configuration and files are kept.") }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $store.selectedServerID) {
                Section("Servers") {
                    ForEach(store.preferences.servers) { server in
                        HStack(spacing: 10) {
                            Image(systemName: "server.rack").font(.system(size: 18)).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(server.name).lineLimit(1)
                                Text(server.source == .sshConfig ? server.connection : "Custom SSH")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            if store.selectedServerID == server.id, store.isConnected {
                                Circle().fill(.green).frame(width: 6, height: 6).accessibilityLabel("Connected")
                            }
                        }
                        .padding(.vertical, 4)
                        .tag(server.id)
                        .contextMenu {
                            Button("Edit Server…") { store.editingServer = server }
                            Button("Remove Server…", role: .destructive) { serverToRemove = server }
                        }
                    }
                }
            }
            .overlay {
                if store.preferences.servers.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "server.rack").font(.system(size: 25, weight: .light)).foregroundStyle(.tertiary)
                        Text("No servers yet").font(.callout).foregroundStyle(.secondary)
                        Button("Add Server…") { store.showAddServer = true }.controlSize(.small)
                    }.padding()
                }
            }
            Divider()
            HStack {
                Button { store.showAddServer = true } label: { Image(systemName: "plus") }
                    .help("Add Server").accessibilityLabel("Add Server").keyboardShortcut("n")
                if let server = store.selectedServer {
                    Button { store.editingServer = server } label: { Image(systemName: "slider.horizontal.3") }
                        .help("Edit Server").accessibilityLabel("Edit Server")
                }
                Spacer()
                Button { store.showSettings = true } label: { Image(systemName: "gearshape") }
                    .help("Settings").accessibilityLabel("Settings")
            }
            .buttonStyle(.borderless).padding(14)
        }
    }

    @ToolbarContentBuilder private var mainToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if let server = store.selectedServer {
                if store.connectionState == .connecting {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { store.disconnect() }
                } else {
                    Button {
                        if store.isConnected { store.disconnect() } else { Task { await store.connect(server.id) } }
                    } label: { Label(store.isConnected ? "Disconnect" : "Connect", systemImage: store.isConnected ? "bolt.slash" : "bolt") }
                }
                Button {
                    Task { await store.navigateLocal(store.localFolder) }
                    if store.isConnected { Task { await store.navigateRemote(store.remotePath) } }
                } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r").help("Refresh Folders (⌘R)")
            }
            Toggle(isOn: $store.showHiddenFiles) { Label("Hidden Files", systemImage: "eye") }
                .help("Show Hidden Files (⇧⌘.)").keyboardShortcut(".", modifiers: [.command, .shift])
        }
    }
}

private struct PaneHeader: View {
    let title: String
    let systemImage: String
    var subtitle: String
    var connected = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage).font(.system(size: 20, weight: .regular))
                .foregroundStyle(connected ? Color.accentColor : .secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }.padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 12)
    }
}

struct LocalBrowserPane: View {
    @ObservedObject var store: AppStore
    @ViewState private var path = NSHomeDirectory()
    @ViewState private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(title: "On This Mac", systemImage: "laptopcomputer", subtitle: "Local files")
            PathBar(path: $path, loading: store.localLoading, home: { Task { await store.navigateLocal(URL(fileURLWithPath: NSHomeDirectory())) } },
                    up: { Task { await store.navigateLocal(store.localFolder.deletingLastPathComponent()) } },
                    submit: { Task { await store.navigateLocal(URL(fileURLWithPath: (path as NSString).expandingTildeInPath)) } })
            searchBar
            FileTable(entries: store.localEntries, selection: $store.localSelection, query: query,
                      showHidden: store.showHiddenFiles, loading: store.localLoading,
                      open: store.openLocal, transfer: { store.uploadSelected() }, transferLabel: "Upload to Server")
            Divider()
            HStack(spacing: 8) {
                Text(itemCount(store.localEntries, selection: store.localSelection, hidden: store.showHiddenFiles)).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { NSWorkspace.shared.activateFileViewerSelecting([store.localFolder]) } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show Local Folder in Finder")
                Button { store.uploadSelected() } label: { Label("Upload", systemImage: "arrow.up.right") }
                    .disabled(store.localSelection.isEmpty || !store.isConnected || store.preparing)
                    .help("Upload selected items to the current remote folder")
            }.padding(12)
        }
        .onChange(of: store.localFolder) { _, folder in path = folder.path }
    }

    private var searchBar: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
            TextField("Filter local files", text: $query).textFieldStyle(.plain).accessibilityLabel("Filter Local Files")
            if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.tertiary) }
        }.font(.system(size: 12)).padding(.horizontal, 18).padding(.vertical, 9)
    }
}

struct RemoteBrowserPane: View {
    @ObservedObject var store: AppStore
    @ViewState private var path = "~"
    @ViewState private var query = ""
    @ViewState private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(title: store.selectedServer?.name ?? "Remote", systemImage: "server.rack",
                       subtitle: store.connectionState.label, connected: store.isConnected)
            if store.isConnected {
                PathBar(path: $path, loading: store.remoteLoading, home: { Task { await store.navigateRemote("~") } },
                        up: { Task { await store.navigateRemote(RemotePath.parent(store.remotePath)) } },
                        submit: { Task { await store.navigateRemote(path) } })
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                    TextField("Filter remote files", text: $query).textFieldStyle(.plain).accessibilityLabel("Filter Remote Files")
                    if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.tertiary) }
                }.font(.system(size: 12)).padding(.horizontal, 18).padding(.vertical, 9)
                FileTable(entries: store.remoteEntries, selection: $store.remoteSelection, query: query,
                          showHidden: store.showHiddenFiles, loading: store.remoteLoading,
                          open: store.openRemote, transfer: { store.downloadSelected() }, transferLabel: "Download…")
            } else { emptyState.frame(maxWidth: .infinity, maxHeight: .infinity) }
            Divider()
            HStack(spacing: 8) {
                Text(store.isConnected ? itemCount(store.remoteEntries, selection: store.remoteSelection, hidden: store.showHiddenFiles) : "SSH · SFTP · scp")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if store.isConnected {
                    Menu {
                        Button("Download to Local Folder") { store.downloadToCurrentFolder() }
                        Button("Download to…") { store.downloadSelected() }
                    } label: { Label("Download", systemImage: "arrow.down.left") }
                    .disabled(store.remoteSelection.isEmpty || store.preparing)
                    Button { store.chooseUploadFiles() } label: { Image(systemName: "square.and.arrow.up") }
                        .help("Choose Files to Upload…").accessibilityLabel("Choose Files to Upload")
                        .disabled(store.preparing)
                }
            }.padding(12)
        }
        .background(dropTargeted ? Color.accentColor.opacity(0.07) : Color.clear)
        .overlay { if dropTargeted { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 2).padding(5).allowsHitTesting(false) } }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            store.upload(files); return true
        } isTargeted: { dropTargeted = $0 }
        .onChange(of: store.remotePath) { _, value in path = RemotePath.display(value, home: store.remoteHome) }
    }

    @ViewBuilder private var emptyState: some View {
        switch store.connectionState {
        case .connecting:
            VStack(spacing: 15) {
                ProgressView()
                Text("Connecting to \(store.selectedServer?.name ?? "server")…").font(.callout).foregroundStyle(.secondary)
            }
        case .failed(let message):
            VStack(spacing: 14) {
                Image(systemName: "bolt.trianglebadge.exclamationmark").font(.system(size: 32, weight: .light)).foregroundStyle(.orange)
                Text("Couldn't connect").font(.title3.weight(.semibold))
                Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).multilineTextAlignment(.center).lineLimit(8)
                HStack {
                    Button("Edit Server…") { store.editingServer = store.selectedServer }
                    Button("Try Again") { if let id = store.selectedServerID { Task { await store.connect(id) } } }.buttonStyle(.borderedProminent)
                }
            }.padding(30)
        default:
            VStack(spacing: 16) {
                Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                    .font(.system(size: 44, weight: .ultraLight)).foregroundStyle(Color.accentColor)
                VStack(spacing: 8) {
                    Text(store.selectedServer == nil ? "A connection worth keeping." : "Ready when you are.")
                        .font(.system(size: 20, weight: .semibold))
                    Text(store.selectedServer == nil ? "Add a server from your SSH config,\nor connect with your own SSH arguments." : "Connect to browse files and move them\nbetween your Mac and this server.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(3)
                }
                if let id = store.selectedServerID {
                    Button("Connect") { Task { await store.connect(id) } }.buttonStyle(.borderedProminent)
                } else { Button("Add Server…") { store.showAddServer = true }.buttonStyle(.borderedProminent) }
            }.padding(30)
        }
    }
}

private struct PathBar: View {
    @Binding var path: String
    var loading: Bool
    let home: () -> Void
    let up: () -> Void
    let submit: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            Button(action: up) { Image(systemName: "arrow.up") }.help("Parent Folder").accessibilityLabel("Parent Folder")
            Button(action: home) { Image(systemName: "house") }.help("Home Folder").accessibilityLabel("Home Folder")
            TextField("Folder path", text: $path).textFieldStyle(.plain).font(.system(size: 12, design: .monospaced))
                .onSubmit(submit).accessibilityLabel("Folder Path")
            if loading { ProgressView().controlSize(.mini).frame(width: 14, height: 14) }
            else { Button(action: submit) { Image(systemName: "arrow.turn.down.left") }.help("Go to Folder").accessibilityLabel("Go to Folder") }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.05)))
        .padding(.horizontal, 14)
    }
}

private struct FileTable: View {
    let entries: [FileEntry]
    @Binding var selection: Set<String>
    let query: String
    let showHidden: Bool
    let loading: Bool
    let open: (FileEntry) -> Void
    let transfer: () -> Void
    let transferLabel: String
    @ViewState private var sortOrder = [KeyPathComparator(\FileEntry.name, comparator: .localizedStandard)]

    private var visible: [FileEntry] {
        entries.filter { (showHidden || !$0.isHidden) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
            .sorted(using: sortOrder).sorted { $0.isDirectory && !$1.isDirectory }
    }

    var body: some View {
        Table(visible, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { entry in
                HStack(spacing: 8) {
                    Image(systemName: entry.icon).foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
                        .frame(width: 16)
                    Text(entry.name).lineLimit(1).truncationMode(.middle)
                }.help(entry.name)
            }.width(min: 130, ideal: 230)
            TableColumn("Size") { entry in Text(entry.sizeLabel).foregroundStyle(.secondary).font(.system(size: 11).monospacedDigit()) }
                .width(65)
            TableColumn("Modified") { entry in
                Text(entry.modified.map { $0.formatted(.dateTime.month(.abbreviated).day().year().locale(Locale(identifier: "en_US"))) } ?? "—")
                    .foregroundStyle(.secondary).font(.system(size: 11))
            }.width(90)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let entry = entries.first(where: { $0.id == id }), ids.count == 1 {
                Button(entry.isDirectory ? "Open Folder" : "Open") { open(entry) }
            }
            if !ids.isEmpty { Button(transferLabel, action: transfer) }
            if let id = ids.first, ids.count == 1 {
                Button("Copy Path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(id, forType: .string) }
            }
        } primaryAction: { ids in
            if let id = ids.first, ids.count == 1, let entry = entries.first(where: { $0.id == id }) { open(entry) }
        }
        .overlay {
            if visible.isEmpty, !loading {
                VStack(spacing: 8) {
                    Image(systemName: query.isEmpty ? "folder" : "magnifyingglass").font(.system(size: 26, weight: .light)).foregroundStyle(.tertiary)
                    Text(query.isEmpty ? "This folder is empty" : "No matching files").font(.callout).foregroundStyle(.secondary)
                }.allowsHitTesting(false)
            }
        }
    }
}

private func itemCount(_ entries: [FileEntry], selection: Set<String>, hidden: Bool) -> String {
    if !selection.isEmpty { return "\(selection.count) selected" }
    let count = entries.filter { hidden || !$0.isHidden }.count
    return "\(count) \(count == 1 ? "item" : "items")"
}
