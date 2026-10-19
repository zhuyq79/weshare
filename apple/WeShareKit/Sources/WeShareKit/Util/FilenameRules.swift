import Foundation

/// Client-side mirror of server/names.py so a bad name is caught before any
/// bytes are sent. The server stores on NTFS.
public enum FilenameRules {
    public static let maxLength = 200

    public enum Violation: Error, LocalizedError, Equatable {
        case empty
        case pathSeparator
        case illegalCharacter(Character)
        case trailingDotOrSpace
        case reservedName(String)
        case tooLong
        case reserved

        public var errorDescription: String? {
            switch self {
            case .empty: return "Name is empty"
            case .pathSeparator: return "Name must not contain / or \\"
            case .illegalCharacter(let c): return "Character '\(c)' is not allowed on Windows"
            case .trailingDotOrSpace: return "Name must not end with a dot or space"
            case .reservedName(let n): return "'\(n)' is a reserved name on Windows"
            case .tooLong: return "Name is longer than \(maxLength) characters"
            case .reserved: return "Reserved name"
            }
        }
    }

    private static let illegal: Set<Character> = ["<", ">", ":", "\"", "|", "?", "*"]
    private static let reservedNames: Set<String> = {
        var s: Set<String> = ["CON", "PRN", "AUX", "NUL"]
        for i in 1...9 { s.insert("COM\(i)"); s.insert("LPT\(i)") }
        return s
    }()
    private static let reservedDirs: Set<String> = [".uploads", ".thumbs"]

    public static func validate(_ raw: String) -> Violation? {
        let name = raw.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces)
        if name.isEmpty || name == "." || name == ".." { return .empty }
        if name.contains("/") || name.contains("\\") { return .pathSeparator }
        for ch in name {
            if illegal.contains(ch) { return .illegalCharacter(ch) }
            if let scalar = ch.unicodeScalars.first, scalar.value < 0x20 || scalar.value == 0x7f {
                return .illegalCharacter(ch)
            }
        }
        if let last = name.last, last == "." || last == " " { return .trailingDotOrSpace }
        let stem = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? name
        if reservedNames.contains(stem.uppercased()) { return .reservedName(name) }
        if name.count > maxLength { return .tooLong }
        if reservedDirs.contains(name) { return .reserved }
        return nil
    }

    public static func isValid(_ name: String) -> Bool { validate(name) == nil }

    /// Best-effort repair for names coming from Photos or Finder.
    public static func sanitized(_ raw: String, fallback: String = "file") -> String {
        var s = raw.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
        s = String(s.map { illegal.contains($0) ? "_" : $0 })
        s = s.filter { ch in
            guard let v = ch.unicodeScalars.first?.value else { return true }
            return v >= 0x20 && v != 0x7f
        }
        while let last = s.last, last == "." || last == " " { s.removeLast() }
        if s.count > maxLength { s = String(s.prefix(maxLength)) }
        if validate(s) != nil {
            let ext = (s as NSString).pathExtension
            s = ext.isEmpty ? fallback : "\(fallback).\(ext)"
        }
        return s
    }
}
