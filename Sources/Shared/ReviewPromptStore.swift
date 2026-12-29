import Foundation

/// App Group persistence for the review-prompt clock. The keyboard and the
/// containing app share this store so a relaunch cannot restart the timer.
enum ReviewPromptStore {
    static let seenVersionKey = "reviewPromptSeenVersion"
    static let timerStartedAtKey = "reviewPromptTimerStartedAt"
    static let requiresUseAfterTimerStartKey = "reviewPromptRequiresUseAfterTimerStart"
    static let firstQualifyingUseAtKey = "reviewPromptFirstQualifyingUseAt"
    static let lastQualifyingUseAtKey = "reviewPromptLastQualifyingUseAt"
    static let requestedVersionKey = "reviewPromptRequestedVersion"
    static let requestDatesKey = "reviewPromptRequestDates"
    static let completedOnboardingKey = "reviewPromptCompletedOnboarding"

    static func currentMarketingVersion(bundle: Bundle = .main) -> String {
        (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
    }

    static func load(from defaults: UserDefaults = SharedDefaults.suite) -> ReviewPromptPolicy {
        let requestDates = (defaults.array(forKey: requestDatesKey) as? [Double] ?? [])
            .map { Date(timeIntervalSince1970: $0) }
        return ReviewPromptPolicy(
            seenVersion: defaults.string(forKey: seenVersionKey),
            timerStartedAt: date(forKey: timerStartedAtKey, in: defaults),
            requiresUseAfterTimerStart: defaults.bool(forKey: requiresUseAfterTimerStartKey),
            firstQualifyingUseAt: date(forKey: firstQualifyingUseAtKey, in: defaults),
            lastQualifyingUseAt: date(forKey: lastQualifyingUseAtKey, in: defaults),
            requestedVersion: defaults.string(forKey: requestedVersionKey),
            requestDates: requestDates
        )
    }

    static func save(_ policy: ReviewPromptPolicy, to defaults: UserDefaults = SharedDefaults.suite) {
        write(merge(latest: load(from: defaults), incoming: policy), to: defaults)
    }

    static func prepareLaunch(
        now: Date = Date(),
        currentVersion: String = currentMarketingVersion(),
        priorInstall: Bool,
        defaults: UserDefaults = SharedDefaults.suite
    ) {
        guard !currentVersion.isEmpty else { return }
        var policy = load(from: defaults)
        let before = policy
        policy.prepareLaunch(now: now, currentVersion: currentVersion, priorInstall: priorInstall)
        guard policy != before else { return }
        save(policy, to: defaults)
    }

    static func recordQualifyingUse(
        now: Date = Date(),
        defaults: UserDefaults = SharedDefaults.suite
    ) {
        var policy = load(from: defaults)
        if let last = policy.lastQualifyingUseAt,
           let started = policy.timerStartedAt,
           last >= started,
           now.timeIntervalSince(last) < 60 {
            return
        }
        policy.recordQualifyingUse(now: now)
        save(policy, to: defaults)
    }

    /// The keyboard may be the first process to run after an update.
    static func prepareFromKeyboard(
        now: Date = Date(),
        currentVersion: String = currentMarketingVersion(),
        defaults: UserDefaults = SharedDefaults.suite
    ) {
        prepareLaunch(
            now: now,
            currentVersion: currentVersion,
            priorInstall: priorInstallEvidence(
                defaults: defaults,
                completedOnboarding: defaults.bool(forKey: completedOnboardingKey),
                historyExists: false
            ),
            defaults: defaults
        )
    }

    static func markRequested(
        now: Date = Date(),
        currentVersion: String = currentMarketingVersion(),
        defaults: UserDefaults = SharedDefaults.suite
    ) {
        var policy = load(from: defaults)
        policy.markRequested(now: now, currentVersion: currentVersion)
        save(policy, to: defaults)
    }

    static func shouldRequest(
        now: Date = Date(),
        currentVersion: String = currentMarketingVersion(),
        naturalMoment: Bool,
        busy: Bool,
        onboardingComplete: Bool,
        defaults: UserDefaults = SharedDefaults.suite
    ) -> Bool {
        load(from: defaults).shouldRequest(
            now: now,
            currentVersion: currentVersion,
            naturalMoment: naturalMoment,
            busy: busy,
            onboardingComplete: onboardingComplete
        )
    }

    static func markOnboardingComplete(defaults: UserDefaults = SharedDefaults.suite) {
        defaults.set(true, forKey: completedOnboardingKey)
    }

    /// Evidence that this App Group already belonged to an installed copy.
    /// Call this before the current launch writes its own session keys.
    static func priorInstallEvidence(
        defaults: UserDefaults = SharedDefaults.suite,
        completedOnboarding: Bool = UserDefaults.standard.bool(forKey: "hasCompletedOnboarding"),
        historyExists: Bool = transcriptionHistoryExists()
    ) -> Bool {
        if completedOnboarding || historyExists { return true }
        if defaults.bool(forKey: completedOnboardingKey) { return true }
        if defaults.object(forKey: "keyboardFullAccessGranted") != nil { return true }
        if defaults.object(forKey: "keyboardExtensionActive") != nil { return true }
        if defaults.object(forKey: "dictationPhase") != nil { return true }
        if defaults.object(forKey: "dictationSessionDurationMinutes") != nil { return true }
        if let history = SharedDefaults.keyboardHistory {
            return FileManager.default.fileExists(atPath: history.url.path)
        }
        return false
    }

    static func transcriptionHistoryExists() -> Bool {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        guard let docs else { return false }
        return FileManager.default.fileExists(atPath: docs.appendingPathComponent("transcriptions.json").path)
    }

    /// Keep durable facts from the latest App Group snapshot so a stale
    /// keyboard or app write cannot erase a request or a newer use.
    private static func merge(latest: ReviewPromptPolicy, incoming: ReviewPromptPolicy) -> ReviewPromptPolicy {
        var merged = incoming
        let sameVersion = latest.seenVersion != nil && latest.seenVersion == incoming.seenVersion
        if sameVersion {
            if let latestTimer = latest.timerStartedAt {
                if let incomingTimer = incoming.timerStartedAt {
                    merged.timerStartedAt = min(latestTimer, incomingTimer)
                } else {
                    merged.timerStartedAt = latestTimer
                }
            }
            merged.requiresUseAfterTimerStart = latest.requiresUseAfterTimerStart || incoming.requiresUseAfterTimerStart
            if let latestFirst = latest.firstQualifyingUseAt {
                merged.firstQualifyingUseAt = min(latestFirst, incoming.firstQualifyingUseAt ?? latestFirst)
            }
            if let latestLast = latest.lastQualifyingUseAt {
                merged.lastQualifyingUseAt = max(latestLast, incoming.lastQualifyingUseAt ?? latestLast)
            }
            if latest.requestedVersion == latest.seenVersion {
                merged.requestedVersion = latest.requestedVersion
            }
        }
        if incoming.requestedVersion == incoming.seenVersion {
            merged.requestedVersion = incoming.requestedVersion
        }
        var dates = latest.requestDates
        for date in incoming.requestDates where !dates.contains(date) {
            dates.append(date)
        }
        merged.requestDates = dates.sorted()
        return merged
    }

    private static func write(_ policy: ReviewPromptPolicy, to defaults: UserDefaults) {
        set(policy.seenVersion, forKey: seenVersionKey, in: defaults)
        set(policy.timerStartedAt, forKey: timerStartedAtKey, in: defaults)
        defaults.set(policy.requiresUseAfterTimerStart, forKey: requiresUseAfterTimerStartKey)
        set(policy.firstQualifyingUseAt, forKey: firstQualifyingUseAtKey, in: defaults)
        set(policy.lastQualifyingUseAt, forKey: lastQualifyingUseAtKey, in: defaults)
        set(policy.requestedVersion, forKey: requestedVersionKey, in: defaults)
        defaults.set(policy.requestDates.map(\.timeIntervalSince1970), forKey: requestDatesKey)
    }

    private static func date(forKey key: String, in defaults: UserDefaults) -> Date? {
        guard defaults.object(forKey: key) != nil else { return nil }
        return Date(timeIntervalSince1970: defaults.double(forKey: key))
    }

    private static func set(_ value: String?, forKey key: String, in defaults: UserDefaults) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    private static func set(_ value: Date?, forKey key: String, in defaults: UserDefaults) {
        if let value {
            defaults.set(value.timeIntervalSince1970, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}
