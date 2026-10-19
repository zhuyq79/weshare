import Foundation
import Observation
import WeShareKit

extension Notification.Name {
    /// Posted (on the main actor) after an upload/mkdir/move/delete changes a folder.
    /// userInfo["path"] is the logical directory path.
    static let weshareFolderDidChange = Notification.Name("weshare.folderDidChange")
}

@MainActor
func notifyFolderChanged(_ path: String) {
    NotificationCenter.default.post(name: .weshareFolderDidChange, object: nil, userInfo: ["path": path])
}

/// Queue of uploads and downloads with progress, shown in `TransfersView`.
@MainActor
@Observable
final class TransferManager {
    enum Kind { case upload, download }

    enum State: Equatable {
        case queued
        case running
        case done
        case failed(String)
        case cancelled

        var isFinished: Bool {
            switch self {
            case .done, .failed, .cancelled: return true
            default: return false
            }
        }
    }

    struct Item: Identifiable {
        let id = UUID()
        var name: String
        var kind: Kind
        /// Logical directory (uploads) or logical file path (downloads).
        var remotePath: String
        var state: State = .queued
        var bytesDone: Int64 = 0
        var bytesTotal: Int64?
        var localURL: URL?

        var fraction: Double? {
            guard let total = bytesTotal, total > 0 else { return nil }
            return min(1, Double(bytesDone) / Double(total))
        }
    }

    private(set) var items: [Item] = []
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var client: APIClient?
    private var server: ServerRecord?

    /// How many uploads run at once. Each one already parallelizes its parts.
    var maxConcurrentUploads = 2

    var activeCount: Int { items.filter { !$0.state.isFinished }.count }
    var hasFailures: Bool { items.contains { if case .failed = $0.state { return true } else { return false } } }

    func configure(client: APIClient, server: ServerRecord) {
        cancelAll()
        items.removeAll()
        self.client = client
        self.server = server
    }

    // MARK: - Uploads

    struct UploadSource {
        var fileURL: URL
        var filename: String
        /// Remove the local file afterwards (temp exports from Photos).
        var deleteWhenDone: Bool
    }

    func enqueueUploads(_ sources: [UploadSource], to directory: String, ifExists: IfExists = .rename) {
        for s in sources {
            var item = Item(name: s.filename, kind: .upload, remotePath: directory)
            item.localURL = s.fileURL
            if let size = try? FileManager.default.attributesOfItem(atPath: s.fileURL.path)[.size] as? NSNumber {
                item.bytesTotal = size.int64Value
            }
            items.append(item)
            pendingUploads.append(PendingUpload(id: item.id, source: s, directory: directory, ifExists: ifExists))
        }
        pumpUploads()
    }

    private struct PendingUpload {
        var id: UUID
        var source: UploadSource
        var directory: String
        var ifExists: IfExists
    }

    private var pendingUploads: [PendingUpload] = []
    private var runningUploads = 0

    private func pumpUploads() {
        while runningUploads < maxConcurrentUploads, !pendingUploads.isEmpty {
            let pending = pendingUploads.removeFirst()
            let id = pending.id, source = pending.source, directory = pending.directory, ifExists = pending.ifExists
            guard let index = items.firstIndex(where: { $0.id == id }), items[index].state == .queued else { continue }
            runningUploads += 1
            items[index].state = .running
            let client = client
            tasks[id] = Task { [weak self] in
                defer {
                    Task { @MainActor [weak self] in
                        self?.runningUploads -= 1
                        self?.tasks[id] = nil
                        self?.pumpUploads()
                    }
                }
                guard let client else {
                    self?.finish(id, .failed("No server selected"))
                    return
                }
                var options = UploadOptions()
                options.ifExists = ifExists
                do {
                    _ = try await Uploader(client: client).upload(
                        fileURL: source.fileURL,
                        filename: source.filename,
                        toDirectory: directory,
                        options: options
                    ) { [weak self] sent, total in
                        Task { @MainActor in self?.progress(id, sent, total) }
                    }
                    self?.finish(id, .done)
                    notifyFolderChanged(directory)
                } catch is CancellationError {
                    self?.finish(id, .cancelled)
                } catch {
                    self?.finish(id, .failed(error.localizedDescription))
                }
                if source.deleteWhenDone {
                    try? FileManager.default.removeItem(at: source.fileURL)
                }
            }
        }
    }

    // MARK: - Downloads

    /// Download a server file into the per-server cache. Returns the local
    /// URL when complete. Already-downloaded files (same size) are reused.
    func download(_ entry: FileEntry) async throws -> URL {
        guard let client, let server else { throw APIError.notAuthenticated }
        let dest = Downloader.cacheDirectory(for: server)
            .appendingPathComponent(Fingerprint.sha256Hex(of: Data("\(entry.path)|\(entry.modified)".utf8)), isDirectory: true)
            .appendingPathComponent(entry.name)
        if let size = entry.size,
           let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
           (attrs[.size] as? NSNumber)?.int64Value == size {
            return dest
        }

        var item = Item(name: entry.name, kind: .download, remotePath: entry.path)
        item.bytesTotal = entry.size
        item.state = .running
        items.append(item)
        let id = item.id

        let task = Task<URL, Error> { [weak self] in
            try await Downloader(client: client).download(path: entry.path, to: dest) { [weak self] done, total in
                Task { @MainActor in self?.progress(id, done, total ?? 0) }
            }
        }
        tasks[id] = Task { _ = try? await task.value }
        do {
            let url = try await task.value
            finish(id, .done)
            if let i = items.firstIndex(where: { $0.id == id }) { items[i].localURL = url }
            return url
        } catch is CancellationError {
            finish(id, .cancelled)
            throw CancellationError()
        } catch {
            finish(id, .failed(error.localizedDescription))
            throw error
        }
    }

    // MARK: - Control

    func cancel(_ id: UUID) {
        tasks[id]?.cancel()
        if let i = items.firstIndex(where: { $0.id == id }), !items[i].state.isFinished {
            items[i].state = .cancelled
        }
        pendingUploads.removeAll { $0.id == id }
    }

    func cancelAll() {
        for (_, t) in tasks { t.cancel() }
        tasks.removeAll()
        pendingUploads.removeAll()
        for i in items.indices where !items[i].state.isFinished {
            items[i].state = .cancelled
        }
        runningUploads = 0
    }

    func retry(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].kind == .upload,
              let url = items[i].localURL, FileManager.default.fileExists(atPath: url.path) else { return }
        let item = items.remove(at: i)
        enqueueUploads([UploadSource(fileURL: url, filename: item.name, deleteWhenDone: false)], to: item.remotePath)
    }

    func clearFinished() {
        items.removeAll { $0.state.isFinished }
    }

    private func progress(_ id: UUID, _ done: Int64, _ total: Int64) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].bytesDone = done
        if total > 0 { items[i].bytesTotal = total }
    }

    private func finish(_ id: UUID, _ state: State) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if items[i].state == .cancelled && state != .cancelled { return }
        items[i].state = state
        if state == .done, let total = items[i].bytesTotal { items[i].bytesDone = total }
    }
}
