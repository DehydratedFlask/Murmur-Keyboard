import Foundation
import Security

/// Minimal Keychain wrapper for storing and retrieving API keys.
/// Items live in the app's default access group; no shared group is used, so
/// nothing here depends on a `keychain-access-groups` entitlement.
enum KeychainHelper {

    enum Lookup: Equatable {
        case found(String)
        case missing
        case failed(OSStatus)
    }

    /// Saves a string value to the Keychain for the given service key.
    /// Overwrites any existing value for that key.
    @discardableResult
    static func save(_ value: String, service: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }

        // Delete any existing item first
        deleteItem(service: service)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: service,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]

        let status = SecItemAdd(query as CFDictionary, nil)
        NotificationCenter.default.post(name: .murmurLocalPreferenceChanged, object: nil)
        return status == errSecSuccess
    }

    /// Loads a string value from the Keychain for the given service key.
    /// Returns nil if no value exists or the read fails.
    static func load(service: String) -> String? {
        if case .found(let value) = lookup(service: service) { return value }
        return nil
    }

    /// Like `load`, but tells a missing item apart from a failed read.
    static func lookup(service: String, synchronizable: Bool = false) -> Lookup {
        var query = baseQuery(service: service, synchronizable: synchronizable)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return .failed(status)
        }
        return .found(value)
    }

    /// Deletes the Keychain item for the given service key.
    @discardableResult
    static func delete(service: String) -> Bool {
        let deleted = deleteItem(service: service)
        NotificationCenter.default.post(name: .murmurLocalPreferenceChanged, object: nil)
        return deleted
    }

    @discardableResult
    private static func deleteItem(service: String) -> Bool {
        let status = SecItemDelete(baseQuery(service: service, synchronizable: false) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: - iCloud Keychain

    /// Stores a value in iCloud Keychain. Updating in place keeps other
    /// devices from briefly observing the item as deleted.
    @discardableResult
    static func saveSynchronizable(_ value: String, service: String) -> Bool {
        let data = Data(value.utf8)
        let query = baseQuery(service: service, synchronizable: true)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }

        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func deleteSynchronizable(service: String) -> Bool {
        let status = SecItemDelete(baseQuery(service: service, synchronizable: true) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private static func baseQuery(service: String, synchronizable: Bool) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: service,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!,
        ]
    }
}
