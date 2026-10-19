import CryptoKit
import Foundation
@testable import WeShareKit

/// URLProtocol that routes every request to an in-memory fake of the
/// server API. Enough of the real behaviour (part validation, session
/// state, sha256 check, refresh rotation) to exercise the kit end to end.
final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var server = FakeServer()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var req = request
        // URLSession moves the body into a stream for URLProtocol; read it back.
        if req.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            let bufSize = 64 * 1024
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
            defer { buf.deallocate() }
            while stream.hasBytesAvailable {
                let n = stream.read(buf, maxLength: bufSize)
                if n <= 0 { break }
                data.append(buf, count: n)
            }
            stream.close()
            req.httpBody = data
        }
        // Run the fake server off the loader queue so concurrent requests
        // really overlap (URLSession serializes startLoading calls).
        let server = Self.server
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (status, body) = server.handle(req)
            guard let self, !self.stopped.value else { return }
            let response = HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    private let stopped = AtomicFlag()
    override func stopLoading() { stopped.set() }

    final class AtomicFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var v = false
        var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
        func set() { lock.lock(); v = true; lock.unlock() }
    }
}

final class FakeServer: @unchecked Sendable {
    struct Session {
        var filename: String
        var totalSize: Int64
        var chunkSize: Int
        var totalParts: Int
        var parts: [Int: Data] = [:]
        var status = "active"
    }

    let lock = NSLock()
    var chunkSize = 1024 * 1024
    var minChunk = 64 * 1024
    var maxParallel = 6
    var sessions: [String: Session] = [:]
    var files: [String: Data] = [:]
    var validAccess: Set<String> = ["access-1"]
    var validRefresh: Set<String> = ["refresh-1"]
    var tokenCounter = 1
    var refreshCalls = 0
    var requestLog: [String] = []
    var maxConcurrentParts = 0
    var currentParts = 0
    /// Artificial delay for part uploads so parallelism is observable.
    var partDelay: TimeInterval = 0.05

    private func json(_ obj: Any, _ status: Int = 200) -> (Int, Data) {
        (status, try! JSONSerialization.data(withJSONObject: obj))
    }

    private func error(_ status: Int, _ detail: String) -> (Int, Data) {
        json(["detail": detail], status)
    }

    func handle(_ req: URLRequest) -> (Int, Data) {
        let url = req.url!
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let path = comps.path.replacingOccurrences(of: "/api/v1", with: "")
        let query = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let method = req.httpMethod ?? "GET"
        let body = req.httpBody ?? Data()
        let bodyJSON = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]

        lock.lock()
        requestLog.append("\(method) \(path)")
        lock.unlock()

        if path == "/server-info" {
            return json(["name": "Fake", "version": "1.1.0", "api_version": "1.1", "https": false,
                         "cert_fingerprint_sha256": NSNull(), "chunk_size": chunkSize, "min_chunk_size": minChunk,
                         "max_parallel_parts": maxParallel, "thumbnail_sizes": [256, 512], "api_features": ["thumbnails"]])
        }
        if path == "/auth/login" {
            guard bodyJSON["username"] as? String == "alice", bodyJSON["password"] as? String == "secret" else {
                return error(401, "Invalid username or password")
            }
            return json(tokenResponse())
        }
        if path == "/auth/refresh" {
            lock.lock(); defer { lock.unlock() }
            refreshCalls += 1
            guard let t = bodyJSON["refresh_token"] as? String, validRefresh.contains(t) else {
                return error(401, "Invalid refresh token")
            }
            validRefresh.remove(t)
            return json(tokenResponseLocked())
        }

        // Everything below needs a valid bearer token.
        let authHeader = req.value(forHTTPHeaderField: "Authorization") ?? ""
        let token = authHeader.replacingOccurrences(of: "Bearer ", with: "")
        lock.lock()
        let ok = validAccess.contains(token)
        lock.unlock()
        guard ok else { return error(401, "Invalid or expired token") }

        switch (method, path) {
        case ("GET", "/auth/me"):
            return json(["id": 1, "username": "alice", "is_admin": false,
                         "roots": [["logical_path": "/alice", "can_read": true, "can_write": true]]])
        case ("GET", "/files"):
            let entries: [[String: Any]] = files.keys.sorted().map { p in
                ["name": (p as NSString).lastPathComponent, "path": p, "type": "file", "size": files[p]!.count,
                 "modified": "2024-05-01T12:00:00Z", "mime_type": "application/octet-stream"]
            }
            return json(["path": query["path"] ?? "/", "entries": entries, "can_write": true])
        case ("POST", "/files/upload"):
            // Parse the multipart body just enough to get the file bytes.
            guard let ct = req.value(forHTTPHeaderField: "Content-Type"), let b = ct.components(separatedBy: "boundary=").last else {
                return error(400, "bad multipart")
            }
            let marker = Data("\r\n\r\n".utf8)
            guard let headerEnd = body.range(of: marker) else { return error(400, "bad multipart") }
            let closing = Data("\r\n--\(b)--".utf8)
            guard let end = body.range(of: closing, options: .backwards) else { return error(400, "bad multipart") }
            let fileData = body[headerEnd.upperBound..<end.lowerBound]
            let name = "simple.bin"
            let dir = query["path"] ?? "/"
            let logical = "\(dir)/\(name)".replacingOccurrences(of: "//", with: "/")
            lock.lock(); files[logical] = Data(fileData); lock.unlock()
            return json(["path": logical, "size": fileData.count, "name": name])
        case ("POST", "/files/uploads"):
            let total = (bodyJSON["total_size"] as? NSNumber)?.int64Value ?? 0
            var cs = chunkSize
            if let requested = (bodyJSON["chunk_size"] as? NSNumber)?.intValue {
                cs = max(minChunk, min(chunkSize, requested))
            }
            let filename = bodyJSON["filename"] as? String ?? "file"
            let dir = bodyJSON["path"] as? String ?? "/"
            let logical = "\(dir)/\(filename)".replacingOccurrences(of: "//", with: "/")
            if bodyJSON["if_exists"] as? String == "skip", files[logical] != nil {
                return json(["upload_id": NSNull(), "chunk_size": cs, "total_parts": 0, "unknown_size": false,
                             "max_parallel_parts": maxParallel, "expires_at": "2099-01-01T00:00:00Z", "skipped": true, "path": logical])
            }
            let parts = total <= 0 ? 0 : Int((total + Int64(cs) - 1) / Int64(cs))
            let id = UUID().uuidString
            lock.lock()
            sessions[id] = Session(filename: filename, totalSize: total, chunkSize: cs, totalParts: parts)
            lock.unlock()
            return json(["upload_id": id, "chunk_size": cs, "total_parts": parts, "unknown_size": parts == 0,
                         "max_parallel_parts": maxParallel, "expires_at": "2099-01-01T00:00:00Z", "skipped": false, "path": NSNull()])
        default:
            break
        }

        if path.hasPrefix("/files/uploads/") {
            let rest = path.dropFirst("/files/uploads/".count).split(separator: "/").map(String.init)
            let id = rest[0]
            lock.lock()
            guard var s = sessions[id] else { lock.unlock(); return error(404, "Upload session not found") }
            lock.unlock()
            if s.status != "active" { return error(410, "Upload session is \(s.status)") }

            if rest.count == 1 && method == "GET" {
                return json(["upload_id": id, "filename": s.filename, "total_size": s.totalSize, "chunk_size": s.chunkSize,
                             "total_parts": s.totalParts, "parts_received": s.parts.keys.sorted(), "status": s.status,
                             "expires_at": "2099-01-01T00:00:00Z"])
            }
            if rest.count == 1 && method == "DELETE" {
                lock.lock(); s.status = "aborted"; sessions[id] = s; lock.unlock()
                return json(["ok": true])
            }
            if rest.count == 3 && rest[1] == "parts" && method == "PUT" {
                let n = Int(rest[2]) ?? 0
                guard n >= 1 && n <= s.totalParts else { return error(400, "Invalid part number") }
                let expected = n < s.totalParts ? s.chunkSize : Int(s.totalSize - Int64(s.totalParts - 1) * Int64(s.chunkSize))
                guard body.count == expected else { return error(400, "Part \(n) size mismatch: expected \(expected), got \(body.count)") }
                lock.lock()
                currentParts += 1
                maxConcurrentParts = max(maxConcurrentParts, currentParts)
                lock.unlock()
                Thread.sleep(forTimeInterval: partDelay)
                lock.lock()
                currentParts -= 1
                s = sessions[id]!
                s.parts[n] = body
                sessions[id] = s
                let received = s.parts.keys.sorted()
                lock.unlock()
                return json(["part_number": n, "parts_received": received, "complete": received.count == s.totalParts])
            }
            if rest.count == 2 && rest[1] == "complete" && method == "POST" {
                lock.lock(); s = sessions[id]!; lock.unlock()
                let missing = (1...max(1, s.totalParts)).filter { s.parts[$0] == nil }
                guard missing.isEmpty else { return error(400, "Missing parts: \(missing)") }
                var merged = Data()
                for n in 1...s.totalParts { merged.append(s.parts[n]!) }
                let digest = SHA256.hash(data: merged).map { String(format: "%02x", $0) }.joined()
                if let want = bodyJSON["sha256"] as? String, want.lowercased() != digest {
                    return error(400, "Checksum mismatch")
                }
                lock.lock()
                s.status = "completed"
                sessions[id] = s
                files["/alice/\(s.filename)"] = merged
                lock.unlock()
                return json(["path": "/alice/\(s.filename)", "size": merged.count, "name": s.filename, "sha256": digest])
            }
        }
        return error(404, "Not Found")
    }

    private func tokenResponse() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return tokenResponseLocked()
    }

    private func tokenResponseLocked() -> [String: Any] {
        tokenCounter += 1
        let access = "access-\(tokenCounter)"
        let refresh = "refresh-\(tokenCounter)"
        validAccess.insert(access)
        validRefresh.insert(refresh)
        return ["access_token": access, "token_type": "bearer", "expires_in": 3600,
                "refresh_token": refresh, "username": "alice", "is_admin": false]
    }

    func expireAccessTokens() {
        lock.lock(); validAccess.removeAll(); lock.unlock()
    }
}

enum TestSupport {
    static func makeClient(server: FakeServer = FakeServer()) -> (APIClient, FakeServer) {
        MockURLProtocol.server = server
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        return (APIClient(baseURL: URL(string: "http://fake.local:8443")!, session: session), server)
    }

    static func tempFile(size: Int, seed: UInt8 = 7) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("weshare-test-\(UUID().uuidString).bin")
        var data = Data(count: size)
        data.withUnsafeMutableBytes { buf in
            var x = UInt32(seed) &+ 1
            for i in 0..<buf.count {
                x = x &* 1664525 &+ 1013904223
                buf[i] = UInt8(truncatingIfNeeded: x >> 24)
            }
        }
        try data.write(to: url)
        return url
    }
}
