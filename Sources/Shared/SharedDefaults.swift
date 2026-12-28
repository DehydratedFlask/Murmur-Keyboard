import Foundation

/// Shared constants and helpers for App Group communication between
/// the main Murmur app and the MurmurKeyboard extension.
enum SharedDefaults {

    // MARK: - App Group

    /// The App Group identifier shared between the main app and the keyboard extension.
    static let appGroupID = "group.murmurkeyboard.shared"

    /// The shared `UserDefaults` suite backed by the App Group container.
    nonisolated(unsafe) static let suite: UserDefaults = {
        guard let defaults = UserDefaults(suiteName: appGroupID) else {
            print("[SharedDefaults] WARNING: Failed to create UserDefaults for App Group: \(appGroupID). Falling back to UserDefaults.standard.")
            return UserDefaults.standard
        }
        return defaults
    }()

    // MARK: - Keys

    private static let pendingTextKey = "pendingTranscribedText"

    static let microphoneLevel: MicrophoneLevelChannel? = FileManager.default
        .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
        .map { MicrophoneLevelChannel(url: $0.appendingPathComponent("microphone-level")) }

    static var keyboardHistory: KeyboardHistory? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
            .map { KeyboardHistory(url: $0.appendingPathComponent("keyboard-history.json")) }
    }

    /// Key to signal that the keyboard initiated a dictation request.
    private static let dictationRequestedKey = "dictationRequested"

    /// Key for the active dictation session ID.
    private static let dictationSessionIDKey = "dictationSessionID"

    /// Key for when the current dictation session started.
    private static let dictationSessionTimestampKey = "dictationSessionTimestamp"

    /// Key for an abandoned or failed dictation session signal.
    private static let dictationAbandonedKey = "dictationAbandoned"

    /// Optional detail describing why the session was abandoned.
    private static let dictationFailureReasonKey = "dictationFailureReason"

    /// Current phase of the keyboard-initiated dictation handoff.
    private static let dictationPhaseKey = "dictationPhase"

    /// Session owning the current dictation phase.
    private static let dictationPhaseSessionIDKey = "dictationPhaseSessionID"

    /// Whether the keyboard has asked the containing app to stop recording.
    private static let dictationStopRequestedKey = "dictationStopRequested"

    /// Session associated with the stop request.
    private static let dictationStopSessionIDKey = "dictationStopSessionID"

    /// Whether the Whisper model is actually ready for a warm handoff.
    private static let modelReadyKey = "modelReady"

    /// Timestamp for when modelReady was most recently updated.
    private static let modelReadyTimestampKey = "modelReadyTimestamp"

    /// Optional human-readable progress text while the model is loading.
    private static let modelLoadingProgressKey = "modelLoadingProgress"

    /// How long a keyboard dictation session stays valid between dictations.
    /// Written by the app from Settings › Session duration.
    private static let dictationSessionDurationKey = "dictationSessionDurationMinutes"

    static func setDictationSessionDurationMinutes(_ minutes: Int) {
        suite.set(max(1, minutes), forKey: dictationSessionDurationKey)
    }

    static func dictationSessionDurationMinutes() -> Int {
        let stored = suite.integer(forKey: dictationSessionDurationKey)
        return stored > 0 ? stored : 5
    }

    // MARK: - Background Session

    private static let standbyLeaseKey = "dictationStandbyLease"
    private static let inPlaceSessionKey = "dictationInPlaceSessionID"
    private static let phaseTimestampKey = "dictationPhaseTimestamp"
    private static let endStandbyKey = "dictationEndStandbyRequested"

    static func publishStandbyLease(_ lease: StandbyLease, notify: Bool = true) {
        suite.set(try? JSONEncoder().encode(lease), forKey: standbyLeaseKey)
        if notify { DarwinNotificationCenter.post(.standbyChanged) }
    }

    static func standbyLease() -> StandbyLease? {
        guard let data = suite.data(forKey: standbyLeaseKey) else { return nil }
        return try? JSONDecoder().decode(StandbyLease.self, from: data)
    }

    static func clearStandbyLease() {
        suite.removeObject(forKey: standbyLeaseKey)
        suite.removeObject(forKey: "warmSessionExpiry")
        suite.removeObject(forKey: "appHeartbeat")
        DarwinNotificationCenter.post(.standbyChanged)
    }

    static func standbyAvailability(at now: Date = Date()) -> StandbyAvailability {
        standbyLease()?.availability(at: now) ?? .appUnavailable
    }

    static func setInPlaceSession(_ sessionID: String?) {
        if let sessionID { suite.set(sessionID, forKey: inPlaceSessionKey) }
        else { suite.removeObject(forKey: inPlaceSessionKey) }
    }

    static func isInPlaceSession(_ sessionID: String) -> Bool {
        suite.string(forKey: inPlaceSessionKey) == sessionID
    }

    static func requestEndStandby() {
        suite.set(true, forKey: endStandbyKey)
        DarwinNotificationCenter.post(.endStandbyRequested)
    }

    static func consumeEndStandbyRequest() -> Bool {
        guard suite.bool(forKey: endStandbyKey) else { return false }
        suite.removeObject(forKey: endStandbyKey)
        return true
    }

    static func dictationPhaseAge(at now: Date = Date()) -> TimeInterval {
        let timestamp = suite.double(forKey: phaseTimestampKey)
        return timestamp > 0 ? now.timeIntervalSince1970 - timestamp : 0
    }

    static func isStopPending(sessionID: String) -> Bool {
        suite.bool(forKey: dictationStopRequestedKey) && suite.string(forKey: dictationStopSessionIDKey) == sessionID
    }

    // MARK: - Key Haptics

    private static let keyHapticsKey = "keyHapticsEnabled"

    /// Off unless the user turns it on: typing should be silent and still by
    /// default.
    static func isKeyHapticsEnabled() -> Bool {
        if suite.object(forKey: keyHapticsKey) == nil { return false }
        return suite.bool(forKey: keyHapticsKey)
    }

    static func setKeyHapticsEnabled(_ enabled: Bool) {
        suite.set(enabled, forKey: keyHapticsKey)
    }

    // MARK: - Dictation preferences and provisional text

    /// One-time migration; both processes subsequently use the App Group values.
    static func migrateDictationPreferences() {
        for key in ["formattingSurface", "dictationAutoDetectLanguage", "dictationSelectedLanguages"] {
            if suite.object(forKey: key) == nil, let value = UserDefaults.standard.object(forKey: key) {
                suite.set(value, forKey: key)
            }
        }
    }

    static var formattingStyle: String {
        get { suite.string(forKey: "formattingSurface") ?? "automatic" }
        set { suite.set(newValue, forKey: "formattingSurface") }
    }

    /// Styles shown in Settings and on the keyboard. Raw values match
    /// `DictationSurface` in the containing app.
    static let formattingStyleChoices: [FormattingStyleChoice] = [
        FormattingStyleChoice(rawValue: "automatic", title: "Automatic"),
        FormattingStyleChoice(rawValue: "general", title: "General"),
        FormattingStyleChoice(rawValue: "chat", title: "Chat"),
        FormattingStyleChoice(rawValue: "email", title: "Email"),
        FormattingStyleChoice(rawValue: "notes", title: "Notes"),
        FormattingStyleChoice(rawValue: "coding", title: "Coding"),
        FormattingStyleChoice(rawValue: "search", title: "Search"),
        FormattingStyleChoice(rawValue: "verbatim", title: "Verbatim"),
    ]

    static func formattingStyleTitle(_ rawValue: String) -> String {
        formattingStyleChoices.first { $0.rawValue == rawValue }?.title ?? "Automatic"
    }

    static var autoDetectLanguage: Bool {
        get { suite.object(forKey: "dictationAutoDetectLanguage") == nil || suite.bool(forKey: "dictationAutoDetectLanguage") }
        set { suite.set(newValue, forKey: "dictationAutoDetectLanguage") }
    }

    // Filtering applies only to reads. Publishing a model must not replace
    // the user's saved preferences with the current model's fallback.
    static var preferredLanguages: [String] {
        suite.stringArray(forKey: "dictationSelectedLanguages") ?? ["en"]
    }

    static var selectedLanguages: [String] {
        get {
            let allowed = languageNames
            let selected = preferredLanguages.filter { allowed[$0] != nil }
            return selected.isEmpty ? ["en"] : selected
        }
        set {
            let allowed = languageNames
            let selected = newValue.filter { allowed[$0] != nil }
            suite.set(selected.isEmpty ? ["en"] : selected, forKey: "dictationSelectedLanguages")
        }
    }

    static var languageNames: [String: String] {
        get { suite.dictionary(forKey: "dictationLanguageNames") as? [String: String] ?? ["en": "English"] }
        set { suite.set(newValue, forKey: "dictationLanguageNames") }
    }

    static var reviewBeforeInsertion: Bool {
        get { suite.bool(forKey: "reviewBeforeInsertion") }
        set { suite.set(newValue, forKey: "reviewBeforeInsertion") }
    }

    static func setLivePreview(_ text: String, sessionID: String) {
        suite.set(["text": String(text.suffix(1500)), "sessionID": sessionID], forKey: "dictationLivePreview")
    }

    static func livePreview(sessionID: String?) -> String {
        guard let sessionID,
              let value = suite.dictionary(forKey: "dictationLivePreview") as? [String: String],
              value["sessionID"] == sessionID else { return "" }
        return value["text"] ?? ""
    }

    static func clearLivePreview() {
        suite.removeObject(forKey: "dictationLivePreview")
    }

    /// A desired state rather than a toggle makes duplicate notifications safe.
    static func requestPause(_ paused: Bool, sessionID: String) {
        suite.set(["sessionID": sessionID, "paused": paused ? "true" : "false"], forKey: "dictationPauseRequest")
        DarwinNotificationCenter.post(.dictationPauseRequested)
    }

    static func consumePauseRequest(sessionID: String?) -> Bool? {
        guard let sessionID,
              let value = suite.dictionary(forKey: "dictationPauseRequest") as? [String: String],
              value["sessionID"] == sessionID else { return nil }
        suite.removeObject(forKey: "dictationPauseRequest")
        return value["paused"] == "true"
    }

    // MARK: - Pending Text

    /// Publish text, identity and deadline together. An edit must not restart
    /// the clock or resurrect a result the keyboard already consumed.
    static func setPendingText(_ text: String, sessionID: String, entryID: String) {
        guard suite.string(forKey: dictationSessionIDKey) == sessionID else { return }
        let payload = PendingTextPayload(text: text, sessionID: sessionID, entryID: entryID, timestamp: Date())
        storePending(payload)
        setDictationPhase(.ready, sessionID: sessionID)
        DarwinNotificationCenter.post(.transcriptionReady)
    }

    static func updatePendingText(entryID: String, text: String) {
        guard let pending = peekPendingTextPayload(), pending.entryID == entryID else { return }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finishPending(pending)
            return
        }
        storePending(pending.edited(text))
        DarwinNotificationCenter.post(.transcriptionReady)
    }

    private static func storePending(_ payload: PendingTextPayload) {
        suite.set(try? JSONEncoder().encode(payload), forKey: pendingTextKey)
    }

    private static func storedPending() -> PendingTextPayload? {
        if let data = suite.data(forKey: pendingTextKey) {
            return try? JSONDecoder().decode(PendingTextPayload.self, from: data)
        }
        // A result may still be waiting when the user upgrades.
        guard let text = suite.string(forKey: pendingTextKey),
              let session = suite.string(forKey: "pendingTranscribedTextSessionID"),
              let entry = suite.string(forKey: "pendingTextEntryID") else { return nil }
        return PendingTextPayload(text: text, sessionID: session, entryID: entry,
            timestamp: Date(timeIntervalSince1970: suite.double(forKey: "pendingTranscribedTextTimestamp")))
    }

    static func peekPendingTextPayload() -> PendingTextPayload? {
        guard let session = suite.string(forKey: dictationSessionIDKey) else { return nil }
        let state = dictationState()
        guard state.phase == .ready, state.sessionID == session else { return nil }
        guard let pending = storedPending(), pending.isValid(at: Date(), for: session) else {
            // A missing timestamp or a deleted result must not leave Start inert.
            if suite.string(forKey: dictationSessionIDKey) == session {
                clearPendingText()
                clearDictationSession()
            }
            return nil
        }
        return pending
    }

    @discardableResult
    static func finishPending(_ expected: PendingTextPayload) -> Bool {
        guard peekPendingTextPayload() == expected else { return false }
        clearPendingText()
        clearDictationSession()
        return true
    }

    static func clearPendingText() {
        suite.removeObject(forKey: pendingTextKey)
        suite.removeObject(forKey: "pendingTextEntryID")
        suite.removeObject(forKey: "pendingTranscribedTextTimestamp")
        suite.removeObject(forKey: "pendingTranscribedTextSessionID")
    }

    // MARK: - Dictation Request Flag

    /// Sets a flag indicating the keyboard has requested dictation.
    static func setDictationRequested(_ requested: Bool) {
        suite.set(requested, forKey: dictationRequestedKey)
    }

    /// Checks and clears the dictation-requested flag.
    static func consumeDictationRequested() -> Bool {
        let requested = suite.bool(forKey: dictationRequestedKey)
        if requested {
            suite.set(false, forKey: dictationRequestedKey)
        }
        return requested
    }

    // MARK: - Dictation Session

    private static let destinationKey = "dictationDestination"

    static func dictationDestination(for sessionID: String) -> DictationDestination? {
        guard let data = suite.data(forKey: destinationKey),
              let destination = try? JSONDecoder().decode(DictationDestination.self, from: data),
              destination.sessionID == sessionID, destination.isValid else { return nil }
        return destination
    }

    static func invalidateDestination(for sessionID: String) {
        guard suite.string(forKey: dictationSessionIDKey) == sessionID else { return }
        suite.removeObject(forKey: destinationKey)
    }

    static func beginDictationSession(destination: DictationDestination) {
        let sessionID = destination.sessionID
        setInPlaceSession(nil)
        suite.set(try? JSONEncoder().encode(destination), forKey: destinationKey)
        clearLivePreview()
        suite.removeObject(forKey: "dictationPauseRequest")
        suite.set(sessionID, forKey: dictationSessionIDKey)
        suite.set(Date().timeIntervalSince1970, forKey: dictationSessionTimestampKey)
        suite.set(false, forKey: dictationAbandonedKey)
        suite.removeObject(forKey: dictationFailureReasonKey)
        suite.set(false, forKey: dictationStopRequestedKey)
        suite.removeObject(forKey: dictationStopSessionIDKey)
        clearPendingText()
        setDictationPhase(.preparing, sessionID: sessionID)
    }

    static func currentDictationSessionID() -> String? {
        guard let sessionID = suite.string(forKey: dictationSessionIDKey), !sessionID.isEmpty else {
            return nil
        }

        let phase = dictationState().phase
        if phase == .ready {
            return peekPendingTextPayload()?.sessionID
        }
        let timestamp = suite.double(forKey: dictationSessionTimestampKey)
        let lifetime: TimeInterval
        switch phase {
        case .recording, .paused, .processing:
            lifetime = 60 * 60
        default:
            lifetime = TimeInterval(dictationSessionDurationMinutes() * 60)
        }
        if timestamp > 0, Date().timeIntervalSince1970 - timestamp >= lifetime {
            abandonDictationSession(reason: "Dictation timed out. Saved text and recordings remain in Murmur.")
            clearDictationSession()
            return nil
        }

        return sessionID
    }

    static func dictationSessionAge() -> TimeInterval? {
        let timestamp = suite.double(forKey: dictationSessionTimestampKey)
        guard timestamp > 0 else { return nil }
        return Date().timeIntervalSince1970 - timestamp
    }

    static func clearDictationSession() {
        setInPlaceSession(nil)
        suite.removeObject(forKey: destinationKey)
        clearLivePreview()
        suite.removeObject(forKey: "dictationPauseRequest")
        suite.removeObject(forKey: dictationSessionIDKey)
        suite.removeObject(forKey: dictationSessionTimestampKey)
        suite.removeObject(forKey: dictationFailureReasonKey)
        suite.set(false, forKey: dictationStopRequestedKey)
        suite.removeObject(forKey: dictationStopSessionIDKey)
        setDictationPhase(.idle, sessionID: nil)
    }

    static func abandonDictationSession(reason: String? = nil) {
        suite.removeObject(forKey: destinationKey)
        suite.set(true, forKey: dictationAbandonedKey)
        if let reason, !reason.isEmpty {
            suite.set(reason, forKey: dictationFailureReasonKey)
        } else {
            suite.removeObject(forKey: dictationFailureReasonKey)
        }
        setDictationPhase(
            .failed,
            sessionID: suite.string(forKey: dictationSessionIDKey)
        )
        // Signal the keyboard that the dictation was abandoned
        DarwinNotificationCenter.post(.dictationAbandoned)
    }

    static func consumeAbandonedDictationSession() -> AbandonedSessionPayload? {
        guard suite.bool(forKey: dictationAbandonedKey) else { return nil }
        let payload = AbandonedSessionPayload(
            sessionID: suite.string(forKey: dictationSessionIDKey),
            reason: suite.string(forKey: dictationFailureReasonKey)
        )
        suite.set(false, forKey: dictationAbandonedKey)
        suite.removeObject(forKey: dictationFailureReasonKey)
        return payload
    }

    // MARK: - Dictation State

    static func setDictationPhase(_ phase: DictationPhase, sessionID: String?) {
        let previous = dictationState()
        if previous.phase != phase || previous.sessionID != sessionID {
            suite.set(Date().timeIntervalSince1970, forKey: phaseTimestampKey)
        }
        suite.set(phase.rawValue, forKey: dictationPhaseKey)
        if let sessionID, !sessionID.isEmpty {
            suite.set(sessionID, forKey: dictationPhaseSessionIDKey)
        } else {
            suite.removeObject(forKey: dictationPhaseSessionIDKey)
        }
        DarwinNotificationCenter.post(.dictationStateChanged)
    }

    static func dictationState() -> DictationState {
        let phase = suite.string(forKey: dictationPhaseKey)
            .flatMap(DictationPhase.init(rawValue:)) ?? .idle
        return DictationState(
            phase: phase,
            sessionID: suite.string(forKey: dictationPhaseSessionIDKey)
        )
    }

    static func requestDictationStop(sessionID: String) {
        suite.set(true, forKey: dictationStopRequestedKey)
        suite.set(sessionID, forKey: dictationStopSessionIDKey)
        DarwinNotificationCenter.post(.dictationStopRequested)
    }

    static func consumeDictationStopRequest(matching sessionID: String?) -> Bool {
        guard suite.bool(forKey: dictationStopRequestedKey) else { return false }
        let requestedSessionID = suite.string(forKey: dictationStopSessionIDKey)
        guard requestedSessionID == nil || requestedSessionID == sessionID else {
            return false
        }
        suite.set(false, forKey: dictationStopRequestedKey)
        suite.removeObject(forKey: dictationStopSessionIDKey)
        return true
    }

    // MARK: - Model Ready

    static func setModelReady(_ ready: Bool, progressText: String? = nil) {
        suite.set(ready, forKey: modelReadyKey)
        suite.set(Date().timeIntervalSince1970, forKey: modelReadyTimestampKey)
        if let progressText, !progressText.isEmpty {
            suite.set(progressText, forKey: modelLoadingProgressKey)
        } else {
            suite.removeObject(forKey: modelLoadingProgressKey)
        }
        // Signal the keyboard that model state changed
        DarwinNotificationCenter.post(.modelStateChanged)
    }

    static func updateModelLoadingProgress(_ text: String?) {
        if let text, !text.isEmpty {
            suite.set(text, forKey: modelLoadingProgressKey)
        } else {
            suite.removeObject(forKey: modelLoadingProgressKey)
        }
        suite.set(Date().timeIntervalSince1970, forKey: modelReadyTimestampKey)
    }

    static func isModelReady() -> Bool {
        suite.bool(forKey: modelReadyKey)
    }

    static func modelReadyTimestamp() -> Date? {
        let timestamp = suite.double(forKey: modelReadyTimestampKey)
        guard timestamp > 0 else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }

    static func modelLoadingProgress() -> String? {
        suite.string(forKey: modelLoadingProgressKey)
    }

    // MARK: - Keyboard Active Flag

    private static let keyboardActiveKey = "keyboardExtensionActive"

    /// Called by the keyboard extension when it loads, to signal the main app.
    static func setKeyboardActive(_ active: Bool) {
        suite.set(active, forKey: keyboardActiveKey)
    }

    /// Returns whether the keyboard extension has been activated at least once.
    static func isKeyboardActive() -> Bool {
        suite.bool(forKey: keyboardActiveKey)
    }

    // MARK: - Keyboard Presence

    private static let keyboardSeenKey = "keyboardVisibleAt"
    private static let keyboardClaimKey = "shortcutKeyboardClaim"

    static func setKeyboardVisible(_ visible: Bool, at now: Date = Date()) {
        if visible { suite.set(now.timeIntervalSince1970, forKey: keyboardSeenKey) }
        else { suite.removeObject(forKey: keyboardSeenKey) }
    }

    static func isKeyboardVisible(at now: Date = Date()) -> Bool {
        KeyboardPresence.isVisible(lastSeen: suite.double(forKey: keyboardSeenKey), now: now)
    }

    /// Asks the visible keyboard to own a dictation the app is starting.
    static func requestKeyboardClaim(sessionID: String) {
        suite.set(sessionID, forKey: keyboardClaimKey)
        DarwinNotificationCenter.post(.keyboardClaimRequested)
    }

    static func pendingKeyboardClaim() -> String? {
        suite.string(forKey: keyboardClaimKey)
    }

    static func clearKeyboardClaim() {
        suite.removeObject(forKey: keyboardClaimKey)
    }

    // MARK: - Keyboard Setup Report

    private static let onboardingAttemptIDKey = "onboardingSetupAttemptID"
    private static let keyboardSetupReportKey = "keyboardSetupReport"

    /// Starts a fresh setup attempt. Any previous attempt ID is replaced, so
    /// stale keyboard reports cannot satisfy the new run.
    static func startOnboardingSetupAttempt() -> String {
        let attemptID = UUID().uuidString
        suite.set(attemptID, forKey: onboardingAttemptIDKey)
        suite.removeObject(forKey: keyboardSetupReportKey)
        return attemptID
    }

    /// Returns the active attempt ID, or nil once onboarding is complete or
    /// has not started.
    static func activeOnboardingAttemptID() -> String? {
        suite.string(forKey: onboardingAttemptIDKey)
    }

    static func endOnboardingSetupAttempt() {
        suite.removeObject(forKey: onboardingAttemptIDKey)
        clearKeyboardSetupReport()
    }

    /// Fresh setup state reported by the keyboard for the current onboarding
    /// attempt. The app resets the token when onboarding starts so reports from
    /// an earlier run cannot satisfy a later requirement.
    typealias KeyboardSetupReport = OnboardingKeyboardReport

    static func setKeyboardSetupReport(
        attemptID: String,
        isActive: Bool,
        hasFullAccess: Bool,
        typed: Bool,
        typedWithFullAccess: Bool
    ) {
        let report: [String: Any] = [
            "attemptID": attemptID,
            "isActive": isActive,
            "hasFullAccess": hasFullAccess,
            "typed": typed,
            "typedWithFullAccess": typedWithFullAccess,
            "timestamp": Date().timeIntervalSince1970,
        ]
        suite.set(report, forKey: keyboardSetupReportKey)
    }

    static func keyboardSetupReport() -> KeyboardSetupReport? {
        guard let raw = suite.dictionary(forKey: keyboardSetupReportKey),
              let attemptID = raw["attemptID"] as? String,
              let timestamp = raw["timestamp"] as? Double,
              timestamp > 0 else {
            return nil
        }
        return KeyboardSetupReport(
            attemptID: attemptID,
            isActive: raw["isActive"] as? Bool ?? false,
            hasFullAccess: raw["hasFullAccess"] as? Bool ?? false,
            typed: raw["typed"] as? Bool ?? false,
            typedWithFullAccess: raw["typedWithFullAccess"] as? Bool ?? false,
            timestamp: Date(timeIntervalSince1970: timestamp)
        )
    }

    static func clearKeyboardSetupReport() {
        suite.removeObject(forKey: keyboardSetupReportKey)
    }

    // MARK: - Full Access Flag

    private static let fullAccessKey = "keyboardFullAccessGranted"

    /// Called by the keyboard extension to signal whether Full Access is granted.
    static func setFullAccessGranted(_ granted: Bool) {
        suite.set(granted, forKey: fullAccessKey)
    }

    /// Returns whether the keyboard extension has Full Access.
    static func isFullAccessGranted() -> Bool {
        suite.bool(forKey: fullAccessKey)
    }

    // MARK: - Formatting Context

    private static let dictationSurfaceKey = "dictationSurfaceHint"
    private static let dictationContextBeforeKey = "dictationContextBefore"
    private static let dictationContextAfterKey = "dictationContextAfter"

    /// Records the kind of field a dictation started from, plus the text on
    /// either side of the cursor, so the formatter can shape the result for the
    /// surface (a chat reply reads differently from an email) and join an
    /// existing sentence cleanly — the iOS version of the context Amical reads
    /// from the active app. The surface travels as a raw string because the
    /// keyboard extension and the app keep separate copies of the type.
    static func setDictationContext(
        surface: String,
        before: String?,
        after: String?
    ) {
        suite.set(surface, forKey: dictationSurfaceKey)
        if let before, !before.isEmpty {
            suite.set(before, forKey: dictationContextBeforeKey)
        } else {
            suite.removeObject(forKey: dictationContextBeforeKey)
        }
        if let after, !after.isEmpty {
            suite.set(after, forKey: dictationContextAfterKey)
        } else {
            suite.removeObject(forKey: dictationContextAfterKey)
        }
    }

    /// Drops a context that will never be used — a cancelled dictation must not
    /// shape the next one.
    static func clearDictationContext() {
        suite.removeObject(forKey: dictationSurfaceKey)
        suite.removeObject(forKey: dictationContextBeforeKey)
        suite.removeObject(forKey: dictationContextAfterKey)
    }

    /// Reads the context and clears it, so a hint never leaks into the next
    /// dictation and the before/after text is only sent once.
    static func consumeDictationContext() -> (
        surface: String?,
        before: String?,
        after: String?
    ) {
        let surface = suite.string(forKey: dictationSurfaceKey)
        let before = suite.string(forKey: dictationContextBeforeKey)
        let after = suite.string(forKey: dictationContextAfterKey)

        clearDictationContext()

        return (surface, before, after)
    }
}

struct FormattingStyleChoice: Hashable, Sendable {
    let rawValue: String
    let title: String
}

struct AbandonedSessionPayload: Sendable {
    let sessionID: String?
    let reason: String?
}

enum DictationPhase: String, Sendable {
    case idle
    case preparing
    case recording
    case paused
    case processing
    case ready
    case failed
}

struct DictationState: Sendable {
    let phase: DictationPhase
    let sessionID: String?
}
