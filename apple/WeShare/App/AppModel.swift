import Foundation
import Observation
import WeShareKit

/// Top-level state: which server we talk to and whether we are signed in.
@MainActor
@Observable
final class AppModel {
    enum Phase: Equatable {
        case noServer
        case signedOut
        case browsing
    }

    private(set) var servers: [ServerRecord]
    private(set) var activeServer: ServerRecord?
    private(set) var session: AuthSession?
    private(set) var thumbnails: ThumbnailCache?
    let transfers = TransferManager()

    private let store = ServerStore()

    /// The active server's client, readable from view initializers (which are
    /// not actor-isolated). Set whenever a server is activated.
    nonisolated(unsafe) private static var sharedClient: APIClient?

    nonisolated static func currentClient() -> APIClient {
        guard let c = sharedClient else {
            preconditionFailure("currentClient() used before a server was activated")
        }
        return c
    }

    var phase: Phase {
        guard activeServer != nil, let session else { return .noServer }
        return session.isSignedIn ? .browsing : .signedOut
    }

    /// The server used most recently. Nothing is connected automatically at
    /// launch; the user picks a server from `ServerSetupView`.
    var lastUsedServerID: UUID? { store.activeServerID }

    init() {
        servers = store.load()
        // Exports left by a previous run (crash, force quit) are useless now
        // and can be very large; reclaim the space off the main thread.
        Task.detached(priority: .utility) { UploadCoordinator.purgeStaleExports() }
    }

    // MARK: - Servers

    func addServer(name: String, baseURL: URL, fingerprint: String?, info: ServerInfo) {
        var record = ServerRecord(name: name, baseURL: baseURL, fingerprint: fingerprint)
        record.chunkSize = info.chunkSize
        record.maxParallelParts = info.maxParallelParts
        record.thumbnailSizes = info.thumbnailSizes
        store.upsert(record)
        servers = store.load()
        activate(record)
    }

    func activate(_ server: ServerRecord) {
        let client = APIClient(baseURL: server.baseURL, fingerprint: server.fingerprint)
        let session = AuthSession(server: server, client: client)
        session.restore()
        self.activeServer = server
        self.session = session
        self.thumbnails = ThumbnailCache(client: client, server: server)
        Self.sharedClient = client
        store.activeServerID = server.id
        transfers.configure(client: client, server: server)
    }

    func forgetServer(_ server: ServerRecord) {
        Task { [session] in
            if session?.server.id == server.id { await session?.signOut() }
        }
        store.remove(id: server.id)
        servers = store.load()
        try? FileManager.default.removeItem(at: Downloader.cacheDirectory(for: server))
        if activeServer?.id == server.id {
            // Fall back to the server list rather than silently connecting elsewhere.
            activeServer = nil
            session = nil
            thumbnails = nil
        }
    }

    func rememberUsername(_ username: String) {
        guard var s = activeServer else { return }
        s.lastUsername = username
        store.upsert(s)
        activeServer = s
        servers = store.load()
    }

    func signOut() async {
        await session?.signOut()
    }

    /// Preferred thumbnail size for grid cells, from the server's configured sizes.
    var gridThumbnailSize: Int {
        (activeServer?.thumbnailSizes ?? [256]).first ?? 256
    }

    var largeThumbnailSize: Int {
        (activeServer?.thumbnailSizes ?? [512]).last ?? 512
    }
}
