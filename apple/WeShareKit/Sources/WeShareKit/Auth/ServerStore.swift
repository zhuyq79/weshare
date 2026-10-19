import Foundation

/// A paired server. Non-secret, kept in UserDefaults; tokens live in the Keychain.
public struct ServerRecord: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var baseURL: URL
    /// Normalized (lowercase hex) certificate fingerprint; nil for http.
    public var fingerprint: String?
    public var lastUsername: String?
    public var chunkSize: Int?
    public var maxParallelParts: Int?
    public var thumbnailSizes: [Int]?

    public init(id: UUID = UUID(), name: String, baseURL: URL, fingerprint: String?, lastUsername: String? = nil) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.fingerprint = fingerprint.map(Fingerprint.normalize)
        self.lastUsername = lastUsername
    }

    public var isSecure: Bool { baseURL.scheme == "https" }
    public var displayAddress: String {
        var s = baseURL.host ?? baseURL.absoluteString
        if let p = baseURL.port { s += ":\(p)" }
        return s
    }
}

/// Persists the list of paired servers.
public final class ServerStore {
    public static let defaultsKey = "weshare.servers"
    public static let activeKey = "weshare.activeServer"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> [ServerRecord] {
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return [] }
        return (try? JSONDecoder().decode([ServerRecord].self, from: data)) ?? []
    }

    public func save(_ servers: [ServerRecord]) {
        defaults.set(try? JSONEncoder().encode(servers), forKey: Self.defaultsKey)
    }

    public func upsert(_ server: ServerRecord) {
        var all = load()
        if let i = all.firstIndex(where: { $0.id == server.id }) {
            all[i] = server
        } else {
            all.append(server)
        }
        save(all)
    }

    public func remove(id: UUID) {
        save(load().filter { $0.id != id })
        if activeServerID == id { activeServerID = nil }
    }

    public var activeServerID: UUID? {
        get { defaults.string(forKey: Self.activeKey).flatMap(UUID.init) }
        set { defaults.set(newValue?.uuidString, forKey: Self.activeKey) }
    }
}
