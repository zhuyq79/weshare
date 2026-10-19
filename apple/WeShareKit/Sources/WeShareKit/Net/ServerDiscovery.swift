import Foundation
import Network
import Observation

/// A server found via Bonjour (`_weshare._tcp`).
public struct DiscoveredServer: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public var name: String
    public var apiVersion: String?
    public var https: Bool
    /// Lowercase hex fingerprint from the TXT record, if HTTPS is on.
    public var fingerprint: String?
    public var endpoint: NWEndpoint

    public static func == (lhs: DiscoveredServer, rhs: DiscoveredServer) -> Bool { lhs.name == rhs.name }
    public func hash(into hasher: inout Hasher) { hasher.combine(name) }
}

/// Browses the LAN for WeShare servers. Observe `servers` from SwiftUI.
@MainActor
@Observable
public final class ServerDiscovery {
    public static let serviceType = "_weshare._tcp"

    public private(set) var servers: [DiscoveredServer] = []
    public private(set) var isBrowsing = false
    public private(set) var lastError: String?

    private var browser: NWBrowser?

    public init() {}

    public func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: params)
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready: self.isBrowsing = true; self.lastError = nil
                case .failed(let err): self.isBrowsing = false; self.lastError = err.localizedDescription
                case .cancelled: self.isBrowsing = false
                default: break
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let mapped = results.compactMap(Self.map)
            Task { @MainActor in
                self?.servers = mapped.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
        }
        self.browser = browser
        browser.start(queue: .global(qos: .userInitiated))
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        isBrowsing = false
    }

    nonisolated private static func map(_ result: NWBrowser.Result) -> DiscoveredServer? {
        guard case .service(let name, _, _, _) = result.endpoint else { return nil }
        var txt: [String: String] = [:]
        if case .bonjour(let record) = result.metadata {
            txt = record.dictionary
        }
        return DiscoveredServer(
            name: name,
            apiVersion: txt["api"],
            https: txt["https"] != "0",
            fingerprint: txt["fp"].map(Fingerprint.normalize),
            endpoint: result.endpoint
        )
    }

    /// Resolve a Bonjour endpoint to a concrete base URL by opening a TCP
    /// connection and reading the remote address.
    nonisolated public static func resolve(_ server: DiscoveredServer, timeout: TimeInterval = 5) async throws -> URL {
        let (host, port) = try await resolveHostPort(server.endpoint, timeout: timeout)
        var comps = URLComponents()
        comps.scheme = server.https ? "https" : "http"
        comps.host = host
        comps.port = port
        guard let url = comps.url else { throw APIError.transport("Could not build server URL") }
        return url
    }

    nonisolated static func resolveHostPort(_ endpoint: NWEndpoint, timeout: TimeInterval) async throws -> (String, Int) {
        let connection = NWConnection(to: endpoint, using: .tcp)
        let once = Once()
        return try await withCheckedThrowingContinuation { cont in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint {
                        once.run { cont.resume(returning: (Self.hostString(host), Int(port.rawValue))) }
                    } else {
                        once.run { cont.resume(throwing: APIError.transport("Could not resolve server address")) }
                    }
                    connection.cancel()
                case .failed(let err):
                    once.run { cont.resume(throwing: APIError.transport(err.localizedDescription)) }
                    connection.cancel()
                case .waiting(let err):
                    once.run { cont.resume(throwing: APIError.transport(err.localizedDescription)) }
                    connection.cancel()
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                once.run { cont.resume(throwing: APIError.transport("Timed out resolving server")) }
                connection.cancel()
            }
        }
    }

    nonisolated static func hostString(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let a):
            return String(describing: a).split(separator: "%").first.map(String.init) ?? String(describing: a)
        case .ipv6(let a):
            // URLComponents adds the brackets itself.
            return String(describing: a).split(separator: "%").first.map(String.init) ?? String(describing: a)
        case .name(let n, _):
            return n
        @unknown default:
            return String(describing: host)
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func run(_ body: () -> Void) {
            lock.lock()
            let first = !done
            done = true
            lock.unlock()
            if first { body() }
        }
    }
}
