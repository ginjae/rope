import SwiftUI

struct QuickSendView: View {
    let store: AppStore
    let selection: QuickSendSelection
    @Environment(\.dismiss) private var dismiss
    /// Its own session, so choosing a destination never moves the main browser.
    @ViewState private var browser = RemoteBrowser()
    @ViewState private var serverID: UUID?
    @ViewState private var pathText = "~"

    private var server: ServerProfile? { store.preferences.servers.first { $0.id == serverID } }
    private var folders: [FileEntry] { browser.listing.rows.filter { $0.isDirectory || $0.kind == .symbolicLink } }
    private var problem: String? {
        if case .failed(let message) = browser.status { return message }
        return browser.errorMessage
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Quick Send", systemImage: "paperplane").font(.title2.weight(.semibold))
                Text(selection.urls.count == 1 ? "Send \(selection.urls[0].lastPathComponent) to a server." : "Send \(selection.urls.count) items to a server.")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(3)
            }
            if store.preferences.servers.isEmpty { noServers }
            else {
                Picker("Server", selection: $serverID) {
                    Text("Choose a server…").tag(nil as UUID?)
                    ForEach(store.preferences.servers) { Text($0.name).tag(Optional($0.id)) }
                }
                destinationBrowser
                Text("Open a folder to choose it, then send here. You'll be asked before replacing existing items.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if !store.preferences.servers.isEmpty {
                    Button("Send Here", action: send)
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(!browser.isConnected || browser.isLoading || browser.serverID != serverID || store.preparing)
                }
            }
        }
        .padding(26).frame(width: 560)
        .onAppear { serverID = store.selectedServerID }
        .task(id: serverID) { await browser.connect(to: server); pathText = browser.displayPath }
        .onChange(of: browser.path) { pathText = browser.displayPath }
        .onDisappear { browser.disconnect() }
    }

    private var destinationBrowser: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Destination").font(.system(size: 12, weight: .medium))
                Spacer()
                Toggle(isOn: Bindable(browser.listing).showHidden) { Image(systemName: "eye") }
                    .toggleStyle(.button).buttonStyle(.borderless)
                    .help("Show Hidden Folders").accessibilityLabel("Show Hidden Folders")
            }
            HStack(spacing: 10) {
                Button { navigate(RemotePath.parent(browser.path)) } label: { Image(systemName: "chevron.up") }
                    .help("Parent Folder").accessibilityLabel("Parent Destination Folder")
                Button { navigate("~") } label: { Image(systemName: "house") }
                    .help("Home Folder").accessibilityLabel("Destination Home Folder")
                TextField("~", text: $pathText)
                    .font(.system(size: 12, design: .monospaced)).textFieldStyle(.plain)
                    .onSubmit { navigate(pathText) }
                    .accessibilityLabel("Destination Folder Path")
                if browser.isLoading { ProgressView().controlSize(.mini).frame(width: 14, height: 14) }
                else {
                    Button { navigate(pathText) } label: { Image(systemName: "arrow.turn.down.left") }
                        .help("Go to Folder").accessibilityLabel("Go to Destination Folder")
                }
            }
            .buttonStyle(.borderless)
            .disabled(!browser.isConnected || browser.isLoading)
            .padding(11).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))

            List(folders) { entry in
                Button { navigate(entry.path) } label: {
                    HStack(spacing: 10) {
                        Image(nsImage: FileIcons.icon(for: entry)).resizable().frame(width: 16, height: 16)
                        Text(entry.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 3).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Open \(entry.name)")
            }
            .listStyle(.inset).frame(height: 220)
            .disabled(browser.isLoading)
            .overlay {
                if browser.isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(browser.isConnected ? "Opening folder…" : "Connecting…").font(.callout).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).background(.background.opacity(0.9))
                } else if !browser.isConnected {
                    VStack(spacing: 10) {
                        Image(systemName: "folder").font(.system(size: 25, weight: .light)).foregroundStyle(.tertiary)
                        Text(serverID == nil ? "Choose a server to browse its home folder." : "Could not load folders.")
                            .font(.callout).foregroundStyle(.secondary)
                        if let server, problem != nil {
                            Button("Try Again") { Task { await browser.connect(to: server) } }
                        }
                    }
                } else if folders.isEmpty {
                    Text("No subfolders. You can send here.").font(.callout).foregroundStyle(.secondary).allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.06)))
            if let problem {
                Label(problem, systemImage: "exclamationmark.circle.fill")
                    .font(.caption).foregroundStyle(.orange).lineLimit(3).textSelection(.enabled)
            }
        }
    }

    private var noServers: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add a server first").font(.headline)
            Text("Save a connection from your SSH config or enter SSH arguments, then use Quick Send again.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Add Server…") { dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { store.showAddServer = true } }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    private func navigate(_ path: String) {
        let expected = serverID
        Task { await browser.navigate(to: path, serverID: expected) }
    }

    private func send() {
        guard let server else { return }
        let typed = pathText
        Task {
            guard let destination = await browser.resolveDestination(typed), serverID == server.id, browser.serverID == server.id else { return }
            dismiss()
            store.prepareUpload(selection.urls, server: server, path: destination, quick: true)
        }
    }
}
