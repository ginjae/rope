import AppKit
import CoreServices
import SwiftUI

struct ServerEditor: View {
    @ObservedObject var store: AppStore
    let existing: ServerProfile?
    @Environment(\.dismiss) private var dismiss
    @ViewState private var source: ServerProfile.Source
    @ViewState private var name: String
    @ViewState private var alias: String
    @ViewState private var command: String
    @ViewState private var compression: Bool
    @ViewState private var aliases: [String] = []
    @ViewState private var validation: String?

    init(store: AppStore, existing: ServerProfile?) {
        self.store = store; self.existing = existing
        _source = ViewState(initialValue: existing?.source ?? .sshConfig)
        _name = ViewState(initialValue: existing?.name ?? "")
        _alias = ViewState(initialValue: existing?.source == .sshConfig ? existing!.connection : "")
        _command = ViewState(initialValue: existing?.source == .command ? existing!.connection : "")
        _compression = ViewState(initialValue: existing?.compressTransfers ?? false)
    }

    private var connection: String { (source == .sshConfig ? alias : command).trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                Image(systemName: "server.rack").font(.system(size: 28, weight: .light)).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text(existing == nil ? "Add Server" : "Edit Server").font(.title2.weight(.semibold))
                    Text("A familiar connection, a shorter trip.").font(.callout).foregroundStyle(.secondary)
                }
            }
            Picker("Connection", selection: $source) {
                Text("SSH Config").tag(ServerProfile.Source.sshConfig)
                Text("SSH Command").tag(ServerProfile.Source.command)
            }.pickerStyle(.segmented).labelsHidden()

            VStack(alignment: .leading, spacing: 14) {
                if source == .sshConfig {
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            Text("Host").font(.system(size: 12, weight: .medium))
                            Spacer()
                            Button("Reload") { aliases = SSHConfigReader.aliases() }.buttonStyle(.borderless).font(.caption)
                        }
                        Picker("SSH Config Host", selection: $alias) {
                            Text("Choose a host…").tag("")
                            ForEach(availableAliases, id: \.self) { Text($0).tag($0) }
                        }.labelsHidden().frame(maxWidth: .infinity).accessibilityLabel("SSH Config Host")
                        Text(aliases.isEmpty ? "No named hosts found. Add a Host entry to ~/.ssh/config, or use SSH Command." : "Reads ~/.ssh/config and its Include files. Wildcard hosts are omitted.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("Open SSH Config…") { NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/.ssh/config")) }
                            .buttonStyle(.link).font(.caption)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("SSH arguments").font(.system(size: 12, weight: .medium))
                        TextField("ssh -p 2222 -i ~/.ssh/id_ed25519 user@host", text: $command, axis: .vertical)
                            .font(.system(size: 12, design: .monospaced)).textFieldStyle(.roundedBorder).lineLimit(2...4)
                            .accessibilityLabel("SSH Arguments")
                        Text("Use connection arguments only, without a remote command. Quoted paths are supported.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Display name").font(.system(size: 12, weight: .medium))
                    TextField("e.g. Studio", text: $name).textFieldStyle(.roundedBorder).accessibilityLabel("Display Name")
                }
                Toggle("Compress transfers", isOn: $compression)
                    .help("Can help on slow networks. Leave off for compressed files or fast local networks.")
                Text("Rope uses your Mac's SSH keys, agent, and host verification. Your SSH config stays the source of truth.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(16).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))

            if let validation {
                Label(validation, systemImage: "exclamationmark.circle.fill").font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(existing == nil ? "Add Server" : "Save Changes", action: save)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(connection.isEmpty || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(26).frame(width: 490)
        .task { aliases = SSHConfigReader.aliases() }
        .onChange(of: alias) { old, value in if name.isEmpty || name == old { name = value } }
    }

    private var availableAliases: [String] {
        var values = aliases
        if !alias.isEmpty, !values.contains(alias) { values.insert(alias, at: 0) }
        return values
    }

    private func save() {
        do {
            var profile = ServerProfile(name: name.trimmingCharacters(in: .whitespacesAndNewlines), source: source,
                                        connection: connection, compressTransfers: compression)
            if let existing { profile.id = existing.id }
            try store.saveServer(profile)
            dismiss()
        } catch { validation = error.localizedDescription }
    }
}

struct RopeSettingsView: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @ViewState private var parallelTransfers: Int
    @ViewState private var validation: String?
    @ViewState private var serviceRegistered = false

    init(store: AppStore) {
        self.store = store
        _parallelTransfers = ViewState(initialValue: store.preferences.parallelTransfers)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("Settings").font(.title2.weight(.semibold))
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Parallel Transfers").font(.headline)
                    Stepper(value: $parallelTransfers, in: 1...8) {
                        HStack { Text("Simultaneous files"); Spacer(); Text("\(parallelTransfers)").monospacedDigit() }
                    }.accessibilityLabel("Simultaneous Files")
                    Text("Files transfer with your Mac's scp over SFTP. This limit also applies to files inside folders. New jobs use the saved limit.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text("Completed files are kept when cancelled. Retrying starts unfinished files from the beginning.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(9)
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Finder Quick Send", systemImage: "cursorarrow.click.2").font(.headline)
                    Text("Select files in Finder, then right-click → Services → Send with Rope. Choose a server, browse from its home (~), and pick a destination folder.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    Text("App uploads use the folder you are browsing. Every connection starts in your remote home (~).")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button(serviceRegistered ? "Finder Service Refreshed" : "Refresh Finder Service") {
                        LSRegisterURL(Bundle.main.bundleURL as CFURL, true)
                        NSUpdateDynamicServices(); serviceRegistered = true
                    }
                    Text("If hidden, enable Send with Rope in System Settings → Keyboard → Keyboard Shortcuts → Services.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(9)
            }
            if let validation { Text(validation).font(.callout).foregroundStyle(.orange) }
            HStack {
                Text("Rope \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.2")").font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    do { try store.saveParallelTransfers(parallelTransfers); dismiss() } catch { validation = error.localizedDescription }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(26).frame(width: 510)
    }
}
