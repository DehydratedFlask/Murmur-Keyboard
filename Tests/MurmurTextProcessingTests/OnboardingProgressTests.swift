import XCTest
@testable import MurmurKeyboardTyping

final class OnboardingProgressTests: XCTestCase {
    func testEveryStepBlocksUntilItsRequirementIsMet() {
        var progress = OnboardingProgress()

        XCTAssertEqual(progress.currentStep, .welcome)
        XCTAssertTrue(progress.canContinue)
        XCTAssertTrue(progress.advance())
        XCTAssertEqual(progress.currentStep, .microphone)

        XCTAssertFalse(progress.canContinue)
        XCTAssertFalse(progress.advance())
        progress.microphoneAllowed = true
        XCTAssertTrue(progress.advance())
        XCTAssertEqual(progress.currentStep, .model)

        XCTAssertFalse(progress.canContinue)
        progress.modelReady = true
        XCTAssertTrue(progress.advance())
        XCTAssertEqual(progress.currentStep, .keyboard)

        XCTAssertFalse(progress.canContinue)
        progress.keyboardVerified = true
        XCTAssertTrue(progress.advance())
        XCTAssertEqual(progress.currentStep, .fullAccess)

        XCTAssertFalse(progress.canContinue)
        progress.fullAccessVerified = true
        XCTAssertTrue(progress.advance())
        XCTAssertEqual(progress.currentStep, .ready)
        XCTAssertTrue(progress.canContinue)
        XCTAssertTrue(progress.allRequirementsMet)
    }

    func testEachPageRequiresItsOwnFullAccessKeystrokeAndReadyKeepsBoth() {
        let start = Date(timeIntervalSince1970: 1_000)
        func verification(_ id: String, access: Bool = true, offset: TimeInterval = 1) -> OnboardingKeyboardVerification {
            let report = OnboardingKeyboardReport(
                attemptID: id, isActive: true, hasFullAccess: access, typed: true,
                typedWithFullAccess: access, timestamp: start.addingTimeInterval(offset)
            )
            return OnboardingKeyboardVerification(
                report: report, activeAttemptID: "current", attemptStartedAt: start.addingTimeInterval(-10),
                pageEnteredAt: start, lastTestFieldChange: start.addingTimeInterval(1)
            )
        }

        var progress = OnboardingProgress(currentStep: .keyboard, microphoneAllowed: true, modelReady: true)
        progress.applyKeyboardVerification(verification("current", access: false))
        XCTAssertFalse(progress.advance())
        progress.applyKeyboardVerification(verification("current"))
        XCTAssertTrue(progress.advance())
        XCTAssertFalse(progress.canContinue)
        progress.applyKeyboardVerification(verification("previous"))
        XCTAssertFalse(progress.advance())
        progress.applyKeyboardVerification(verification("current", offset: -1))
        XCTAssertFalse(progress.advance())
        progress.applyKeyboardVerification(verification("current"))
        XCTAssertTrue(progress.advance())
        XCTAssertEqual(progress.currentStep, .ready)
        progress.applyKeyboardVerification(verification("expired"))
        XCTAssertTrue(progress.allRequirementsMet)
        XCTAssertTrue(progress.goBack())
        XCTAssertFalse(progress.canContinue)
        XCTAssertTrue(progress.keyboardVerified)
        XCTAssertTrue(progress.goBack())
        XCTAssertFalse(progress.keyboardVerified)
    }

    func testFullAccessRequiresKeyboardVerificationToo() {
        let progress = OnboardingProgress(
            currentStep: .fullAccess,
            microphoneAllowed: true,
            modelReady: true,
            keyboardVerified: false,
            fullAccessVerified: true
        )
        XCTAssertFalse(progress.canContinue)
        XCTAssertFalse(progress.allRequirementsMet)
        XCTAssertEqual(progress.blockingReason, "Switch to the Murmur keyboard and type one letter in the test field first.")
    }

    func testCannotAdvancePastReadyOrGoBackFromWelcome() {
        var progress = OnboardingProgress(
            currentStep: .ready,
            microphoneAllowed: true,
            modelReady: true,
            keyboardVerified: true,
            fullAccessVerified: true
        )
        XCTAssertFalse(progress.advance())
        XCTAssertEqual(progress.currentStep, .ready)

        var welcome = OnboardingProgress()
        XCTAssertFalse(welcome.canGoBack)
        XCTAssertFalse(welcome.goBack())
    }

    func testBackNavigationAllowsEarlierPagesButNotSkippingRequirement() {
        var progress = OnboardingProgress(
            currentStep: .keyboard,
            microphoneAllowed: true,
            modelReady: true
        )
        XCTAssertTrue(progress.canGoBack)
        XCTAssertTrue(progress.goBack())
        XCTAssertEqual(progress.currentStep, .model)
        XCTAssertTrue(progress.canContinue)

        progress.microphoneAllowed = false
        XCTAssertTrue(progress.goBack())
        XCTAssertEqual(progress.currentStep, .microphone)
        XCTAssertFalse(progress.canContinue)
    }

    func testKeyboardReportRequiresFreshTypingAndFullAccess() {
        let base = OnboardingKeyboardReport(
            attemptID: "attempt-1",
            isActive: true,
            hasFullAccess: false,
            typed: false,
            typedWithFullAccess: false,
            timestamp: Date()
        )
        XCTAssertFalse(base.confirmsKeyboardInput)
        XCTAssertFalse(base.confirmsFullAccess)

        let typedWithoutFullAccess = OnboardingKeyboardReport(
            attemptID: "attempt-1",
            isActive: true,
            hasFullAccess: false,
            typed: true,
            typedWithFullAccess: false,
            timestamp: Date()
        )
        XCTAssertTrue(typedWithoutFullAccess.confirmsKeyboardInput)
        XCTAssertFalse(typedWithoutFullAccess.confirmsFullAccess)

        let fullAccessWithoutTyping = OnboardingKeyboardReport(
            attemptID: "attempt-1",
            isActive: true,
            hasFullAccess: true,
            typed: false,
            typedWithFullAccess: false,
            timestamp: Date()
        )
        XCTAssertFalse(fullAccessWithoutTyping.confirmsKeyboardInput)
        XCTAssertFalse(fullAccessWithoutTyping.confirmsFullAccess)

        let fullAccessBeforeTyping = OnboardingKeyboardReport(
            attemptID: "attempt-1",
            isActive: true,
            hasFullAccess: true,
            typed: true,
            typedWithFullAccess: false,
            timestamp: Date()
        )
        XCTAssertTrue(fullAccessBeforeTyping.confirmsKeyboardInput)
        XCTAssertFalse(fullAccessBeforeTyping.confirmsFullAccess)

        let complete = OnboardingKeyboardReport(
            attemptID: "attempt-1",
            isActive: true,
            hasFullAccess: true,
            typed: true,
            typedWithFullAccess: true,
            timestamp: Date()
        )
        XCTAssertTrue(complete.confirmsKeyboardInput)
        XCTAssertTrue(complete.confirmsFullAccess)
    }

    func testVerificationRejectsStaleOrUnrelatedReports() {
        let pageEntered = Date(timeIntervalSince1970: 1_000)
        let attemptStarted = Date(timeIntervalSince1970: 900)
        let fieldEdit = Date(timeIntervalSince1970: 1_010)
        let reportTime = Date(timeIntervalSince1970: 1_011)

        let report = OnboardingKeyboardReport(
            attemptID: "attempt-1",
            isActive: true,
            hasFullAccess: true,
            typed: true,
            typedWithFullAccess: true,
            timestamp: reportTime
        )

        let verified = OnboardingKeyboardVerification(
            report: report,
            activeAttemptID: "attempt-1",
            attemptStartedAt: attemptStarted,
            pageEnteredAt: pageEntered,
            lastTestFieldChange: fieldEdit
        )
        XCTAssertTrue(verified.keyboardVerified)
        XCTAssertTrue(verified.fullAccessVerified)

        let otherAttempt = OnboardingKeyboardVerification(
            report: report,
            activeAttemptID: "attempt-2",
            attemptStartedAt: attemptStarted,
            pageEnteredAt: pageEntered,
            lastTestFieldChange: fieldEdit
        )
        XCTAssertFalse(otherAttempt.keyboardVerified)
        XCTAssertFalse(otherAttempt.fullAccessVerified)

        let oldReport = OnboardingKeyboardReport(
            attemptID: "attempt-1",
            isActive: true,
            hasFullAccess: true,
            typed: true,
            typedWithFullAccess: true,
            timestamp: Date(timeIntervalSince1970: 800)
        )
        let stale = OnboardingKeyboardVerification(
            report: oldReport,
            activeAttemptID: "attempt-1",
            attemptStartedAt: attemptStarted,
            pageEnteredAt: pageEntered,
            lastTestFieldChange: fieldEdit
        )
        XCTAssertFalse(stale.keyboardVerified)
        XCTAssertFalse(stale.fullAccessVerified)

        let editBeforePage = OnboardingKeyboardVerification(
            report: report,
            activeAttemptID: "attempt-1",
            attemptStartedAt: attemptStarted,
            pageEnteredAt: pageEntered,
            lastTestFieldChange: Date(timeIntervalSince1970: 950)
        )
        XCTAssertFalse(editBeforePage.keyboardVerified)

        let unrelatedReport = OnboardingKeyboardVerification(
            report: report,
            activeAttemptID: "attempt-1",
            attemptStartedAt: attemptStarted,
            pageEnteredAt: pageEntered,
            lastTestFieldChange: Date(timeIntervalSince1970: 1_100)
        )
        XCTAssertFalse(unrelatedReport.keyboardVerified)
    }

    func testChecklistTracksFreshKeyboardAndFullAccessState() {
        let started = Date(timeIntervalSince1970: 1_000)
        var checklist = KeyboardChecklistObservation(startedAt: started)

        let oldReport = OnboardingKeyboardReport(
            attemptID: "attempt-1",
            isActive: true,
            hasFullAccess: true,
            typed: true,
            typedWithFullAccess: true,
            timestamp: Date(timeIntervalSince1970: 900)
        )
        checklist.refresh(report: oldReport, attemptID: "attempt-1", keyboardVerified: false)
        XCTAssertFalse(checklist.keyboardLoaded)
        XCTAssertFalse(checklist.typedInTestField)
        XCTAssertFalse(checklist.fullAccessGranted)

        let freshReport = OnboardingKeyboardReport(
            attemptID: "attempt-1",
            isActive: true,
            hasFullAccess: true,
            typed: true,
            typedWithFullAccess: true,
            timestamp: Date(timeIntervalSince1970: 1_010)
        )
        checklist.refresh(report: freshReport, attemptID: "attempt-1", keyboardVerified: true)
        XCTAssertTrue(checklist.keyboardLoaded)
        XCTAssertTrue(checklist.typedInTestField)
        XCTAssertTrue(checklist.fullAccessGranted)

        let lockedReport = OnboardingKeyboardReport(
            attemptID: "attempt-1",
            isActive: true,
            hasFullAccess: false,
            typed: true,
            typedWithFullAccess: false,
            timestamp: Date(timeIntervalSince1970: 1_020)
        )
        checklist.refresh(report: lockedReport, attemptID: "attempt-1", keyboardVerified: true)
        XCTAssertTrue(checklist.keyboardLoaded)
        XCTAssertTrue(checklist.typedInTestField)
        XCTAssertFalse(checklist.fullAccessGranted)
    }
}
