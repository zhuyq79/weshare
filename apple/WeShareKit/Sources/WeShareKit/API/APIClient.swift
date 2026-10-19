import Foundation

/// Supplies bearer tokens to `APIClient` and refreshes them after a 401.
/// Implemented by `AuthSession`.
public protocol APIAuthProvider: AnyObject {
    func currentAccessToken() async -> String?
    /// Return a fresh access token, or throw if the user must sign in again.
    func refreshAccessToken() async throws -> String
}

/// Thin async wrapper over the server's REST API (see docs/openapi.yaml).
public final class APIClient: @unchecked Sendable {
    public let baseURL: URL
    public let session: URLSession
    public weak var auth: APIAuthProvider?

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }()

    /// `baseURL` is the server origin, e.g. `https://192.168.1.20:8443`.
    /// When `fingerprint` is given, TLS is pinned to that certificate.
    public convenience init(baseURL: URL, fingerprint: String?) {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60 * 6
        config.waitsForConnectivity = false
        let delegate = PinnedSessionDelegate(mode: fingerprint.map { .pin(fingerprint: $0) } ?? .systemDefault)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        self.init(baseURL: baseURL, session: session)
    }

    public init(baseURL: URL, session: URLSession) {
        self.baseURL = baseURL
        self.session = session
    }

    // MARK: - Discovery / auth (no token)

    public func serverInfo() async throws -> ServerInfo {
        try await send(request("GET", "server-info"), authenticated: false)
    }

    public func login(username: String, password: String) async throws -> TokenResponse {
        try await send(request("POST", "auth/login", json: ["username": username, "password": password]), authenticated: false)
    }

    public func refresh(refreshToken: String) async throws -> TokenResponse {
        try await send(request("POST", "auth/refresh", json: ["refresh_token": refreshToken]), authenticated: false)
    }

    public func logout(refreshToken: String?) async throws {
        let body: [String: String?] = ["refresh_token": refreshToken]
        let _: OkResponse = try await send(request("POST", "auth/logout", json: body))
    }

    public func me() async throws -> MeResponse {
        try await send(request("GET", "auth/me"))
    }

    // MARK: - Files

    public func list(path: String) async throws -> DirectoryListing {
        try await send(request("GET", "files", query: [("path", path)]))
    }

    public func stat(path: String, hash: Bool = false) async throws -> StatResponse {
        try await send(request("GET", "files/stat", query: [("path", path), ("hash", hash ? "1" : "0")]))
    }

    public func mkdir(path: String) async throws -> MkdirResponse {
        try await send(request("POST", "files/mkdir", query: [("path", path)]))
    }

    public func move(src: String, dst: String) async throws -> MoveResponse {
        try await send(request("POST", "files/move", json: ["src": src, "dst": dst]))
    }

    public func delete(path: String) async throws {
        let _: OkResponse = try await send(request("DELETE", "files", query: [("path", path)]))
    }

    public func thumbnail(path: String, size: Int) async throws -> Data {
        try await sendData(request("GET", "files/thumbnail", query: [("path", path), ("size", String(size))]))
    }

    /// Authorized GET request for streaming a file (used by `Downloader`).
    public func downloadRequest(path: String) async throws -> URLRequest {
        var req = request("GET", "files/download", query: [("path", path)])
        try await attachToken(&req, required: true)
        return req
    }

    /// Single-request upload (multipart/form-data). Body is held in memory, so
    /// only use for files up to a chunk or so; `Uploader` picks the route.
    public func uploadSimple(directory: String, filename: String, data: Data, mimeType: String = "application/octet-stream") async throws -> UploadResult {
        let boundary = "weshare-\(UUID().uuidString)"
        var body = Data()
        body.append("--\(boundary)\r\n")
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename.replacingOccurrences(of: "\"", with: "_"))\"\r\n")
        body.append("Content-Type: \(mimeType)\r\n\r\n")
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n")
        var req = request("POST", "files/upload", query: [("path", directory)])
        req.httpBody = body
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        return try await send(req)
    }

    // MARK: - Multipart upload

    public func initiateUpload(_ body: InitiateUploadRequest) async throws -> UploadInitResponse {
        try await send(request("POST", "files/uploads", jsonEncodable: body))
    }

    public func uploadStatus(id: String) async throws -> UploadStatusResponse {
        try await send(request("GET", "files/uploads/\(id)"))
    }

    public func uploadPart(id: String, partNumber: Int, data: Data) async throws -> PartResponse {
        var req = request("PUT", "files/uploads/\(id)/parts/\(partNumber)")
        req.httpBody = data
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        return try await send(req)
    }

    public func completeUpload(id: String, finalParts: Int? = nil, sha256: String? = nil) async throws -> UploadResult {
        try await send(request("POST", "files/uploads/\(id)/complete", jsonEncodable: CompleteUploadRequest(finalParts: finalParts, sha256: sha256)))
    }

    public func abortUpload(id: String) async throws {
        let _: OkResponse = try await send(request("DELETE", "files/uploads/\(id)"))
    }

    // MARK: - Request plumbing

    func request(_ method: String, _ endpoint: String, query: [(String, String)] = []) -> URLRequest {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/v1/\(endpoint)"), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            comps.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(APIClient.userAgent, forHTTPHeaderField: "User-Agent")
        return req
    }

    func request<B: Encodable>(_ method: String, _ endpoint: String, jsonEncodable body: B) -> URLRequest {
        var req = request(method, endpoint)
        req.httpBody = try? encoder.encode(body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return req
    }

    func request(_ method: String, _ endpoint: String, json body: [String: String?]) -> URLRequest {
        var req = request(method, endpoint)
        let object: [String: Any] = body.mapValues { value -> Any in
            if let value { return value }
            return NSNull()
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: object)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return req
    }

    private func attachToken(_ req: inout URLRequest, required: Bool) async throws {
        if let token = await auth?.currentAccessToken() {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        } else if required {
            throw APIError.notAuthenticated
        }
    }

    func send<T: Decodable>(_ req: URLRequest, authenticated: Bool = true) async throws -> T {
        let data = try await sendData(req, authenticated: authenticated)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw APIError.decoding(String(describing: error))
        }
    }

    func sendData(_ req: URLRequest, authenticated: Bool = true) async throws -> Data {
        var req = req
        if authenticated { try await attachToken(&req, required: false) }
        var (data, response) = try await perform(req)
        if response.statusCode == 401, authenticated, let auth {
            // Token expired: refresh once and retry.
            let token = try await auth.refreshAccessToken()
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            (data, response) = try await perform(req)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw APIError.http(status: response.statusCode, detail: APIClient.detail(from: data, status: response.statusCode))
        }
        return data
    }

    private func perform(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
            return (data, http)
        } catch let e as APIError {
            throw e
        } catch {
            throw APIError.transport(APIClient.describe(error))
        }
    }

    static func detail(from data: Data, status: Int) -> String {
        if let body = try? JSONDecoder().decode(APIErrorBody.self, from: data), let d = body.detail {
            return d.text
        }
        return HTTPURLResponse.localizedString(forStatusCode: status)
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorServerCertificateUntrusted, NSURLErrorSecureConnectionFailed:
                return "Secure connection failed: the server's certificate does not match the one paired with this app."
            case NSURLErrorCancelled where ns.userInfo[NSURLErrorFailingURLStringErrorKey] != nil:
                // Pinning rejections surface as a cancelled challenge.
                return "Secure connection failed: the server's certificate does not match the one paired with this app."
            case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorTimedOut, NSURLErrorNotConnectedToInternet:
                return "Cannot reach the server. Make sure you are on the same network and it is running."
            default: break
            }
        }
        return ns.localizedDescription
    }

    static let userAgent: String = {
        #if os(iOS)
        let platform = "iOS"
        #else
        let platform = "macOS"
        #endif
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        return "WeShare/\(v) (\(platform))"
    }()
}

private extension Data {
    mutating func append(_ s: String) {
        append(s.data(using: .utf8)!)
    }
}
