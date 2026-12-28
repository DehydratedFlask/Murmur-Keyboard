import Foundation

/// The device's current iCloud account.
struct CloudAccount {
    let token: NSObject & NSCoding

    init(_ token: NSObject & NSCoding) {
        self.token = token
    }

    init?(archived data: Data) {
        guard let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        unarchiver.requiresSecureCoding = false
        defer { unarchiver.finishDecoding() }
        guard let token = unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? NSObject & NSCoding else {
            return nil
        }
        self.token = token
    }

    func archived() -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false)
    }

    func isSame(as other: CloudAccount) -> Bool {
        token.isEqual(other.token)
    }
}

enum CloudStoreChange {
    case updated
    case quotaExceeded
}

/// iCloud storage for non-secret preferences.
@MainActor
protocol CloudPreferenceStore: AnyObject {
    /// The device's iCloud account, or nil when iCloud is unavailable.
    func account() -> CloudAccount?
    /// Flushes pending writes. Returns false when the store can't be reached.
    @discardableResult func synchronize() -> Bool
    func data(forKey key: String) -> Data?
    func set(_ data: Data, forKey key: String)
    func observeChanges(_ handler: @escaping @MainActor (CloudStoreChange) -> Void)
    func stopObservingChanges()
}

/// Stores preferences in iCloud key-value storage.
@MainActor
final class KeyValuePreferenceStore: CloudPreferenceStore {
    private var observers: [NSObjectProtocol] = []
    private var store: NSUbiquitousKeyValueStore { .default }

    func account() -> CloudAccount? {
        guard let token = FileManager.default.ubiquityIdentityToken as? NSObject & NSCoding else { return nil }
        return CloudAccount(token)
    }

    @discardableResult
    func synchronize() -> Bool {
        store.synchronize()
    }

    func data(forKey key: String) -> Data? {
        store.data(forKey: key)
    }

    func set(_ data: Data, forKey key: String) {
        store.set(data, forKey: key)
    }

    func observeChanges(_ handler: @escaping @MainActor (CloudStoreChange) -> Void) {
        stopObservingChanges()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: store, queue: .main
        ) { notification in
            let reason = notification.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
            let change: CloudStoreChange = reason == NSUbiquitousKeyValueStoreQuotaViolationChange ? .quotaExceeded : .updated
            MainActor.assumeIsolated { handler(change) }
        })
        observers.append(center.addObserver(forName: .NSUbiquityIdentityDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { handler(.updated) }
        })
    }

    func stopObservingChanges() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }
}

/// Secret storage for cloud transcription API keys.
@MainActor
protocol APIKeyStore: AnyObject {
    func lookup(_ provider: CloudProvider) -> KeychainHelper.Lookup
    @discardableResult func save(_ key: String, for provider: CloudProvider) -> Bool
    @discardableResult func delete(_ provider: CloudProvider) -> Bool
}

@MainActor
final class LocalAPIKeyStore: APIKeyStore {
    func lookup(_ provider: CloudProvider) -> KeychainHelper.Lookup {
        KeychainHelper.lookup(service: provider.keychainService)
    }

    func save(_ key: String, for provider: CloudProvider) -> Bool {
        KeychainHelper.save(key, service: provider.keychainService)
    }

    func delete(_ provider: CloudProvider) -> Bool {
        KeychainHelper.delete(service: provider.keychainService)
    }
}

/// API keys shared through iCloud Keychain, kept apart from the local items.
@MainActor
final class ICloudAPIKeyStore: APIKeyStore {
    static func service(for provider: CloudProvider) -> String {
        "com.murmur.icloud.apikey.\(provider.rawValue)"
    }

    func lookup(_ provider: CloudProvider) -> KeychainHelper.Lookup {
        KeychainHelper.lookup(service: Self.service(for: provider), synchronizable: true)
    }

    func save(_ key: String, for provider: CloudProvider) -> Bool {
        KeychainHelper.saveSynchronizable(key, service: Self.service(for: provider))
    }

    func delete(_ provider: CloudProvider) -> Bool {
        KeychainHelper.deleteSynchronizable(service: Self.service(for: provider))
    }
}
