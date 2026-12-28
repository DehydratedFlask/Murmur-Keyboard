import Foundation

extension Notification.Name {
    /// A preference stored outside UserDefaults changed on this device.
    static let murmurLocalPreferenceChanged = Notification.Name("murmurLocalPreferenceChanged")
    /// Preferences were restored from iCloud.
    static let murmurPreferencesRestored = Notification.Name("murmurPreferencesRestored")
}

/// One preference that may travel through iCloud.
@MainActor
struct SyncedPreference {
    let id: String
    let read: @MainActor () -> Data
    /// Returns false when the payload is not a valid value for this preference.
    let write: @MainActor (Data) -> Bool
    let isValid: @MainActor (Data) -> Bool
}

/// The allowlist of preferences Murmur syncs. Anything not listed here,
/// including on-device model choices and downloads, history, recordings,
/// onboarding state and API keys, never reaches this iCloud storage.
@MainActor
enum SyncedPreferences {
    static let cloudKeyPrefix = "murmur.preference."
    nonisolated static let apiKeysID = "apiKeys"
    nonisolated static let restoredIDsKey = "restoredIDs"

    /// Whether a `murmurPreferencesRestored` notification covers cloud dictation.
    nonisolated static func restoredCloudSettings(_ notification: Notification) -> Bool {
        let ids = notification.userInfo?[restoredIDsKey] as? Set<String> ?? []
        return ids.contains { $0 == apiKeysID || $0.hasPrefix("cloud") }
    }

    static func all(
        standard: UserDefaults,
        shared: UserDefaults,
        snippets: SnippetStore
    ) -> [SyncedPreference] {
        let cloud = CloudSettings(defaults: standard)
        var preferences: [SyncedPreference] = [
            choice("appearanceMode", in: standard, default: AppearanceMode.auto),
            choice(MurmurPreferences.formattingSurfaceKey, in: shared, default: DictationSurface.automatic),
            choice("recordingSilenceMode", in: standard, default: RecordingSilenceMode.thinkingTime),
            flag("livePreviewEnabled", in: standard, default: false),
            flag(MurmurPreferences.aiCleanupKey, in: standard, default: true),
            flag("keyHapticsEnabled", in: shared, default: false),
            flag("reviewBeforeInsertion", in: shared, default: false),
            flag(MurmurPreferences.autoDetectLanguageKey, in: shared, default: true),
            make(MurmurPreferences.selectedLanguagesKey, read: {
                shared.stringArray(forKey: MurmurPreferences.selectedLanguagesKey) ?? ["en"]
            }, isValid: { codes in
                !codes.isEmpty && codes.count <= 200 && codes.allSatisfy { !$0.isEmpty && $0.count <= 16 }
            }, write: { codes in
                // Stored unfiltered so a language the current model lacks survives.
                shared.set(codes, forKey: MurmurPreferences.selectedLanguagesKey)
            }),
            make(MurmurPreferences.sessionDurationKey, read: {
                standard.string(forKey: MurmurPreferences.sessionDurationKey)
                    .flatMap(DictationSessionDuration.init(rawValue:))?.rawValue
                    ?? DictationSessionDuration.fiveMinutes.rawValue
            }, isValid: { DictationSessionDuration(rawValue: $0) != nil }, write: { raw in
                guard let duration = DictationSessionDuration(rawValue: raw) else { return }
                standard.set(raw, forKey: MurmurPreferences.sessionDurationKey)
                shared.set(max(1, duration.minutes), forKey: "dictationSessionDurationMinutes")
            }),
            make(MurmurPreferences.historyRetentionKey, read: {
                (HistoryRetention(rawValue: standard.integer(forKey: MurmurPreferences.historyRetentionKey)) ?? .forever).rawValue
            }, isValid: { HistoryRetention(rawValue: $0) != nil }, write: {
                standard.set($0, forKey: MurmurPreferences.historyRetentionKey)
            }),
            make("personalDictionary", read: {
                PersonalDictionary.storedEntries(in: standard)
            }, isValid: { (entries: [PersonalDictionaryEntry]) in
                // Hidden spellings can push storage past the 250 visible words.
                // Every device uses this same rule, and a dictionary a device
                // can store is not rejected for that extra raw count.
                Set(entries.map(\.id)).count == entries.count
            }, write: {
                PersonalDictionary.saveSynced($0, in: standard)
            }),
            make("snippets", read: {
                snippets.snippets
            }, isValid: { (items: [Snippet]) in
                Set(items.map(\.id)).count == items.count
                    && items.allSatisfy { !$0.trigger.isEmpty && !$0.expansion.isEmpty }
            }, write: {
                snippets.replaceAll(with: $0)
            }),
            make(CloudSettings.providerKey, read: {
                cloud.provider.rawValue
            }, isValid: { CloudProvider(rawValue: $0) != nil }, write: { raw in
                guard let provider = CloudProvider(rawValue: raw) else { return }
                cloud.provider = provider
            }),
        ]

        for provider in CloudProvider.allCases {
            preferences.append(make(provider.selectedModelKey, read: {
                cloud.model(for: provider)
            }, isValid: { id in
                provider.models.contains { $0.id == id }
            }, write: {
                cloud.setModel($0, for: provider)
            }))

            guard let defaultRegion = provider.supportedRegionID(nil) else { continue }
            preferences.append(make(provider.selectedRegionKey, read: {
                cloud.region(for: provider) ?? defaultRegion
            }, isValid: { id in
                provider.regions.contains { $0.id == id }
            }, write: {
                cloud.setRegion($0, for: provider)
            }))
        }
        return preferences
    }

    static func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)) ?? Data()
    }

    private static func make<T: Codable>(
        _ id: String,
        read: @escaping @MainActor () -> T,
        isValid: @escaping @MainActor (T) -> Bool,
        write: @escaping @MainActor (T) -> Void
    ) -> SyncedPreference {
        func decode(_ data: Data) -> T? {
            guard let value = try? JSONDecoder().decode(T.self, from: data), isValid(value) else { return nil }
            return value
        }
        return SyncedPreference(
            id: id,
            read: { encode(read()) },
            write: { data in
                guard let value = decode(data) else { return false }
                write(value)
                return true
            },
            isValid: { decode($0) != nil }
        )
    }

    private static func flag(_ key: String, in defaults: UserDefaults, default fallback: Bool) -> SyncedPreference {
        make(key, read: {
            defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
        }, isValid: { _ in true }, write: {
            defaults.set($0, forKey: key)
        })
    }

    private static func choice<Choice: RawRepresentable>(
        _ key: String,
        in defaults: UserDefaults,
        default fallback: Choice
    ) -> SyncedPreference where Choice.RawValue == String {
        make(key, read: {
            defaults.string(forKey: key).flatMap { Choice(rawValue: $0) }?.rawValue ?? fallback.rawValue
        }, isValid: { Choice(rawValue: $0) != nil }, write: {
            defaults.set($0, forKey: key)
        })
    }
}
