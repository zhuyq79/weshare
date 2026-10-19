import Foundation
import XCTest
@testable import WeShareKit

final class FilenameRulesTests: XCTestCase {
    func testRejectsWindowsIllegalNames() {
        XCTAssertEqual(FilenameRules.validate("a:b.jpg"), .illegalCharacter(":"))
        XCTAssertEqual(FilenameRules.validate("CON.txt"), .reservedName("CON.txt"))
        XCTAssertEqual(FilenameRules.validate("nul"), .reservedName("nul"))
        XCTAssertEqual(FilenameRules.validate("name."), .trailingDotOrSpace)
        XCTAssertEqual(FilenameRules.validate("x<y.png"), .illegalCharacter("<"))
        XCTAssertEqual(FilenameRules.validate("a/b.jpg"), .pathSeparator)
        XCTAssertEqual(FilenameRules.validate(".."), .empty)
        XCTAssertEqual(FilenameRules.validate(""), .empty)
        XCTAssertEqual(FilenameRules.validate(".uploads"), .reserved)
        XCTAssertEqual(FilenameRules.validate(String(repeating: "a", count: 201)), .tooLong)
    }

    func testAcceptsNormalNames() {
        XCTAssertNil(FilenameRules.validate("IMG_1234.HEIC"))
        XCTAssertNil(FilenameRules.validate("clip (1).mov"))
        XCTAssertNil(FilenameRules.validate("照片.jpg"))
        XCTAssertNil(FilenameRules.validate("console.log"))  // only exact stem CON is reserved
    }

    func testSanitize() {
        XCTAssertEqual(FilenameRules.sanitized("a:b/c.jpg"), "a_b-c.jpg")
        XCTAssertEqual(FilenameRules.sanitized("name. "), "name")
        XCTAssertEqual(FilenameRules.sanitized("CON.txt"), "file.txt")
        XCTAssertNil(FilenameRules.validate(FilenameRules.sanitized("<<<>>>.mov")))
    }
}

final class FingerprintTests: XCTestCase {
    func testNormalizeAndDisplay() {
        let shown = "AE:9C:0D:71:01:5E"
        XCTAssertEqual(Fingerprint.normalize(shown), "ae9c0d71015e")
        XCTAssertEqual(Fingerprint.display("ae9c0d71015e"), shown)
        XCTAssertTrue(Fingerprint.matches(shown, "ae9c 0d71 015e"))
        XCTAssertFalse(Fingerprint.matches("", ""))
        XCTAssertFalse(Fingerprint.matches(shown, "ae9c0d71015f"))
    }

    func testSHA256() {
        XCTAssertEqual(Fingerprint.sha256Hex(of: Data("hello".utf8)),
                       "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
    }
}

final class PartMathTests: XCTestCase {
    func testTotalPartsAndRanges() {
        let chunk = 1024
        XCTAssertEqual(Uploader.totalParts(totalSize: 0, chunkSize: chunk), 0)
        XCTAssertEqual(Uploader.totalParts(totalSize: 1, chunkSize: chunk), 1)
        XCTAssertEqual(Uploader.totalParts(totalSize: 1024, chunkSize: chunk), 1)
        XCTAssertEqual(Uploader.totalParts(totalSize: 1025, chunkSize: chunk), 2)
        XCTAssertEqual(Uploader.totalParts(totalSize: 5 * 1024 + 12, chunkSize: chunk), 6)
        XCTAssertEqual(Uploader.partRange(part: 1, chunkSize: chunk, totalSize: 5 * 1024 + 12), 0..<1024)
        XCTAssertEqual(Uploader.partRange(part: 6, chunkSize: chunk, totalSize: 5 * 1024 + 12), 5120..<5132)
    }
}

final class ModelDecodingTests: XCTestCase {
    func testDecodesServerShapes() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        let listing = """
        {"path":"/photos","can_write":true,"entries":[
          {"name":"a.heic","path":"/photos/a.heic","type":"image","size":123,"modified":"2024-05-01T12:00:00Z","mime_type":"image/heic"},
          {"name":"sub","path":"/photos/sub","type":"directory","size":null,"modified":"2024-05-01T12:00:00Z","mime_type":null}]}
        """
        let l = try decoder.decode(DirectoryListing.self, from: Data(listing.utf8))
        XCTAssertEqual(l.entries.count, 2)
        XCTAssertEqual(l.entries[0].type, .image)
        XCTAssertEqual(l.entries[0].modifiedDate?.timeIntervalSince1970, 1714564800)
        XCTAssertTrue(l.entries[1].isDirectory)
        XCTAssertNil(l.entries[1].size)

        let initJSON = """
        {"upload_id":null,"chunk_size":1048576,"total_parts":0,"unknown_size":false,"max_parallel_parts":6,
         "expires_at":"2024-05-02T12:00:00Z","skipped":true,"path":"/photos/a.heic"}
        """
        let i = try decoder.decode(UploadInitResponse.self, from: Data(initJSON.utf8))
        XCTAssertTrue(i.skipped)
        XCTAssertNil(i.uploadId)

        let tokenJSON = """
        {"access_token":"x","token_type":"bearer","expires_in":86400,"refresh_token":"r","username":"alice","is_admin":false}
        """
        let t = try decoder.decode(TokenResponse.self, from: Data(tokenJSON.utf8))
        XCTAssertEqual(t.refreshToken, "r")

        let info = """
        {"name":"Home Fileshare","version":"1.1.0","api_version":"1.1","https":true,
         "cert_fingerprint_sha256":"AE:9C","chunk_size":8388608,"min_chunk_size":1048576,"max_parallel_parts":6,
         "thumbnail_sizes":[256,512],"api_features":["thumbnails"]}
        """
        let s = try decoder.decode(ServerInfo.self, from: Data(info.utf8))
        XCTAssertEqual(s.certFingerprintSha256, "AE:9C")
    }

    func testErrorDetailParsing() {
        XCTAssertEqual(APIClient.detail(from: Data(#"{"detail":"Nope"}"#.utf8), status: 400), "Nope")
        XCTAssertEqual(APIClient.detail(from: Data(#"{"detail":[{"msg":"a"},{"msg":"b"}]}"#.utf8), status: 422), "a, b")
        XCTAssertEqual(APIClient.detail(from: Data(), status: 404), HTTPURLResponse.localizedString(forStatusCode: 404))
    }
}
