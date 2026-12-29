import UIKit
import SwiftUI

/// Built off the main actor so `requestSupplementaryLexicon` can call it from
/// the queue UIKit uses for the reply.
private func murmurLexiconHandler(for model: KeyboardViewModel) -> @Sendable (UILexicon) -> Void {
    { [weak model] lexicon in
        Task { @MainActor in
            let entries = lexicon.entries.prefix(KeyboardAutocorrector.vocabularyLimit)
                .map { (input: $0.userInput, replacement: $0.documentText) }
            model?.applyVocabulary(entries)
        }
    }
}

/// UIKit imports `documentIdentifier` as a non-optional `UUID`, but the host
/// can return nil. Bridging that nil traps in
/// `UUID._unconditionallyBridgeFromObjectiveC`. Read the Objective-C `NSUUID`
/// so a missing identifier stays nil.
private extension UITextDocumentProxy {
    var optionalDocumentIdentifier: UUID? {
        guard let object = self as? NSObject else { return nil }
        let selector = NSSelectorFromString("documentIdentifier")
        guard object.responds(to: selector),
              let unmanaged = object.perform(selector) else { return nil }
        switch unmanaged.takeUnretainedValue() {
        case let uuid as UUID:
            return uuid
        case let uuid as NSUUID:
            return uuid as UUID
        default:
            return nil
        }
    }
}

/// Main controller for the MurmurKeyboard extension.
/// Uses UIHostingController to embed the SwiftUI keyboard view.
class KeyboardViewController: UIInputViewController {

    // MARK: - Properties

    private var hostingController: UIHostingController<KeyboardView>?
    private var pendingTextTimer: Timer?
    private var heightConstraint: NSLayoutConstraint?
    /// Last time the field's traits were read, for the typing-path throttle.
    private var lastTraitRefresh: Date?
    /// A text-change pass is already queued for the next runloop turn.
    private var textChangeScheduled = false
    private var acceptsInput = false
    /// Darwin handlers are process-wide, and an outgoing keyboard can disappear
    /// after the next app's keyboard has appeared.
    private static weak var observerOwner: KeyboardViewController?
    private var lastDocumentID: UUID?

    /// Stale-session timeout, driven by the app's Session duration setting.
    private var dictationTimeout: TimeInterval {
        TimeInterval(SharedDefaults.dictationSessionDurationMinutes() * 60)
    }

    /// ViewModel shared with the SwiftUI view layer.
    private let viewModel = KeyboardViewModel()

    // MARK: - Lifecycle

    /// A keyboard without Full Access cannot write to the App Group.
    /// Lifecycle events must never refresh the timestamp of a previous key.
    private func reportSetupState(typed: Bool = false) {
        guard hasFullAccess, let attemptID = SharedDefaults.activeOnboardingAttemptID() else { return }
        if !typed, SharedDefaults.keyboardSetupReport()?.attemptID == attemptID { return }
        SharedDefaults.setKeyboardSetupReport(
            attemptID: attemptID,
            isActive: true,
            hasFullAccess: true,
            typed: typed,
            typedWithFullAccess: typed
        )
        DarwinNotificationCenter.post(.keyboardSetupChanged)
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        viewModel.textDocumentProxy = textDocumentProxy
        lastDocumentID = viewModel.documentIdentifier(for: textDocumentProxy)
        viewModel.inputViewController = self
        viewModel.hasFullAccess = hasFullAccess
        viewModel.showGlobeKey = needsInputModeSwitchKey
        viewModel.prepareHaptics()
        viewModel.prepareVocabulary()
        viewModel.autoCapitalize()
        viewModel.refreshTextTraits()
        viewModel.refreshSharedState()

        let keyboardView = KeyboardView(viewModel: viewModel)
        let hosting = UIHostingController(rootView: keyboardView)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false

        // CRITICAL: In keyboard extensions, UIHostingController can collapse
        // to zero height if it tries to size itself from intrinsic content.
        // Disable automatic sizing so our explicit height constraint wins.
        if #available(iOS 16.0, *) {
            hosting.sizingOptions = []
        }

        hosting.view.backgroundColor = .clear

        addChild(hosting)
        view.addSubview(hosting.view)
        hosting.didMove(toParent: self)

        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        hostingController = hosting

        // Explicit height so the system allocates space for the keyboard.
        // The system adds its own language-switch / dictation strip below
        // this, so we don't reserve any room for it.
        let desiredHeight = view.heightAnchor.constraint(equalToConstant: keyboardHeight)
        desiredHeight.priority = .init(999)
        desiredHeight.isActive = true
        heightConstraint = desiredHeight
        registerForTraitChanges([UITraitVerticalSizeClass.self]) { (controller: KeyboardViewController, _) in
            controller.updateKeyboardHeight()
        }
        viewModel.prepareAutocorrection()
    }

    private var keyboardHeight: CGFloat {
        KeyboardMetrics.metrics(compact: traitCollection.verticalSizeClass == .compact).keyboardHeight
    }

    private func updateKeyboardHeight() {
        let height = keyboardHeight
        if heightConstraint?.constant != height { heightConstraint?.constant = height }
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        updateKeyboardHeight()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        viewModel.textDocumentProxy = textDocumentProxy
        viewModel.hasFullAccess = hasFullAccess
        ReviewPromptStore.prepareFromKeyboard()
        if hasFullAccess {
            SharedDefaults.setKeyboardActive(true)
            SharedDefaults.setFullAccessGranted(true)
            reportSetupState()
        }
        viewModel.showGlobeKey = needsInputModeSwitchKey
        updateKeyboardHeight()
        viewModel.invalidateTypingContext()
        lastTraitRefresh = nil
        viewModel.prepareVocabulary()
        viewModel.restoreActiveDictationSession()
        viewModel.refreshSharedState()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // A proxy in viewWillAppear can still describe the outgoing field.
        acceptsInput = true
        viewModel.textDocumentProxy = textDocumentProxy
        viewModel.hasFullAccess = hasFullAccess
        reportSetupState()
        viewModel.showGlobeKey = needsInputModeSwitchKey
        startDarwinObservers()
        if hasFullAccess { SharedDefaults.setKeyboardVisible(true) }
        // Let UIKit attach the returning host's proxy before validating the caret.
        scheduleTextChange()
        DispatchQueue.main.async { [weak self] in self?.checkForPendingText() }
        startPendingTextTimer()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        acceptsInput = false
        if hasFullAccess, Self.observerOwner === self { SharedDefaults.setKeyboardVisible(false) }
        viewModel.closeHistory()
        viewModel.textDocumentProxy = nil
        stopDarwinObservers()
        stopPendingTextTimer()
        viewModel.suspendFallbackChecks()
        viewModel.invalidateTypingContext()
    }

    override func viewWillTransition(
        to size: CGSize,
        with coordinator: any UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            self?.updateKeyboardHeight()
        }, completion: { [weak self] _ in
            self?.updateKeyboardHeight()
        })
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        viewModel.invalidateSuggestionContext()
        scheduleTextChange()
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        viewModel.invalidateSuggestionContext()
        scheduleTextChange()
    }

    /// Refresh suggestions after the keyboard edits the document. Some hosts
    /// do not send `textDidChange` for the extension's own insert or delete.
    func keyboardDidEditDocument(typedKey: Bool = false, countsAsUse: Bool = false) {
        if typedKey { reportSetupState(typed: true) }
        if countsAsUse { ReviewPromptStore.recordQualifyingUse() }
        scheduleTextChange()
    }

    private func scheduleTextChange() {
        // Never touch the text proxy from inside its own change callback. Doing
        // that re-enters the host's text system, and several hosts (Notes among
        // them) will block there — the keyboard then looks frozen: keys highlight
        // and nothing arrives. Coalesce every change into one pass on the next
        // runloop turn instead.
        guard !textChangeScheduled else { return }
        textChangeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.textChangeScheduled = false
            self.processTextChange()
        }
    }

    private func processTextChange() {
        guard acceptsInput else { return }
        viewModel.textDocumentProxy = textDocumentProxy

        guard let snapshot = viewModel.contextSnapshot() else { return }
        let context = snapshot.before ?? ""
        if lastDocumentID != snapshot.documentID {
            lastDocumentID = snapshot.documentID
            lastTraitRefresh = nil
            viewModel.invalidateTypingContext()
        }
        viewModel.observeTypingContext(snapshot)
        if viewModel.activeSessionID != nil {
            checkForPendingText()
            if viewModel.activeSessionID == nil { return }
        }
        refreshTraitsIfStale(context: context)
        viewModel.refreshReturnKeyState(context: context)
        viewModel.autoCapitalize(context: context)
        viewModel.refreshSuggestions(snapshot: snapshot)
    }

    /// Traits change when the field changes, not per letter. A short throttle
    /// keeps the layout and appearance right without paying for it on every
    /// keystroke.
    private func refreshTraitsIfStale(context: String) {
        let now = Date()
        if let last = lastTraitRefresh, now.timeIntervalSince(last) < 0.6 {
            return
        }
        lastTraitRefresh = now
        viewModel.refreshTextTraits(context: context)
    }

    // MARK: - Pending Text Handling

    private func checkForPendingText() {
        guard acceptsInput, viewModel.hasFullAccess else { return }
        SharedDefaults.setKeyboardVisible(true)
        viewModel.claimShortcutDictation()
        viewModel.expireHistoryRows()
        viewModel.restoreActiveDictationSession()

        if let abandoned = SharedDefaults.consumeAbandonedDictationSession() {
            if viewModel.consumeAbandonmentSuppression() {
                SharedDefaults.clearDictationSession()
                viewModel.activeSessionID = nil
                viewModel.refreshSharedState()
                return
            }
            if abandoned.sessionID == nil || abandoned.sessionID == viewModel.activeSessionID {
                SharedDefaults.clearDictationSession()
                viewModel.activeSessionID = nil
                viewModel.presentHandoffError(abandoned.reason ?? "Dictation ended before a transcription was ready.")
                viewModel.refreshSharedState()
                return
            }
        }

        viewModel.refreshSharedState()
        viewModel.checkDictationHealth()
        if viewModel.hasPendingDictation {
            viewModel.insertPendingDictationIfAvailable()
            return
        }

        if viewModel.activeSessionID != nil,
           viewModel.dictationPhase == .preparing,
           let age = SharedDefaults.dictationSessionAge(),
           age >= dictationTimeout {
            SharedDefaults.abandonDictationSession(reason: "Murmur took too long to respond. Please try again.")
            SharedDefaults.clearPendingText()
            SharedDefaults.clearDictationSession()
            viewModel.activeSessionID = nil
            viewModel.presentHandoffError("Murmur took too long to respond. Please try again.")
            viewModel.refreshSharedState()
        }
    }

    // MARK: - Darwin Notification Observers

    private func startDarwinObservers() {
        Self.observerOwner = self
        // Listen for instant cross-process signals from the main app
        DarwinNotificationCenter.observe(.keyboardHistoryChanged) { [weak self] in
            Task { @MainActor in self?.viewModel.reloadHistory() }
        }
        DarwinNotificationCenter.observe(.transcriptionReady) { [weak self] in
            Task { @MainActor in
                self?.checkForPendingText()
            }
        }
        DarwinNotificationCenter.observe(.dictationAbandoned) { [weak self] in
            Task { @MainActor in
                self?.checkForPendingText()
            }
        }
        DarwinNotificationCenter.observe(.preferencesChanged) { [weak self] in
            Task { @MainActor in self?.viewModel.refreshSharedState() }
        }
        DarwinNotificationCenter.observe(.modelStateChanged) { [weak self] in
            Task { @MainActor in
                self?.viewModel.refreshSharedState()
            }
        }
        DarwinNotificationCenter.observe(.standbyChanged) { [weak self] in
            Task { @MainActor in self?.checkForPendingText() }
        }
        DarwinNotificationCenter.observe(.keyboardClaimRequested) { [weak self] in
            Task { @MainActor in self?.checkForPendingText() }
        }
        DarwinNotificationCenter.observe(.dictationStateChanged) { [weak self] in
            Task { @MainActor in
                self?.checkForPendingText()
            }
        }
    }

    private func stopDarwinObservers() {
        guard Self.observerOwner === self else { return }
        Self.observerOwner = nil
        DarwinNotificationCenter.removeObserver(.preferencesChanged)
        DarwinNotificationCenter.removeObserver(.keyboardHistoryChanged)
        DarwinNotificationCenter.removeObserver(.transcriptionReady)
        DarwinNotificationCenter.removeObserver(.dictationAbandoned)
        DarwinNotificationCenter.removeObserver(.modelStateChanged)
        DarwinNotificationCenter.removeObserver(.dictationStateChanged)
        DarwinNotificationCenter.removeObserver(.standbyChanged)
        DarwinNotificationCenter.removeObserver(.keyboardClaimRequested)
    }

    private func startPendingTextTimer() {
        stopPendingTextTimer()
        // Fallback safety-net poll at a relaxed interval — Darwin notifications
        // handle the fast path; this catches edge cases where a notification is missed.
        pendingTextTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkForPendingText()
            }
        }
    }

    private func stopPendingTextTimer() {
        pendingTextTimer?.invalidate()
        pendingTextTimer = nil
    }
}

// MARK: - Keyboard ViewModel

/// Observable view model bridging UIKit (textDocumentProxy) to the SwiftUI keyboard view.
@MainActor
final class KeyboardViewModel: ObservableObject {

    // MARK: - State

    @Published var isShifted = false
    @Published var isCapsLocked = false
    @Published private(set) var page: KeyboardPage = .letters
    @Published private(set) var isTrackpadActive = false
    @Published var hasFullAccess = false
    @Published var showGlobeKey = true
    @Published var handoffError: String?
    @Published var isModelWarm = false
    @Published private(set) var standbyAvailability: StandbyAvailability = .appUnavailable
    @Published private(set) var modelProgress: String?
    private var lastStopResend: Date?
    @Published private(set) var pendingSessionID: String?
    var hasPendingDictation: Bool { pendingSessionID != nil }
    @Published var dictationPhase: DictationPhase = .idle
    @Published var displayedDictationText = ""
    @Published var formattingStyle = SharedDefaults.formattingStyle
    @Published var dictationLanguage = SharedDefaults.autoDetectLanguage ? "auto" : (SharedDefaults.selectedLanguages.first ?? "en")
    @Published var keyboardType: UIKeyboardType = .default
    @Published var returnKeyType: UIReturnKeyType = .default
    @Published var autocapitalizationType: UITextAutocapitalizationType = .sentences
    @Published var enablesReturnKeyAutomatically = false
    @Published var returnKeyEnabled = true
    /// Briefly true right after a finished dictation is inserted, so the
    /// toolbar can confirm that the text landed.
    @Published var showsInsertionConfirmation = false
    /// Predictions shown in the toolbar like Apple's prediction bar.
    @Published private(set) var suggestions: [KeyboardSuggestion] = []
    @Published private(set) var showsHistory = false
    @Published private(set) var historyItems: [KeyboardHistoryItem] = []
    @Published private(set) var historyMessage: String?
    private var historyTask: Task<Void, Never>?
    private var historyLocation: KeyboardSuggestionContext?
    private var destination: DictationDestination?
    var activeSessionID: String? {
        didSet {
            if oldValue != activeSessionID { destination = nil }
        }
    }
    private var handoffDismissTask: Task<Void, Never>?
    private var insertionConfirmationTask: Task<Void, Never>?
    private var warmFallbackTask: Task<Void, Never>?
    private var pauseFallbackTask: Task<Void, Never>?

    /// Set when the user cancels from the keyboard, so the failure signal the
    /// container app sends back is not surfaced as an error banner.
    private var suppressesAbandonmentNotice = false

    // Haptic feedback generators
    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
    private let mediumHaptic = UIImpactFeedbackGenerator(style: .medium)
    private let selectionHaptic = UISelectionFeedbackGenerator()

    // Continuous backspace
    private var backspaceTimer: Timer?
    private var deleteGeneration: UInt64 = 0

    // Double-space period shortcut
    private var lastSpace: (date: Date, context: KeyboardSuggestionContext)?
    private var layoutDocumentID: UUID?
    private var lastShiftTapTime: Date?

    private var composition = KeyboardComposition()
    private var correctionHistory = KeyboardCorrectionHistory()
    /// What the press in progress typed, so a long press that opens the accent
    /// palette can take it back.
    private var lastPressCommit: KeyboardPressCommit?
    private var lastPressContext: KeyboardSuggestionContext?
    private var retractedPress: KeyboardPressCommit?
    private var keyHapticsEnabled = false
    private var allowsAutocorrection = true
    private var suggestionGeneration: UInt64 = 0
    private var suggestionContext: KeyboardSuggestionContext?
    private var suggestionTask: Task<Void, Never>?

    /// The proxy through which the keyboard inserts/deletes text.
    var textDocumentProxy: UITextDocumentProxy?
    /// Used when the host has not yet supplied a document identifier.
    private let missingDocumentID = UUID()

    func documentIdentifier(for proxy: UITextDocumentProxy) -> UUID {
        proxy.optionalDocumentIdentifier ?? missingDocumentID
    }

    /// Reference to the input view controller (for advanceToNextInputMode).
    weak var inputViewController: UIInputViewController?

    // MARK: - Init

    func prepareHaptics() {
        lightHaptic.prepare()
        mediumHaptic.prepare()
        selectionHaptic.prepare()
    }

    func refreshSharedState() {
        keyHapticsEnabled = SharedDefaults.isKeyHapticsEnabled()
        let style = SharedDefaults.formattingStyle
        if formattingStyle != style { formattingStyle = style }
        let language = SharedDefaults.languageNames.count > 1 && SharedDefaults.autoDetectLanguage ? "auto" : (SharedDefaults.selectedLanguages.first ?? "en")
        if dictationLanguage != language { dictationLanguage = language }
        let lease = hasFullAccess ? SharedDefaults.standbyLease() : nil
        let now = Date()
        let availability = lease?.availability(at: now) ?? .appUnavailable
        if standbyAvailability != availability {
            if standbyAvailability.canStartInPlace, case .ended(let reason?) = availability,
               reason != .userEnded, activeSessionID == nil {
                presentHandoffError(reason.keyboardMessage)
            }
            standbyAvailability = availability
        }
        let newModelWarm = lease.map { $0.isAlive(at: now) && $0.model == .ready } ?? false
        if isModelWarm != newModelWarm {
            isModelWarm = newModelWarm
        }
        let progress = newModelWarm ? nil : SharedDefaults.modelLoadingProgress()
        if modelProgress != progress { modelProgress = progress }

        let payload = hasFullAccess ? SharedDefaults.peekPendingTextPayload() : nil
        let canPaste = payload != nil && payload?.sessionID == activeSessionID
        let sessionToInsert = canPaste ? payload?.sessionID : nil
        if pendingSessionID != sessionToInsert { pendingSessionID = sessionToInsert }

        let sharedState = SharedDefaults.dictationState()
        let newPhase: DictationPhase
        if hasFullAccess, let activeSessionID, sharedState.sessionID == activeSessionID,
           sharedState.phase != .ready || canPaste {
            newPhase = sharedState.phase
        } else {
            newPhase = .idle
        }
        if dictationPhase != newPhase {
            dictationPhase = newPhase
        }
        if showsHistory && (showsDictationPanel || !hasFullAccess) { closeHistory() }
        let text = canPaste ? (payload?.text ?? "") : SharedDefaults.livePreview(sessionID: activeSessionID)
        if displayedDictationText != text { displayedDictationText = text }
    }

    func restoreActiveDictationSession() {
        let session = hasFullAccess ? SharedDefaults.currentDictationSessionID() : nil
        guard activeSessionID != session else { return }
        activeSessionID = session
        if let session { destination = SharedDefaults.dictationDestination(for: session) }
    }

    func refreshTextTraits(context: String? = nil) {
        KeyboardPerformance.measure("ProxyTraits") {
            applyTextTraits(context: context)
        }
    }

    private func applyTextTraits(context: String?) {
        let newKeyboardType = textDocumentProxy?.keyboardType ?? .default
        let newAllowsAutocorrection = textDocumentProxy?.autocorrectionType != .no
        if newKeyboardType != keyboardType || newAllowsAutocorrection != allowsAutocorrection {
            invalidateSuggestions()
        }
        allowsAutocorrection = newAllowsAutocorrection
        let newReturnKeyType = textDocumentProxy?.returnKeyType ?? .default
        let newAutocapitalizationType =
            textDocumentProxy?.autocapitalizationType ?? .sentences
        let newEnablesReturnKeyAutomatically =
            textDocumentProxy?.enablesReturnKeyAutomatically ?? false

        let documentContext = context ?? (proxyContextBefore() ?? "")
        let newReturnKeyEnabled =
            !newEnablesReturnKeyAutomatically || !documentContext.isEmpty

        let documentID = textDocumentProxy.map { documentIdentifier(for: $0) }
        let resetLayout = layoutDocumentID != documentID || keyboardType != newKeyboardType
        layoutDocumentID = documentID
        if keyboardType != newKeyboardType { keyboardType = newKeyboardType }
        if returnKeyType != newReturnKeyType { returnKeyType = newReturnKeyType }
        if autocapitalizationType != newAutocapitalizationType {
            autocapitalizationType = newAutocapitalizationType
        }
        if enablesReturnKeyAutomatically != newEnablesReturnKeyAutomatically {
            enablesReturnKeyAutomatically = newEnablesReturnKeyAutomatically
        }
        if returnKeyEnabled != newReturnKeyEnabled {
            returnKeyEnabled = newReturnKeyEnabled
        }

        guard resetLayout else { return }
        hasTypedInField = false
        correctionHistory.reset()
        switch newKeyboardType {
        case .numberPad, .asciiCapableNumberPad:
            show(.numberPad(decimal: false))
        case .phonePad:
            show(.phonePad(symbols: false))
        case .decimalPad:
            show(.numberPad(decimal: true))
        case .numbersAndPunctuation:
            show(.numbers)
        default:
            show(.letters)
        }
    }

    /// The only trait that actually changes while typing. Re-reading the other
    /// five from the host on every keystroke was latency, not information.
    func refreshReturnKeyState(context: String) {
        guard enablesReturnKeyAutomatically else {
            if !returnKeyEnabled { returnKeyEnabled = true }
            return
        }
        let enabled = !context.isEmpty
        if returnKeyEnabled != enabled { returnKeyEnabled = enabled }
    }

    func presentHandoffError(_ message: String) {        handoffError = message
        handoffDismissTask?.cancel()
        handoffDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled {
                self.handoffError = nil
            }
        }
    }

    // MARK: - Computed

    var isUppercase: Bool {
        isShifted || isCapsLocked
    }

    /// The kind of field the user is typing into, as far as a keyboard
    /// extension can tell: iOS exposes the keyboard type and the return key,
    /// not the host app. Sent as the raw `DictationSurface` value, which the
    /// app parses.
    private var dictationSurfaceHint: String {
        switch keyboardType {
        case .emailAddress:
            return "email"
        case .webSearch, .URL:
            return "search"
        default:
            switch returnKeyType {
            case .send, .google:
                return "chat"
            case .search:
                return "search"
            default:
                return "general"
            }
        }
    }

    /// A short tail of the surrounding text, capped so the formatter prompt
    /// stays small and only ever carries what it needs.
    private func dictationSnippet(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return String(text.suffix(200))
    }

    /// Whether the recording panel replaces the key grid. A failed start keeps
    /// the panel up with a retry action rather than dropping back to an error
    /// banner the user can't act on.
    var showsDictationPanel: Bool {
        switch dictationPhase {
        case .preparing, .recording, .paused, .processing, .failed:
            return true
        case .ready:
            return hasPendingDictation && SharedDefaults.reviewBeforeInsertion
        case .idle:
            return false
        }
    }

    // MARK: - Haptics

    /// Feedback uses the cached preference and haptics only, keeping shared
    /// preference reads and audio-system work out of key delivery.
    func triggerLightHaptic() {
        guard keyHapticsEnabled, hasFullAccess else { return }
        KeyboardPerformance.measure("Feedback") {
            lightHaptic.impactOccurred()
            lightHaptic.prepare()
        }
    }

    func triggerMediumHaptic() {
        guard keyHapticsEnabled, hasFullAccess else { return }
        KeyboardPerformance.measure("Feedback") {
            mediumHaptic.impactOccurred()
            mediumHaptic.prepare()
        }
    }

    /// A light tick as the accent palette's selection moves, matching the feel
    /// of Apple's keyboard rather than a full key press.
    func triggerSelectionHaptic() {
        guard keyHapticsEnabled, hasFullAccess else { return }
        KeyboardPerformance.measure("Feedback") {
            selectionHaptic.selectionChanged()
            selectionHaptic.prepare()
        }
    }

    private func proxyContextBefore(_ proxy: UITextDocumentProxy? = nil) -> String? {
        KeyboardPerformance.measure("ProxyContext") {
            (proxy ?? textDocumentProxy)?.documentContextBeforeInput
        }
    }

    private func insertIntoProxy(
        _ text: String,
        proxy: UITextDocumentProxy? = nil,
        fromKey: Bool = false,
        fromTyping: Bool = false
    ) {
        guard let target = proxy ?? textDocumentProxy else { return }
        invalidateSuggestionContext()
        KeyboardPerformance.measure("ProxyInsert") {
            target.insertText(text)
        }
        // Inserting history, a suggestion or dictated text is not a key press.
        let typedKey = fromKey && text.contains { $0.isLetter || $0.isNumber }
        (inputViewController as? KeyboardViewController)?.keyboardDidEditDocument(
            typedKey: typedKey,
            countsAsUse: fromKey || fromTyping
        )
    }

    private func deleteFromProxy(_ proxy: UITextDocumentProxy? = nil) {
        invalidateSuggestionContext()
        KeyboardPerformance.measure("ProxyDelete") {
            (proxy ?? textDocumentProxy)?.deleteBackward()
        }
        (inputViewController as? KeyboardViewController)?.keyboardDidEditDocument()
    }

    // MARK: - Text Input

    // Press feedback is fired by the keys themselves on touch-down (see
    // KeyboardKey.swift), so nothing here clicks a second time on lift.

    func insertText(_ text: String) {
        lastPressCommit = nil
        lastPressContext = nil
        let textToInsert =
            (isUppercase || autocapitalizationType == .allCharacters)
                ? text.uppercased()
                : text.lowercased()
        composition.type(textToInsert, before: proxyContextBefore())
        insertIntoProxy(textToInsert, fromKey: true)
        lastSpace = nil

        // Auto-unshift after typing a letter (unless caps lock)
        if isShifted &&
            !isCapsLocked &&
            autocapitalizationType != .allCharacters {
            isShifted = false
        }
    }

    func insertCharacter(_ character: String, pressToken: UUID = UUID()) {
        retractedPress = nil
        hasTypedInField = true
        if Self.punctuationCommittingWord.contains(character) {
            let snapshot = contextSnapshot()
            autocorrectTrailingWord(in: snapshot)
            removeSuggestionSpace(in: snapshot)
        }
        composition.type(character, before: proxyContextBefore())
        insertIntoProxy(character, fromKey: true)
        lastSpace = nil
        suggestionSpace = nil
        lastPressContext = nil
        lastPressCommit = textDocumentProxy.map {
            KeyboardPressCommit(token: pressToken, text: character, documentID: documentIdentifier(for: $0))
        }
    }

    /// Like Apple's keyboard, only the space a tapped suggestion added is
    /// dropped before punctuation. A space the user typed stays.
    private func removeSuggestionSpace(in snapshot: KeyboardSuggestionContext?) {
        guard let proxy = textDocumentProxy, let suggestionSpace,
              suggestionSpace.matchesCaret(snapshot) else { return }
        deleteFromProxy(proxy)
    }

    func insertAlternate(_ character: String, pressToken: UUID = UUID(), tap: KeyboardTap? = nil) {
        suggestionSpace = nil
        hasTypedInField = true
        // Resolve the case here instead of trusting the key's label: with the
        // text bookkeeping deferred by a runloop turn, a stale shift state would
        // otherwise type the rest of the sentence in capitals.
        // A held accent replaces the same press, including its original case
        // after the initial letter has already consumed one-shot shift.
        let uppercase = retractedPress?.token == pressToken
            ? retractedPress?.text.first?.isUppercase == true
            : isUppercase
        retractedPress = nil
        let resolved = uppercase ? character.uppercased() : character.lowercased()
        composition.type(resolved, tap: tap, before: proxyContextBefore())
        insertIntoProxy(resolved, fromKey: true)
        lastSpace = nil
        lastPressContext = nil
        lastPressCommit = textDocumentProxy.map {
            KeyboardPressCommit(token: pressToken, text: resolved, documentID: documentIdentifier(for: $0))
        }
        if isShifted && !isCapsLocked {
            isShifted = false
        }
    }

    /// Undoes the character typed by a press that has turned into an accent
    /// choice. Only removes text whose final character is still the one this
    /// press inserted, so it can never eat anything else.
    @discardableResult
    func retractKeyPress(_ token: UUID) -> Bool {
        guard let committed = lastPressCommit, committed.token == token else { return false }
        let expectedContext = lastPressContext
        lastPressCommit = nil
        lastPressContext = nil
        guard let snapshot = contextSnapshot(), snapshot.selectedText == nil,
              let context = snapshot.before,
              expectedContext == nil || expectedContext == snapshot,
              committed.canRetract(token: token, documentID: snapshot.documentID, context: context)
        else { return false }

        for _ in 0..<committed.text.count { deleteFromProxy() }
        composition.retract(committed.text)
        retractedPress = committed
        lastSpace = nil
        return true
    }

    func deleteBackward() {
        lastPressCommit = nil
        lastPressContext = nil
        deleteCharacter()
        lastSpace = nil
        suggestionSpace = nil
    }

    private func deleteCharacter(_ proxy: UITextDocumentProxy? = nil) {
        let before = proxyContextBefore(proxy) ?? ""
        revisitCorrection(endingAt: before)
        composition.delete(before: before)
        if let last = before.last, !last.isLetter {
            revisitCorrection(endingAt: String(before.dropLast()))
        }
        deleteFromProxy(proxy)
    }

    private func revisitCorrection(endingAt context: String) {
        guard !composition.isComposing, let entry = correctionHistory.entry(endingAt: context) else { return }
        composition.revisit(original: entry.original, replacement: entry.replacement, anchor: entry.anchor)
    }

    func insertSpace() {
        lastPressCommit = nil
        lastPressContext = nil
        // Double-space period shortcut (matches Apple behavior)
        let now = Date()
        let snapshot = contextSnapshot()
        suggestionSpace = nil
        hasTypedInField = true
        returnToLetters()
        if let lastSpace, now.timeIntervalSince(lastSpace.date) < 0.6,
           lastSpace.context.matchesCaret(snapshot),
           canReplaceDoubleSpace(in: snapshot?.before ?? "") {
                deleteFromProxy()
            insertIntoProxy(". ", fromTyping: true)
            self.lastSpace = nil
            autoCapitalize()
            return
        }

        autocorrectTrailingWord(in: snapshot)
        insertIntoProxy(" ", fromTyping: true)
        let result = contextSnapshot()
        lastSpace = result.map { (now, $0) }
        autoCapitalize(context: result?.before ?? "")
    }

    func insertReturn() {
        lastPressCommit = nil
        lastPressContext = nil
        autocorrectTrailingWord(in: contextSnapshot())
        insertIntoProxy("\n", fromTyping: true)
        lastSpace = nil
        suggestionSpace = nil
        returnToLetters()
        autoCapitalize()
    }

    // MARK: - Autocorrection

    // Apple's contract: a word is corrected when it is *committed* — space,
    // punctuation or return — not while it is still being typed. Going back to
    // a corrected word offers the original spelling, and a word the user went
    // back to edit is left alone. Everything runs on-device.

    /// Shared across controllers so kept spellings last for the whole process.
    private static let sharedAutocorrector = KeyboardAutocorrector()
    private static var hasPreparedAutocorrection = false
    private var autocorrector: KeyboardAutocorrector { Self.sharedAutocorrector }
    private var hasRequestedVocabulary = false
    private var suggestionSpace: KeyboardSuggestionContext?
    private var hasTypedInField = false
    private var manualShiftContext: String?

    func prepareAutocorrection() {
        guard !Self.hasPreparedAutocorrection else { return }
        Self.hasPreparedAutocorrection = true
        Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { () -> (KeyboardLexicon, KeyboardBigrams?)? in
                let bundle = Bundle(for: KeyboardViewController.self)
                func resource(_ name: String) -> Data? {
                    bundle.url(forResource: name, withExtension: "txt").flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
                }
                guard let data = resource("KeyboardLexicon") else { return nil }
                let lexicon = KeyboardLexicon(data: data)
                let bigrams = resource("KeyboardBigrams").map { KeyboardBigrams(data: $0, lexicon: lexicon) }
                return (lexicon, bigrams)
            }.value
            guard let (lexicon, bigrams) = loaded else { return }
            Self.sharedAutocorrector.lexicon = lexicon
            Self.sharedAutocorrector.bigrams = bigrams
            if let self, self.textDocumentProxy != nil { self.refreshSuggestions() }
        }
    }

    private static let punctuationCommittingWord: Set<String> = [
        ".", ",", "!", "?", ";", ":", ")", "]", "}",
    ]

    /// Apple does not autocorrect URL, email or web-search fields, and neither
    /// does Murmur.
    private var supportsCorrection: Bool {
        guard allowsAutocorrection else { return false }
        switch keyboardType {
        case .URL, .emailAddress, .webSearch, .numberPad, .decimalPad,
             .phonePad, .namePhonePad, .asciiCapableNumberPad:
            return false
        default:
            return true
        }
    }

    /// UIKit supplies the user's supplementary lexicon asynchronously. Prepare
    /// a bounded exact mapping once per extension instance, never on key-down.
    func prepareVocabulary() {
        guard !hasRequestedVocabulary, let inputViewController else { return }
        hasRequestedVocabulary = true
        // The completion is not main-actor isolated. UIKit calls it from an
        // XPC reply queue, and a MainActor closure traps in Swift 6.
        inputViewController.requestSupplementaryLexicon(
            completion: murmurLexiconHandler(for: self)
        )
    }

    fileprivate func applyVocabulary(_ entries: [(input: String, replacement: String)]) {
        autocorrector.setVocabulary(entries)
        invalidateSuggestions()
    }

    /// Replaces an obvious typo in the word before the caret.
    private func autocorrectTrailingWord(in snapshot: KeyboardSuggestionContext?) {
        defer { composition.reset() }

        guard supportsCorrection,
              let proxy = textDocumentProxy,
              let snapshot, snapshot.selectedText == nil,
              let context = snapshot.before,
              let word = KeyboardInputRules.correctableWord(before: context, after: snapshot.after)
        else { return }

        let head = String(context.dropLast(word.count))
        if let original = composition.revisitedOriginal, original.lowercased() == word.lowercased() {
            autocorrector.reject(original)
            correctionHistory.forget(after: head)
            return
        }
        guard composition.allowsCorrection(of: word) else { return }
        correctionHistory.forget(after: head)
        guard let replacement = correction(for: word, in: context), replacement != word else {
            autocorrector.remember(word)
            return
        }

        replace(word, with: replacement, in: proxy)
        correctionHistory.record(original: word, replacement: replacement, before: head)
    }

    private func correction(for word: String, in context: String) -> String? {
        KeyboardPerformance.measure("Correction") {
            autocorrector.correction(
                for: word,
                previous: KeyboardInputRules.previousWord(before: context, excluding: word),
                sentenceStart: KeyboardInputRules.startsSentence(String(context.dropLast(word.count))),
                taps: composition.taps(for: word)
            )
        }
    }

    /// Rewrites only the part of the word that changed.
    private func replace(_ word: String, with replacement: String, in proxy: UITextDocumentProxy) {
        let shared = zip(word, replacement).prefix { $0 == $1 }.count
        for _ in shared..<word.count { deleteFromProxy(proxy) }
        let tail = String(replacement.dropFirst(shared))
        if !tail.isEmpty { insertIntoProxy(tail, proxy: proxy) }
    }

    // MARK: - Suggestions

    func contextSnapshot() -> KeyboardSuggestionContext? {
        guard let proxy = textDocumentProxy else { return nil }
        return KeyboardPerformance.measure("ProxyContext") {
            KeyboardSuggestionContext(
                before: proxy.documentContextBeforeInput,
                after: proxy.documentContextAfterInput,
                documentID: documentIdentifier(for: proxy),
                selectedText: proxy.selectedText
            )
        }
    }

    private func dictationLocation(_ snapshot: KeyboardSuggestionContext?) -> KeyboardSuggestionContext? {
        guard let snapshot, let proxy = textDocumentProxy else { return nil }
        return snapshot.dictationLocation(missingDocumentID: missingDocumentID, hasText: proxy.hasText)
    }

    private func invalidateDestination() {
        guard let destination else { return }
        SharedDefaults.invalidateDestination(for: destination.sessionID)
        self.destination = nil
    }

    func invalidateSuggestions() {
        invalidateSuggestionContext()
        if !suggestions.isEmpty { suggestions = [] }
    }

    /// Keeps the shown predictions until fresh ones arrive, so the bar does
    /// not flicker on every key. A stale prediction can no longer be applied.
    func invalidateSuggestionContext() {
        suggestionGeneration &+= 1
        suggestionTask?.cancel()
        suggestionTask = nil
        suggestionContext = nil
    }

    /// Reuse the controller's deferred snapshot to detect cursor / host edits
    /// while a key is held, without adding a proxy context read per key-down.
    func observeTypingContext(_ snapshot: KeyboardSuggestionContext) {
        if destination != nil {
            let location = dictationLocation(snapshot)
            destination?.observe(location)
            if destination?.isValid == false { invalidateDestination() }
        }
        if showsHistory, historyLocation != snapshot { closeHistory() }
        if lastSpace?.context != snapshot { lastSpace = nil }
        if suggestionSpace != snapshot { suggestionSpace = nil }
        composition.observe(before: snapshot.before ?? "")
        if snapshot.selectedText == nil { revisitCorrection(endingAt: snapshot.before ?? "") }
        guard let committed = lastPressCommit else { return }
        guard snapshot.selectedText == nil,
              committed.canRetract(token: committed.token, documentID: snapshot.documentID, context: snapshot.before ?? ""),
              lastPressContext == nil || lastPressContext == snapshot
        else {
            lastPressCommit = nil
            lastPressContext = nil
            return
        }
        lastPressContext = snapshot
    }

    func invalidateTypingContext() {
        stopContinuousDelete()
        lastShiftTapTime = nil
        retractedPress = nil
        lastPressCommit = nil
        lastPressContext = nil
        composition.reset()
        lastSpace = nil
        suggestionSpace = nil
        manualShiftContext = nil
        invalidateSuggestions()
    }

    /// Publish only after a short pause and only for the exact document / cursor
    /// context that produced the candidates.
    func refreshSuggestions(snapshot: KeyboardSuggestionContext? = nil) {
        invalidateSuggestionContext()
        guard let snapshot = snapshot ?? contextSnapshot(), supportsCorrection,
              !isTrackpadActive, snapshot.selectedText == nil
        else {
            if !suggestions.isEmpty { suggestions = [] }
            return
        }
        let generation = suggestionGeneration
        suggestionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let self,
                  self.suggestionGeneration == generation,
                  self.supportsCorrection,
                  self.contextSnapshot() == snapshot
            else { return }
            let next = KeyboardPerformance.measure("Suggestions") { self.predictions(for: snapshot) }
            self.suggestionContext = snapshot
            if self.suggestions != next { self.suggestions = next }
        }
    }

    private func predictions(for snapshot: KeyboardSuggestionContext) -> [KeyboardSuggestion] {
        let context = snapshot.before ?? ""
        if let word = KeyboardInputRules.correctableWord(before: context, after: snapshot.after) {
            let composing = composition.allowsCorrection(of: word)
                && composition.revisitedOriginal?.lowercased() != word.lowercased()
            if !composition.isComposing, let entry = correctionHistory.entry(endingAt: context) {
                return autocorrector.revertSuggestions(
                    original: entry.original,
                    replacement: entry.replacement,
                    previous: KeyboardInputRules.previousWord(before: context, excluding: entry.replacement)
                )
            }
            return autocorrector.suggestions(
                for: word,
                previous: KeyboardInputRules.previousWord(before: context, excluding: word),
                sentenceStart: KeyboardInputRules.startsSentence(String(context.dropLast(word.count))),
                taps: composition.taps(for: word),
                appliesCorrection: composing
            )
        }
        guard hasTypedInField, context.last == " " else { return [] }
        if let next = snapshot.after?.first, !next.isWhitespace { return [] }
        let sentenceStart = KeyboardInputRules.startsSentence(context)
        let previous = KeyboardInputRules.previousWord(before: context, excluding: nil)
        guard sentenceStart || previous != nil else { return [] }
        return autocorrector.nextWords(after: previous, sentenceStart: sentenceStart)
    }

    /// A displayed candidate is never allowed to act on a different word.
    func applySuggestion(_ suggestion: KeyboardSuggestion) {
        guard suggestions.contains(suggestion), supportsCorrection,
              let expectedContext = suggestionContext,
              contextSnapshot() == expectedContext,
              let proxy = textDocumentProxy
        else {
            refreshSuggestions()
            return
        }
        invalidateSuggestionContext()
        lastPressCommit = nil
        lastPressContext = nil
        hasTypedInField = true
        triggerLightHaptic()

        let context = expectedContext.before ?? ""
        let wasComposing = composition.isComposing
        composition.reset()
        switch suggestion.kind {
        case .nextWord:
            insertIntoProxy(suggestion.text, proxy: proxy)
        case .revert:
            guard let entry = correctionHistory.entry(endingAt: context) else { return }
            correctionHistory.remove(entry)
            autocorrector.reject(entry.original)
            replace(entry.replacement, with: entry.original, in: proxy)
        case .literal, .correction, .completion:
            guard var word = Self.trailingWord(in: context) else { return }
            if suggestion.kind == .completion, !wasComposing, let entry = correctionHistory.entry(endingAt: context) {
                word = entry.replacement
                correctionHistory.remove(entry)
            }
            if suggestion.kind == .literal {
                autocorrector.reject(word)
            } else if word != suggestion.text {
                replace(word, with: suggestion.text, in: proxy)
                if suggestion.kind == .correction {
                    correctionHistory.record(
                        original: word, replacement: suggestion.text, before: String(context.dropLast(word.count))
                    )
                }
            }
        }
        let followedBySpace = expectedContext.after?.first == " "
        if followedBySpace {
            proxy.adjustTextPosition(byCharacterOffset: 1)
            lastSpace = nil
        } else {
            insertIntoProxy(" ", proxy: proxy)
            let result = contextSnapshot()
            suggestionSpace = result
            lastSpace = result.map { (Date(), $0) }
        }
        returnToLetters()
        autoCapitalize()
    }

    private static func trailingWord(in context: String) -> String? {
        KeyboardTypingPolicy.trailingWord(in: context)
    }

    // MARK: - Auto-capitalization (matches Apple behavior)

    func autoCapitalize(context: String? = nil) {
        guard !isCapsLocked else { return }

        if let manualShiftContext {
            let current = context ?? (proxyContextBefore() ?? "")
            if current == manualShiftContext { return }
            self.manualShiftContext = nil
        }

        if autocapitalizationType == .none ||
            keyboardType == .URL ||
            keyboardType == .emailAddress ||
            keyboardType == .webSearch {
            if isShifted { isShifted = false }
            return
        }
        if autocapitalizationType == .allCharacters {
            if !isShifted { isShifted = true }
            return
        }

        let documentContext = context ?? (proxyContextBefore() ?? "")
        if autocapitalizationType == .words {
            let shouldShift =
                documentContext.isEmpty ||
                documentContext.last?.isWhitespace == true ||
                documentContext.last?.isNewline == true
            if isShifted != shouldShift { isShifted = shouldShift }
            return
        }

        let shouldShift = KeyboardInputRules.startsSentence(documentContext)
        if isShifted != shouldShift {
            isShifted = shouldShift
        }
    }

    // MARK: - Continuous Backspace

    func startContinuousDelete() {
        stopContinuousDelete()
        guard let proxy = textDocumentProxy else { return }
        let documentID = documentIdentifier(for: proxy)
        lastPressCommit = nil
        lastPressContext = nil
        triggerMediumHaptic()
        deleteCharacter()
        lastSpace = nil
        suggestionSpace = nil

        // Apple's keyboard: one character on touch-down, then a held key repeats
        // at a steady rate after a short delay. It never jumps to deleting whole
        // words, and the timer runs in the common modes so it keeps ticking while
        // the finger is down.
        let generation = deleteGeneration
        let timer = Timer(
            fire: Date().addingTimeInterval(0.4),
            interval: 0.1,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.deleteGeneration == generation,
                      self.backspaceTimer != nil else { return }
                guard let proxy = self.textDocumentProxy, self.documentIdentifier(for: proxy) == documentID,
                      proxy.selectedText == nil else {
                    self.stopContinuousDelete()
                    return
                }
                self.deleteCharacter(proxy)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        backspaceTimer = timer
    }

    func stopContinuousDelete() {
        deleteGeneration &+= 1
        backspaceTimer?.invalidate()
        backspaceTimer = nil
    }

    private func canReplaceDoubleSpace(in context: String) -> Bool {
        guard context.last == " " else { return false }
        var characters = context.reversed().makeIterator()
        guard characters.next() != nil, let previousCharacter = characters.next() else { return false }
        return previousCharacter.isLetter || previousCharacter.isNumber
    }

    // MARK: - Mode Toggles

    func toggleShift() {
        if isCapsLocked {
            isCapsLocked = false
            isShifted = false
            lastShiftTapTime = nil
        } else {
            let now = Date()
            if let previousTap = lastShiftTapTime,
               now.timeIntervalSince(previousTap) < 0.35 {
                isCapsLocked = true
                isShifted = true
                lastShiftTapTime = nil
            } else {
                isShifted.toggle()
                lastShiftTapTime = now
            }
        }
        manualShiftContext = proxyContextBefore() ?? ""
    }

    func holdShift() {
        isShifted = true
        lastShiftTapTime = nil
    }

    /// A letter reached by sliding off the shift key.
    func insertShiftedLetter(_ letter: String, token: UUID) {
        isShifted = true
        lastShiftTapTime = nil
        manualShiftContext = nil
        insertAlternate(letter, pressToken: token)
    }

    func show(_ newPage: KeyboardPage) {
        if page != newPage { page = newPage }
    }

    func toggleNumbers() {
        show(page == .letters ? .numbers : .letters)
    }

    func toggleSymbols() {
        if case .phonePad(let symbols) = page {
            show(.phonePad(symbols: !symbols))
            return
        }
        show(page == .symbols ? .numbers : .symbols)
    }

    /// Apple returns to the phone digits after one symbol.
    func returnToPhoneDigits() {
        if page == .phonePad(symbols: true) { show(.phonePad(symbols: false)) }
    }

    /// Apple returns to letters after a space, return or apostrophe.
    func returnToLetters() {
        if page == .numbers || page == .symbols { show(.letters) }
    }

    func advanceToNextInputMode() {
        inputViewController?.advanceToNextInputMode()
    }

    func handleInputModeList(from sender: UIView, with event: UIEvent) {
        inputViewController?.handleInputModeList(from: sender, with: event)
    }

    func cursorContext() -> (before: String, after: String)? {
        guard let proxy = textDocumentProxy else { return nil }
        return (proxy.documentContextBeforeInput ?? "", proxy.documentContextAfterInput ?? "")
    }

    func beginTrackpad() -> (before: String, after: String)? {
        guard let context = cursorContext() else { return nil }
        invalidateTypingContext()
        isTrackpadActive = true
        triggerMediumHaptic()
        return context
    }

    func endTrackpad() {
        isTrackpadActive = false
        (inputViewController as? KeyboardViewController)?.keyboardDidEditDocument()
    }

    func moveCursor(byCharacterOffset offset: Int) {
        guard offset != 0 else { return }
        KeyboardPerformance.measure("ProxyMoveCursor") {
            textDocumentProxy?.adjustTextPosition(byCharacterOffset: offset)
        }
    }

    // MARK: - Keyboard history

    func openHistory() {
        guard hasFullAccess else {
            presentHandoffError("Allow Full Access in Keyboard Settings to see Murmur history.")
            return
        }
        guard !showsDictationPanel, let context = contextSnapshot() else { return }
        invalidateTypingContext()
        invalidateDestination()
        historyLocation = context
        showsHistory = true
        reloadHistory()
    }

    func closeHistory() {
        historyTask?.cancel()
        historyTask = nil
        historyLocation = nil
        historyItems = []
        historyMessage = nil
        showsHistory = false
    }

    func reloadHistory() {
        guard showsHistory else { return }
        historyTask?.cancel()
        historyItems = []
        historyMessage = "Loading history…"
        readHistory(selecting: nil)
    }

    func insertHistoryItem(_ item: KeyboardHistoryItem) {
        guard showsHistory, historyTask == nil, historyItems.contains(item) else { return }
        readHistory(selecting: item)
    }

    /// Re-read on tap so a stale preview cannot restore deleted or edited text.
    /// Only the currently visible panel may deliver the result of a read.
    private func readHistory(selecting item: KeyboardHistoryItem?) {
        guard hasFullAccess, let file = SharedDefaults.keyboardHistory else {
            closeHistory()
            presentHandoffError("Murmur history is unavailable. Check Full Access in Keyboard Settings.")
            return
        }
        historyTask = Task { [weak self] in
            let rows = await Task.detached(priority: .userInitiated) {
                try? file.read()
            }.value
            guard let self, !Task.isCancelled, self.showsHistory else { return }
            self.historyTask = nil
            guard self.hasFullAccess, !self.showsDictationPanel,
                  let location = self.historyLocation, self.contextSnapshot() == location,
                  let proxy = self.textDocumentProxy else {
                self.closeHistory()
                return
            }
            guard let rows else {
                self.historyItems = []
                self.historyMessage = "Open Murmur to refresh your history."
                return
            }
            self.historyItems = rows
            self.historyMessage = rows.isEmpty ? "No saved dictations yet" : nil
            guard let item else { return }
            switch item.selection(in: rows, pending: SharedDefaults.peekPendingTextPayload(), at: Date()) {
            case .refresh:
                return
            case .insert:
                break
            case .finishPending(let pending):
                guard SharedDefaults.finishPending(pending) else {
                    self.reloadHistory()
                    return
                }
                self.activeSessionID = nil
            }
            self.closeHistory()
            self.insertTranscript(item.text, into: proxy)
        }
    }

    func expireHistoryRows() {
        guard showsHistory, historyItems.contains(where: { !$0.isAvailable(at: Date()) }) else { return }
        reloadHistory()
    }

    // MARK: - Dictation

    func dismissPendingDictation(sessionID: String) {
        guard let result = SharedDefaults.peekPendingTextPayload(),
              result.sessionID == sessionID, SharedDefaults.finishPending(result) else {
            refreshSharedState()
            return
        }
        activeSessionID = nil
        refreshSharedState()
    }

    func handleMurmurButtonTap(displayedSession: String?) {
        restoreActiveDictationSession()
        refreshSharedState()
        guard hasFullAccess else {
            // A dead control teaches nothing; explain the missing switch.
            presentHandoffError(
                NSLocalizedString(
                    "Turn on Full Access for Murmur in Settings › General › Keyboard › Keyboards.",
                    comment: "Keyboard dictation requested without Full Access"
                )
            )
            return
        }
        // A pending result can expire between rendering Insert and the tap.
        // Do not turn that tap into a new recording, or Start into an insertion.
        guard displayedSession == pendingSessionID else { return }
        if hasPendingDictation {
            _ = insertPendingDictationIfAvailable(confirmed: true)
            return
        }

        switch dictationPhase {
        case .recording, .paused:
            requestStop()
        case .preparing:
            // Nothing was confirmed for long enough to be useful; drop it and
            // start over instead of leaving a dead Start button.
            retryDictation()
        case .processing, .ready:
            break
        case .idle, .failed:
            triggerLightHaptic()
            openMurmurForDictation()
        }
    }

    @discardableResult
    func insertPendingDictationIfAvailable(confirmed: Bool = false) -> Bool {
        guard hasFullAccess, let activeSessionID, !showsHistory else { return false }
        if !confirmed {
            guard let stored = SharedDefaults.dictationDestination(for: activeSessionID) else { return false }
            if destination == nil { destination = stored }
            guard let current = dictationLocation(contextSnapshot()) else { return false }
            guard destination?.allowsAutomaticInsertion(
                      session: activeSessionID, current: current, review: SharedDefaults.reviewBeforeInsertion
                  ) == true else {
                invalidateDestination()
                return false
            }
        }
        guard let payload = SharedDefaults.peekPendingTextPayload(),
              payload.sessionID == activeSessionID else { return false }
        guard let proxy = textDocumentProxy else { return false }
        let text = textForInsertion(payload.text)
        guard SharedDefaults.finishPending(payload) else {
            refreshSharedState()
            return false
        }
        self.activeSessionID = nil
        insertTranscript(text, into: proxy)
        return true
    }

    private func insertTranscript(_ text: String, into proxy: UITextDocumentProxy) {
        invalidateTypingContext()
        triggerMediumHaptic()
        insertIntoProxy(text, proxy: proxy)
        refreshSharedState()
        autoCapitalize()
        confirmInsertion()
    }

    private func confirmInsertion() {
        showsInsertionConfirmation = true
        insertionConfirmationTask?.cancel()
        insertionConfirmationTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled {
                self.showsInsertionConfirmation = false
            }
        }
    }

    private func requestStop() {
        guard let activeSessionID else { return }
        let wasPaused = dictationPhase == .paused
        pauseFallbackTask?.cancel()
        triggerMediumHaptic()
        // A pending fallback must never reopen the app now that the user has
        // stopped; it would pull them out of whatever they were typing in.
        warmFallbackTask?.cancel()
        warmFallbackTask = nil
        SharedDefaults.setDictationPhase(.processing, sessionID: activeSessionID)
        SharedDefaults.requestDictationStop(sessionID: activeSessionID)
        refreshSharedState()
        if wasPaused, !SharedDefaults.standbyAvailability().canStartInPlace,
           let url = URL(string: "murmur://finish") { openContainingApp(url) }
    }

    /// Stops recording from the dictation panel and lets Murmur transcribe,
    /// clean up and insert the result.
    func finishDictation() {
        refreshSharedState()
        switch dictationPhase {
        case .recording, .paused:
            requestStop()
        case .ready:
            _ = insertPendingDictationIfAvailable(confirmed: true)
        case .preparing:
            // The app never confirmed recording. Release the microphone and let
            // the user start again rather than leaving the panel stuck.
            cancelDictation()
        default:
            break
        }
    }

    /// Drops the current dictation. Nothing is inserted into the document, and
    /// the container app is asked to release the microphone.
    func cancelDictation() {
        guard let sessionID = activeSessionID else {
            refreshSharedState()
            return
        }
        triggerMediumHaptic()
        suppressesAbandonmentNotice = true
        warmFallbackTask?.cancel()
        pauseFallbackTask?.cancel()

        SharedDefaults.clearPendingText()
        SharedDefaults.clearDictationContext()
        SharedDefaults.clearDictationSession()
        activeSessionID = nil

        // Sent after clearing: clearDictationSession() also resets the
        // persistent stop flag, which would cancel the request.
        SharedDefaults.requestDictationStop(sessionID: sessionID)
        refreshSharedState()
    }

    /// Consumes the flag set by `cancelDictation()` so the deliberate cancel is
    /// not reported back to the user as a failed dictation.
    func consumeAbandonmentSuppression() -> Bool {
        defer { suppressesAbandonmentNotice = false }
        return suppressesAbandonmentNotice
    }

    /// Retries a dictation that failed to start (busy microphone, interrupted
    /// session) without leaving the current app when that is possible.
    func retryDictation() {
        handoffError = nil
        warmFallbackTask?.cancel()
        if let activeSessionID {
            SharedDefaults.requestDictationStop(sessionID: activeSessionID)
        }
        SharedDefaults.clearPendingText()
        SharedDefaults.clearDictationSession()
        activeSessionID = nil
        dictationPhase = .idle
        suppressesAbandonmentNotice = false
        openMurmurForDictation()
    }

    /// Dismisses the failed-dictation panel without retrying.
    func dismissDictationError() {
        handoffError = nil
        warmFallbackTask?.cancel()
        warmFallbackTask = nil
        SharedDefaults.clearPendingText()
        SharedDefaults.clearDictationContext()
        SharedDefaults.clearDictationSession()
        SharedDefaults.setDictationRequested(false)
        activeSessionID = nil
        dictationPhase = .idle
        refreshSharedState()
    }

    private func textForInsertion(_ text: String) -> String {
        // The formatter decides the seam spacing when it can see the text
        // around the cursor; never second-guess a leading space it added.
        if text.first?.isWhitespace == true {
            return text
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let previousCharacter = proxyContextBefore()?.last
        else {
            return text
        }

        let spacingPunctuation: Set<Character> = [".", ",", "!", "?", ";", ":", ")", "]", "}"]
        let previousNeedsSeparation =
            previousCharacter.isLetter ||
            previousCharacter.isNumber ||
            spacingPunctuation.contains(previousCharacter)
        let insertedStartsInline = trimmed.first?.isLetter == true || trimmed.first?.isNumber == true
        return previousNeedsSeparation && insertedStartsInline ? " " + text : text
    }

    /// Opens the app without starting a dictation (the toolbar's menu button).
    func openMurmurApp() {
        guard let url = URL(string: "murmur://") else { return }
        openContainingApp(url)
    }

    func setFormattingStyle(_ style: String) {
        // Style applies to the next dictation. A pending Insert must not block it.
        guard hasFullAccess else { return }
        SharedDefaults.formattingStyle = style
        DarwinNotificationCenter.post(.preferencesChanged)
        refreshSharedState()
    }

    func setDictationLanguage(_ code: String) {
        guard hasFullAccess, dictationPhase == .idle || dictationPhase == .failed else { return }
        guard code == "auto" ? SharedDefaults.languageNames.count > 1 : SharedDefaults.languageNames[code] != nil else { return }
        SharedDefaults.autoDetectLanguage = code == "auto"
        if code != "auto" {
            var languages = SharedDefaults.selectedLanguages.filter { $0 != code }
            languages.insert(code, at: 0)
            SharedDefaults.selectedLanguages = languages
        }
        DarwinNotificationCenter.post(.preferencesChanged)
        refreshSharedState()
    }

    func toggleRecordingPause() {
        guard let sessionID = activeSessionID, dictationPhase == .recording || dictationPhase == .paused else { return }
        let desiredPause = dictationPhase != .paused
        SharedDefaults.requestPause(desiredPause, sessionID: sessionID)
        pauseFallbackTask?.cancel()
        if !desiredPause, !SharedDefaults.standbyAvailability().canStartInPlace {
            // iOS can suspend the app while its engine is paused. Resume visibly if needed.
            pauseFallbackTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, self.activeSessionID == sessionID,
                      SharedDefaults.dictationState().phase == .paused,
                      let url = URL(string: "murmur://resume") else { return }
                self.openContainingApp(url)
            }
        }
    }

    func editPendingDictation() {
        guard let entryID = SharedDefaults.peekPendingTextPayload()?.entryID,
              let url = URL(string: "murmur://edit?id=\(entryID)") else { return }
        openContainingApp(url)
    }

    func openMurmurForDictation() {
        guard hasFullAccess else { return }

        // One fallback at a time: a timer left over from the previous request
        // could otherwise reopen the app while this one is already recording.
        warmFallbackTask?.cancel()
        warmFallbackTask = nil

        suppressesAbandonmentNotice = false

        // Hand the formatter the two things only the keyboard knows: which
        // kind of field this is, and the text around the cursor.
        let origin = contextSnapshot()
        SharedDefaults.setDictationContext(
            surface: dictationSurfaceHint,
            before: dictationSnippet(origin?.before),
            after: dictationSnippet(origin?.after)
        )

        let sessionID = UUID().uuidString
        activeSessionID = sessionID
        let target = DictationDestination(sessionID: sessionID, origin: dictationLocation(origin))
        destination = target
        SharedDefaults.beginDictationSession(destination: target)
        SharedDefaults.setDictationRequested(true)

        if SharedDefaults.standbyAvailability().canStartInPlace {
            SharedDefaults.setInPlaceSession(sessionID)
            DarwinNotificationCenter.post(.dictationRequested)
            refreshSharedState()
            scheduleWarmFallback(for: sessionID)
            return
        }
        refreshSharedState()
        guard let url = URL(string: "murmur://dictate") else { return }
        openContainingApp(url)
    }

    /// Takes over a dictation started from the Action Button or Shortcuts, so
    /// the result is inserted where the user is typing.
    func claimShortcutDictation() {
        guard hasFullAccess, textDocumentProxy != nil, let sessionID = SharedDefaults.pendingKeyboardClaim() else { return }
        // The app reads the session once the claim is gone, so clear it last.
        defer { SharedDefaults.clearKeyboardClaim() }
        guard SharedDefaults.peekPendingTextPayload() == nil else { return }
        warmFallbackTask?.cancel()
        warmFallbackTask = nil
        suppressesAbandonmentNotice = false
        handoffError = nil
        let origin = contextSnapshot()
        SharedDefaults.setDictationContext(
            surface: dictationSurfaceHint,
            before: dictationSnippet(origin?.before),
            after: dictationSnippet(origin?.after)
        )
        activeSessionID = sessionID
        let target = DictationDestination(sessionID: sessionID, origin: dictationLocation(origin))
        destination = target
        SharedDefaults.setDictationRequested(false)
        SharedDefaults.beginDictationSession(destination: target)
    }

    /// Polls faster than the one-second safety net while an in-place start is pending.
    private func scheduleWarmFallback(for sessionID: String) {
        warmFallbackTask?.cancel()
        warmFallbackTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled, self.activeSessionID == sessionID,
                      SharedDefaults.dictationState().phase == .preparing else { return }
                self.checkDictationHealth()
            }
        }
    }

    /// A hidden keyboard must not open Murmur over whatever app is now in front.
    func suspendFallbackChecks() {
        warmFallbackTask?.cancel()
        warmFallbackTask = nil
        pauseFallbackTask?.cancel()
        pauseFallbackTask = nil
    }

    /// Recovers when the app that owns this dictation has gone away.
    func checkDictationHealth() {
        guard hasFullAccess, textDocumentProxy != nil, let sessionID = activeSessionID else { return }
        let state = SharedDefaults.dictationState()
        guard state.sessionID == sessionID else { return }
        let now = Date()
        let decision = DictationWatchdog.evaluate(
            phase: state.phase,
            sessionID: sessionID,
            startedInPlace: SharedDefaults.isInPlaceSession(sessionID),
            elapsed: SharedDefaults.dictationPhaseAge(at: now),
            lease: SharedDefaults.standbyLease(),
            stopPending: SharedDefaults.isStopPending(sessionID: sessionID),
            now: now
        )
        switch decision {
        case .wait:
            break
        case .openApp:
            warmFallbackTask?.cancel()
            warmFallbackTask = nil
            SharedDefaults.setInPlaceSession(nil)
            SharedDefaults.setDictationRequested(true)
            if let url = URL(string: "murmur://dictate") { openContainingApp(url) }
        case .resendStop:
            guard lastStopResend.map({ now.timeIntervalSince($0) >= DictationWatchdog.stopLimit }) ?? true else { return }
            lastStopResend = now
            if SharedDefaults.dictationPhaseAge(at: now) >= DictationWatchdog.stopLimit * 4 {
                recoverLostDictation(sessionID: sessionID, message: DictationWatchdog.lostMessage)
            } else {
                DarwinNotificationCenter.post(.dictationStopRequested)
            }
        case .recover(let message):
            recoverLostDictation(sessionID: sessionID, message: message)
        }
    }

    private func recoverLostDictation(sessionID: String, message: String) {
        warmFallbackTask?.cancel()
        warmFallbackTask = nil
        pauseFallbackTask?.cancel()
        suppressesAbandonmentNotice = false
        SharedDefaults.setDictationRequested(false)
        SharedDefaults.clearDictationContext()
        SharedDefaults.clearDictationSession()
        SharedDefaults.requestDictationStop(sessionID: sessionID)
        activeSessionID = nil
        presentHandoffError(message)
        refreshSharedState()
    }

    func endStandbySession() {
        guard hasFullAccess else { return }
        SharedDefaults.requestEndStandby()
        standbyAvailability = .ended(.userEnded)
    }

    private func openContainingApp(_ url: URL) {
        // Prefer the public extension API. Some older iOS releases reject
        // opening a containing app from a keyboard, so retain the responder
        // fallback only when the supported path explicitly reports failure.
        guard let extensionContext = inputViewController?.extensionContext else {
            openContainingAppFallback(url)
            return
        }
        extensionContext.open(url) { [weak self] success in
            Task { @MainActor in
                guard let self else { return }
                if !success {
                    self.openContainingAppFallback(url)
                }
            }
        }
    }

    private func openContainingAppFallback(_ url: URL) {
        var responder: UIResponder? = inputViewController
        while let r = responder {
            if let app = r as? UIApplication {
                app.open(url, options: [:], completionHandler: nil)
                return
            }
            // Try the selector-based approach for the host app
            let selector = sel_registerName("openURL:")
            if r.responds(to: selector) {
                r.perform(selector, with: url)
                return
            }
            responder = r.next
        }

        SharedDefaults.setDictationRequested(false)
        SharedDefaults.abandonDictationSession(
            reason: "Could not open Murmur. Please open the app manually."
        )
        SharedDefaults.clearDictationSession()
        activeSessionID = nil
        presentHandoffError("Could not open Murmur. Please open the app manually.")
    }
}
