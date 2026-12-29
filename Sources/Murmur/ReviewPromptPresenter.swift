import StoreKit
import UIKit

/// Asks StoreKit for a review at a quiet moment after the stored timer allows it.
@MainActor
enum ReviewPromptPresenter {
    private static var pendingCheck: Task<Void, Never>?

    static func bootstrap() {
        if UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") {
            ReviewPromptStore.markOnboardingComplete()
        }
        ReviewPromptStore.prepareLaunch(priorInstall: ReviewPromptStore.priorInstallEvidence())
    }

    static func recordQualifyingUse() {
        ReviewPromptStore.recordQualifyingUse()
    }

    static func considerPresenting(after delay: Duration = .milliseconds(700)) {
        pendingCheck?.cancel()
        pendingCheck = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            presentIfAppropriate()
        }
    }

    static func presentIfAppropriate() {
        let capture = CaptureCoordinator.shared
        let busy = capture.recorder.isRecording
            || capture.recorder.isStarting
            || capture.isProcessing
            || capture.captureStartPending
            || capture.isDictationFromKeyboard
        let onboardingComplete = UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
        guard UIApplication.shared.applicationState == .active else { return }
        guard ReviewPromptStore.shouldRequest(
            naturalMoment: true,
            busy: busy,
            onboardingComplete: onboardingComplete
        ) else { return }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }

        if #available(iOS 18.0, *) {
            AppStore.requestReview(in: scene)
        } else {
            SKStoreReviewController.requestReview(in: scene)
        }
        ReviewPromptStore.markRequested()
    }
}
