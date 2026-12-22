import Foundation
import Security

/// Keychain wrapper for tokens. Service `com.diam0ndnex.nexaihub`,
/// account = connection id. Never store the token in UserDefaults or logs.
enum KeychainStore {
    static let service = "com.diam0ndnex.nexaihub"

    private static let lock = NSLock()
    private static var memory: [String: String] = [:]

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    @discardableResult
    static func save(_ value: String, account: String) -> Bool {
        delete(account: account) // avoid errSecDuplicateItem
        var query = baseQuery(account: account)
        query[kSecValueData as String] = Data(value.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status != errSecSuccess else { return true }
        // A build signed without keychain access. Keep the token for this
        // run, so the app works, and say why it asks for a PIN next time.
        lock.withLock { memory[account] = value }
        ActivityLog.shared.log("keychain refused the token (\(status)), it is kept until the app closes",
                               level: "err")
        return false
    }

    static func read(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return lock.withLock { memory[account] }
        }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func delete(account: String) -> Bool {
        lock.withLock { memory[account] = nil }
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}