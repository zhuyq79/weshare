import Observation
import Photos
import SwiftUI
import WeShareKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// "Save" for a server file: photos/videos go to the Photos library, other
/// files go to the share sheet (iOS) or a save panel (macOS).
@MainActor
@Observable
final class SaveCoordinator {
    var error: UserError?
    var toast: String?
    var shareItem: ShareItem?
    private(set) var busyPaths: Set<String> = []

    struct ShareItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    func save(_ entry: FileEntry, transfers: TransferManager) {
        guard !busyPaths.contains(entry.path) else { return }
        busyPaths.insert(entry.path)
        Task {
            defer { busyPaths.remove(entry.path) }
            do {
                let url = try await transfers.download(entry)
                if entry.isMedia {
                    try await Self.addToPhotos(url, entry: entry)
                    showToast("Saved to Photos")
                } else {
                    exportFile(url, suggestedName: entry.name)
                }
            } catch {
                if !(error is CancellationError) { self.error = UserError(error) }
            }
        }
    }

    #if os(macOS)
    func saveAs(_ entry: FileEntry, transfers: TransferManager) {
        Task {
            do {
                let url = try await transfers.download(entry)
                exportFile(url, suggestedName: entry.name)
            } catch {
                if !(error is CancellationError) { self.error = UserError(error) }
            }
        }
    }
    #endif

    private func showToast(_ text: String) {
        toast = text
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if toast == text { toast = nil }
        }
    }

    private func exportFile(_ url: URL, suggestedName: String) {
        #if os(iOS)
        shareItem = ShareItem(url: url)
        #else
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let dest = panel.url else { return }
            do {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: url, to: dest)
                Task { @MainActor in self.showToast("Saved") }
            } catch {
                Task { @MainActor in self.error = UserError(error) }
            }
        }
        #endif
    }

    private static func addToPhotos(_ url: URL, entry: FileEntry) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw APIError.transport("Allow WeShare to add to your Photos library in Settings.")
        }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = entry.name
            request.addResource(with: entry.type == .video ? .video : .photo, fileURL: url, options: options)
        }
    }
}

struct SavePresentersModifier: ViewModifier {
    @Bindable var saver: SaveCoordinator

    func body(content: Content) -> some View {
        content
            #if os(iOS)
            .sheet(item: $saver.shareItem) { item in
                ActivityView(url: item.url)
                    .presentationDetents([.medium, .large])
            }
            #endif
            .overlay(alignment: .top) {
                if let toast = saver.toast {
                    Label(toast, systemImage: "checkmark.circle.fill")
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.default, value: saver.toast)
    }
}

extension View {
    func savePresenters(_ saver: SaveCoordinator) -> some View {
        modifier(SavePresentersModifier(saver: saver))
    }
}

#if os(iOS)
struct ActivityView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
#endif
