import SwiftUI
import WeShareKit

struct TransfersView: View {
    @Environment(TransferManager.self) private var transfers
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                summary
                if transfers.items.isEmpty {
                    ContentUnavailableView("No transfers", systemImage: "arrow.up.arrow.down.circle",
                                           description: Text("Uploads and downloads will appear here."))
                        .listRowBackground(Color.clear)
                }
                ForEach(transfers.items.reversed()) { item in
                    TransferRow(item: item)
                        .swipeActions(edge: .trailing) {
                            if item.state.isFinished {
                                Button(role: .destructive) { transfers.cancel(item.id); remove(item.id) } label: { Label("Remove", systemImage: "trash") }
                            } else {
                                Button(role: .destructive) { transfers.cancel(item.id) } label: { Label("Cancel", systemImage: "xmark") }
                            }
                        }
                        .contextMenu {
                            if case .failed = item.state, item.kind == .upload {
                                Button { transfers.retry(item.id) } label: { Label("Retry", systemImage: "arrow.clockwise") }
                            }
                            if !item.state.isFinished {
                                Button(role: .destructive) { transfers.cancel(item.id) } label: { Label("Cancel", systemImage: "xmark") }
                            }
                        }
                }
            }
            .navigationTitle("Transfers")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Clear Finished") { transfers.clearFinished() }
                        .disabled(!transfers.items.contains { $0.state.isFinished })
                }
            }
        }
    }

    /// Overall progress, above the per-file rows.
    @ViewBuilder
    private var summary: some View {
        let upload = transfers.uploadProgress()
        let download = transfers.downloadSummary
        if upload != nil || download != nil {
            Section {
                if let upload { UploadProgressSummary(progress: upload) }
                if let download { DownloadProgressSummary(summary: download) }
            }
        }
    }

    private func remove(_ id: UUID) {
        // Items are removed through clearFinished; single removal just cancels.
    }
}

private struct TransferRow: View {
    let item: TransferManager.Item

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(color)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if item.state == .running {
                    if let f = item.fraction {
                        ProgressView(value: f)
                    } else {
                        ProgressView()
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var icon: String {
        switch item.state {
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle"
        case .queued: return "clock"
        case .running: return item.kind == .upload ? "arrow.up.circle" : "arrow.down.circle"
        }
    }

    private var color: Color {
        switch item.state {
        case .done: return .green
        case .failed: return .red
        case .cancelled, .queued: return .secondary
        case .running: return .accentColor
        }
    }

    private var subtitle: String {
        let where_ = item.kind == .upload ? "to \(item.remotePath)" : "from server"
        switch item.state {
        case .queued: return "Waiting · \(where_)"
        case .running:
            if let total = item.bytesTotal {
                return "\(Format.bytes(item.bytesDone)) of \(Format.bytes(total)) · \(where_)"
            }
            return "\(Format.bytes(item.bytesDone)) · \(where_)"
        case .done: return "\(item.kind == .upload ? "Uploaded" : "Downloaded") · \(Format.bytes(item.bytesTotal))"
        case .failed(let msg): return msg
        case .cancelled: return "Cancelled"
        }
    }
}
