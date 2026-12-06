import AppKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

// Keep property wrappers unambiguous with the macOS 27 SDK, as in Usage Overlay.
typealias ViewState<Value> = SwiftUI.State<Value>

struct BrowserView: View {
    @Bindable var store: AppStore
    @ViewState private var serverToRemove: ServerProfile?
    @ViewState private var promptText = ""

    var body: some View {
        NavigationSplitView {
            ServerSidebar(store: store, serverToRemove: $serverToRemove)
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 300)
        } detail: {
            VStack(spacing: 0) {
                HSplitView {
                    FilePane(store: store, side: .local).frame(minWidth: 340)
                    FilePane(store: store, side: .remote).frame(minWidth: 360)
                }
                if store.preparing {
                    Divider()
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Checking destination…").font(.callout)
                        Spacer()
                        Button("Cancel") { store.cancelPreparation() }.buttonStyle(.borderless)
                    }.padding(.horizontal, 18).padding(.vertical, 8)
                }
                TransferShelf(store: store)
            }
            .navigationTitle("Rope")
            .toolbar { toolbar }
        }
        .frame(minWidth: 1000, minHeight: 620)
        .task { await store.local.navigate(to: store.local.path) }
        .onChange(of: store.selectedServerID) { Task { await store.connectSelected() } }
        .sheet(isPresented: $store.showAddServer) { ServerEditor(store: store, existing: nil) }
        .sheet(item: $store.editingServer) { server in ServerEditor(store: store, existing: server) }
        .sheet(isPresented: $store.showSettings) { RopeSettingsView(store: store) }
        .sheet(item: $store.quickSend) { selection in QuickSendView(store: store, selection: selection) }
        .sheet(item: $store.confirmation) { confirmation in CollisionView(store: store, confirmation: confirmation) }
        .alert(store.prompt?.title ?? "", isPresented: present($store.prompt), presenting: store.prompt) { prompt in
            TextField(prompt.message, text: $promptText)
            Button("Cancel", role: .cancel) {}
            Button(prompt.confirm) { store.submit(prompt, text: promptText) }
        } message: { prompt in Text(prompt.message) }
        .onChange(of: store.prompt?.id) { promptText = store.prompt?.initial ?? "" }
        .confirmationDialog(deletionTitle, isPresented: present($store.pendingDeletion), presenting: store.pendingDeletion) { entries in
            Button("Delete", role: .destructive) { store.confirmDeletion(entries) }
            Button("Cancel", role: .cancel) {}
        } message: { entries in
            Text("\(deletionSubject(entries)) permanently deleted from \(store.remote.server?.name ?? "the server"), including everything inside folders. This can't be undone.")
        }
        .confirmationDialog("Remove \(serverToRemove?.name ?? "server")?", isPresented: present($serverToRemove), presenting: serverToRemove) { server in
            Button("Remove Server", role: .destructive) { store.removeServer(server) }
        } message: { _ in Text("This removes the server from Rope. Its SSH configuration and files are kept.") }
        .alert("Rope", isPresented: present($store.errorMessage)) {
            Button("OK", role: .cancel) {}
        } message: { Text(store.errorMessage ?? "") }
    }

    private func deletionSubject(_ entries: [FileEntry]) -> String {
        let names = entries.map { "“\($0.name)”" }
        switch names.count {
        case 1: return names[0] + " will be"
        case 2, 3: return names.dropLast().joined(separator: ", ") + " and " + names.last! + " will be"
        default: return "These \(names.count) items will be"
        }
    }

    private var deletionTitle: String {
        guard let entries = store.pendingDeletion else { return "" }
        return entries.count == 1 ? "Delete “\(entries[0].name)”?" : "Delete \(entries.count) items?"
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if store.selectedServer != nil {
                switch store.remote.status {
                case .connecting:
                    Button { store.remote.disconnect() } label: { Label("Cancel", systemImage: "xmark") }.help("Cancel Connecting")
                case .connected:
                    Button { store.remote.disconnect() } label: { Label("Disconnect", systemImage: "bolt.slash") }.help("Disconnect")
                default:
                    Button { Task { await store.connectSelected() } } label: { Label("Connect", systemImage: "bolt") }.help("Connect")
                }
            }
            Button { store.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }.help("Refresh Folders (⌘R)")
            Toggle(isOn: $store.showHiddenFiles) { Label("Hidden Files", systemImage: "eye") }.help("Show Hidden Files (⇧⌘.)")
        }
    }
}

/// A Bool binding that is true while an optional is set, and clears it when dismissed.
private func present<Value>(_ value: Binding<Value?>) -> Binding<Bool> {
    Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
}

private struct ServerSidebar: View {
    @Bindable var store: AppStore
    @Binding var serverToRemove: ServerProfile?
    @ViewState private var rowWidth: CGFloat?

    var body: some View {
        List(selection: $store.selectedServerID) {
            Section("Servers") {
                ForEach(store.preferences.servers) { server in
                    row(server)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { rowWidth = $0 }
                        .contentShape(Rectangle())
                        .draggable(ServerDrag(id: server.id)) { dragPreview(server) }
                        .tag(server.id)
                        .contextMenu { menu(server) }
                }
                .dropDestination(for: ServerDrag.self) { items, index in
                    guard let item = items.first else { return }
                    store.moveServer(item.id, to: index)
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
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                HStack {
                    Button { store.showAddServer = true } label: { Image(systemName: "plus") }
                        .help("Add Server (⌘N)").accessibilityLabel("Add Server")
                    if let server = store.selectedServer {
                        Button { store.editingServer = server } label: { Image(systemName: "slider.horizontal.3") }
                            .help("Edit Server").accessibilityLabel("Edit Server")
                    }
                    Spacer()
                    Button { store.showSettings = true } label: { Image(systemName: "gearshape") }
                        .help("Settings (⌘,)").accessibilityLabel("Settings")
                }
                .buttonStyle(.borderless).padding(12)
            }
        }
    }

    private func row(_ server: ServerProfile) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "server.rack").font(.system(size: 16)).foregroundStyle(.secondary).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(server.name).lineLimit(1)
                Text(server.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if store.remote.serverID == server.id {
                switch store.remote.status {
                case .connecting: ProgressView().controlSize(.mini)
                case .connected: Circle().fill(.green).frame(width: 7, height: 7).accessibilityLabel("Connected")
                case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityLabel("Connection Failed")
                case .idle: EmptyView()
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func dragPreview(_ server: ServerProfile) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        return row(server)
            .frame(width: rowWidth)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Color(nsColor: .controlBackgroundColor), in: shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.14)) }
    }

    @ViewBuilder private func menu(_ server: ServerProfile) -> some View {
        if store.remote.serverID == server.id, store.remote.status != .idle {
            Button("Disconnect") { store.remote.disconnect() }
        } else {
            Button("Connect") {
                if store.selectedServerID == server.id { Task { await store.connectSelected() } } else { store.selectedServerID = server.id }
            }
        }
        Divider()
        Button("Edit Server…") { store.editingServer = server }
        if store.preferences.servers.count > 1 {
            Button("Move Up") { store.moveServer(server.id, by: -1) }
                .disabled(store.preferences.servers.first?.id == server.id)
            Button("Move Down") { store.moveServer(server.id, by: 1) }
                .disabled(store.preferences.servers.last?.id == server.id)
        }
        Button("Remove Server…", role: .destructive) { serverToRemove = server }
    }
}

private struct ServerDrag: Codable, Transferable {
    let id: UUID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "com.ginjae.rope.server"))
            .visibility(.ownProcess)
    }
}
