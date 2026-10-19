import Foundation

// Codable mirrors of server/schemas.py. JSON keys are snake_case; the
// APIClient decoder uses .convertFromSnakeCase so property names are camelCase.

public struct TokenResponse: Codable, Equatable, Sendable {
    public var accessToken: String
    public var tokenType: String
    public var expiresIn: Int
    public var refreshToken: String?
    public var username: String
    public var isAdmin: Bool
}

public struct RootInfo: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var logicalPath: String
    public var canRead: Bool
    public var canWrite: Bool
    public var id: String { logicalPath }
}

public struct MeResponse: Codable, Equatable, Sendable {
    public var id: Int
    public var username: String
    public var isAdmin: Bool
    public var roots: [RootInfo]
}

public enum EntryType: String, Codable, Sendable {
    case file, directory, image, video
}

public struct FileEntry: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var name: String
    public var path: String
    public var type: EntryType
    public var size: Int64?
    public var modified: String
    public var mimeType: String?

    public var id: String { path }
    public var isDirectory: Bool { type == .directory }
    public var isMedia: Bool { type == .image || type == .video }

    public var modifiedDate: Date? { ISO8601.parse(modified) }

    public init(name: String, path: String, type: EntryType, size: Int64?, modified: String, mimeType: String?) {
        self.name = name
        self.path = path
        self.type = type
        self.size = size
        self.modified = modified
        self.mimeType = mimeType
    }
}

public struct DirectoryListing: Codable, Equatable, Sendable {
    public var path: String
    public var entries: [FileEntry]
    public var canWrite: Bool
}

public struct StatResponse: Codable, Equatable, Sendable {
    public var name: String
    public var path: String
    public var type: EntryType
    public var size: Int64?
    public var modified: String
    public var mimeType: String?
    public var sha256: String?
}

public struct MoveResponse: Codable, Equatable, Sendable {
    public var path: String
    public var name: String
}

public struct MkdirResponse: Codable, Equatable, Sendable {
    public var path: String
    public var created: Bool
}

public struct UploadResult: Codable, Equatable, Sendable {
    public var path: String
    public var size: Int64
    public var name: String
    public var sha256: String?
}

public struct OkResponse: Codable, Equatable, Sendable {
    public var ok: Bool
}

public enum IfExists: String, Codable, Sendable, CaseIterable {
    case rename, skip, replace
}

public struct InitiateUploadRequest: Codable, Equatable, Sendable {
    public var path: String
    public var filename: String
    public var totalSize: Int64
    public var chunkSize: Int?
    public var ifExists: IfExists

    public init(path: String, filename: String, totalSize: Int64, chunkSize: Int? = nil, ifExists: IfExists = .rename) {
        self.path = path
        self.filename = filename
        self.totalSize = totalSize
        self.chunkSize = chunkSize
        self.ifExists = ifExists
    }
}

public struct UploadInitResponse: Codable, Equatable, Sendable {
    public var uploadId: String?
    public var chunkSize: Int
    public var totalParts: Int
    public var unknownSize: Bool
    public var maxParallelParts: Int
    public var expiresAt: String
    public var skipped: Bool
    public var path: String?
}

public struct UploadStatusResponse: Codable, Equatable, Sendable {
    public var uploadId: String
    public var filename: String
    public var totalSize: Int64
    public var chunkSize: Int
    public var totalParts: Int
    public var partsReceived: [Int]
    public var status: String
    public var expiresAt: String
}

public struct PartResponse: Codable, Equatable, Sendable {
    public var partNumber: Int
    public var partsReceived: [Int]
    public var complete: Bool
}

public struct CompleteUploadRequest: Codable, Equatable, Sendable {
    public var finalParts: Int?
    public var sha256: String?
}

public struct ServerInfo: Codable, Equatable, Sendable {
    public var name: String
    public var version: String
    public var apiVersion: String
    public var https: Bool
    public var certFingerprintSha256: String?
    public var chunkSize: Int
    public var minChunkSize: Int
    public var maxParallelParts: Int
    public var thumbnailSizes: [Int]
    public var apiFeatures: [String]
}

struct APIErrorBody: Decodable {
    // FastAPI returns either a string or a list of validation errors.
    var detail: Detail?

    enum Detail: Decodable {
        case message(String)
        case validation([ValidationItem])

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self) {
                self = .message(s)
            } else {
                self = .validation(try c.decode([ValidationItem].self))
            }
        }

        var text: String {
            switch self {
            case .message(let s): return s
            case .validation(let items): return items.map(\.msg).joined(separator: ", ")
            }
        }
    }

    struct ValidationItem: Decodable {
        var msg: String
    }
}

public enum ISO8601 {
    private static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public static func parse(_ s: String) -> Date? {
        plain.date(from: s) ?? withFraction.date(from: s)
    }
}
