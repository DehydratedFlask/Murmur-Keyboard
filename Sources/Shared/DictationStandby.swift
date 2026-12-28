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

    private(set) var expiresAt: Date?
    private(set) var duration: TimeInterval = 0
    private(set) var isBusy = false
    private(set) var endReason: StandbyEndReason?
    private(set) var unloadAfterCapture = false

    var isActive: Bool { expiresAt != nil }

    static func effectiveDuration(minutes: Int, lowPower: Bool) -> TimeInterval {
        let requested = TimeInterval(max(0, minutes) * 60)
        return lowPower ? min(requested, lowPowerLimit) : requested
    }

    @discardableResult
    mutating func arm(duration: TimeInterval, now: Date, busy: Bool) -> Bool {
        guard duration > 0 else {
            end(.disabled)
            return false
        }
        self.duration = duration
        isBusy = busy
        expiresAt = now.addingTimeInterval(duration)
        endReason = nil
        return true
    }

    mutating func captureBegan(now: Date) {
        guard isActive else { return }
        isBusy = true
        expiresAt = now.addingTimeInterval(duration)
    }

    /// Returns whether the model should now be released.
    mutating func captureEnded(now: Date) -> Bool {
        let unload = unloadAfterCapture
        unloadAfterCapture = false
        guard isActive else { return unload }
        isBusy = false
        let window = unload ? min(duration, Self.pressureLimit) : duration
        expiresAt = now.addingTimeInterval(window)
        return unload
    }

    mutating func updateDuration(_ newDuration: TimeInterval, now: Date) {
        guard isActive else { return }
        guard newDuration > 0 else {
            end(.disabled)
            return
        }
        duration = newDuration
        expiresAt = now.addingTimeInterval(newDuration)
    }

    func hasExpired(now: Date) -> Bool {
        guard let expiresAt, !isBusy else { return false }
        return now >= expiresAt
    }

    mutating func end(_ reason: StandbyEndReason) {
        guard isActive || reason == .disabled else { return }
        expiresAt = nil
        isBusy = false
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
                self.expiresAt = min(expiresAt, now.addingTimeInterval(Self.pressureLimit))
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

    static let lostMessage = "Murmur stopped running. Saved audio is in Murmur’s History."
}
