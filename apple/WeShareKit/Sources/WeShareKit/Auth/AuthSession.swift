import Foundation
import Observation

public struct StoredTokens: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date
    public var username: String
    public var isAdmin: Bool

    public var isExpiringSoon: Bool { expiresAt.timeIntervalSinceNow < 60 }

    init(_ r: TokenResponse) {
        accessToken = r.accessToken
        refreshToken = r.refreshToken
        expiresAt = Date().addingTimeInterval(TimeInterval(r.expiresIn))
        username = r.username
        isAdmin = r.isAdmin
    }
}

/// Owns the tokens for one server and supplies them to `APIClient`.
///
/// Refresh is single-flight: if several requests hit 401 at once only one
/// `/auth/refresh` call is made and all callers wait for it. On refresh
/// failure the session signs out (the UI falls back to the login screen).
@MainActor
@Observable
public final class AuthSession: APIAuthProvider {
    public let server: ServerRecord
    public let client: APIClient

    public private(set) var tokens: StoredTokens?
    public private(set) var roots: [RootInfo] = []

    public var isSignedIn: Bool { tokens != nil }
    public var username: String? { tokens?.username }
    public var isAdmin: Bool { tokens?.isAdmin ?? false }

    private let storage: TokenStorage
    private var refreshTask: Task<String, Error>?
    private var storageKey: String { "tokens.\(server.id.uuidString)" }

    public init(server: ServerRecord, client: APIClient, storage: TokenStorage = KeychainTokenStorage()) {
        self.server = server
        self.client = client
        self.storage = storage
        client.auth = self
    }

    /// Load tokens saved from a previous launch. Returns true if signed in.
    @discardableResult
    public func restore() -> Bool {
        if let data = storage.load(key: storageKey),
           let t = try? JSONDecoder().decode(StoredTokens.self, from: data) {
            tokens = t
            return true
        }
        return false
    }

    public func signIn(username: String, password: String) async throws {
        let response = try await client.login(username: username, password: password)
        store(StoredTokens(response))
    }

    public func signOut() async {
        let refresh = tokens?.refreshToken
        tokens = nil
        roots = []
        storage.remove(key: storageKey)
        refreshTask?.cancel()
        refreshTask = nil
        if let refresh {
            // Best effort; the access token may already be gone.
            try? await client.logout(refreshToken: refresh)
        }
    }

    public func loadRoots() async throws -> [RootInfo] {
        let me = try await client.me()
        roots = me.roots
        return me.roots
    }

    private func store(_ t: StoredTokens) {
        tokens = t
        if let data = try? JSONEncoder().encode(t) {
            try? storage.save(data, key: storageKey)
        }
    }

    // MARK: - APIAuthProvider

    nonisolated public func currentAccessToken() async -> String? {
        await MainActor.run { tokens?.accessToken }
    }

    nonisolated public func refreshAccessToken() async throws -> String {
        try await performRefresh()
    }

    private func performRefresh() async throws -> String {
        if let task = refreshTask {
            return try await task.value
        }
        guard let refresh = tokens?.refreshToken else {
            tokens = nil
            storage.remove(key: storageKey)
            throw APIError.notAuthenticated
        }
        let task = Task<String, Error> { [client] in
            let response = try await client.refresh(refreshToken: refresh)
            return await MainActor.run {
                self.store(StoredTokens(response))
                return response.accessToken
            }
        }
        refreshTask = task
        defer { refreshTask = nil }
        do {
            return try await task.value
        } catch {
            if let api = error as? APIError, api.status == 401 {
                tokens = nil
                roots = []
                storage.remove(key: storageKey)
                throw APIError.notAuthenticated
            }
            throw error
        }
    }
}
