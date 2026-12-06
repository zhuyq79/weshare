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
        /// Upload batch the item was queued in; see `uploadProgress(at:)`.
        var batch = 0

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
    /// This also bounds how many prepared (exported) files exist in temp storage.
    var maxConcurrentUploads = 2

    var activeCount: Int { items.filter { !$0.state.isFinished }.count }
    var hasFailures: Bool { items.contains { if case .failed = $0.state { return true } else { return false } } }

    func configure(client: APIClient, server: ServerRecord) {
        cancelAll()
        items.removeAll()
        requests.removeAll()
        resetUploadBatch()
        self.client = client
        self.server = server
        restorePersistedUploads(for: server)
    }

    // MARK: - Uploads

    struct UploadSource {
        var fileURL: URL
        var filename: String
        /// Remove the local file afterwards (temp exports from Photos).
        var deleteWhenDone: Bool
    }

    /// An upload whose local file is produced right before it is sent.
    /// Selecting thousands of photos must not copy them all into temp storage
    /// up front (that exhausted disk space and got the app killed); instead
    /// `prepare` runs when the queue reaches the item, so at most
    /// `maxConcurrentUploads` exported files exist at any time.
    struct UploadRequest {
        /// Shown while queued, before the real filename is known.
        var displayName: String
        var estimatedSize: Int64?
        /// Set for Photos items so the queue can be rebuilt after a relaunch.
        var persistent: PersistentUpload?
        var prepare: () async throws -> UploadSource

        init(displayName: String, estimatedSize: Int64? = nil, persistent: PersistentUpload? = nil,
             prepare: @escaping () async throws -> UploadSource) {
            self.displayName = displayName
            self.estimatedSize = estimatedSize
            self.persistent = persistent
            self.prepare = prepare
        }

        /// A file that already exists locally.
        init(source: UploadSource) {
            displayName = source.filename
            estimatedSize = (try? FileManager.default.attributesOfItem(atPath: source.fileURL.path)[.size] as? NSNumber)?.int64Value
            prepare = {
                guard FileManager.default.fileExists(atPath: source.fileURL.path) else {
                    throw APIError.transport("The local file is no longer available")
                }
                return source
            }
        }
    }

    func enqueueUploads(_ requests: [UploadRequest], to directory: String, ifExists: IfExists = .rename) {
        if !requests.isEmpty, !hasUnfinishedUploads { beginUploadBatch() }
        for r in requests {
            var item = Item(name: r.displayName, kind: .upload, remotePath: directory)
            item.bytesTotal = r.estimatedSize
            item.batch = uploadBatch
            items.append(item)
            self.requests[item.id] = r
            pendingUploads.append(PendingUpload(id: item.id, directory: directory, ifExists: ifExists))
        }
        schedulePersist()
        pumpUploads()
    }

    func enqueueUploads(_ sources: [UploadSource], to directory: String, ifExists: IfExists = .rename) {
        enqueueUploads(sources.map(UploadRequest.init(source:)), to: directory, ifExists: ifExists)
    }

    private struct PendingUpload {
        var id: UUID
        var directory: String
        var ifExists: IfExists
    }

    private var pendingUploads: [PendingUpload] = []
    /// Kept for every upload item so a failed one can be retried by preparing again.
    private var requests: [UUID: UploadRequest] = [:]
    /// Pending records of uploads currently in flight, so they can go back in the queue.
    private var inFlight: [UUID: PendingUpload] = [:]
    /// Uploads whose cancellation means "put it back in the queue", not "give up".
    private var requeueOnCancel: Set<UUID> = []
    private var runningUploads = 0

    // MARK: Foreground / background

    /// While held, no new upload starts. In-flight ones keep going.
    private(set) var isHeld = false

    /// Called when the app leaves the foreground. iOS suspends us shortly
    /// after, so stop pulling new work; the caller uses the remaining
    /// background time to let in-flight uploads finish.
    func holdQueue() {
        isHeld = true
        batchClock?.pause(at: Date())
    }

    /// Background time is about to run out: cancel the in-flight uploads and
    /// put them back at the head of the queue. They restart from scratch when
    /// the app is active again instead of failing halfway through.
    func suspendRunningUploads() {
        let running = items.filter { $0.kind == .upload && $0.state == .running && inFlight[$0.id] != nil }
        for item in running {
            requeueOnCancel.insert(item.id)
            tasks[item.id]?.cancel()
        }
    }

    func resumeQueue() {
        isHeld = false
        batchClock?.resume(at: Date())
        pumpUploads()
    }

    private func pumpUploads() {
        while !isHeld, runningUploads < maxConcurrentUploads, !pendingUploads.isEmpty {
            let pending = pendingUploads.removeFirst()
            let id = pending.id, directory = pending.directory, ifExists = pending.ifExists
            guard let index = items.firstIndex(where: { $0.id == id }), items[index].state == .queued,
                  let request = requests[id] else { continue }
            runningUploads += 1
            inFlight[id] = pending
            items[index].state = .running
            let client = client
            tasks[id] = Task { [weak self] in
                defer {
                    Task { @MainActor [weak self] in
                        self?.runningUploads -= 1
                        self?.tasks[id] = nil
                        self?.inFlight[id] = nil
                        self?.pumpUploads()
                    }
                }
                guard let client else {
                    self?.finish(id, .failed("No server selected"))
                    return
                }

                // Produce the local file now, not when the item was enqueued.
                let source: UploadSource
                do {
                    source = try await request.prepare()
                } catch is CancellationError {
                    self?.didCancel(id)
                    return
                } catch {
                    self?.finish(id, .failed(error.localizedDescription))
                    return
                }
                if Task.isCancelled {
                    self?.didCancel(id)
                    if source.deleteWhenDone { try? FileManager.default.removeItem(at: source.fileURL) }
                    return
                }
                self?.didPrepare(id, source)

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
                    self?.didCancel(id)
                } catch {
                    self?.finish(id, .failed(error.localizedDescription))
                }
                if source.deleteWhenDone {
                    try? FileManager.default.removeItem(at: source.fileURL)
                }
            }
        }
    }

    /// A cancelled upload either goes back to the queue (background suspension)
    /// or is marked cancelled (user action).
    private func didCancel(_ id: UUID) {
        if requeueOnCancel.remove(id) != nil, let pending = inFlight[id],
           let i = items.firstIndex(where: { $0.id == id }) {
            items[i].state = .queued
            items[i].bytesDone = 0
            pendingUploads.insert(pending, at: 0)
        } else {
            finish(id, .cancelled)
        }
    }

    // MARK: Persistence

    /// What is needed to rebuild a queued Photos upload after a relaunch. iOS
    /// terminates suspended apps freely, and a multi-thousand item queue must
    /// not vanish when that happens.
    struct PersistentUpload: Codable, Equatable {
        var assetLocalIdentifier: String
        var directory: String
        var ifExists: IfExists
    }

    private var persistTask: Task<Void, Never>?

    private static func queueFile(for server: ServerRecord) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("weshare", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("pending-uploads-\(server.id.uuidString).json")
    }

    /// Unfinished Photos uploads, in queue order (in-flight first).
    private var persistableUploads: [PersistentUpload] {
        let pendingByID = Dictionary(pendingUploads.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return items.compactMap { item in
            guard item.kind == .upload, !item.state.isFinished,
                  let request = requests[item.id], var p = request.persistent else { return nil }
            let pending = inFlight[item.id] ?? pendingByID[item.id]
            p.directory = pending?.directory ?? item.remotePath
            if let pending { p.ifExists = pending.ifExists }
            return p
        }
    }

    /// Writes are coalesced: with thousands of items a completion every few
    /// hundred milliseconds would otherwise rewrite the file just as often.
    private func schedulePersist() {
        guard persistTask == nil else { return }
        persistTask = Task {
            try? await Task.sleep(for: .seconds(1))
            persistNow()
            persistTask = nil
        }
    }

    private func persistNow() {
        guard let server else { return }
        let file = Self.queueFile(for: server)
        let uploads = persistableUploads
        if uploads.isEmpty {
            try? FileManager.default.removeItem(at: file)
        } else if let data = try? JSONEncoder().encode(uploads) {
            try? data.write(to: file, options: .atomic)
        }
    }

    private func restorePersistedUploads(for server: ServerRecord) {
        let file = Self.queueFile(for: server)
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode([PersistentUpload].self, from: data),
              !saved.isEmpty else { return }
        // Group consecutive items with the same destination to keep order.
        var run: [PersistentUpload] = []
        func flush() {
            guard let first = run.first else { return }
            let requests = run.map { UploadCoordinator.request(restoring: $0) }
            enqueueUploads(requests, to: first.directory, ifExists: first.ifExists)
            run.removeAll()
        }
        for p in saved {
            if let first = run.first, first.directory != p.directory || first.ifExists != p.ifExists { flush() }
            run.append(p)
        }
        flush()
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
        requeueOnCancel.remove(id)
        tasks[id]?.cancel()
        if let i = items.firstIndex(where: { $0.id == id }), !items[i].state.isFinished {
            items[i].state = .cancelled
        }
        pendingUploads.removeAll { $0.id == id }
        schedulePersist()
        uploadDidSettle()
    }

    func cancelAll() {
        requeueOnCancel.removeAll()
        for (_, t) in tasks { t.cancel() }
        tasks.removeAll()
        pendingUploads.removeAll()
        inFlight.removeAll()
        for i in items.indices where !items[i].state.isFinished {
            items[i].state = .cancelled
        }
        runningUploads = 0
        schedulePersist()
        uploadDidSettle()
    }

    func retry(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].kind == .upload,
              let request = requests[id] else { return }
        let item = items.remove(at: i)
        requests[id] = nil
        enqueueUploads([request], to: item.remotePath)
    }

    func clearFinished() {
        if hasUnfinishedUploads {
            // The batch is still running: remember what its cleared rows
            // contributed so "123 of 1,000" does not shrink.
            for item in items where item.kind == .upload && item.batch == uploadBatch {
                switch item.state {
                case .done: clearedSucceeded += 1
                case .failed: clearedFailed += 1
                case .queued, .running, .cancelled: break
                }
            }
        } else {
            resetUploadBatch()
        }
        for item in items where item.state.isFinished { requests[item.id] = nil }
        items.removeAll { $0.state.isFinished }
    }

    /// The local file exists now; show its real name and size.
    private func didPrepare(_ id: UUID, _ source: UploadSource) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].name = source.filename
        items[i].localURL = source.fileURL
        if let size = try? FileManager.default.attributesOfItem(atPath: source.fileURL.path)[.size] as? NSNumber {
            items[i].bytesTotal = size.int64Value
        }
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
        if items[i].kind == .upload {
            schedulePersist()
            uploadDidSettle()
        }
    }

    // MARK: - Overall progress

    /// Uploads queued while others are still pending join the same batch, so
    /// "123 of 1,000" keeps counting across several picker selections and
    /// starts over once everything has finished.
    private var uploadBatch = 0
    /// Running while the current batch is; nil between batches.
    private var batchClock: ActiveStopwatch?
    /// Results of this batch's rows that "Clear Finished" already removed.
    private var clearedSucceeded = 0
    private var clearedFailed = 0
    /// True for a few seconds after a batch ends, so its result is seen.
    private(set) var showsUploadResult = false
    private var uploadResultTask: Task<Void, Never>?

    private var hasUnfinishedUploads: Bool {
        items.contains { $0.kind == .upload && !$0.state.isFinished }
    }

    /// Progress of the current upload batch, or of the last one until its
    /// rows are cleared. Nil when there is nothing to report.
    func uploadProgress(at now: Date = Date()) -> BatchProgress? {
        var progress = BatchProgress()
        progress.succeeded = clearedSucceeded
        progress.failed = clearedFailed
        progress.total = clearedSucceeded + clearedFailed
        for item in items where item.kind == .upload && item.batch == uploadBatch {
            switch item.state {
            case .queued:
                progress.total += 1
            case .running:
                progress.total += 1
                progress.inFlightWork += item.fraction ?? 0
            case .done:
                progress.total += 1
                progress.succeeded += 1
            case .failed:
                progress.total += 1
                progress.failed += 1
            case .cancelled:
                break
            }
        }
        guard progress.total > 0 else { return nil }
        progress.elapsed = batchClock?.elapsed(at: now) ?? 0
        return progress
    }

    struct DownloadSummary: Equatable {
        var count: Int
        /// The file's name when exactly one is downloading.
        var name: String?
        /// Nil when a size is unknown.
        var fraction: Double?
    }

    /// The downloads running right now, or nil when there are none.
    var downloadSummary: DownloadSummary? {
        let running = items.filter { $0.kind == .download && $0.state == .running }
        guard let first = running.first else { return nil }
        var done: Int64 = 0, total: Int64 = 0, sizesKnown = true
        for item in running {
            done += item.bytesDone
            if let size = item.bytesTotal, size > 0 { total += size } else { sizesKnown = false }
        }
        return DownloadSummary(
            count: running.count,
            name: running.count == 1 ? first.name : nil,
            fraction: sizesKnown ? min(1, Double(done) / Double(total)) : nil
        )
    }

    /// Progress (0...1) of the running download of a server file, if any.
    func downloadFraction(of path: String) -> Double? {
        items.last { $0.kind == .download && $0.remotePath == path && $0.state == .running }?.fraction
    }

    private func beginUploadBatch() {
        resetUploadBatch()
        uploadBatch += 1
        batchClock = ActiveStopwatch(startedAt: Date(), paused: isHeld)
    }

    private func resetUploadBatch() {
        batchClock = nil
        clearedSucceeded = 0
        clearedFailed = 0
        showsUploadResult = false
        uploadResultTask?.cancel()
        uploadResultTask = nil
    }

    /// An upload reached a final state. When it was the batch's last one,
    /// keep the result on screen for a moment.
    private func uploadDidSettle() {
        guard batchClock != nil, !hasUnfinishedUploads else { return }
        batchClock = nil
        // Nothing to announce when every item was cancelled.
        guard let result = uploadProgress(), result.finished > 0 else { return }
        showsUploadResult = true
        uploadResultTask?.cancel()
        uploadResultTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.showsUploadResult = false
            self?.uploadResultTask = nil
        }
    }
}
