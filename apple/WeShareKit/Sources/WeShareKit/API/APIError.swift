import Foundation

public enum APIError: Error, LocalizedError, Equatable {
    /// Server answered with a non-2xx status. `detail` is the server's message.
    case http(status: Int, detail: String)
    /// Networking failure (no connection, TLS pinning rejection, timeout...).
    case transport(String)
    /// Response body could not be decoded.
    case decoding(String)
    /// A request that needs a token was made without being signed in.
    case notAuthenticated
    /// The response was not an HTTP response at all.
    case invalidResponse

    public var status: Int? {
        if case .http(let s, _) = self { return s }
        return nil
    }

    public var errorDescription: String? {
        switch self {
        case .http(let status, let detail):
            return detail.isEmpty ? "Server error (HTTP \(status))" : detail
        case .transport(let msg):
            return msg
        case .decoding(let msg):
            return "Unexpected server response: \(msg)"
        case .notAuthenticated:
            return "Not signed in"
        case .invalidResponse:
            return "Invalid response from server"
        }
    }
}
