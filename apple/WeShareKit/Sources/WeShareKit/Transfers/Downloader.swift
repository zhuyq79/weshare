import Foundation

public typealias DownloadProgress = @Sendable (Int64, Int64?) -> Void

/// Streams a server file to local disk through the pinned session.
public final class Downloader: @unchecked Sendable {
    public let client: APIClient

    public init(client: APIClient) {
        self.client = client
    }

    /// Download `path` to `destination` (overwritten). Returns the destination.
    @discardableResult
    public func download(path: String, to destination: URL, progress: DownloadProgress? = nil) async throws -> URL {
        var request = try await client.downloadRequest(path: path)
        var (bytes, response) = try await openStream(request)
        if response.statusCode == 401, let auth = client.auth {
            let token = try await auth.refreshAccessToken()
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            (bytes, response) = try await openStream(request)
        }
        guard (200..<300).contains(response.statusCode) else {
            var body = Data()
            for try await b in bytes { body.append(b); if body.count > 64 * 1024 { break } }
            throw APIError.http(status: response.statusCode, detail: APIClient.detail(from: body, status: response.statusCode))
        }
        let expected: Int64? = response.expectedContentLength > 0 ? response.expectedContentLength : nil

        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(256 * 1024)
        var written: Int64 = 0
        var lastReport = Date.distantPast
        do {
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= 256 * 1024 {
                    try handle.write(contentsOf: buffer)
                    written += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    if Date().timeIntervalSince(lastReport) > 0.1 {
                        lastReport = Date()
                        progress?(written, expected)
                    }
                    try Task.checkCancellation()
                }
            }
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: destination)
            if error is CancellationError { throw error }
            throw APIError.transport(APIClient.describe(error))
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            written += Int64(buffer.count)
        }
        progress?(written, expected ?? written)
        return destination
    }

    private func openStream(_ request: URLRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        do {
            let (bytes, response) = try await client.session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
            return (bytes, http)
        } catch let e as APIError {
            throw e
        } catch {
            throw APIError.transport(APIClient.describe(error))
        }
    }

    /// A per-server cache folder for downloaded originals (previews, saves).
    public static func cacheDirectory(for server: ServerRecord) -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("weshare/downloads/\(server.id.uuidString)", isDirectory: true)
    }
}
