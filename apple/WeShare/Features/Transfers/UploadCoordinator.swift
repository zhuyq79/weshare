import Observation
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import WeShareKit

/// Drives the Photos and Files pickers and turns their results into lazy
/// upload requests for `TransferManager`. Nothing is copied until the queue
/// reaches an item: a 5000-photo selection used to be exported to temp
/// storage in one go (tens of GB), which filled the disk and killed the app.
/// Photos are exported as the original resource (HEIC/MOV with the real
/// filename) when the library allows it.
@MainActor
@Observable
final class UploadCoordinator {
    var showPhotos = false
    var showFiles = false
    var photoSelection: [PhotosPickerItem] = []
    var error: UserError?

    func pickPhotos() { showPhotos = true }
    func pickFiles() { showFiles = true }

    // MARK: Photos

    /// One request per picked item. The real filename is only known after export.
    func requests(for items: [PhotosPickerItem]) -> [TransferManager.UploadRequest] {
        items.map { item in
            let isVideo = item.supportedContentTypes.contains { $0.conforms(to: .movie) }
            // Destination is filled in by TransferManager when it persists the queue.
            let persistent = item.itemIdentifier.map {
                TransferManager.PersistentUpload(assetLocalIdentifier: $0, directory: "", ifExists: .rename)
            }
            return TransferManager.UploadRequest(displayName: isVideo ? "Video" : "Photo", persistent: persistent) {
                try await Self.exportPhoto(item)
            }
        }
    }

    /// Rebuild a Photos upload saved by a previous run.
    static func request(restoring saved: TransferManager.PersistentUpload) -> TransferManager.UploadRequest {
        TransferManager.UploadRequest(displayName: "Photo", persistent: saved) {
            guard await ensurePhotoAccess() else {
                throw APIError.transport("Allow WeShare to access your Photos library in Settings.")
            }
            guard let source = try await exportOriginal(localIdentifier: saved.assetLocalIdentifier) else {
                throw APIError.transport("This item is no longer in the Photos library")
            }
            return source
        }
    }

    private static func exportPhoto(_ item: PhotosPickerItem) async throws -> TransferManager.UploadSource {
        if await ensurePhotoAccess(), let id = item.itemIdentifier,
           let source = try await exportOriginal(localIdentifier: id) {
            return source
        }
        if let source = try await exportTransferable(item) {
            return source
        }
        throw APIError.transport("This item could not be read from the Photos library")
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

    /// One request per regular file (directories are skipped). The copy into
    /// our temp area happens when the upload starts, so uploads do not depend
    /// on the picker's security-scoped access window and a big selection is
    /// not duplicated on disk all at once.
    nonisolated static func requests(fromFileURLs urls: [URL]) -> [TransferManager.UploadRequest] {
        urls.compactMap { url in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
            return TransferManager.UploadRequest(displayName: url.lastPathComponent, estimatedSize: size) {
                try await copyToTemp(url)
            }
        }
    }

    nonisolated private static func copyToTemp(_ url: URL) async throws -> TransferManager.UploadSource {
        try await Task.detached(priority: .utility) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let name = FilenameRules.sanitized(url.lastPathComponent)
            let dest = tempDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: dest)
            return TransferManager.UploadSource(fileURL: dest, filename: name, deleteWhenDone: true)
        }.value
    }

    nonisolated static func tempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("weshare-uploads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Delete exports left behind by an earlier run. Queued uploads do not
    /// survive a relaunch, so anything present at launch is garbage. Only the
    /// entries that exist right now are removed, so an export started by this
    /// run cannot be swept up.
    nonisolated static func purgeStaleExports() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("weshare-uploads", isDirectory: true)
        guard let stale = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in stale {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

struct UploadPickersModifier: ViewModifier {
    @Bindable var coordinator: UploadCoordinator
    let onRequests: ([TransferManager.UploadRequest]) -> Void

    func body(content: Content) -> some View {
        content
            .photosPicker(
                isPresented: $coordinator.showPhotos,
                selection: $coordinator.photoSelection,
                maxSelectionCount: 10_000,
                matching: .any(of: [.images, .videos]),
                photoLibrary: .shared()
            )
            .onChange(of: coordinator.photoSelection) { _, items in
                guard !items.isEmpty else { return }
                onRequests(coordinator.requests(for: items))
                coordinator.photoSelection = []
            }
            .fileImporter(
                isPresented: $coordinator.showFiles,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    let requests = UploadCoordinator.requests(fromFileURLs: urls)
                    if !requests.isEmpty { onRequests(requests) }
                case .failure(let err):
                    coordinator.error = UserError(err)
                }
            }
    }
}

extension View {
    func uploadPickers(_ coordinator: UploadCoordinator, onRequests: @escaping ([TransferManager.UploadRequest]) -> Void) -> some View {
        modifier(UploadPickersModifier(coordinator: coordinator, onRequests: onRequests))
    }
}
