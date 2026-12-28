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
        case accountChanged
        case quotaExceeded
        case keychainError
    }

    struct Record: Codable, Equatable {
        var value: Data
        /// Seconds since 1970. Zero marks a value seeded before any edit.
        var modifiedAt: TimeInterval
        // For collections, a version without a corresponding item records a deletion.
        // Optional so records from earlier builds still decode.
        var entryVersions: [UUID: TimeInterval]?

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
        static let paused = "iCloudSyncPausedForAccountChange"
        static let pendingKeyPulls = "iCloudSyncPendingKeyPulls"
        static let pendingUploads = "iCloudSyncPendingUploads"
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
    private var pendingUploads: Set<String>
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
        let paused = defaults.bool(forKey: Keys.paused)
        let enabled = !paused && defaults.bool(forKey: Keys.enabled)
        isEnabled = enabled
        if paused { status = .accountChanged }
        includesAPIKeys = enabled && defaults.bool(forKey: Keys.includesAPIKeys)
        baseline = defaults.data(forKey: Keys.baseline)
            .flatMap { try? PropertyListDecoder().decode([String: Baseline].self, from: $0) } ?? [:]
        pendingUploads = Set(defaults.stringArray(forKey: Keys.pendingUploads) ?? [])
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
        guard enabled != isEnabled, status != .accountChanged else { return }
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

        guard let account = cloud.account() else {
            update(.unavailable)
            return
        }
        if let saved = defaults.data(forKey: Keys.account) {
            guard let previous = CloudAccount(archived: saved), previous.isSame(as: account) else {
                pauseForAccountChange()
                return
            }
        } else {
            guard let data = account.archived() else { update(.unavailable); return }
            defaults.set(data, forKey: Keys.account)
        }
        guard cloud.synchronize() else { update(.unavailable); return }
        guard stillSignedIn(to: account) else { return }

        var restored = Set<String>()
        var keychainFailed = false
        if includesAPIKeys {
            guard let result = syncAPIKeys(account: account) else { return }
            keychainFailed = result.failed
            if result.restored { restored.insert(SyncedPreferences.apiKeysID) }
        }

        let plan = plan()
        for (key, data) in plan.uploads {
            guard stillSignedIn(to: account) else { return }
            cloud.set(data, forKey: key)
        }
        if !plan.uploads.isEmpty { cloud.synchronize() }
        if plan.baseline != baseline {
            baseline = plan.baseline
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            defaults.set(try? encoder.encode(baseline), forKey: Keys.baseline)
        }
        if plan.pendingUploads != pendingUploads {
            pendingUploads = plan.pendingUploads
            defaults.set(Array(pendingUploads).sorted(), forKey: Keys.pendingUploads)
        }

        if plan.oversized {
            update(.quotaExceeded)
        } else {
            update(keychainFailed ? .keychainError : .active)
        }
        announce(restored.union(plan.restored))
    }

    private func stillSignedIn(to account: CloudAccount) -> Bool {
        guard let current = cloud.account() else { update(.unavailable); return false }
        guard current.isSame(as: account) else { pauseForAccountChange(); return false }
        return true
    }

    var accountForConfirmation: CloudAccount? {
        status == .accountChanged ? cloud.account() : nil
    }

    /// A prompt shown for one account cannot authorize sharing with a later one.
    func confirmAccountChange(_ account: CloudAccount) {
        guard let current = accountForConfirmation, current.isSame(as: account),
              let data = account.archived() else { return }
        if defaults.data(forKey: Keys.account).flatMap(CloudAccount.init(archived:))?.isSame(as: account) != true {
            baseline = [:]
            pendingUploads = []
            keyFingerprints = [:]
            for key in [Keys.baseline, Keys.keyFingerprints, Keys.pendingKeyPulls, Keys.pendingUploads] {
                defaults.removeObject(forKey: key)
            }
            defaults.set(data, forKey: Keys.account)
        }
        defaults.removeObject(forKey: Keys.paused)
        status = .off
        setEnabled(true)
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
        var pendingUploads: Set<String>
    }

    private func plan() -> Plan {
        var plan = Plan(baseline: baseline, pendingUploads: pendingUploads)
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

            let previous = baseline[preference.id]
            if previous?.local == local, previous?.record == remote,
               !plan.pendingUploads.contains(preference.id) { continue }

            if preference.id == "snippets" || preference.id == "personalDictionary" {
                let merged: Record
                if preference.id == "snippets" {
                    merged = mergeCollection(local: local, base: previous, remote: remote, limit: nil,
                                             name: { (item: Snippet) in Self.snippetName(item.trigger) },
                                             editedAt: { _ in 0 })
                } else {
                    merged = fitDictionary(mergeCollection(
                        local: local, base: previous, remote: remote, limit: nil,
                        name: { (item: PersonalDictionaryEntry) in Self.dictionaryName(item.phrase) },
                        editedAt: { $0.editedAt.timeIntervalSince1970 }
                    ))
                }
                guard preference.isValid(merged.value) else {
                    plan.oversized = true
                    continue
                }
                if preference.id == "personalDictionary" {
                    // Apply the merged dictionary even when the upload cannot fit,
                    // so a size trim does not leave this device on the old list.
                    // Keep the last uploaded record until this upload succeeds,
                    // but remember the list that was applied so a retry does not
                    // treat those pulled entries as new local edits.
                    let uploaded = merged == remote || store(merged)
                    var applied = local == merged.value
                    if !applied, preference.write(merged.value) {
                        plan.restored.insert(preference.id)
                        applied = true
                    }
                    if uploaded, applied {
                        plan.baseline[preference.id] = Baseline(record: merged, local: preference.read())
                        plan.pendingUploads.remove(preference.id)
                    } else if !uploaded {
                        if applied, let previous = plan.baseline[preference.id] {
                            plan.baseline[preference.id] = Baseline(
                                record: previous.record,
                                local: preference.read()
                            )
                        }
                        plan.pendingUploads.insert(preference.id)
                    }
                } else if merged == remote || store(merged) {
                    restore(merged)
                }
                continue
            }

            guard let base = previous else {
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

    /// iCloud delivers whole arrays, including snapshots made before a peer's
    /// changes arrived. Resolve each ID independently and keep deletions so
    /// delayed snapshots cannot bring back entries that were removed.
    /// Locale-independent so two devices agree on which snippets are the same trigger.
    private static func snippetName(_ trigger: String) -> String {
        trigger.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Exact spelling, so every device agrees and a locale cannot delete a
    /// spelling another device stores as a separate entry.
    private static func dictionaryName(_ phrase: String) -> String {
        phrase
    }

    private func mergeCollection<Item: Codable & Identifiable & Equatable>(
        local: Data, base: Baseline?, remote: Record?, limit: Int?,
        name: (Item) -> String, editedAt: (Item) -> TimeInterval
    ) -> Record where Item.ID == UUID {
        func decode(_ data: Data?) -> [Item] {
            guard let data else { return [] }
            return (try? JSONDecoder().decode([Item].self, from: data)) ?? []
        }
        let localItems = decode(local)
        let prior = decode(base?.local)
        let remoteItems = decode(remote?.value)
        func index(_ items: [Item]) -> [UUID: Item] {
            Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let before = index(prior)
        let current = index(localItems)
        let incoming = index(remoteItems)
        let baselineItems = index(decode(base?.record.value))
        let latest = max(base?.record.modifiedAt ?? 0, remote?.modifiedAt ?? 0)
        let changedAt = max(now().timeIntervalSince1970, latest.nextUp)

        // Seed legacy records with their snapshot time. Missing IDs in a new
        // snapshot are unknown unless that device explicitly deleted them.
        var versions = base?.record.entryVersions ?? [:]
        for item in prior where versions[item.id] == nil {
            versions[item.id] = base?.record.modifiedAt
        }
        var remoteVersions = remote?.entryVersions ?? [:]
        if remote?.entryVersions == nil {
            // A record from an earlier build has one timestamp for the whole list.
            // Only entries that differ from the last synced snapshot count as edits,
            // and an entry edited here since that snapshot keeps its newer version.
            let baselineIsVersioned = base?.record.entryVersions != nil
            for item in remoteItems where baselineItems[item.id] != item {
                // Once this entry has a per-item version, a whole-list timestamp
                // cannot prove the other device edited it later.
                if baselineIsVersioned, versions[item.id] != nil { continue }
                remoteVersions[item.id] = remote?.modifiedAt
            }
        }
        var result = current
        for (id, version) in remoteVersions where version >= (versions[id] ?? -1) {
            result[id] = incoming[id]
            versions[id] = version
        }
        // Unsynced local changes win on their own IDs, including local deletes.
        // On first sync combine the lists, respecting known remote deletions.
        for id in Set(before.keys).union(current.keys) where before[id] != current[id] {
            if base == nil, let remoteVersion = remoteVersions[id] {
                let localEdited = current[id].map(editedAt) ?? 0
                // Keep the local copy only when it was edited after the remote one.
                if localEdited <= remoteVersion { continue }
            }
            result[id] = current[id]
            // First sync has no edit clock for a snippet. A dictionary entry is
            // as new as its later of creation and edit. Using the sync time
            // would beat a remote entry that was actually edited later.
            versions[id] = base == nil ? current[id].map(editedAt) ?? 0 : changedAt
        }

        // Independently created entries can have different IDs but the same
        // trigger or spelling. Keep the most recent edit, with a stable tie break.
        let byName = Dictionary(grouping: result.values, by: name)
        for duplicates in byName.values where duplicates.count > 1 {
            let winner = duplicates.max {
                (versions[$0.id] ?? 0, $0.id.uuidString) < (versions[$1.id] ?? 0, $1.id.uuidString)
            }
            for item in duplicates where item.id != winner?.id {
                result[item.id] = nil
                versions[item.id] = changedAt
            }
        }
        // Retain the cloud order and append local additions to avoid reordering
        // the same content on each sync.
        var items = (remoteItems + localItems).compactMap { result.removeValue(forKey: $0.id) }
        // Each device can be under the dictionary limit while their union is not.
        // Keep the newest entries so both devices can still sync the rest.
        if let limit, items.count > limit {
            let ranked = items.sorted {
                (versions[$0.id] ?? 0, $0.id.uuidString) > (versions[$1.id] ?? 0, $1.id.uuidString)
            }
            let keep = Set(ranked.prefix(limit).map(\.id))
            for item in items where !keep.contains(item.id) {
                versions[item.id] = changedAt
            }
            items.removeAll { !keep.contains($0.id) }
        }
        return Record(value: SyncedPreferences.encode(items), modifiedAt: max(latest, versions.values.max() ?? 0),
                      entryVersions: versions)
    }

    /// Drop only enough dictionary entries for the merged value to fit iCloud.
    /// Every device uses the same POSIX fold, so the trim does not depend on
    /// the current locale. Older hidden spellings go before newer visible words.
    private func fitDictionary(_ record: Record) -> Record {
        guard var items = try? JSONDecoder().decode([PersonalDictionaryEntry].self, from: record.value) else {
            return record
        }
        var versions = record.entryVersions ?? [:]
        let changedAt = max(now().timeIntervalSince1970, record.modifiedAt.nextUp)
        var trimmed = false
        while SyncedPreferences.encode(items).count > Self.maximumValueBytes, let drop = items.min(by: { left, right in
            dictionaryTrimRank(left, in: items, versions: versions) < dictionaryTrimRank(right, in: items, versions: versions)
        }) {
            items.removeAll { $0.id == drop.id }
            versions[drop.id] = changedAt
            trimmed = true
        }
        guard trimmed else { return record }
        return Record(
            value: SyncedPreferences.encode(items),
            modifiedAt: max(record.modifiedAt, versions.values.max() ?? 0),
            entryVersions: versions
        )
    }

    /// Lower rank is dropped first: hidden spellings, then older versions, then ID.
    private func dictionaryTrimRank(
        _ entry: PersonalDictionaryEntry,
        in items: [PersonalDictionaryEntry],
        versions: [UUID: TimeInterval]
    ) -> (Int, TimeInterval, String) {
        let key = Self.dictionaryFold(entry.phrase)
        let visible = items
            .filter { Self.dictionaryFold($0.phrase) == key }
            .max {
                (versions[$0.id] ?? 0, $0.id.uuidString) < (versions[$1.id] ?? 0, $1.id.uuidString)
            }
        let hidden = visible?.id == entry.id ? 1 : 0
        return (hidden, versions[entry.id] ?? 0, entry.id.uuidString)
    }

    private static func dictionaryFold(_ phrase: String) -> String {
        phrase.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }

    // MARK: - API keys

    private func syncAPIKeys(account: CloudAccount) -> (restored: Bool, failed: Bool)? {
        var restored = false
        var failed = false
        let previous = keyFingerprints
        let pending = Set(defaults.stringArray(forKey: Keys.pendingKeyPulls) ?? [])
        var retry = pending

        for provider in CloudProvider.allCases {
            let localLookup = localKeys.lookup(provider)
            let remoteLookup = cloudKeys.lookup(provider)
            guard stillSignedIn(to: account) else { return nil }
            if case .failed = localLookup { failed = true; continue }
            if case .failed = remoteLookup { failed = true; continue }

            let local = Self.secret(localLookup)
            let remote = Self.secret(remoteLookup)
            let localPrint = Self.fingerprint(local)
            let remotePrint = Self.fingerprint(remote)

            func pull() {
                if local != remote {
                    guard Self.write(remote, for: provider, to: localKeys) else {
                        retry.insert(provider.rawValue)
                        failed = true
                        return
                    }
                    restored = true
                }
                retry.remove(provider.rawValue)
                keyFingerprints[provider.rawValue] = remotePrint
            }

            func push() {
                if local != remote {
                    guard Self.write(local, for: provider, to: cloudKeys) else { failed = true; return }
                }
                retry.remove(provider.rawValue)
                keyFingerprints[provider.rawValue] = localPrint
            }

            // A failed replacement can leave the local item missing. Retry the
            // pull even after relaunch instead of exporting an unintended deletion.
            if pending.contains(provider.rawValue), local == nil {
                pull()
                continue
            }
            guard let base = keyFingerprints[provider.rawValue] else {
                if remote != nil { pull() } else { push() }
                continue
            }

            if localPrint != base {
                push()
            } else if remotePrint != base || pending.contains(provider.rawValue) {
                pull()
            }
        }

        if retry != pending {
            defaults.set(retry.sorted(), forKey: Keys.pendingKeyPulls)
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

    private func pauseForAccountChange() {
        // Keep the previous identity and progress until the user chooses to reconnect.
        defaults.set(true, forKey: Keys.paused)
        setEnabled(false)
        status = .accountChanged
    }

    private func update(_ newStatus: Status) {
        if status != newStatus { status = newStatus }
    }

    private var hasLocalChanges: Bool {
        if !pendingUploads.isEmpty { return true }
        return preferences.contains {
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
