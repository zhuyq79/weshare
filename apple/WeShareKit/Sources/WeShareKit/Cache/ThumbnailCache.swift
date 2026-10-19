import Foundation

/// Memory + disk cache for server thumbnails, keyed by path, modified time
/// and requested size so a replaced file gets a fresh thumbnail.
public actor ThumbnailCache {
    private let client: APIClient
    private let directory: URL
    private let memory = NSCache<NSString, NSData>()
    private var inflight: [String: Task<Data, Error>] = [:]

    public init(client: APIClient, server: ServerRecord) {
        self.client = client
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.directory = base.appendingPathComponent("weshare/thumbs/\(server.id.uuidString)", isDirectory: true)
        memory.totalCostLimit = 64 * 1024 * 1024
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public static func key(for entry: FileEntry, size: Int) -> String {
        Fingerprint.sha256Hex(of: Data("\(entry.path)|\(entry.modified)|\(entry.size ?? -1)|\(size)".utf8))
    }

    public func thumbnail(for entry: FileEntry, size: Int) async throws -> Data {
        let key = Self.key(for: entry, size: size)
        if let hit = memory.object(forKey: key as NSString) {
            return hit as Data
        }
        let file = directory.appendingPathComponent("\(key).jpg")
        if let data = try? Data(contentsOf: file), !data.isEmpty {
            memory.setObject(data as NSData, forKey: key as NSString, cost: data.count)
            return data
        }
        if let task = inflight[key] {
            return try await task.value
        }
        let task = Task<Data, Error> { [client] in
            let data = try await client.thumbnail(path: entry.path, size: size)
            try? data.write(to: file, options: .atomic)
            return data
        }
        inflight[key] = task
        defer { inflight[key] = nil }
        let data = try await task.value
        memory.setObject(data as NSData, forKey: key as NSString, cost: data.count)
        return data
    }

    public func clearDisk() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        memory.removeAllObjects()
    }
}
