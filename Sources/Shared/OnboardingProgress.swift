import Foundation

/// A fresh keyboard report that belongs to one onboarding attempt.
struct OnboardingKeyboardReport: Equatable, Sendable {
    let attemptID: String
    let isActive: Bool
    let hasFullAccess: Bool
    /// The extension inserted a letter or number during this attempt.
    let typed: Bool
    /// The extension inserted a letter or number with Full Access on, after
    /// that access was granted for this attempt.
    let typedWithFullAccess: Bool
    let timestamp: Date

    /// The only state that unlocks the keyboard page: the Murmur extension
    /// loaded and delivered text in this attempt.
    var confirmsKeyboardInput: Bool {
        isActive && typed
    }

    /// The only state that unlocks the Full Access page: a fresh typing proof
    /// delivered while the extension reports Full Access.
    var confirmsFullAccess: Bool {
        confirmsKeyboardInput && hasFullAccess && typedWithFullAccess
    }
}

/// Combines a live keyboard report with the current attempt and the app's
/// test-field edit timing so stale or unrelated reports cannot unlock a step.
struct OnboardingKeyboardVerification: Equatable, Sendable {
    let keyboardVerified: Bool
    let fullAccessVerified: Bool

    init(
        report: OnboardingKeyboardReport?,
        activeAttemptID: String?,
        attemptStartedAt: Date?,
        pageEnteredAt: Date?,
        lastTestFieldChange: Date?,
        fieldTypingWindow: TimeInterval = 5
    ) {
        guard let activeAttemptID,
              let report,
              report.attemptID == activeAttemptID,
              let attemptStartedAt, report.timestamp >= attemptStartedAt,
              report.confirmsKeyboardInput,
              let pageEnteredAt, report.timestamp >= pageEnteredAt,
              let lastTestFieldChange,
              lastTestFieldChange >= pageEnteredAt,
              abs(lastTestFieldChange.timeIntervalSince(report.timestamp)) <= fieldTypingWindow else {
            keyboardVerified = false
            fullAccessVerified = false
            return
        }
        keyboardVerified = true
        fullAccessVerified = report.confirmsFullAccess
    }
}

/// Live observation for the keyboard and Full Access pages.
struct KeyboardChecklistObservation: Equatable, Sendable {
    let startedAt: Date
    var keyboardLoaded = false
    var typedInTestField = false
    var fullAccessGranted = false

    init(startedAt: Date) {
        self.startedAt = startedAt
    }

    mutating func refresh(
        report: OnboardingKeyboardReport?,
        attemptID: String?,
        keyboardVerified: Bool
    ) {
        let fresh = report?.attemptID == attemptID
            && report.map { $0.timestamp >= startedAt && $0.isActive } ?? false
        keyboardLoaded = fresh
        typedInTestField = keyboardVerified
        fullAccessGranted = keyboardVerified && fresh && report?.confirmsFullAccess == true
    }
}

/// Pure, testable rules for the required onboarding sequence.
///
/// Each step has exactly one requirement. The UI reads `isSatisfied` to decide
/// whether Continue is enabled, and the keyboard extension reports only fresh
/// state for the current attempt so earlier runs cannot unlock a step.
struct OnboardingProgress: Equatable, Sendable {
    enum Step: Int, CaseIterable, Sendable {
        case welcome
        case microphone
        case model
        case keyboard
        case ready
    }

    var currentStep: Step = .welcome
    var microphoneAllowed = false
    var modelSelected = false
    /// A fresh, same-attempt report must prove the keyboard typed into the
    /// test field. Stale flags and a bare extension load do not count.
    var keyboardVerified = false
    /// A fresh, same-attempt report must prove Full Access while typing.
    var fullAccessVerified = false

    /// Kept as explicit aliases for the page UI.
    var keyboardDetected: Bool { keyboardVerified }
    var fullAccessGranted: Bool { fullAccessVerified }

    var requirements: [Requirement] {
        [
            Requirement(kind: .microphone, isSatisfied: microphoneAllowed),
            Requirement(kind: .model, isSatisfied: modelSelected),
            Requirement(kind: .keyboard, isSatisfied: keyboardVerified),
            Requirement(kind: .fullAccess, isSatisfied: fullAccessVerified),
        ]
    }

    struct Requirement: Equatable, Sendable {
        enum Kind: CaseIterable, Sendable {
            case microphone
            case model
            case keyboard
            case fullAccess
        }

        let kind: Kind
        let isSatisfied: Bool
    }

    /// A single fresh edit from Murmur proves both requirements.
    mutating func applyKeyboardVerification(_ verification: OnboardingKeyboardVerification) {
        guard currentStep == .keyboard else { return }
        keyboardVerified = verification.keyboardVerified
        fullAccessVerified = verification.fullAccessVerified
    }

    mutating func resetKeyboardTest() {
        keyboardVerified = false
        fullAccessVerified = false
    }

    var canContinue: Bool {
        switch currentStep {
        case .welcome:
            return true
        case .microphone:
            return microphoneAllowed
        case .model:
            return modelSelected
        case .keyboard:
            return keyboardVerified && fullAccessVerified
        case .ready:
            return allRequirementsMet
        }
    }

    var allRequirementsMet: Bool {
        requirements.allSatisfy(\.isSatisfied)
    }

    var blockingReason: String? {
        guard !canContinue else { return nil }
        switch currentStep {
        case .welcome, .ready:
            return "Finish the earlier setup steps first."
        case .microphone:
            return "Allow microphone access to continue."
        case .model:
            return "Choose a speech model to continue."
        case .keyboard:
            return "Enable Full Access, then type a letter with Murmur."
        }
    }

    var canGoBack: Bool {
        currentStep != .welcome
    }

    mutating func advance() -> Bool {
        guard canContinue, let next = Step(rawValue: currentStep.rawValue + 1) else {
            return false
        }
        currentStep = next
        if next == .keyboard { resetKeyboardTest() }
        return true
    }

    mutating func goBack() -> Bool {
        guard canGoBack, let previous = Step(rawValue: currentStep.rawValue - 1) else {
            return false
        }
        currentStep = previous
        if previous == .keyboard { resetKeyboardTest() }
        return true
    }
}
