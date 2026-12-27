import SwiftUI
import UIKit

private let onboardingAccent = Color(red: 0.39, green: 0.28, blue: 0.95)

/// Required setup sequence:
/// 1. Welcome
/// 2. Microphone access (mandatory)
/// 3. Speech model readiness (mandatory)
/// 4. Add Murmur, enable Full Access, and type in the first test field
/// 5. Confirm Full Access with a second typing test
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
    /// Non-nil when OnboardingView is embedded outside the SwiftUI app shell
    /// (for example a UIKit test host), so its Continue button can still
    /// advance. The normal app binding is the shared AppStorage key.
    @State private var localCompletionOverride: Bool?
    @State private var isRequestingPermission = false
    @State private var keyboardTestText = ""
    @FocusState private var testFieldFocused: Bool
    @State private var viewportHeight: CGFloat = 0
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
                ScrollViewReader { proxy in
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
                    // Focus and the initial keyboard resize can arrive in either order.
                    .onChange(of: testFieldFocused) { _, focused in
                        if focused { proxy.scrollTo(progress.currentStep, anchor: .center) }
                    }
                    // A taller keyboard can cover the field without a new
                    // focus event. Leave expanding space alone during dismissal.
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        let shrank = height < viewportHeight
                        viewportHeight = height
                        guard shrank, testFieldFocused else { return }
                        proxy.scrollTo(progress.currentStep, anchor: .center)
                    }
                }
                footer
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
        }
        .tint(onboardingAccent)
        .onAppear(perform: beginOnboarding)
        .onChange(of: keyboardTestText) { oldText, newText in
            guard (progress.currentStep == .keyboard || progress.currentStep == .fullAccess),
                  newText.count > oldText.count,
                  newText.contains(where: { $0.isLetter || $0.isNumber }) else { return }
            lastTestFieldChange = Date()
            refreshSetupStatus()
        }
        .onDisappear {
            endKeyboardTest()
            stopObservingSetup()
            onboardingTask?.cancel()
            onboardingTask = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                // Settings may revoke Full Access without another keyboard write.
                if progress.currentStep == .ready { _ = progress.goBack() }
                if progress.currentStep == .keyboard || progress.currentStep == .fullAccess {
                    progress.resetKeyboardTest()
                    endKeyboardTest()
                }
            } else if phase == .active {
                if attemptID == nil { handleStepChange(progress.currentStep) }
                refreshSetupStatus()
            }
        }
        .onChange(of: recorder.hasPermission) { _, _ in refreshSetupStatus() }
        .onChange(of: transcription.cachedModelBytes) { _, _ in refreshModelIfCached() }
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
        case .fullAccess: return "Step 5 of 6: Confirm Full Access"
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
            if !testFieldFocused, let reason = progress.blockingReason {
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

            Text("Set up the microphone and offline speech model, then test the Murmur keyboard.")
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 12) {
                requirementRow("Microphone access", systemImage: "mic.fill")
                requirementRow("Offline speech model", systemImage: "arrow.down.circle.fill")
                requirementRow("Add Murmur and allow Full Access", systemImage: "keyboard.fill")
                requirementRow("Confirm Full Access by typing", systemImage: "lock.open.fill")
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
                subtitle: "Turn on Full Access before typing. Murmur needs it to share dictation and recent messages with the keyboard.",
                systemImage: "keyboard.fill"
            )

            instructionList([
                "Open Settings → General → Keyboard → Keyboards → Add New Keyboard.",
                "Add Murmur, then tap Murmur in the Keyboards list.",
                "Turn on Allow Full Access and tap Allow.",
                "Return here, tap the test field, then hold the globe key to choose Murmur.",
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
            .id(OnboardingProgress.Step.keyboard)

            statusCard(
                isDone: progress.keyboardDetected,
                title: progress.keyboardDetected
                    ? "Murmur keyboard detected"
                    : "Waiting for the Murmur keyboard",
                detail: progress.keyboardDetected
                    ? "You typed with Murmur in the test field."
                    : "Check that Full Access is on and type with Murmur, using the globe key to switch keyboards."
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

    private var fullAccessPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            pageHeader(
                title: "Confirm Full Access",
                subtitle: "Type one more letter with the Murmur keyboard below. This checks that Full Access is still on.",
                systemImage: "lock.open.fill"
            )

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
                placeholder: "Type one more letter with Murmur"
            )
            .id(OnboardingProgress.Step.fullAccess)

            statusCard(
                isDone: progress.fullAccessGranted,
                title: progress.fullAccessGranted
                    ? "Full Access confirmed"
                    : "Waiting for Full Access",
                detail: progress.fullAccessGranted
                    ? "Murmur reported Full Access after you typed in the test field."
                    : "If this check stalls, check Allow Full Access in Settings → General → Keyboard → Keyboards → Murmur."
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
            .focused($testFieldFocused)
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
        handleStepChange(progress.currentStep)
        refreshSetupStatus()
        startObservingSetupIfNeeded()
        refreshModelIfCached()
    }

    private func refreshModelIfCached() {
        guard transcription.modelState == .unloaded, !isRequestingPermission,
              transcription.cachedModelBytes > 0 else { return }
        onboardingTask = Task {
            await transcription.loadModel()
            refreshSetupStatus()
        }
    }

    private func refreshSetupStatus() {
        recorder.checkPermission()
        progress.microphoneAllowed = recorder.hasPermission
        progress.modelReady = transcription.modelState == .loaded

        guard let attemptID, let attemptStartedAt else { return }
        let report = SharedDefaults.keyboardSetupReport()
        let verification = OnboardingKeyboardVerification(
            report: report,
            activeAttemptID: attemptID,
            attemptStartedAt: attemptStartedAt,
            pageEnteredAt: attemptStartedAt,
            lastTestFieldChange: lastTestFieldChange
        )
        progress.applyKeyboardVerification(verification)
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
        endKeyboardTest()
        if step == .model { refreshModelIfCached() }
        guard scenePhase == .active, step == .keyboard || step == .fullAccess else { return }
        progress.resetKeyboardTest()
        let start = Date()
        attemptStartedAt = start
        keyboardChecklist = KeyboardChecklistObservation(startedAt: start)
        attemptID = SharedDefaults.startOnboardingSetupAttempt()
        refreshSetupStatus()
    }

    private func endKeyboardTest() {
        SharedDefaults.endOnboardingSetupAttempt()
        attemptID = nil
        attemptStartedAt = nil
        keyboardChecklist = nil
        lastTestFieldChange = nil
        keyboardTestText = ""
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
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                _ = progress.advance()
            }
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
        endKeyboardTest()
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
