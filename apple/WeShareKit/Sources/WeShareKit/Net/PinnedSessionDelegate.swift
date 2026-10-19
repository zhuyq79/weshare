import Foundation
import Security

/// URLSession delegate that replaces hostname/CA validation with certificate
/// pinning. The server uses a self-signed certificate whose SAN lists the LAN
/// IPs at generation time, so normal validation breaks whenever DHCP changes
/// the address; pinning the leaf fingerprint (trust on first use) is both
/// more robust and stricter.
public final class PinnedSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    public enum Mode {
        /// Accept only the certificate with this SHA-256 fingerprint.
        case pin(fingerprint: String)
        /// Pairing: accept any certificate and report its fingerprint.
        case observe(onObserve: @Sendable (String) -> Void)
        /// Plain system validation (used for `http://` servers).
        case systemDefault
    }

    public let mode: Mode

    public init(mode: Mode) {
        self.mode = mode
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        evaluate(challenge)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        evaluate(challenge)
    }

    private func evaluate(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        switch mode {
        case .systemDefault:
            return (.performDefaultHandling, nil)
        case .observe(let onObserve):
            if let fp = Fingerprint.leaf(of: trust) {
                onObserve(fp)
                return (.useCredential, URLCredential(trust: trust))
            }
            return (.cancelAuthenticationChallenge, nil)
        case .pin(let expected):
            guard let fp = Fingerprint.leaf(of: trust), Fingerprint.matches(fp, expected) else {
                return (.cancelAuthenticationChallenge, nil)
            }
            return (.useCredential, URLCredential(trust: trust))
        }
    }
}

/// One-shot helper used during pairing: fetch `/server-info` from an
/// untrusted server and return what it says plus the certificate we saw.
public enum PairingProbe {
    public struct Result: Sendable, Identifiable {
        public var info: ServerInfo
        /// Fingerprint of the certificate actually presented (nil for http).
        public var observedFingerprint: String?
        /// The URL that worked (scheme may have been upgraded to https).
        public var baseURL: URL

        public var id: String { baseURL.absoluteString }
    }

    public static func probe(_ url: URL) async throws -> Result {
        let box = FingerprintBox()
        let delegate = PinnedSessionDelegate(mode: .observe(onObserve: { box.set($0) }))
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var candidates = [url]
        if url.scheme == "http", var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            // Server is https by default; try that first if the user typed http.
            comps.scheme = "https"
            if let https = comps.url { candidates.insert(https, at: 0) }
        }

        var lastError: Error = APIError.transport("Could not contact server")
        for candidate in candidates {
            box.set(nil)
            let client = APIClient(baseURL: candidate, session: session)
            do {
                let info = try await client.serverInfo()
                return Result(info: info, observedFingerprint: candidate.scheme == "https" ? box.get() : nil, baseURL: candidate)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private final class FingerprintBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        func set(_ v: String?) { lock.lock(); value = v; lock.unlock() }
        func get() -> String? { lock.lock(); defer { lock.unlock() }; return value }
    }
}
