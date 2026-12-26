import SwiftUI
import UIKit

private let onboardingAccent = Color(red: 0.39, green: 0.28, blue: 0.95)

/// Required, page-by-page baby walkthrough:
/// 1. Welcome
/// 2. Microphone access (mandatory)
/// 3. Speech model readiness (mandatory)
/// 4. Add Murmur in Settings, switch to it in the test field, and type (mandatory)
/// 5. Allow Full Access in Settings, return, and type again (mandatory)
/// 6. Ready summary (only reachable once every requirement is satisfied)
struct OnboardingView: View {
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    private var completionBinding: Binding<Bool> {
        Binding(
            get: { localCompletionOverride ?? hasCompletedOnboarding },
            set: { newValue in
                if localCompletionOverride != nil {
                    localCompletionOverride = newValue
                } else {
                    hasCompletedOnboarding = newValue
                }
            }
        )
    }
    @EnvironmentObject private var recorder: AudioRecorder
    @EnvironmentObject private var transcription: TranscriptionService
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var progress = OnboardingProgress()
    @State private var attemptID: String?
    @State private var attemptStartedAt: Date?
    @State private var lastTestFieldChange: Date?
    @State private var keyboardChecklist: KeyboardChecklistObservation?
    @State private var stepEnteredAt = Date()
    /// Non-nil when OnboardingView is embedded outside the SwiftUI app shell
    /// (for example a UIKit test host), so its Continue button can still
    /// advance. The normal app binding is the shared AppStorage key.
    @State private var localCompletionOverride: Bool?
    @State private var isRequestingPermission = false
    @State private var keyboardTestText = ""
    @State private var settingsError: String?
    @State private var setupObserverInstalled = false
    @State private var onboardingTask: Task<Void, Never>?

    init(localCompletionOverride: Bool? = nil) {
        _localCompletionOverride = State(initialValue: localCompletionOverride)
    }

    /// The keyboard-page requirement is only met after Murmur itself inserts
    /// text during this onboarding attempt. Switching to the Murmur keyboard
    /// without typing does not unlock the page.
    private var canContinue: Bool {
        progress.canContinue
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                stepIndicator
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        pageContent
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                    .frame(maxWidth: 560, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("Set Up Murmur")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if progress.canGoBack {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: goBack) {
                            Label("Back", systemImage: "chevron.left")
                        }
                        .accessibilityIdentifier("onboarding-back")
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                footer
            }
        }
        .tint(onboardingAccent)
        .onAppear(perform: beginOnboarding)
        .onChange(of: keyboardTestText) { oldText, newText in
            guard (progress.currentStep == .keyboard || progress.currentStep == .fullAccess),
                  newText != oldText else { return }
            lastTestFieldChange = Date()
            refreshSetupStatus()
        }
        .onDisappear {
            stopObservingSetup()
            onboardingTask?.cancel()
            onboardingTask = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshSetupStatus() }
        }
        .onChange(of: recorder.hasPermission) { _, _ in refreshSetupStatus() }
        .onChange(of: transcription.modelState) { _, _ in refreshSetupStatus() }
        .onChange(of: progress.currentStep) { _, step in
            handleStepChange(step)
        }
    }

    // MARK: - Frame

    private var stepIndicator: some View {
        HStack(spacing: 6) {
            ForEach(OnboardingProgress.Step.allCases, id: \.rawValue) { step in
                Capsule()
                    .fill(step.rawValue <= progress.currentStep.rawValue ? onboardingAccent : Color.secondary.opacity(0.22))
                    .frame(height: 4)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Setup step \(progress.currentStep.rawValue + 1) of \(OnboardingProgress.Step.allCases.count)")
        .accessibilityValue(stepTitle)
    }

    private var stepTitle: String {
        switch progress.currentStep {
        case .welcome: return "Step 1 of 6: Welcome"
        case .microphone: return "Step 2 of 6: Microphone access"
        case .model: return "Step 3 of 6: Speech model"
        case .keyboard: return "Step 4 of 6: Add and test keyboard"
        case .fullAccess: return "Step 5 of 6: Allow Full Access"
        case .ready: return "Step 6 of 6: Ready"
        }
    }

    @ViewBuilder
    private var pageContent: some View {
        switch progress.currentStep {
        case .welcome: welcomePage
        case .microphone: microphonePage
        case .model: modelPage
        case .keyboard: keyboardPage
        case .fullAccess: fullAccessPage
        case .ready: readyPage
        }
    }

    private var footer: some View {
        VStack(spacing: 10) {
            if let reason = progress.blockingReason {
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button(action: goForward) {
                Text(progress.currentStep == .ready ? "Continue to Murmur" : "Continue")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!canContinue)
            .accessibilityIdentifier(progress.currentStep == .ready ? "onboarding-finish" : "onboarding-continue")
            .accessibilityHint(canContinue
                               ? "Go to the next setup step."
                               : (progress.blockingReason ?? "Finish this requirement to continue."))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: - Pages

    private var welcomePage: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "waveform")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(onboardingAccent)
                .accessibilityHidden(true)

            Text("Your voice.\nReady for every app.")
                .font(.largeTitle.bold())
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            Text("I’ll walk you through every required step one page at a time. Each step must be completed before you can continue to the next one.")
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 12) {
                requirementRow("Microphone access", systemImage: "mic.fill")
                requirementRow("Offline speech model", systemImage: "arrow.down.circle.fill")
                requirementRow("Add and test the Murmur keyboard", systemImage: "keyboard.fill")
                requirementRow("Allow Full Access", systemImage: "lock.open.fill")
            }
            .padding(16)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Text("You’ll finish in a few short pages. Murmur cannot skip a required step.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var microphonePage: some View {
        VStack(alignment: .leading, spacing: 18) {
            pageHeader(
                title: "Allow the microphone",
                subtitle: "Murmur needs the microphone to record your voice. This step is required.",
                systemImage: "mic.fill"
            )

            if recorder.hasPermission {
                successCard("Microphone access is allowed.")
            } else if recorder.permissionDenied {
                warningCard("Microphone access is off. Turn on Microphone for Murmur in iOS Settings.")
                Button("Open Microphone Settings", action: openSettings)
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("onboarding-open-settings")
            } else {
                Text("Tap below and choose Allow when iOS asks.")
                    .foregroundStyle(.secondary)
                Button {
                    isRequestingPermission = true
                    onboardingTask = Task {
                        await recorder.requestPermission()
                        isRequestingPermission = false
                        refreshSetupStatus()
                    }
                } label: {
                    HStack {
                        Text(isRequestingPermission ? "Requesting access…" : "Allow Microphone")
                        if isRequestingPermission {
                            ProgressView()
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isRequestingPermission)
            }

            Text("Recording happens in the Murmur app. iOS keyboards cannot use the microphone directly.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var modelPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            pageHeader(
                title: "Prepare the speech model",
                subtitle: "Download the speech model once so Murmur can transcribe on this device, offline.",
                systemImage: "arrow.down.circle.fill"
            )

            switch transcription.modelState {
            case .unloaded:
                Text("First-time setup needs an internet connection.")
                    .foregroundStyle(.secondary)
                Button("Prepare Offline Transcription", action: prepareModel)
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("onboarding-prepare-model")
            case .loading:
                ProgressView {
                    Text("Preparing offline transcription")
                }
                Text(transcription.loadingProgress.isEmpty
                     ? "Getting the speech model ready…"
                     : transcription.loadingProgress)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            case .loaded:
                successCard("Offline transcription is ready.")
                Text("You can now turn recordings into text on this device.")
                    .foregroundStyle(.secondary)
            case .error(let message):
                warningCard(message)
                Button("Try Model Setup Again", action: prepareModel)
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: 44)
            }
        }
    }

    private var keyboardPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            pageHeader(
                title: "Add and test the keyboard",
                subtitle: "Add Murmur in iOS Settings, then switch to it in the test field below and type one letter.",
                systemImage: "keyboard.fill"
            )

            instructionList([
                "Open Settings → General → Keyboard → Keyboards → Add New Keyboard.",
                "Choose Murmur.",
                "Tap the test field below, then touch and hold the globe key to choose Murmur.",
                "Type one letter with the Murmur keyboard.",
            ])

            Button("Open iOS Settings", action: openSettings)
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
                .accessibilityIdentifier("onboarding-open-settings")

            if let settingsError {
                Text(settingsError)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            testField(
                placeholder: "Tap here and type with the Murmur keyboard"
            )
            .id("keyboard-test-field")

            statusCard(
                isDone: progress.keyboardDetected,
                title: progress.keyboardDetected
                    ? "Murmur keyboard detected"
                    : "Waiting for the Murmur keyboard",
                detail: progress.keyboardDetected
                    ? "You typed with Murmur in the test field."
                    : "Typing with the system keyboard does not count. Switch to Murmur, then type a letter."
            )

            if let keyboardChecklist {
                checklistCard(keyboardChecklist)
            }

            Button("Check Again", action: refreshSetupStatus)
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
                .accessibilityIdentifier("onboarding-check-again")

            Text("Tap this field, switch keyboards with the globe key, and type a letter with Murmur. Murmur is listening for its keyboard's live report while you are on this page.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var fullAccessPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            pageHeader(
                title: "Allow Full Access",
                subtitle: "Murmur needs Full Access to exchange dictation and recent saved messages between the keyboard and the app.",
                systemImage: "lock.open.fill"
            )

            instructionList([
                "Open Settings → General → Keyboard → Keyboards → Murmur.",
                "Turn on Allow Full Access.",
                "Return to Murmur.",
                "Tap the test field below and type one more letter with the Murmur keyboard.",
                "Murmur confirms Full Access only after the current keyboard session reports it while typing.",
            ])

            Button("Open iOS Settings", action: openSettings)
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
                .accessibilityIdentifier("onboarding-open-settings")

            if let settingsError {
                Text(settingsError)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            testField(
                placeholder: "Return here and type a letter to confirm Full Access"
            )
            .id("full-access-test-field")

            statusCard(
                isDone: progress.fullAccessGranted,
                title: progress.fullAccessGranted
                    ? "Full Access confirmed"
                    : "Waiting for Full Access",
                detail: progress.fullAccessGranted
                    ? "Murmur reported Full Access after you typed in the test field."
                    : "Turn on Allow Full Access, come back to Murmur, and type in the test field. This step is required."
            )

            if let keyboardChecklist {
                checklistCard(keyboardChecklist)
            }

            Button("Check Again", action: refreshSetupStatus)
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
                .accessibilityIdentifier("onboarding-check-again")
        }
    }

    private var readyPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            pageHeader(
                title: "You’re ready",
                subtitle: "Every required setup step is complete.",
                systemImage: "checkmark.seal.fill"
            )

            VStack(alignment: .leading, spacing: 12) {
                completedRow("Microphone allowed", isSatisfied: progress.microphoneAllowed)
                completedRow("Offline speech model ready", isSatisfied: progress.modelReady)
                completedRow("Murmur keyboard added and tested", isSatisfied: progress.keyboardVerified)
                completedRow("Full Access confirmed", isSatisfied: progress.fullAccessVerified)
            }
            .padding(16)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Text("Tap Continue to open Murmur. You can change keyboard settings at any time in iOS Settings.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Building Blocks

    private func pageHeader(title: String, subtitle: String, systemImage: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 38, weight: .semibold))
                .foregroundStyle(onboardingAccent)
                .accessibilityHidden(true)

            Text(title)
                .font(.largeTitle.bold())
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            Text(subtitle)
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func instructionList(_ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .top, spacing: 12) {
                    Text("\(index + 1)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(onboardingAccent, in: Circle())
                    Text(item)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func testField(placeholder: String) -> some View {
        TextField(placeholder, text: $keyboardTestText, axis: .vertical)
            .textFieldStyle(.roundedBorder)
            .lineLimit(2...4)
            .accessibilityLabel("Keyboard test field")
            .accessibilityHint("Switch to the Murmur keyboard and type one letter.")
    }

    private func requirementRow(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.subheadline)
    }

    private func completedRow(_ title: String, isSatisfied: Bool) -> some View {
        Label(
            title,
            systemImage: isSatisfied ? "checkmark.circle.fill" : "circle.dashed"
        )
        .foregroundStyle(isSatisfied ? Color.primary : Color.secondary)
        .font(.subheadline.weight(.medium))
    }

    private func successCard(_ text: String) -> some View {
        Label(text, systemImage: "checkmark.circle.fill")
            .font(.headline)
            .foregroundStyle(.green)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func warningCard(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.orange)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func statusCard(isDone: Bool, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: isDone ? "checkmark.circle.fill" : "circle.dashed")
                .font(.title2)
                .foregroundStyle(isDone ? .green : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((isDone ? Color.green : Color.secondary).opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - State

    private func beginOnboarding() {
        recorder.checkPermission()
        // Every launch of onboarding starts a new attempt. Reports and typed
        // proof from an earlier launch can never unlock a page.
        let newAttemptID = SharedDefaults.startOnboardingSetupAttempt()
        attemptID = newAttemptID
        attemptStartedAt = Date()
        lastTestFieldChange = nil
        keyboardChecklist = KeyboardChecklistObservation(startedAt: attemptStartedAt ?? Date())
        refreshSetupStatus()
        startObservingSetupIfNeeded()
        refreshModelIfCached()
    }

    private func refreshModelIfCached() {
        guard transcription.modelState != .loaded,
              transcription.cachedModelBytes > 0 else { return }
        onboardingTask?.cancel()
        onboardingTask = Task {
            await transcription.loadModel()
            refreshSetupStatus()
        }
    }

    private func refreshSetupStatus() {
        recorder.checkPermission()
        progress.microphoneAllowed = recorder.hasPermission
        progress.modelReady = transcription.modelState == .loaded

        let report = SharedDefaults.keyboardSetupReport()
        let verification = OnboardingKeyboardVerification(
            report: report,
            activeAttemptID: attemptID,
            attemptStartedAt: attemptStartedAt,
            pageEnteredAt: stepEnteredAt,
            lastTestFieldChange: lastTestFieldChange
        )
        progress.keyboardVerified = verification.keyboardVerified
        progress.fullAccessVerified = verification.fullAccessVerified
        keyboardChecklist?.refresh(
            report: report,
            attemptID: attemptID,
            keyboardVerified: verification.keyboardVerified
        )
    }

    private func startObservingSetupIfNeeded() {
        guard !setupObserverInstalled else { return }
        setupObserverInstalled = true
        DarwinNotificationCenter.observe(.keyboardSetupChanged) { [self] in
            Task { @MainActor in
                refreshSetupStatus()
            }
        }
    }

    private func stopObservingSetup() {
        guard setupObserverInstalled else { return }
        setupObserverInstalled = false
        DarwinNotificationCenter.removeObserver(.keyboardSetupChanged)
    }

    private func handleStepChange(_ step: OnboardingProgress.Step) {
        stepEnteredAt = Date()
        if step == .keyboard || step == .fullAccess {
            keyboardTestText = ""
            lastTestFieldChange = nil
            refreshSetupStatus()
        }
    }

    // MARK: - Actions

    private func prepareModel() {
        onboardingTask = Task {
            await transcription.loadModel()
            refreshSetupStatus()
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        openURL(url) { accepted in
            settingsError = accepted ? nil : "Open the Settings app, then follow the steps on this page."
        }
    }

    private func goForward() {
        refreshSetupStatus()
        guard progress.canContinue else { return }

        switch progress.currentStep {
        case .ready:
            completeOnboarding()
        default:
            moveToNextStep()
        }
    }

    private func moveToNextStep() {
        // Always re-verify live state immediately before unlocking the next page.
        refreshSetupStatus()
        guard progress.canContinue else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            _ = progress.advance()
        }
    }

    private func goBack() {
        guard progress.canGoBack else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            _ = progress.goBack()
        }
        refreshSetupStatus()
    }

    private func completeOnboarding() {
        refreshSetupStatus()
        guard progress.allRequirementsMet else { return }
        SharedDefaults.endOnboardingSetupAttempt()
        attemptID = nil
        attemptStartedAt = nil
        keyboardChecklist = nil
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            completionBinding.wrappedValue = true
        }
    }

    private func checklistCard(_ checklist: KeyboardChecklistObservation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            checklistRow("Murmur keyboard loaded", isDone: checklist.keyboardLoaded)
            checklistRow("Typed in the test field", isDone: checklist.typedInTestField)
            checklistRow("Allow Full Access", isDone: checklist.fullAccessGranted)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func checklistRow(_ title: String, isDone: Bool) -> some View {
        Label(title, systemImage: isDone ? "checkmark.circle.fill" : "circle.dashed")
            .font(.subheadline)
            .foregroundStyle(isDone ? Color.primary : Color.secondary)
    }
}

#Preview {
    OnboardingView(localCompletionOverride: false)
        .environmentObject(AudioRecorder())
        .environmentObject(TranscriptionService())
}
