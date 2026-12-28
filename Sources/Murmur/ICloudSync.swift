import Combine
import CryptoKit
import Foundation
import UIKit

/// Optional background sync of preferences through the device's iCloud account.
@MainActor
final class ICloudSync: ObservableObject {
    enum Status: Equatable {
        case off
        case active
        case unavailable
        case quotaExceeded
        case keychainError
    }

    struct Record: Codable, Equatable {
        var value: Data
        /// Seconds since 1970. Zero marks a value seeded before any edit.
        var modifiedAt: TimeInterval

        func encoded() -> Data {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            return (try? encoder.encode(self)) ?? Data()
        }

        static func decode(_ data: Data) -> Record? {
            try? PropertyListDecoder().decode(Record.self, from: data)
        }
    }

    private struct Baseline: Codable, Equatable {
        var record: Record
        /// The local value right after syncing, which may be normalized.
        var local: Data
    }

    enum Keys {
        static let enabled = "iCloudSyncEnabled"
        static let includesAPIKeys = "iCloudSyncIncludesAPIKeys"
        static let baseline = "iCloudSyncBaseline"
        static let keyFingerprints = "iCloudSyncKeyFingerprints"
        static let account = "iCloudSyncAccount"
    }

    /// iCloud key-value storage holds 1 MB in total.
    static let maximumValueBytes = 256 * 1024
    static let maximumTotalBytes = 900 * 1024

    @Published private(set) var isEnabled: Bool
    @Published private(set) var includesAPIKeys: Bool
    @Published private(set) var status: Status = .off

    var onRestore: ((Set<String>) -> Void)?

    private let defaults: UserDefaults
    private let preferences: [SyncedPreference]
    private let cloud: CloudPreferenceStore
    private let localKeys: APIKeyStore
    private let cloudKeys: APIKeyStore
    private let now: () -> Date
    private let observesChanges: Bool

    private var baseline: [String: Baseline]
    private var keyFingerprints: [String: String]
    private var observers: [NSObjectProtocol] = []
    private var pendingSync: Task<Void, Never>?
    private var keychainPoller: Task<Void, Never>?
    private var forcePending = false
    private var isSyncing = false

    init(
        defaults: UserDefaults,
        preferences: [SyncedPreference],
        cloud: CloudPreferenceStore,
        localKeys: APIKeyStore,
        cloudKeys: APIKeyStore,
        observesChanges: Bool = true,
        now: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.preferences = preferences
        self.cloud = cloud
        self.localKeys = localKeys
        self.cloudKeys = cloudKeys
        self.observesChanges = observesChanges
        self.now = now
        let enabled = defaults.bool(forKey: Keys.enabled)
        isEnabled = enabled
        includesAPIKeys = enabled && defaults.bool(forKey: Keys.includesAPIKeys)
        baseline = defaults.data(forKey: Keys.baseline)
            .flatMap { try? PropertyListDecoder().decode([String: Baseline].self, from: $0) } ?? [:]
        keyFingerprints = defaults.dictionary(forKey: Keys.keyFingerprints) as? [String: String] ?? [:]
    }

    static func live(snippets: SnippetStore) -> ICloudSync {
        ICloudSync(
            defaults: .standard,
            preferences: SyncedPreferences.all(standard: .standard, shared: SharedDefaults.suite, snippets: snippets),
            cloud: KeyValuePreferenceStore(),
            localKeys: LocalAPIKeyStore(),
            cloudKeys: ICloudAPIKeyStore()
        )
    }

    /// Resumes sync at launch when the user has turned it on.
    func start() {
        guard isEnabled else { return }
        beginObserving()
        sync()
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: Keys.enabled)
        // Progress stays so turning sync back on keeps edits made while it was off.
        if enabled {
            start()
        } else {
            stopObserving()
            includesAPIKeys = false
            defaults.set(false, forKey: Keys.includesAPIKeys)
            status = .off
        }
    }

    func setIncludesAPIKeys(_ included: Bool) {
        let included = included && isEnabled
        guard included != includesAPIKeys else { return }
        includesAPIKeys = included
        defaults.set(included, forKey: Keys.includesAPIKeys)
        sync()
    }

    func sync() {
        guard isEnabled, !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        guard let account = cloud.account(), cloud.synchronize() else {
            update(.unavailable)
            return
        }

        let previous = defaults.data(forKey: Keys.account).flatMap(CloudAccount.init(archived:))
        if let previous {
            if !previous.isSame(as: account) {
                accountChanged()
                remember(account)
            }
        } else {
            remember(account)
        }

        var restored = Set<String>()
        var keychainFailed = false
        if includesAPIKeys {
            let result = syncAPIKeys()
            keychainFailed = result.failed
            if result.restored { restored.insert(SyncedPreferences.apiKeysID) }
        }

        let plan = plan()
        for (key, data) in plan.uploads {
            cloud.set(data, forKey: key)
        }
        if !plan.uploads.isEmpty { cloud.synchronize() }
        if plan.baseline != baseline {
            baseline = plan.baseline
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            defaults.set(try? encoder.encode(baseline), forKey: Keys.baseline)
        }

        if plan.oversized {
            update(.quotaExceeded)
        } else {
            update(keychainFailed ? .keychainError : .active)
        }
        announce(restored.union(plan.restored))
    }

    private func remember(_ account: CloudAccount) {
        defaults.set(account.archived(), forKey: Keys.account)
    }

    private func announce(_ restored: Set<String>) {
        guard !restored.isEmpty else { return }
        objectWillChange.send()
        onRestore?(restored)
        NotificationCenter.default.post(name: .murmurPreferencesRestored, object: nil,
                                        userInfo: [SyncedPreferences.restoredIDsKey: restored])
    }

    // MARK: - Preferences

    static func cloudKey(_ preference: SyncedPreference) -> String {
        SyncedPreferences.cloudKeyPrefix + preference.id
    }

    private struct Plan {
        var baseline: [String: Baseline]
        var uploads: [String: Data] = [:]
        var restored: Set<String> = []
        var oversized = false
    }

    private func plan() -> Plan {
        var plan = Plan(baseline: baseline)
        var stored: [String: Data] = [:]
        for preference in preferences {
            let key = Self.cloudKey(preference)
            stored[key] = cloud.data(forKey: key)
        }
        var totalBytes = stored.values.reduce(0) { $0 + $1.count }

        for preference in preferences {
            let key = Self.cloudKey(preference)
            let local = preference.read()
            let remote = stored[key]
                .flatMap(Record.decode)
                .flatMap { preference.isValid($0.value) ? $0 : nil }

            func restore(_ record: Record) {
                if local != record.value {
                    guard preference.write(record.value) else { return }
                    plan.restored.insert(preference.id)
                }
                plan.baseline[preference.id] = Baseline(record: record, local: preference.read())
            }

            @discardableResult
            func store(_ record: Record) -> Bool {
                let data = record.encoded()
                let newTotal = totalBytes - (stored[key]?.count ?? 0) + data.count
                guard record.value.count <= Self.maximumValueBytes, newTotal <= Self.maximumTotalBytes else {
                    plan.oversized = true
                    return false
                }
                totalBytes = newTotal
                stored[key] = data
                plan.uploads[key] = data
                return true
            }

            func upload(_ record: Record) {
                if store(record) {
                    plan.baseline[preference.id] = Baseline(record: record, local: local)
                }
            }

            guard let base = baseline[preference.id] else {
                if let remote {
                    restore(remote)
                } else {
                    // Key-value storage may still be downloading, so a seeded
                    // value yields to anything already saved by another device.
                    upload(Record(value: local, modifiedAt: 0))
                }
                continue
            }

            if local != base.local {
                // An unsynced edit here wins and is ordered after any record
                // already seen, so another device's fast clock can't erase it.
                let latest = max(base.record.modifiedAt, remote?.modifiedAt ?? 0)
                let changedAt = max(now().timeIntervalSince1970, latest.nextUp)
                upload(Record(value: local, modifiedAt: changedAt))
            } else if let remote {
                guard remote != base.record else { continue }
                if remote.modifiedAt >= base.record.modifiedAt {
                    restore(remote)
                } else {
                    store(base.record)
                }
            } else {
                store(base.record)
            }
        }
        return plan
    }

    // MARK: - API keys

    private func syncAPIKeys() -> (restored: Bool, failed: Bool) {
        var restored = false
        var failed = false
        let previous = keyFingerprints

        for provider in CloudProvider.allCases {
            let localLookup = localKeys.lookup(provider)
            let remoteLookup = cloudKeys.lookup(provider)
            if case .failed = localLookup { failed = true; continue }
            if case .failed = remoteLookup { failed = true; continue }

            let local = Self.secret(localLookup)
            let remote = Self.secret(remoteLookup)
            let localPrint = Self.fingerprint(local)
            let remotePrint = Self.fingerprint(remote)

            func pull() {
                if local != remote {
                    guard Self.write(remote, for: provider, to: localKeys) else { failed = true; return }
                    restored = true
                }
                keyFingerprints[provider.rawValue] = remotePrint
            }

            func push() {
                if local != remote {
                    guard Self.write(local, for: provider, to: cloudKeys) else { failed = true; return }
                }
                keyFingerprints[provider.rawValue] = localPrint
            }

            guard let base = keyFingerprints[provider.rawValue] else {
                if remote != nil { pull() } else { push() }
                continue
            }

            if localPrint != base {
                push()
            } else if remotePrint != base {
                pull()
            }
        }

        if keyFingerprints != previous {
            defaults.set(keyFingerprints, forKey: Keys.keyFingerprints)
        }
        return (restored, failed)
    }

    private static func secret(_ lookup: KeychainHelper.Lookup) -> String? {
        guard case .found(let value) = lookup, !value.isEmpty else { return nil }
        return value
    }

    private static func write(_ secret: String?, for provider: CloudProvider, to store: APIKeyStore) -> Bool {
        if let secret { return store.save(secret, for: provider) }
        return store.delete(provider)
    }

    /// Only a digest is kept outside the Keychain.
    private static func fingerprint(_ secret: String?) -> String {
        guard let secret else { return "" }
        return SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Lifecycle

    private func accountChanged() {
        resetProgress()
        // API keys never move into a different iCloud account on their own.
        includesAPIKeys = false
        defaults.set(false, forKey: Keys.includesAPIKeys)
    }

    private func resetProgress() {
        baseline = [:]
        keyFingerprints = [:]
        for key in [Keys.baseline, Keys.keyFingerprints, Keys.account] {
            defaults.removeObject(forKey: key)
        }
    }

    private func update(_ newStatus: Status) {
        if status != newStatus { status = newStatus }
    }

    private var hasLocalChanges: Bool {
        preferences.contains {
            let local = $0.read()
            return baseline[$0.id]?.local != local && local.count <= Self.maximumValueBytes
        }
    }

    private func scheduleSync(force: Bool) {
        guard isEnabled else { return }
        forcePending = forcePending || force
        guard pendingSync == nil else { return }
        pendingSync = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.pendingSync = nil
            let forced = self.forcePending
            self.forcePending = false
            if forced || (self.status != .unavailable && self.hasLocalChanges) {
                self.sync()
            }
        }
    }

    private func beginObserving() {
        guard observesChanges, observers.isEmpty else { return }
        let center = NotificationCenter.default

        func observe(_ name: Notification.Name, _ action: @escaping @MainActor (ICloudSync) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    action(self)
                }
            })
        }

        cloud.observeChanges { [weak self] change in
            guard let self, self.isEnabled else { return }
            switch change {
            case .updated: self.sync()
            case .quotaExceeded: self.update(.quotaExceeded)
            }
        }
        observe(UserDefaults.didChangeNotification) {
            if $0.status != .unavailable { $0.scheduleSync(force: false) }
        }
        observe(.murmurLocalPreferenceChanged) { $0.scheduleSync(force: true) }
        observe(UIApplication.didBecomeActiveNotification) { $0.sync() }
        observe(UIApplication.didEnterBackgroundNotification) { $0.flushBeforeSuspending() }

        DarwinNotificationCenter.observe(.preferencesChanged) { [weak self] in
            Task { @MainActor in self?.scheduleSync(force: false) }
        }

        // iCloud Keychain doesn't announce changes from other devices.
        keychainPoller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                if self.includesAPIKeys, UIApplication.shared.applicationState == .active { self.sync() }
            }
        }
    }

    private func flushBeforeSuspending() {
        guard isEnabled, pendingSync != nil || hasLocalChanges else { return }
        pendingSync?.cancel()
        pendingSync = nil
        forcePending = false
        sync()
    }

    private func stopObserving() {
        pendingSync?.cancel()
        pendingSync = nil
        forcePending = false
        keychainPoller?.cancel()
        keychainPoller = nil
        cloud.stopObservingChanges()
        guard !observers.isEmpty else { return }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        DarwinNotificationCenter.removeObserver(.preferencesChanged)
    }
}
