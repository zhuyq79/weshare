import Foundation
import XCTest
@testable import WeShareKit

@MainActor
final class AuthSessionTests: XCTestCase {
    func testSignInRestoreAndRefreshSingleFlight() async throws {
        let (client, server) = TestSupport.makeClient()
        let record = ServerRecord(name: "Fake", baseURL: client.baseURL, fingerprint: nil)
        let storage = InMemoryTokenStorage()
        let session = AuthSession(server: record, client: client, storage: storage)

        try await session.signIn(username: "alice", password: "secret")
        XCTAssertTrue(session.isSignedIn)
        XCTAssertEqual(session.username, "alice")

        // A second session restores from storage without a network call.
        let restored = AuthSession(server: record, client: client, storage: storage)
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.tokens, session.tokens)

        // Expire tokens server-side: concurrent requests must trigger exactly one refresh.
        server.expireAccessTokens()
        async let a = client.me()
        async let b = client.me()
        async let c = client.list(path: "/alice")
        _ = try await (a, b, c)
        XCTAssertEqual(server.refreshCalls, 1)
        XCTAssertTrue(session.isSignedIn)

        // Refresh token was rotated: the old one is dead.
        let oldRefresh = "refresh-2"
        XCTAssertFalse(server.validRefresh.contains(oldRefresh))

        // Bad password surfaces as a 401 APIError.
        do {
            try await session.signIn(username: "alice", password: "wrong")
            XCTFail("expected failure")
        } catch let e as APIError {
            XCTAssertEqual(e.status, 401)
        }
    }

    func testRefreshFailureSignsOut() async throws {
        let (client, server) = TestSupport.makeClient()
        let record = ServerRecord(name: "Fake", baseURL: client.baseURL, fingerprint: nil)
        let session = AuthSession(server: record, client: client, storage: InMemoryTokenStorage())
        try await session.signIn(username: "alice", password: "secret")
        server.expireAccessTokens()
        server.validRefresh.removeAll()
        do {
            _ = try await client.me()
            XCTFail("expected failure")
        } catch let e as APIError {
            XCTAssertEqual(e, .notAuthenticated)
        }
        XCTAssertFalse(session.isSignedIn)
    }
}

final class UploaderTests: XCTestCase {
    private func signedInClient() async throws -> (APIClient, FakeServer, AuthSession) {
        let (client, server) = TestSupport.makeClient()
        let record = ServerRecord(name: "Fake", baseURL: client.baseURL, fingerprint: nil)
        let session = await AuthSession(server: record, client: client, storage: InMemoryTokenStorage())
        try await session.signIn(username: "alice", password: "secret")
        return (client, server, session)
    }

    func testMultipartParallelUploadWithChecksum() async throws {
        let (client, server, session) = try await signedInClient()
        defer { withExtendedLifetime(session) {} }
        server.chunkSize = 256 * 1024
        server.minChunk = 64 * 1024
        let file = try TestSupport.tempFile(size: 5 * 256 * 1024 + 777)
        defer { try? FileManager.default.removeItem(at: file) }

        var options = UploadOptions()
        options.chunkSize = 256 * 1024
        options.simpleThreshold = 1024
        options.maxParallel = 4

        let progressBox = ProgressBox()
        let outcome = try await Uploader(client: client).upload(fileURL: file, toDirectory: "/alice", options: options) { sent, total in
            progressBox.record(sent, total)
        }
        guard case .uploaded(let result) = outcome else { return XCTFail("expected upload") }
        XCTAssertEqual(result.size, Int64(5 * 256 * 1024 + 777))
        XCTAssertEqual(result.sha256, try Uploader.sha256(of: file))
        XCTAssertEqual(server.files[result.path], try Data(contentsOf: file))
        XCTAssertGreaterThan(server.maxConcurrentParts, 1, "parts should upload in parallel")
        XCTAssertEqual(progressBox.last, Int64(5 * 256 * 1024 + 777))
        XCTAssertTrue(progressBox.monotonic)
    }

    func testChunkSizeIsClampedByServer() async throws {
        let (client, server, session) = try await signedInClient()
        defer { withExtendedLifetime(session) {} }
        server.chunkSize = 128 * 1024
        server.minChunk = 128 * 1024
        let file = try TestSupport.tempFile(size: 300 * 1024)
        defer { try? FileManager.default.removeItem(at: file) }
        var options = UploadOptions()
        options.chunkSize = 4 * 1024 * 1024  // bigger than the server allows
        options.simpleThreshold = 0
        _ = try await Uploader(client: client).upload(fileURL: file, toDirectory: "/alice", options: options)
        let parts = server.requestLog.filter { $0.contains("/parts/") }.count
        XCTAssertEqual(parts, 3)  // 300 KiB at 128 KiB chunks
    }

    func testSimpleRouteForSmallFiles() async throws {
        let (client, server, session) = try await signedInClient()
        defer { withExtendedLifetime(session) {} }
        let file = try TestSupport.tempFile(size: 2048)
        defer { try? FileManager.default.removeItem(at: file) }
        let outcome = try await Uploader(client: client).upload(fileURL: file, toDirectory: "/alice")
        guard case .uploaded(let r) = outcome else { return XCTFail() }
        XCTAssertEqual(r.size, 2048)
        XCTAssertTrue(server.requestLog.contains("POST /files/upload"))
        XCTAssertFalse(server.requestLog.contains("POST /files/uploads"))
    }

    func testSkipWhenExists() async throws {
        let (client, server, session) = try await signedInClient()
        defer { withExtendedLifetime(session) {} }
        server.files["/alice/dup.bin"] = Data([1, 2, 3])
        let file = try TestSupport.tempFile(size: 10_000)
        defer { try? FileManager.default.removeItem(at: file) }
        var options = UploadOptions()
        options.ifExists = .skip
        options.simpleThreshold = 0
        let outcome = try await Uploader(client: client).upload(fileURL: file, filename: "dup.bin", toDirectory: "/alice", options: options)
        XCTAssertEqual(outcome, .skipped(path: "/alice/dup.bin"))
        XCTAssertFalse(server.requestLog.contains { $0.contains("/parts/") })
    }

    func testResumeSkipsReceivedParts() async throws {
        let (client, server, session) = try await signedInClient()
        defer { withExtendedLifetime(session) {} }
        server.chunkSize = 64 * 1024
        server.minChunk = 64 * 1024
        let size = 4 * 64 * 1024
        let file = try TestSupport.tempFile(size: size)
        defer { try? FileManager.default.removeItem(at: file) }

        // Pretend an earlier attempt got parts 1 and 3 through.
        let initResp = try await client.initiateUpload(InitiateUploadRequest(path: "/alice", filename: "r.bin", totalSize: Int64(size)))
        let id = initResp.uploadId!
        for n in [1, 3] {
            let data = try Uploader.read(file, range: Uploader.partRange(part: n, chunkSize: 64 * 1024, totalSize: Int64(size)))
            _ = try await client.uploadPart(id: id, partNumber: n, data: data)
        }
        server.requestLog.removeAll()

        let outcome = try await Uploader(client: client).resume(uploadID: id, fileURL: file)
        guard case .uploaded(let r) = outcome else { return XCTFail() }
        XCTAssertEqual(server.files[r.path], try Data(contentsOf: file))
        let sentParts = server.requestLog.filter { $0.contains("/parts/") }.map { $0.split(separator: "/").last! }
        XCTAssertEqual(Set(sentParts), ["2", "4"])
    }

    func testRejectsBadFilenameBeforeNetwork() async throws {
        let (client, server, session) = try await signedInClient()
        defer { withExtendedLifetime(session) {} }
        let file = try TestSupport.tempFile(size: 10)
        defer { try? FileManager.default.removeItem(at: file) }
        server.requestLog.removeAll()
        do {
            _ = try await Uploader(client: client).upload(fileURL: file, filename: "bad:name.jpg", toDirectory: "/alice")
            XCTFail("expected failure")
        } catch let v as FilenameRules.Violation {
            XCTAssertEqual(v, .illegalCharacter(":"))
        }
        XCTAssertTrue(server.requestLog.isEmpty)
    }

    func testCancellationAbortsSession() async throws {
        let (client, server, session) = try await signedInClient()
        defer { withExtendedLifetime(session) {} }
        server.chunkSize = 64 * 1024
        server.minChunk = 64 * 1024
        server.partDelay = 0.3
        let file = try TestSupport.tempFile(size: 8 * 64 * 1024)
        defer { try? FileManager.default.removeItem(at: file) }
        var options = UploadOptions()
        options.simpleThreshold = 0
        options.chunkSize = 64 * 1024
        let task = Task {
            try await Uploader(client: client).upload(fileURL: file, toDirectory: "/alice", options: options)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch {
            // CancellationError or a transport error from the cancelled request.
        }
        // The uploader awaits the abort before rethrowing; give the fake
        // server's in-flight part handlers a moment to drain regardless.
        for _ in 0..<40 where !server.sessions.values.contains(where: { $0.status == "aborted" }) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(server.sessions.values.contains { $0.status == "aborted" })
        XCTAssertFalse(server.sessions.values.contains { $0.status == "completed" })
        // Let stray part requests finish before the next test swaps the fake server.
        try await Task.sleep(nanoseconds: 400_000_000)
    }

    private final class ProgressBox: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var last: Int64 = 0
        private(set) var monotonic = true
        func record(_ sent: Int64, _ total: Int64) {
            lock.lock(); defer { lock.unlock() }
            if sent < last { monotonic = false }
            last = sent
        }
    }
}

/// Runs against a live Python server when WESHARE_TEST_URL is set, e.g.
///   WESHARE_TEST_URL=http://127.0.0.1:8765 WESHARE_TEST_USER=admin WESHARE_TEST_PASS=changeme swift test
final class LiveServerTests: XCTestCase {
    func testEndToEnd() async throws {
        guard let urlString = ProcessInfo.processInfo.environment["WESHARE_TEST_URL"], let url = URL(string: urlString) else {
            throw XCTSkip("WESHARE_TEST_URL not set")
        }
        let user = ProcessInfo.processInfo.environment["WESHARE_TEST_USER"] ?? "admin"
        let pass = ProcessInfo.processInfo.environment["WESHARE_TEST_PASS"] ?? "changeme"

        let probe = try await PairingProbe.probe(url)
        XCTAssertTrue(probe.info.apiFeatures.contains("thumbnails"))

        let record = ServerRecord(name: "live", baseURL: probe.baseURL, fingerprint: probe.observedFingerprint)
        let client = APIClient(baseURL: record.baseURL, fingerprint: record.fingerprint)
        let session = await AuthSession(server: record, client: client, storage: InMemoryTokenStorage())
        try await session.signIn(username: user, password: pass)
        let roots = try await session.loadRoots()
        guard let root = roots.first(where: { $0.canWrite }) else { return XCTFail("no writable root") }

        let dir = root.logicalPath == "/" ? "/kit-e2e" : "\(root.logicalPath)/kit-e2e"
        _ = try await client.mkdir(path: dir)

        // Multipart with checksum, 2.5 chunks at the server minimum chunk size.
        let big = try TestSupport.tempFile(size: Int(Double(probe.info.minChunkSize) * 2.5))
        defer { try? FileManager.default.removeItem(at: big) }
        var options = UploadOptions()
        options.chunkSize = probe.info.minChunkSize
        options.simpleThreshold = 0
        let outcome = try await Uploader(client: client).upload(fileURL: big, filename: "big.bin", toDirectory: dir, options: options)
        guard case .uploaded(let result) = outcome else { return XCTFail() }
        XCTAssertEqual(result.sha256, try Uploader.sha256(of: big))

        // Simple upload of a tiny PNG, then thumbnail it.
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
        let small = try await client.uploadSimple(directory: dir, filename: "dot.png", data: png, mimeType: "image/png")
        let thumb = try await client.thumbnail(path: small.path, size: 256)
        XCTAssertGreaterThan(thumb.count, 100)

        let listing = try await client.list(path: dir)
        XCTAssertEqual(Set(listing.entries.map(\.name)), ["big.bin", "dot.png"])
        XCTAssertTrue(listing.entries.allSatisfy { $0.modifiedDate != nil })

        // Download and compare.
        let dl = FileManager.default.temporaryDirectory.appendingPathComponent("e2e-dl.bin")
        defer { try? FileManager.default.removeItem(at: dl) }
        try await Downloader(client: client).download(path: result.path, to: dl)
        XCTAssertEqual(try Data(contentsOf: dl), try Data(contentsOf: big))

        let moved = try await client.move(src: small.path, dst: "\(dir)/dot2.png")
        XCTAssertEqual(moved.name, "dot2.png")
        let st = try await client.stat(path: result.path, hash: true)
        XCTAssertEqual(st.sha256, result.sha256)

        try await client.delete(path: dir)
        await session.signOut()
    }

    func testPinningRejectsWrongFingerprint() async throws {
        guard let urlString = ProcessInfo.processInfo.environment["WESHARE_TEST_URL"], let url = URL(string: urlString) else {
            throw XCTSkip("WESHARE_TEST_URL not set")
        }
        let probe = try await PairingProbe.probe(url)
        guard probe.observedFingerprint != nil else { throw XCTSkip("server is not HTTPS") }

        let wrong = String(repeating: "ab", count: 32)
        let client = APIClient(baseURL: probe.baseURL, fingerprint: wrong)
        do {
            _ = try await client.serverInfo()
            XCTFail("connection should have been refused")
        } catch let e as APIError {
            guard case .transport = e else { return XCTFail("unexpected error \(e)") }
        }

        // And the right one works without any system trust for the self-signed cert.
        let good = APIClient(baseURL: probe.baseURL, fingerprint: probe.observedFingerprint)
        _ = try await good.serverInfo()
    }
}
