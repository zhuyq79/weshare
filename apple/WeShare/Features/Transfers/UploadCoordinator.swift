import Observation
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import WeShareKit

/// Drives the Photos and Files pickers and turns their results into local
/// files ready for `TransferManager`. Photos are exported as the original
/// resource (HEIC/MOV with the real filename) when the library allows it.
@MainActor
@Observable
final class UploadCoordinator {
    var showPhotos = false
    var showFiles = false
    var photoSelection: [PhotosPickerItem] = []
    var error: UserError?
    private(set) var preparingCount = 0

    func pickPhotos() { showPhotos = true }
    func pickFiles() { showFiles = true }

    // MARK: Photos

    func export(_ items: [PhotosPickerItem]) async -> [TransferManager.UploadSource] {
        preparingCount = items.count
        defer { preparingCount = 0 }
        var out: [TransferManager.UploadSource] = []
        let authorized = await Self.ensurePhotoAccess()
        for item in items {
            do {
                if authorized, let id = item.itemIdentifier, let source = try await Self.exportOriginal(localIdentifier: id) {
                    out.append(source)
                } else if let source = try await Self.exportTransferable(item) {
                    out.append(source)
                }
            } catch {
                self.error = UserError(error)
            }
            preparingCount = max(0, preparingCount - 1)
        }
        return out
    }

    private static func ensurePhotoAccess() async -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        switch status {
        case .authorized, .limited: return true
        case .notDetermined:
            let s = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            return s == .authorized || s == .limited
        default: return false
        }
    }

    /// Write the asset's original bytes to a temp file, keeping the original filename.
    private static func exportOriginal(localIdentifier: String) async throws -> TransferManager.UploadSource? {
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetch.firstObject else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        let wanted: PHAssetResourceType = asset.mediaType == .video ? .video : .photo
        guard let resource = resources.first(where: { $0.type == wanted }) ?? resources.first else { return nil }

        let name = FilenameRules.sanitized(resource.originalFilename, fallback: "IMG_\(Int(Date().timeIntervalSince1970))")
        let dest = tempDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true  // fetch from iCloud if needed
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: dest, options: options) { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
        return TransferManager.UploadSource(fileURL: dest, filename: name, deleteWhenDone: true)
    }

    /// Fallback when we have no library access: the picker hands us bytes.
    private static func exportTransferable(_ item: PhotosPickerItem) async throws -> TransferManager.UploadSource? {
        guard let data = try await item.loadTransferable(type: Data.self) else { return nil }
        let type = item.supportedContentTypes.first
        let ext = type?.preferredFilenameExtension ?? (type?.conforms(to: .movie) == true ? "mov" : "jpg")
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let name = "IMG_\(formatter.string(from: Date())).\(ext)"
        let dest = tempDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: dest)
        return TransferManager.UploadSource(fileURL: dest, filename: name, deleteWhenDone: true)
    }

    // MARK: Files

    /// Copy user-selected files into our temp area so uploads do not depend
    /// on the security-scoped access window of the picker.
    nonisolated static func sources(fromFileURLs urls: [URL]) -> [TransferManager.UploadSource] {
        var out: [TransferManager.UploadSource] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let name = FilenameRules.sanitized(url.lastPathComponent)
            let dest = tempDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(name)
            do {
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: url, to: dest)
                out.append(TransferManager.UploadSource(fileURL: dest, filename: name, deleteWhenDone: true))
            } catch {
                continue
            }
        }
        return out
    }

    nonisolated static func tempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("weshare-uploads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

struct UploadPickersModifier: ViewModifier {
    @Bindable var coordinator: UploadCoordinator
    let onSources: ([TransferManager.UploadSource]) -> Void

    func body(content: Content) -> some View {
        content
            .photosPicker(
                isPresented: $coordinator.showPhotos,
                selection: $coordinator.photoSelection,
                maxSelectionCount: 50,
                matching: .any(of: [.images, .videos]),
                photoLibrary: .shared()
            )
            .onChange(of: coordinator.photoSelection) { _, items in
                guard !items.isEmpty else { return }
                Task {
                    let sources = await coordinator.export(items)
                    coordinator.photoSelection = []
                    if !sources.isEmpty { onSources(sources) }
                }
            }
            .fileImporter(
                isPresented: $coordinator.showFiles,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    Task.detached {
                        let sources = UploadCoordinator.sources(fromFileURLs: urls)
                        await MainActor.run { if !sources.isEmpty { onSources(sources) } }
                    }
                case .failure(let err):
                    coordinator.error = UserError(err)
                }
            }
            .overlay(alignment: .bottom) {
                if coordinator.preparingCount > 0 {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Preparing \(coordinator.preparingCount) item\(coordinator.preparingCount == 1 ? "" : "s") from Photos…")
                            .font(.callout)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.default, value: coordinator.preparingCount)
    }
}

extension View {
    func uploadPickers(_ coordinator: UploadCoordinator, onSources: @escaping ([TransferManager.UploadSource]) -> Void) -> some View {
        modifier(UploadPickersModifier(coordinator: coordinator, onSources: onSources))
    }
}
