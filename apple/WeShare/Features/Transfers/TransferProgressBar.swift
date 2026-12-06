import SwiftUI
import WeShareKit

/// Pinned to the bottom of the browser while anything is transferring, and
/// for a few seconds after an upload batch ends. Tapping it opens Transfers.
struct TransferProgressBar: View {
    @Environment(TransferManager.self) private var transfers
    let action: () -> Void

    var body: some View {
        let upload = visibleUpload
        let download = transfers.downloadSummary
        let isVisible = upload != nil || download != nil
        VStack(spacing: 0) {
            if isVisible {
                Button(action: action) {
                    VStack(alignment: .leading, spacing: 10) {
                        if let upload { UploadProgressSummary(progress: upload) }
                        if let download { DownloadProgressSummary(summary: download) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(.bar)
                .overlay(alignment: .top) { Divider() }
                .accessibilityHint("Shows all transfers")
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.default, value: isVisible)
    }

    /// A finished batch is only shown while its result is fresh.
    private var visibleUpload: BatchProgress? {
        guard let progress = transfers.uploadProgress() else { return nil }
        return progress.isComplete && !transfers.showsUploadResult ? nil : progress
    }
}

/// "Uploaded 123 of 1,000", failures and time left for an upload batch.
struct UploadProgressSummary: View {
    let progress: BatchProgress

    var body: some View {
        SummaryRow(icon: icon, color: color, title: title, detail: detail,
                   fraction: progress.isComplete ? nil : .known(progress.fraction))
    }

    private var failedText: String? {
        progress.failed > 0 ? "\(progress.failed.formatted()) failed" : nil
    }

    private var title: String {
        if !progress.isComplete {
            return "Uploaded \(progress.succeeded.formatted()) of \(progress.total.formatted())"
        }
        return progress.failed == 0 ? "Upload complete" : "Upload finished with errors"
    }

    private var detail: String {
        let parts: [String?]
        if progress.isComplete {
            parts = ["\(progress.succeeded.formatted()) uploaded", failedText]
        } else {
            parts = [failedText, progress.secondsRemaining.map(TimeLeft.text(seconds:)) ?? "estimating time left…"]
        }
        return parts.compactMap { $0 }.joined(separator: " · ")
    }

    private var icon: String {
        if !progress.isComplete { return "arrow.up.circle" }
        return progress.failed == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }

    private var color: Color {
        if !progress.isComplete { return .accentColor }
        return progress.failed == 0 ? .green : .orange
    }
}

/// "Downloading IMG_1234.MOV · 45%" for the downloads in flight.
struct DownloadProgressSummary: View {
    let summary: TransferManager.DownloadSummary

    var body: some View {
        SummaryRow(icon: "arrow.down.circle", color: .accentColor, title: title, detail: detail,
                   fraction: summary.fraction.map(SummaryRow.Fraction.known) ?? .unknown)
    }

    private var title: String {
        summary.name.map { "Downloading \($0)" } ?? "Downloading \(summary.count.formatted()) files"
    }

    private var detail: String? {
        summary.fraction.map { "\(Int($0 * 100))%" }
    }
}

private struct SummaryRow: View {
    enum Fraction {
        case known(Double)
        case unknown
    }

    let icon: String
    let color: Color
    let title: String
    let detail: String?
    /// Nil hides the progress bar.
    let fraction: Fraction?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(color)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                switch fraction {
                case .known(let value): ProgressView(value: value)
                case .unknown: ProgressView().controlSize(.small)
                case nil: EmptyView()
                }
            }
            .monospacedDigit()
        }
    }
}
