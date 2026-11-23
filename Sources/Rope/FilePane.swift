import AppKit
import SwiftUI

/// One side of the window: this Mac on the left, the server on the right.
struct FilePane: View {
    let store: AppStore
    let side: PaneSide

    private var browser: any FileBrowser { store.browser(side) }

    var body: some View {
        VStack(spacing: 0) {
            header
            if browser.isReady {
                PathBar(store: store, side: side)
                if let message = browser.errorMessage { ErrorBanner(message: message) { store.browser(side).errorMessage = nil } }
                FileTable(store: store, side: side, rows: browser.listing.rows, selection: browser.listing.selection, folder: browser.path)
                    .overlay { if browser.listing.rows.isEmpty, !browser.isLoading { EmptyFolder(side: side, filtered: !browser.listing.query.isEmpty) } }
            } else {
                RemoteStatusView(store: store).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
        }
        .animation(.snappy(duration: 0.2), value: browser.errorMessage)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: side == .local ? "laptopcomputer" : "server.rack")
                .font(.system(size: 17)).frame(width: 24)
                .foregroundStyle(side == .local || store.isConnected ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(side == .local ? "This Mac" : store.selectedServer?.name ?? "Server")
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                HStack(spacing: 5) {
                    if side == .remote { StatusDot(status: store.remote.status) }
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if browser.isReady { FilterField(listing: browser.listing).frame(maxWidth: 170) }
        }
        .padding(.horizontal, 14).frame(height: 52)
    }

    private var subtitle: String {
        if side == .local { return "Local files" }
        guard let server = store.selectedServer else { return "No server selected" }
        return store.remote.status == .connected ? server.subtitle : store.remote.status.label
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let activity = browser.activity {
                ProgressView().controlSize(.small)
                Text(activity).lineLimit(1)
            } else if browser.isReady {
                Text(browser.listing.summary).lineLimit(1)
            } else { Text("SSH · SFTP · scp").foregroundStyle(.tertiary) }
            Spacer(minLength: 8)
            if browser.isReady {
                Button { store.newFolder(on: side) } label: { Image(systemName: "folder.badge.plus") }
                    .buttonStyle(.borderless).help("New Folder (⇧⌘N)").accessibilityLabel("New Folder")
                if side == .local { uploadButton } else { remoteActions }
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 14).frame(height: 40)
    }

    private var uploadButton: some View {
        Button { store.uploadSelection() } label: { Label("Upload", systemImage: "arrow.right") }
            .disabled(store.local.listing.selection.isEmpty || !store.isConnected || store.preparing)
            .help(store.isConnected ? "Upload the selection to the open server folder (⌘U)" : "Connect to a server to upload")
    }

    @ViewBuilder private var remoteActions: some View {
        let selected = store.remote.listing.selection
        Button { store.delete(store.remote.listing.selected, on: .remote) } label: { Image(systemName: "trash") }
            .buttonStyle(.borderless).disabled(selected.isEmpty)
            .help("Delete from Server (⌘⌫)").accessibilityLabel("Delete from Server")
        Menu {
            Button("Download to “\(RemotePath.name(store.local.path))”") { store.downloadSelection() }
            Button("Download To…") { store.downloadSelection(choosingFolder: true) }
        } label: { Label("Download", systemImage: "arrow.left") } primaryAction: { store.downloadSelection() }
            .fixedSize().disabled(selected.isEmpty || store.preparing)
            .help("Download the selection to the open local folder (⌘D)")
    }
}

private struct StatusDot: View {
    let status: RemoteBrowser.Status
    var body: some View {
        switch status {
        case .connecting: ProgressView().controlSize(.mini).frame(width: 8, height: 8)
        case .connected: Circle().fill(.green).frame(width: 6, height: 6)
        case .failed: Circle().fill(.orange).frame(width: 6, height: 6)
        case .idle: Circle().strokeBorder(.tertiary).frame(width: 6, height: 6)
        }
    }
}

private struct FilterField: View {
    @Bindable var listing: FileListing
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
            TextField("Filter", text: $listing.query).textFieldStyle(.plain).accessibilityLabel("Filter Files")
            if !listing.query.isEmpty {
                Button { listing.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.tertiary).accessibilityLabel("Clear Filter")
            }
        }
        .font(.system(size: 12)).padding(.horizontal, 8).frame(height: 24)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct ErrorBanner: View {
    let message: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).font(.callout).lineLimit(4).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).help(message)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.borderless).accessibilityLabel("Dismiss")
        }
        .padding(10).background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 12).padding(.bottom, 8)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// Clickable path components that also accept drops. Double-click, or ⇧⌘G, to type a path instead.
private struct PathBar: View {
    let store: AppStore
    let side: PaneSide
    @ViewState private var text = ""
    @ViewState private var dropTarget: String?
    @FocusState private var typing: Bool

    private var browser: any FileBrowser { store.browser(side) }
    private var displayPath: String {
        side == .local ? (browser.path as NSString).abbreviatingWithTildeInPath : RemotePath.display(browser.path, home: browser.home)
    }

    var body: some View {
        HStack(spacing: 4) {
            Button { store.goUp(on: side) } label: { Image(systemName: "chevron.up").frame(width: 18, height: 18) }
                .help("Enclosing Folder (⌘↑)").accessibilityLabel("Enclosing Folder").disabled(browser.path == "/")
            Button { store.goHome(on: side) } label: { Image(systemName: "house").frame(width: 18, height: 18) }
                .help("Home Folder").accessibilityLabel("Home Folder")
            Divider().frame(height: 14).padding(.horizontal, 2)
            if store.editingPath == side { field } else { crumbs }
            if browser.isLoading { ProgressView().controlSize(.mini).frame(width: 16) }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 6).frame(height: 28)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))
        .padding(.horizontal, 12).padding(.bottom, 8)
    }

    private var field: some View {
        TextField("Folder path", text: $text)
            .textFieldStyle(.plain).font(.system(size: 12, design: .monospaced))
            .focused($typing).accessibilityLabel("Folder Path")
            .onAppear { text = displayPath; typing = true }
            .onSubmit {
                let target = text
                Task { if await store.browser(side).navigate(to: target) { store.editingPath = nil } }
            }
            .onExitCommand { store.editingPath = nil }
            .onChange(of: typing) { _, focused in if !focused, store.editingPath == side { store.editingPath = nil } }
    }

    /// Short paths sit at the leading edge; long ones scroll so the open folder stays visible.
    private var crumbs: some View {
        let items = RemotePath.crumbs(browser.path, home: browser.home)
        return GeometryReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 1) {
                    ForEach(Array(items.enumerated()), id: \.element.path) { index, crumb in
                        if index > 0 { Image(systemName: "chevron.compact.right").font(.system(size: 10)).foregroundStyle(.tertiary) }
                        crumbButton(crumb.name, path: crumb.path, current: index == items.count - 1)
                    }
                }
                .frame(minWidth: proxy.size.width, minHeight: proxy.size.height, alignment: .leading)
            }
            .defaultScrollAnchor(.trailing)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { store.editingPath = side }
    }

    private func crumbButton(_ name: String, path: String, current: Bool) -> some View {
        Button { Task { await store.browser(side).navigate(to: path) } } label: {
            Text(name).font(.system(size: 12, weight: current ? .semibold : .regular))
                .foregroundStyle(current ? .primary : .secondary).lineLimit(1)
                .padding(.horizontal, 5).padding(.vertical, 3)
                .background(dropTarget == path ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain).help(path)
        .dropDestination(for: DragItem.self) { items, _ in
            store.drop(items, into: path, on: side)
        } isTargeted: { targeted in
            if targeted { dropTarget = path } else if dropTarget == path { dropTarget = nil }
        }
    }
}

private struct EmptyFolder: View {
    let side: PaneSide
    let filtered: Bool
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: filtered ? "magnifyingglass" : "folder").font(.system(size: 26, weight: .light)).foregroundStyle(.tertiary)
            Text(filtered ? "No matching items" : "This folder is empty").font(.callout).foregroundStyle(.secondary)
            if !filtered {
                Text(side == .local ? "Drop items from the server here to download them." : "Drop files here to upload them.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
        }.allowsHitTesting(false)
    }
}

/// The server pane before a session is open.
private struct RemoteStatusView: View {
    let store: AppStore

    var body: some View {
        switch store.remote.status {
        case .connecting:
            VStack(spacing: 14) {
                ProgressView()
                Text("Connecting to \(store.selectedServer?.name ?? "server")…").font(.callout).foregroundStyle(.secondary)
                Button("Cancel") { store.remote.disconnect() }.controlSize(.small)
            }
        case .failed(let message):
            VStack(spacing: 14) {
                Image(systemName: "bolt.trianglebadge.exclamationmark").font(.system(size: 32, weight: .light)).foregroundStyle(.orange)
                Text("Couldn't connect").font(.title3.weight(.semibold))
                Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    .multilineTextAlignment(.center).lineLimit(8).frame(maxWidth: 380)
                HStack {
                    Button("Edit Server…") { store.editingServer = store.selectedServer }
                    Button("Try Again") { Task { await store.connectSelected() } }.buttonStyle(.borderedProminent)
                }
            }.padding(30)
        default:
            VStack(spacing: 16) {
                Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                    .font(.system(size: 44, weight: .ultraLight)).foregroundStyle(Color.accentColor)
                VStack(spacing: 8) {
                    Text(store.selectedServer == nil ? "A connection worth keeping." : "Ready when you are.")
                        .font(.system(size: 20, weight: .semibold))
                    Text(store.selectedServer == nil ? "Add a server from your SSH config,\nor connect with your own SSH arguments." : "Connect to browse files, then drag them\nbetween your Mac and this server.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(3)
                }
                if store.selectedServer != nil {
                    Button("Connect") { Task { await store.connectSelected() } }.buttonStyle(.borderedProminent)
                } else { Button("Add Server…") { store.showAddServer = true }.buttonStyle(.borderedProminent) }
            }.padding(30)
        }
    }
}
