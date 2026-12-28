import Foundation

/// Why a background dictation session ended.
enum StandbyEndReason: String, Codable, Sendable {
    case idleTimeout
    case userEnded
    case disabled
    case memoryPressure
    case thermal
    case audioInterrupted
    case audioRouteChanged
    case audioUnavailable

    var keyboardMessage: String {
        switch self {
        case .idleTimeout: return "Dictation session timed out. Start opens Murmur again."
        case .userEnded: return "Dictation session ended."
        case .disabled: return "Dictation session is off."
        case .memoryPressure: return "Low memory ended the dictation session."
        case .thermal: return "This iPhone is warm, so the dictation session ended."
        case .audioInterrupted: return "Another app or a call took the microphone."
        case .audioRouteChanged: return "The audio device changed, so the dictation session ended."
        case .audioUnavailable: return "The microphone stopped responding."
        }
    }
}

enum StandbyModelState: String, Codable, Sendable {
    case ready, loading, unloaded, failed
}

/// The app's published view of its background session. Written as one value
/// so the keyboard never combines fields from two different moments.
struct StandbyLease: Codable, Equatable, Sendable {
    var processID: String
    var heartbeat: Date
    var expiresAt: Date?
    var model: StandbyModelState
    var modelLabel: String
    var captureSessionID: String?
    var fallbackSessionID: String?
    var endReason: StandbyEndReason?

    /// How long the keyboard trusts a lease after the last heartbeat.
    static let heartbeatLimit: TimeInterval = 6

    func isAlive(at now: Date) -> Bool {
        let age = now.timeIntervalSince(heartbeat)
        return age >= -2 && age < Self.heartbeatLimit
    }

    func availability(at now: Date) -> StandbyAvailability {
        guard isAlive(at: now) else { return .appUnavailable }
        guard let expiresAt else { return .ended(endReason) }
        if captureSessionID == nil, now >= expiresAt { return .ended(.idleTimeout) }
        return .ready(model: model)
    }
}

enum StandbyAvailability: Equatable, Sendable {
    case ready(model: StandbyModelState)
    case ended(StandbyEndReason?)
    case appUnavailable

    var canStartInPlace: Bool {
        if case .ready = self { return true }
        return false
    }
}

enum MemoryPressureLevel: Sendable { case warning, critical }

enum MemoryPressureResponse: Equatable, Sendable {
    case unloadModel
    case unloadModelAfterCapture
    case endStandbyAndUnload
}

/// Value-only owner of the background session window.
struct StandbyPolicy: Equatable, Sendable {
    static let lowPowerLimit: TimeInterval = 5 * 60
    static let pressureLimit: TimeInterval = 2 * 60
    /// Longest idle window a session may use.
    static let maximumDuration: TimeInterval = 60 * 60
    /// How long an idle session keeps the model in memory. The microphone
    /// session can outlast this; the next dictation reloads the model.
    static let modelRetention: TimeInterval = 20 * 60
    /// Below this much headroom before the process memory limit, release the model.
    static let minimumHeadroom: UInt64 = 150 * 1_048_576

    private(set) var expiresAt: Date?
    private(set) var duration: TimeInterval = 0
    private(set) var isBusy = false
    private(set) var endReason: StandbyEndReason?
    private(set) var unloadAfterCapture = false
    private(set) var idleSince: Date?
    /// Latest expiry allowed after memory pressure, until the next capture.
    private var pressureDeadline: Date?

    var isActive: Bool { expiresAt != nil }

    static func effectiveDuration(minutes: Int, lowPower: Bool, hot: Bool = false) -> TimeInterval {
        let requested = min(TimeInterval(max(0, minutes) * 60), maximumDuration)
        return lowPower || hot ? min(requested, lowPowerLimit) : requested
    }

    /// `available` is `os_proc_available_memory()`, which is 0 when unknown.
    static func isHeadroomLow(_ available: UInt64) -> Bool {
        available > 0 && available < minimumHeadroom
    }

    func shouldReleaseModel(now: Date) -> Bool {
        guard isActive, !isBusy, let idleSince else { return false }
        return now.timeIntervalSince(idleSince) >= Self.modelRetention
    }

    @discardableResult
    mutating func arm(duration: TimeInterval, now: Date, busy: Bool) -> Bool {
        guard duration > 0 else {
            end(.disabled)
            return false
        }
        self.duration = duration
        pressureDeadline = nil
        isBusy = busy
        idleSince = busy ? nil : now
        expiresAt = now.addingTimeInterval(duration)
        endReason = nil
        return true
    }

    mutating func captureBegan(now: Date) {
        guard isActive else { return }
        pressureDeadline = nil
        isBusy = true
        idleSince = nil
        expiresAt = now.addingTimeInterval(duration)
    }

    /// Returns whether the model should now be released.
    mutating func captureEnded(now: Date) -> Bool {
        let unload = unloadAfterCapture
        unloadAfterCapture = false
        guard isActive else { return unload }
        isBusy = false
        idleSince = now
        pressureDeadline = unload ? now.addingTimeInterval(Self.pressureLimit) : nil
        expiresAt = expiry(from: now)
        return unload
    }

    mutating func updateDuration(_ newDuration: TimeInterval, now: Date) {
        guard isActive else { return }
        guard newDuration > 0 else {
            end(.disabled)
            return
        }
        duration = newDuration
        // Power, thermal and scene changes aren't fresh microphone activity.
        expiresAt = expiry(from: idleSince ?? now)
    }

    private func expiry(from now: Date) -> Date {
        let full = now.addingTimeInterval(duration)
        guard let pressureDeadline else { return full }
        return min(full, pressureDeadline)
    }

    func hasExpired(now: Date) -> Bool {
        guard let expiresAt, !isBusy else { return false }
        return now >= expiresAt
    }

    mutating func end(_ reason: StandbyEndReason) {
        guard isActive || reason == .disabled else { return }
        expiresAt = nil
        pressureDeadline = nil
        isBusy = false
        idleSince = nil
        endReason = reason
    }

    mutating func respond(to level: MemoryPressureLevel, capturing: Bool, now: Date) -> MemoryPressureResponse {
        if capturing {
            unloadAfterCapture = true
            return .unloadModelAfterCapture
        }
        switch level {
        case .critical:
            end(.memoryPressure)
            return .endStandbyAndUnload
        case .warning:
            if let expiresAt {
                let deadline = min(pressureDeadline ?? .distantFuture, now.addingTimeInterval(Self.pressureLimit))
                pressureDeadline = deadline
                self.expiresAt = min(expiresAt, deadline)
            }
            return .unloadModel
        }
    }
}

/// Keyboard-side decisions about a dictation owned by the app process.
enum DictationWatchdog {
    static let acknowledgementLimit: TimeInterval = 2.5
    static let startLimit: TimeInterval = 8
    static let stopLimit: TimeInterval = 4
    /// Past this, the user has moved on, so opening Murmur would be a surprise.
    static let staleStartLimit: TimeInterval = 20

    enum Decision: Equatable, Sendable {
        case wait
        case openApp
        case resendStop
        case recover(String)
    }

    static func evaluate(
        phase: DictationPhase,
        sessionID: String,
        startedInPlace: Bool,
        elapsed: TimeInterval,
        lease: StandbyLease?,
        stopPending: Bool,
        now: Date
    ) -> Decision {
        let alive = lease?.isAlive(at: now) ?? false
        switch phase {
        case .preparing:
            guard startedInPlace else { return .wait }
            if elapsed >= staleStartLimit { return .recover(staleStartMessage) }
            guard alive, let lease else { return .openApp }
            if lease.fallbackSessionID == sessionID { return .openApp }
            if lease.captureSessionID == sessionID {
                return elapsed >= startLimit ? .openApp : .wait
            }
            if lease.expiresAt == nil || elapsed >= acknowledgementLimit { return .openApp }
            return .wait
        case .recording:
            return alive ? .wait : .recover(lostMessage)
        case .paused:
            // Without a background session a paused engine lets iOS suspend the app.
            if startedInPlace, !alive { return .recover(lostMessage) }
            return .wait
        case .processing:
            guard alive else { return .recover(lostMessage) }
            if stopPending, elapsed >= stopLimit { return .resendStop }
            return .wait
        case .idle, .ready, .failed:
            return .wait
        }
    }

    static let staleStartMessage = "Dictation didn’t start. Tap to try again."
    static let lostMessage = "Murmur stopped running. Saved audio is in Murmur’s History."
}

/// Decisions for dictation started from the Action Button or Shortcuts.
enum ShortcutDictation {
    enum CaptureState: Equatable, Sendable {
        case idle, starting, recording, processing
    }

    enum Action: Equatable, Sendable {
        case start
        case stop
    }

    /// The same shortcut starts and stops, so a second press always finishes.
    /// During transcription it waits for and delivers the result.
    static func action(for state: CaptureState) -> Action {
        switch state {
        case .idle: return .start
        case .starting, .recording, .processing: return .stop
        }
    }

    /// iOS only allows recording from a background shortcut with a Live Activity
    /// and microphone access that was granted earlier.
    static func canStartInPlace(supportsBackgroundRecording: Bool, microphoneGranted: Bool, liveActivitiesEnabled: Bool) -> Bool {
        supportsBackgroundRecording && microphoneGranted && liveActivitiesEnabled
    }

    enum Delivery: Equatable, Sendable {
        case keyboard
        case clipboard
        case openAppToCopy
        case history
    }

    static func delivery(copiesToClipboard: Bool, keyboardVisible: Bool, appActive: Bool) -> Delivery {
        guard copiesToClipboard else { return .history }
        if appActive { return .clipboard }
        if keyboardVisible { return .keyboard }
        return .openAppToCopy
    }

    /// Longest a shortcut waits for the transcript before returning.
    static let resultTimeout: TimeInterval = 20
    /// How long the app waits for a visible keyboard to take over a dictation.
    static let keyboardClaimTimeout: TimeInterval = 0.6
    /// A clipboard result that could not be copied is kept this long.
    static let pendingClipboardLifetime: TimeInterval = 15 * 60
}

enum ShortcutResult: Equatable, Sendable {
    case none
    case started
    case inserted
    case copied
    case needsAppToCopy
    case saved
    case failed(String)
    case timedOut
}

/// Whether the Murmur keyboard is on screen, refreshed while it is visible.
enum KeyboardPresence {
    static let limit: TimeInterval = 3

    static func isVisible(lastSeen: TimeInterval, now: Date) -> Bool {
        guard lastSeen > 0 else { return false }
        let age = now.timeIntervalSince1970 - lastSeen
        return age >= -1 && age < limit
    }
}

/// A clipboard result waiting for Murmur to be in the foreground.
struct PendingClipboard: Codable, Equatable, Sendable {
    var text: String
    var createdAt: Date

    func isFresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince(createdAt)
        return age >= -5 && age < ShortcutDictation.pendingClipboardLifetime
    }
}
