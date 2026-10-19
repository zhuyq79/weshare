import Foundation
import Security

/// Minimal generic-password Keychain wrapper.
public enum Keychain {
    public static var service = "com.weshare.client"

    public enum KeychainError: Error, LocalizedError {
        case status(OSStatus)
        public var errorDescription: String? {
            if case .status(let s) = self {
                return (SecCopyErrorMessageString(s, nil) as String?) ?? "Keychain error \(s)"
            }
            return nil
        }
    }

    private static func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public static func set(_ data: Data, account: String) throws {
        var query = baseQuery(account)
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            query.merge(attrs) { $1 }
            status = SecItemAdd(query as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    public static func get(account: String) -> Data? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess else { return nil }
        return out as? Data
    }

    public static func delete(account: String) {
        SecItemDelete(baseQuery(account) as CFDictionary)
    }
}

/// Where `AuthSession` keeps tokens. Keychain in the app, memory in tests.
public protocol TokenStorage: AnyObject {
    func load(key: String) -> Data?
    func save(_ data: Data, key: String) throws
    func remove(key: String)
}

public final class KeychainTokenStorage: TokenStorage {
    public init() {}
    public func load(key: String) -> Data? { Keychain.get(account: key) }
    public func save(_ data: Data, key: String) throws { try Keychain.set(data, account: key) }
    public func remove(key: String) { Keychain.delete(account: key) }
}

public final class InMemoryTokenStorage: TokenStorage, @unchecked Sendable {
    private var store: [String: Data] = [:]
    private let lock = NSLock()
    public init() {}
    public func load(key: String) -> Data? { lock.lock(); defer { lock.unlock() }; return store[key] }
    public func save(_ data: Data, key: String) throws { lock.lock(); store[key] = data; lock.unlock() }
    public func remove(key: String) { lock.lock(); store[key] = nil; lock.unlock() }
}
