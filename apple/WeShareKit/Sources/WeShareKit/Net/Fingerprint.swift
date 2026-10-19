import CryptoKit
import Foundation
import Security

/// Helpers for the certificate SHA-256 fingerprint the server prints at
/// startup and exposes via `/server-info` (`AA:BB:...`) and Bonjour TXT `fp`
/// (lowercase hex, no separators).
public enum Fingerprint {
    /// Lowercase hex with no separators; the canonical comparison form.
    public static func normalize(_ s: String) -> String {
        s.lowercased().filter { $0.isHexDigit }
    }

    /// `AA:BB:CC...` for showing to users.
    public static func display(_ s: String) -> String {
        let hex = normalize(s).uppercased()
        var out: [String] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            out.append(String(hex[i..<j]))
            i = j
        }
        return out.joined(separator: ":")
    }

    public static func matches(_ a: String, _ b: String) -> Bool {
        let na = normalize(a), nb = normalize(b)
        return !na.isEmpty && na == nb
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Fingerprint of the leaf certificate in a server trust, if any.
    public static func leaf(of trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else { return nil }
        let der = SecCertificateCopyData(leaf) as Data
        return sha256Hex(of: der)
    }
}
