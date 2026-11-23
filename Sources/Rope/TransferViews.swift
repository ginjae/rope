import SwiftUI


struct CollisionView: View {
    let store: AppStore
    let confirmation: TransferConfirmation
    @Environment(\.dismiss) private var dismiss
    @ViewState private var policy = CollisionPolicy.skip

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Items already exist", systemImage: "doc.on.doc").font(.title2.weight(.semibold))
            Text("Choose how to handle matching items at the destination.").font(.callout).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(confirmation.collisions.prefix(6)), id: \.self) { Text($0).font(.system(size: 12, design: .monospaced)).lineLimit(1) }
                if confirmation.collisions.count > 6 { Text("and \(confirmation.collisions.count - 6) more…").font(.caption).foregroundStyle(.secondary) }
            }.padding(13).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
            Picker("Existing files", selection: $policy) { ForEach(CollisionPolicy.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.radioGroup)
            Text(policy == .skip ? "Existing files are kept. New files are added, including inside matching folders." : "Matching files are replaced. Folders are merged; other destination files are kept.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Continue") {
                    var request = confirmation.request; request.policy = policy
                    dismiss(); store.enqueue(request)
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(26).frame(width: 480)
    }
}

struct TransferShelf: View {
    let store: AppStore
    @ViewState private var detailItem: TransferItem?

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 9) {
                Button { store.transfersExpanded.toggle() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(store.transfersExpanded ? 90 : 0))
                        Text("Transfers").font(.system(size: 12, weight: .semibold))
                        if store.activeTransferCount > 0 {
                            Text("\(store.activeTransferCount)").font(.system(size: 10, weight: .medium).monospacedDigit())
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Spacer()
                if store.transfers.contains(where: { !$0.state.isActive }) {
                    Button("Clear Finished") { store.clearFinishedTransfers() }.buttonStyle(.borderless).font(.caption)
                } else if store.transfers.isEmpty {
                    Text("Drag items between the panes to transfer them").font(.caption).foregroundStyle(.tertiary)
                }
            }.padding(.horizontal, 18).frame(height: 36)
            if store.transfersExpanded, !store.transfers.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(store.transfers.reversed()) { item in
                            TransferRow(item: item, store: store) { detailItem = item }
                            if item.id != store.transfers.first?.id { Divider().padding(.leading, 52) }
                        }
                    }
                }.frame(height: min(196, CGFloat(store.transfers.count) * 58))
            }
        }
        .animation(.snappy(duration: 0.2), value: store.transfersExpanded)
        .sheet(item: $detailItem) { item in
            VStack(alignment: .leading, spacing: 16) {
                Text("Transfer Details").font(.title2.weight(.semibold))
                Text("\(item.request.direction.rawValue) · \(item.request.server.name) · \(item.request.title)").font(.callout)
                Text(item.request.destination).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                ScrollView {
                    Text(item.detail + "\n\n" + item.output).font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }.background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8)).frame(height: 290)
                HStack { Spacer(); Button("Done") { detailItem = nil }.keyboardShortcut(.defaultAction) }
            }.padding(24).frame(width: 650)
        }
    }
}

private struct TransferRow: View {
    let item: TransferItem
    let store: AppStore
    let showDetails: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 19, weight: .light)).foregroundStyle(color).frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.request.title).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Text(item.request.direction == .upload ? "→ \(item.request.server.name)" : "← \(item.request.server.name)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(item.state.rawValue).font(.caption).foregroundStyle(item.state == .failed ? .orange : .secondary)
                }
                if item.state == .running {
                    if let progress = item.fileProgress { ProgressView(value: progress).progressViewStyle(.linear).controlSize(.small) }
                    else { ProgressView().progressViewStyle(.linear).controlSize(.small) }
                }
                Text(item.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Group {
                if item.state.isActive {
                    Button { store.cancelTransfer(item.id) } label: { Image(systemName: "xmark.circle.fill") }
                        .help("Cancel Transfer").accessibilityLabel("Cancel Transfer")
                } else if item.state == .failed || item.state == .cancelled {
                    Button { store.retryTransfer(item.id) } label: { Image(systemName: "arrow.clockwise.circle") }
                        .help("Retry Transfer").accessibilityLabel("Retry Transfer")
                }
                Button(action: showDetails) { Image(systemName: "info.circle") }
                    .help("Transfer Details").accessibilityLabel("Transfer Details")
            }.buttonStyle(.borderless).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18).padding(.vertical, 9).frame(minHeight: 58)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: showDetails)
    }

    private var symbol: String {
        switch item.state {
        case .completed: return "checkmark.circle"
        case .failed: return "exclamationmark.circle"
        case .cancelled: return "minus.circle"
        default: return item.request.direction == .upload ? "arrow.up.circle" : "arrow.down.circle"
        }
    }

    private var color: Color {
        switch item.state {
        case .completed: return .green
        case .failed: return .orange
        case .cancelled: return .secondary
        default: return .accentColor
        }
    }
}
