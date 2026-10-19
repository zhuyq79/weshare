import CryptoKit
import Foundation

public struct UploadOptions: Sendable {
    /// Requested chunk size; the server clamps it to its allowed range.
    public var chunkSize: Int = 4 * 1024 * 1024
    /// Files at or below this size use the single-request upload.
    public var simpleThreshold: Int64 = 4 * 1024 * 1024
    /// Cap on concurrent part uploads (also capped by the server).
    public var maxParallel: Int = 6
    public var ifExists: IfExists = .rename
    public var partRetries: Int = 3
    public var verifyChecksum = true

    public init() {}
}

public enum UploadOutcome: Equatable, Sendable {
    case uploaded(UploadResult)
    /// `if_exists == .skip` and the file already existed.
    case skipped(path: String)

    public var path: String {
        switch self {
        case .uploaded(let r): return r.path
        case .skipped(let p): return p
        }
    }
}

/// Progress callback: bytes sent so far and total bytes.
public typealias UploadProgress = @Sendable (Int64, Int64) -> Void

/// Uploads a local file into a server directory, using the resumable
/// multipart flow for anything larger than a chunk. Cancel the surrounding
/// `Task` to abort; the server-side session is cleaned up.
public final class Uploader: @unchecked Sendable {
    public let client: APIClient

    public init(client: APIClient) {
        self.client = client
    }

    public static func partRange(part: Int, chunkSize: Int, totalSize: Int64) -> Range<Int64> {
        let start = Int64(part - 1) * Int64(chunkSize)
        let end = min(start + Int64(chunkSize), totalSize)
        return start..<end
    }

    public static func totalParts(totalSize: Int64, chunkSize: Int) -> Int {
        totalSize <= 0 ? 0 : Int((totalSize + Int64(chunkSize) - 1) / Int64(chunkSize))
    }

    public func upload(
        fileURL: URL,
        filename: String? = nil,
        toDirectory directory: String,
        options: UploadOptions = UploadOptions(),
        progress: UploadProgress? = nil
    ) async throws -> UploadOutcome {
        let name = filename ?? fileURL.lastPathComponent
        if let violation = FilenameRules.validate(name) { throw violation }

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw APIError.transport("File is empty") }

        if size <= options.simpleThreshold && options.ifExists == .rename {
            let data = try Data(contentsOf: fileURL)
            let result = try await client.uploadSimple(directory: directory, filename: name, data: data, mimeType: MIME.forFilename(name))
            progress?(size, size)
            return .uploaded(result)
        }
        return try await uploadMultipart(fileURL: fileURL, name: name, size: size, directory: directory, options: options, progress: progress)
    }

    /// Resume an interrupted multipart upload. Parts the server already has are skipped.
    public func resume(
        uploadID: String,
        fileURL: URL,
        options: UploadOptions = UploadOptions(),
        progress: UploadProgress? = nil
    ) async throws -> UploadOutcome {
        let status = try await client.uploadStatus(id: uploadID)
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size == status.totalSize else {
            throw APIError.transport("Local file size changed since the upload started")
        }
        return try await runParts(
            uploadID: uploadID, fileURL: fileURL, size: size,
            chunkSize: status.chunkSize, totalParts: status.totalParts,
            alreadyReceived: Set(status.partsReceived),
            maxParallel: options.maxParallel, options: options, progress: progress
        )
    }

    private func uploadMultipart(
        fileURL: URL, name: String, size: Int64, directory: String,
        options: UploadOptions, progress: UploadProgress?
    ) async throws -> UploadOutcome {
        let initResponse = try await client.initiateUpload(
            InitiateUploadRequest(path: directory, filename: name, totalSize: size, chunkSize: options.chunkSize, ifExists: options.ifExists)
        )
        if initResponse.skipped {
            progress?(size, size)
            return .skipped(path: initResponse.path ?? "\(directory)/\(name)")
        }
        guard let id = initResponse.uploadId else { throw APIError.decoding("missing upload_id") }
        return try await runParts(
            uploadID: id, fileURL: fileURL, size: size,
            chunkSize: initResponse.chunkSize, totalParts: initResponse.totalParts,
            alreadyReceived: [],
            maxParallel: min(options.maxParallel, max(1, initResponse.maxParallelParts)),
            options: options, progress: progress
        )
    }

    private func runParts(
        uploadID: String, fileURL: URL, size: Int64, chunkSize: Int, totalParts: Int,
        alreadyReceived: Set<Int>, maxParallel: Int, options: UploadOptions, progress: UploadProgress?
    ) async throws -> UploadOutcome {
        let sent = Counter()
        for part in alreadyReceived where part <= totalParts {
            sent.add(Int64(Self.partRange(part: part, chunkSize: chunkSize, totalSize: size).count))
        }
        progress?(sent.value, size)

        // Hash the whole file in parallel with the network work.
        let hashTask: Task<String, Error>? = options.verifyChecksum
            ? Task.detached(priority: .utility) { try Self.sha256(of: fileURL) }
            : nil

        do {
            let pending = (1...max(totalParts, 1)).filter { !alreadyReceived.contains($0) && totalParts > 0 }
            try await withThrowingTaskGroup(of: Void.self) { group in
                var iterator = pending.makeIterator()
                var inflight = 0
                func enqueue() {
                    guard let part = iterator.next() else { return }
                    inflight += 1
                    group.addTask { [self] in
                        try await self.sendPart(uploadID: uploadID, part: part, fileURL: fileURL, chunkSize: chunkSize, totalSize: size, retries: options.partRetries)
                        sent.add(Int64(Self.partRange(part: part, chunkSize: chunkSize, totalSize: size).count))
                        progress?(sent.value, size)
                    }
                }
                for _ in 0..<max(1, maxParallel) { enqueue() }
                while inflight > 0 {
                    try await group.next()
                    inflight -= 1
                    enqueue()
                }
            }
            let sha = try await hashTask?.value
            let result = try await client.completeUpload(id: uploadID, sha256: sha)
            progress?(size, size)
            return .uploaded(result)
        } catch {
            hashTask?.cancel()
            // Give up the server-side session on cancel or hard failure.
            // (Checksum mismatch keeps the session, but we surface it as an error.)
            if error is CancellationError || (error as? APIError)?.status != 400 {
                try? await client.abortUpload(id: uploadID)
            }
            throw error
        }
    }

    private func sendPart(uploadID: String, part: Int, fileURL: URL, chunkSize: Int, totalSize: Int64, retries: Int) async throws {
        let range = Self.partRange(part: part, chunkSize: chunkSize, totalSize: totalSize)
        var lastError: Error = APIError.transport("Part \(part) failed")
        for attempt in 1...max(1, retries) {
            try Task.checkCancellation()
            do {
                let data = try Self.read(fileURL, range: range)
                _ = try await client.uploadPart(id: uploadID, partNumber: part, data: data)
                return
            } catch let e as APIError where e.status == 400 || e.status == 404 || e.status == 410 || e == .notAuthenticated {
                throw e  // not retryable
            } catch {
                lastError = error
                if attempt < retries {
                    try await Task.sleep(nanoseconds: UInt64(500_000_000) * UInt64(attempt))
                }
            }
        }
        throw lastError
    }

    static func read(_ url: URL, range: Range<Int64>) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lowerBound))
        return try handle.read(upToCount: Int(range.count)) ?? Data()
    }

    public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n: Int64 = 0
        var value: Int64 { lock.lock(); defer { lock.unlock() }; return n }
        func add(_ d: Int64) { lock.lock(); n += d; lock.unlock() }
    }
}

public enum MIME {
    private static let table: [String: String] = [
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "gif": "image/gif",
        "webp": "image/webp", "bmp": "image/bmp", "avif": "image/avif",
        "heic": "image/heic", "heif": "image/heif",
        "mp4": "video/mp4", "m4v": "video/x-m4v", "mov": "video/quicktime",
        "avi": "video/x-msvideo", "mkv": "video/x-matroska", "webm": "video/webm",
        "pdf": "application/pdf", "txt": "text/plain", "zip": "application/zip",
    ]

    public static func forFilename(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        return table[ext] ?? "application/octet-stream"
    }
}
