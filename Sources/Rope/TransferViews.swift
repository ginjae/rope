import SwiftUI


struct CollisionView: View {
    @ObservedObject var store: AppStore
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
    @ObservedObject var store: AppStore
    @ViewState private var detailItem: TransferItem?

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 9) {
                Button { store.transfersExpanded.toggle() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: store.transfersExpanded ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                        Text("Transfers").font(.system(size: 12, weight: .semibold))
                        if store.activeTransferCount > 0 {
                            Text("\(store.activeTransferCount)").font(.system(size: 10, weight: .medium)).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                        }
                    }
                }.buttonStyle(.plain)
                Spacer()
                if !store.transfers.isEmpty {
                    Button("Clear Finished") { store.clearFinishedTransfers() }.buttonStyle(.borderless).font(.caption)
                } else { Text("Ready for the next trip").font(.caption).foregroundStyle(.tertiary) }
            }.padding(.horizontal, 18).padding(.vertical, 11)
            if store.transfersExpanded, !store.transfers.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(store.transfers.reversed()) { item in
                            transferRow(item)
                            if item.id != store.transfers.first?.id { Divider().padding(.leading, 51) }
                        }
                    }
                }.frame(height: min(210, CGFloat(store.transfers.count * 78)))
            }
        }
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

    private func transferRow(_ item: TransferItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol(item)).font(.system(size: 20, weight: .light))
                .foregroundStyle(color(item)).frame(width: 24)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(item.request.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Text("· \(item.request.server.name) · \(item.state.rawValue)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                }
                Text(item.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                if item.state == .running {
                    HStack(spacing: 8) {
                        if let progress = item.fileProgress { ProgressView(value: progress).progressViewStyle(.linear) }
                        else { ProgressView().progressViewStyle(.linear) }
                        Text("Files").font(.system(size: 9)).foregroundStyle(.tertiary)
                    }
                }
            }
            if item.state == .queued || item.state == .running {
                Button { store.cancelTransfer(item.id) } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.borderless).help("Cancel Transfer").accessibilityLabel("Cancel Transfer")
            } else if item.state == .failed || item.state == .cancelled {
                Button { store.retryTransfer(item.id) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Retry Transfer").accessibilityLabel("Retry Transfer")
            }
            Button { detailItem = item } label: { Image(systemName: "info.circle") }
                .buttonStyle(.borderless).help("Transfer Details").accessibilityLabel("Transfer Details")
        }.padding(.horizontal, 18).padding(.vertical, 12).frame(minHeight: 72)
    }

    private func symbol(_ item: TransferItem) -> String {
        switch item.state {
        case .completed: return "checkmark.circle"
        case .failed: return "exclamationmark.circle"
        case .cancelled: return "minus.circle"
        default: return item.request.direction == .upload ? "arrow.up.circle" : "arrow.down.circle"
        }
    }
    private func color(_ item: TransferItem) -> Color {
        switch item.state {
        case .completed: return .green
        case .failed: return .orange
        case .cancelled: return .secondary
        default: return .accentColor
        }
    }
}
