@preconcurrency import ActivityKit
import Foundation

/// Attributes shared with the widget extension. The identical definition lives
/// in `Sources/MurmurWidget/MurmurWidget.swift`; ActivityKit matches activities
/// by this type's name, so both copies must stay in sync.
struct MurmurDictationAttributes: ActivityAttributes, Sendable {
    struct ContentState: Codable, Hashable, Sendable {
        /// When dictation started; the island renders a live timer from this.
        var startedAt: Date
        var isPaused: Bool = false
        /// Set while the background session waits for the next dictation.
        var standbyUntil: Date? = nil
        /// Set for dictation started from the Action Button or Shortcuts.
        var shortcut: ShortcutPhase? = nil
    }

    enum ShortcutPhase: String, Codable, Sendable {
        case listening, transcribing, copyPending
    }

    /// Shown on the Lock Screen / expanded island.
    var title: String
}

/// One Live Activity covers a whole background session. iOS only lets an app
/// start an activity in the foreground or from a LiveActivityIntent, so later
/// dictations update this one.
@MainActor
enum MurmurDictationLiveActivity {
    private typealias State = MurmurDictationAttributes.ContentState
    private static var desired: State?
    private static var updateTask: Task<Void, Never>?

    @discardableResult
    static func start(shortcut: Bool = false) -> Bool {
        show(State(startedAt: Date(), shortcut: shortcut ? .listening : nil))
        return isRunning
    }

    static var isEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    static var isRunning: Bool { desired != nil && !liveActivities.isEmpty }

    @discardableResult
    static func showShortcut(_ phase: MurmurDictationAttributes.ShortcutPhase, adopt: Bool = false) -> Bool {
        guard var state = desired, adopt || state.shortcut != nil else { return false }
        state.shortcut = phase
        state.standbyUntil = nil
        state.isPaused = false
        show(state)
        return isRunning
    }

    static func showStandby(until expiry: Date) {
        show(State(startedAt: Date(), standbyUntil: expiry))
    }

    static func end() {
        desired = nil
        schedule()
    }

    static func setPaused(_ paused: Bool) {
        guard var state = desired, state.standbyUntil == nil else { return }
        state.isPaused = paused
        show(state)
    }

    /// Clears anything left over from a previous run (for example if the app was
    /// killed mid-recording).
    static func endAllImmediately() {
        end()
    }

    private static func show(_ state: State) {
        desired = state
        if liveActivities.isEmpty {
            guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            do {
                _ = try Activity.request(
                    attributes: MurmurDictationAttributes(title: "Murmur is listening"),
                    content: content(for: state)
                )
            } catch {
                print("[Murmur] Could not start Live Activity: \(error.localizedDescription)")
            }
            return
        }
        schedule()
    }

    private static var liveActivities: [Activity<MurmurDictationAttributes>] {
        Activity<MurmurDictationAttributes>.activities.filter { $0.activityState == .active || $0.activityState == .stale }
    }

    private static func content(for state: State) -> ActivityContent<State> {
        ActivityContent(state: state, staleDate: state.standbyUntil ?? Date().addingTimeInterval(15 * 60))
    }

    /// Applies the latest state in order, so a late end cannot remove a newer start.
    private static func schedule() {
        let previous = updateTask
        updateTask = Task {
            await previous?.value
            for activity in liveActivities {
                if let desired {
                    await activity.update(content(for: desired))
                } else {
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
    }
}
