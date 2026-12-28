import SwiftUI
import UIKit

/// The main SwiftUI keyboard view — native iOS QWERTY layout with a
/// Murmur dictation button integrated into the predictive-text row.
struct KeyboardView: View {
    @ObservedObject var viewModel: KeyboardViewModel

    @Environment(\.verticalSizeClass) private var verticalSizeClass

    // Inherit the keyboard window's live appearance. A text field can report
    // a different keyboardAppearance, especially during an app switch.
    @Environment(\.colorScheme) private var colorScheme
    private var isDarkMode: Bool { colorScheme == .dark }

    /// Murmur's accent, matching the container app so the keyboard reads as
    /// the same product rather than a generic extension.
    private let murmurAccent = Color(red: 0.39, green: 0.28, blue: 0.95)
    private var waveformColor: Color {
        isDarkMode ? Color(red: 0.72, green: 0.66, blue: 1) : murmurAccent
    }

    private var isCompact: Bool { verticalSizeClass == .compact }
    private var metrics: KeyboardMetrics { .metrics(compact: isCompact) }

    // MARK: - Body

    var body: some View {
        VStack(spacing: 0) {
            banners
            if viewModel.showsDictationPanel {
                dictationPanel
                    .transition(.opacity)
            } else if viewModel.showsHistory {
                historyPanel
            } else {
                toolbarRow
                    .opacity(viewModel.isTrackpadActive ? 0 : 1)
                    .allowsHitTesting(!viewModel.isTrackpadActive)
                    .animation(.easeOut(duration: 0.15), value: viewModel.isTrackpadActive)
                KeyboardPlane(
                    model: viewModel,
                    configuration: KeyboardPlaneConfiguration(
                        model: viewModel, isDarkMode: isDarkMode, isCompact: isCompact
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Fill the height the system gave the input view. Without this the
        // content only reaches its ideal height and the host app shows through
        // a strip under the bottom key row.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background { keyboardBackdrop }
        // One flat keyboard surface: no inset card, so there is no seam between
        // the keys and the area around them. Key popups are drawn by the keys
        // themselves, so nothing here can clip them.
        .animation(.snappy(duration: 0.24), value: viewModel.showsDictationPanel)
    }

    // MARK: - Banners (error / full-access warning)

    @ViewBuilder
    private var banners: some View {
        if let error = viewModel.handoffError {
            Text(error)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity)
                .background(Color.red.opacity(0.85))
        }

    }

    // MARK: - Toolbar Row

    private var showsSuggestions: Bool { !viewModel.suggestions.isEmpty }

    private var toolbarRow: some View {
        HStack(spacing: showsSuggestions ? 2 : 8) {
            dictationOptionsMenu
            Button(action: viewModel.openHistory) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(toolbarForeground)
                    .frame(width: toolbarIconWidth, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dictation history")
            .accessibilityHint("Shows your five most recent saved messages.")

            if showsSuggestions {
                suggestionBar
            } else {
                Spacer(minLength: 8)
            }

            dictationPill
                .fixedSize()
        }
        .padding(.horizontal, showsSuggestions && !isCompact ? 8 : 16)
        .padding(.top, isCompact ? 6 : 8)
        .padding(.bottom, isCompact ? 6 : 4)
        .frame(height: metrics.toolbarHeight)
    }

    private var toolbarIconWidth: CGFloat { showsSuggestions ? 34 : 40 }

    /// Up to three predictions, laid out like Apple's prediction bar.
    private var suggestionBar: some View {
        HStack(spacing: 0) {
            ForEach(Array(viewModel.suggestions.enumerated()), id: \.offset) { index, suggestion in
                if index > 0 {
                    Rectangle()
                        .fill(toolbarForeground.opacity(0.15))
                        .frame(width: 1, height: 20)
                }
                suggestionButton(suggestion)
            }
            // Undo stays in the leading slot however many alternatives follow.
            if viewModel.suggestions.first?.kind == .revert {
                ForEach(0..<max(0, 3 - viewModel.suggestions.count), id: \.self) { _ in
                    Color.clear.frame(maxWidth: .infinity, maxHeight: dictationPillHeight)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Recent dictations

    private var historyPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: viewModel.closeHistory) {
                    Label("Back", systemImage: "chevron.left")
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .overlay {
                Text("History")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }
            Divider()
            if let message = viewModel.historyMessage {
                Text(message)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(viewModel.historyItems) { item in
                            Button {
                                viewModel.insertHistoryItem(item)
                            } label: {
                                HStack(spacing: 10) {
                                    Text(item.text.trimmingCharacters(in: .whitespacesAndNewlines))
                                        .font(.body)
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(item.timestamp, format: Calendar.current.isDateInToday(item.timestamp)
                                        ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day())
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(toolbarForeground.opacity(0.65))
                                        .lineLimit(1)
                                    Image(systemName: "arrow.turn.down.left")
                                        .font(.footnote.weight(.semibold))
                                        .accessibilityHidden(true)
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Inserts the full message and returns to the keyboard.")
                            if item.id != viewModel.historyItems.last?.id { Divider() }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(.horizontal, 16)
        .foregroundStyle(toolbarForeground)
    }

    private var dictationOptionsMenu: some View {
        Menu {
            if let session = viewModel.pendingSessionID {
                Button("Dismiss pending dictation", systemImage: "xmark.circle") {
                    viewModel.dismissPendingDictation(sessionID: session)
                }
                .accessibilityHint("Keeps the message in History and restores Start.")
            }
            if viewModel.standbyAvailability.canStartInPlace {
                Button("End dictation session", systemImage: "mic.slash") { viewModel.endStandbySession() }
                    .accessibilityHint("Releases the microphone until you start dictation again.")
            }
            Button("Open Murmur", systemImage: "arrow.up.forward.app") { viewModel.openMurmurApp() }
            Menu("Formatting style") {
                ForEach(SharedDefaults.formattingStyleChoices, id: \.rawValue) { style in
                    Button {
                        viewModel.setFormattingStyle(style.rawValue)
                    } label: {
                        if style.rawValue == viewModel.formattingStyle {
                            Label(style.title, systemImage: "checkmark")
                        } else {
                            Text(style.title)
                        }
                    }
                }
            }
            .disabled(!viewModel.hasFullAccess)
            Menu("Dictation language") {
                if SharedDefaults.languageNames.count > 1 {
                    Button {
                        viewModel.setDictationLanguage("auto")
                    } label: {
                        if viewModel.dictationLanguage == "auto" { Label("Automatic", systemImage: "checkmark") }
                        else { Text("Automatic") }
                    }
                }
                ForEach(SharedDefaults.languageNames.keys.sorted(), id: \.self) { code in
                    Button {
                        viewModel.setDictationLanguage(code)
                    } label: {
                        let title = SharedDefaults.languageNames[code] ?? code
                        if viewModel.dictationLanguage == code { Label(title, systemImage: "checkmark") }
                        else { Text(title) }
                    }
                }
            }
            .disabled(!viewModel.hasFullAccess)
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(toolbarForeground)
                .frame(width: toolbarIconWidth, height: 34)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Dictation options")
        .accessibilityValue("\(SharedDefaults.formattingStyleTitle(viewModel.formattingStyle)), \(viewModel.dictationLanguage == "auto" ? "Automatic language" : SharedDefaults.languageNames[viewModel.dictationLanguage] ?? viewModel.dictationLanguage)")
    }

    /// The pending autocorrection is highlighted, as on Apple's keyboard.
    private func suggestionButton(_ suggestion: KeyboardSuggestion) -> some View {
        let isCorrection = suggestion.kind == .correction
        return Button {
            viewModel.applySuggestion(suggestion)
        } label: {
            suggestionTitle(suggestion)
                .font(.system(size: isCompact ? 15 : 16, weight: isCorrection ? .medium : .regular))
                .foregroundStyle(toolbarForeground)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, minHeight: dictationPillHeight, maxHeight: dictationPillHeight)
                .background {
                    if isCorrection {
                        Capsule(style: .continuous)
                            .fill(isDarkMode ? Color.white.opacity(0.14) : Color.white.opacity(0.7))
                            .padding(.horizontal, 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(suggestionAccessibilityLabel(suggestion))
    }

    private func suggestionTitle(_ suggestion: KeyboardSuggestion) -> Text {
        switch suggestion.kind {
        case .literal: return Text("“\(suggestion.text)”")
        case .revert: return Text("\(suggestion.text) \(Image(systemName: "arrow.uturn.backward"))")
        case .correction, .completion, .nextWord: return Text(suggestion.text)
        }
    }

    private func suggestionAccessibilityLabel(_ suggestion: KeyboardSuggestion) -> String {
        switch suggestion.kind {
        case .literal: return "Keep \(suggestion.text)"
        case .revert: return "Undo correction and restore \(suggestion.text)"
        case .correction, .completion: return "Replace with \(suggestion.text)"
        case .nextWord: return "Insert \(suggestion.text)"
        }
    }

    private var toolbarForeground: Color {
        isDarkMode ? .white : .black
    }

    private var dictationPill: some View {
        Button { [session = viewModel.pendingSessionID] in
            viewModel.handleMurmurButtonTap(displayedSession: session)
        } label: {
            HStack(spacing: 6) {
                if !compactsDictationPill {
                    Text(dictationPillTitle)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(dictationButtonGlyph)
                }
                Image(systemName: viewModel.hasPendingDictation ? "checkmark" : (canDictateInPlace ? "mic.fill" : "waveform"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(viewModel.hasPendingDictation ? Color.white : waveformColor)
            }
            .padding(.horizontal, compactsDictationPill ? 0 : 16)
            .frame(minWidth: compactsDictationPill ? 40 : nil)
            .frame(height: dictationPillHeight)
            .background(Capsule(style: .continuous).fill(dictationPillFill))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(DictationButtonPressStyle())
        .accessibilityLabel(dictationButtonAccessibilityLabel)
        .accessibilityHint(dictationButtonAccessibilityHint)
    }

    /// Predictions need the width, so Start shrinks to its icon while typing.
    private var compactsDictationPill: Bool {
        showsSuggestions && !viewModel.hasPendingDictation && !isCompact
    }

    private var dictationPillTitle: String {
        if viewModel.hasPendingDictation { return "Insert" }
        return canDictateInPlace ? "Dictate" : "Start"
    }

    private var canDictateInPlace: Bool {
        viewModel.hasFullAccess && viewModel.standbyAvailability.canStartInPlace
    }

    private var dictationPillHeight: CGFloat {
        verticalSizeClass == .compact ? 30 : 36
    }

    private var dictationPillFill: Color {
        if viewModel.hasPendingDictation { return murmurAccent }
        if !viewModel.hasFullAccess {
            return isDarkMode
                ? Color.white.opacity(0.14)
                : Color.white.opacity(0.60)
        }
        return isDarkMode ? letterKeyBackground : .white
    }

    private var dictationButtonGlyph: Color {
        if viewModel.hasPendingDictation { return .white }
        if !viewModel.hasFullAccess {
            return isDarkMode ? .white.opacity(0.50) : .black.opacity(0.35)
        }
        return toolbarForeground
    }

    private var toolbarStatusTitle: String {
        if viewModel.showsInsertionConfirmation { return "Inserted" }
        if !viewModel.hasFullAccess { return "Full Access" }
        if viewModel.hasPendingDictation { return "Ready to insert" }
        if !viewModel.isModelWarm { return "Warming up" }
        return "On-device"
    }

    private var toolbarStatusIcon: String {
        if viewModel.showsInsertionConfirmation { return "checkmark.circle.fill" }
        if !viewModel.hasFullAccess { return "exclamationmark.triangle.fill" }
        if viewModel.hasPendingDictation { return "checkmark.circle.fill" }
        return "lock.shield"
    }

    private var toolbarStatusColor: Color {
        if viewModel.showsInsertionConfirmation { return .green }
        if !viewModel.hasFullAccess { return .orange }
        if viewModel.hasPendingDictation { return .green }
        return .secondary
    }

    private var dictationButtonAccessibilityLabel: String {
        if viewModel.hasPendingDictation { return "Insert completed dictation" }
        return canDictateInPlace ? "Dictate with Murmur" : "Start Murmur dictation"
    }

    private var dictationButtonAccessibilityHint: String {
        if !viewModel.hasFullAccess {
            return "Enable Full Access in Settings to dictate with Murmur."
        }
        if viewModel.hasPendingDictation {
            return "Puts the finished text into this field."
        }
        if canDictateInPlace {
            return "Starts dictation here. Tap the checkmark to finish."
        }
        return "Opens Murmur to start the microphone. Swipe back to this app and finish from the keyboard."
    }

    // MARK: - Dictation Panel

    /// Full-width recording surface shown while Murmur owns the microphone.
    /// Cancel, pause/resume, provisional recent speech, and final review share
    /// the same session-bound recording surface.
    private var dictationPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                panelControl(
                    systemImage: "xmark",
                    isPrimary: false,
                    enabled: true,
                    label: viewModel.dictationPhase == .failed ? "Close" : "Cancel dictation",
                    hint: viewModel.dictationPhase == .failed
                        ? "Dismisses this message."
                        : "Stops this dictation without inserting any text."
                ) {
                    if viewModel.dictationPhase == .failed {
                        viewModel.dismissDictationError()
                    } else {
                        viewModel.cancelDictation()
                    }
                }

                Spacer(minLength: 0)

                if viewModel.dictationPhase == .recording || viewModel.dictationPhase == .paused {
                    panelControl(
                        systemImage: viewModel.dictationPhase == .paused ? "play.fill" : "pause.fill",
                        isPrimary: false, enabled: true,
                        label: viewModel.dictationPhase == .paused ? "Resume recording" : "Pause recording",
                        hint: "Pauses or resumes this recording."
                    ) { viewModel.toggleRecordingPause() }
                    Spacer(minLength: 0)
                }

                panelControl(
                    systemImage: viewModel.dictationPhase == .failed ? "arrow.clockwise" : "checkmark",
                    isPrimary: true,
                    enabled: viewModel.dictationPhase == .recording
                        || viewModel.dictationPhase == .paused
                        || viewModel.dictationPhase == .ready
                        || viewModel.dictationPhase == .preparing
                        || viewModel.dictationPhase == .failed,
                    label: viewModel.dictationPhase == .failed ? "Try again" : (viewModel.dictationPhase == .ready ? "Insert dictation" : "Finish dictation"),
                    hint: viewModel.dictationPhase == .failed
                        ? "Starts a new recording. Saved recordings can be retried in Murmur."
                        : "Murmur transcribes, cleans up and inserts the result."
                ) {
                    if viewModel.dictationPhase == .failed {
                        viewModel.retryDictation()
                    } else {
                        viewModel.finishDictation()
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)

            Spacer(minLength: 0)

            panelStatus

            Spacer(minLength: 0)

            panelFooter
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }

    private var panelStatus: some View {
        VStack(spacing: 8) {
            if viewModel.dictationPhase == .processing {
                ProgressView().tint(murmurAccent)
            } else if viewModel.displayedDictationText.isEmpty {
                ListeningWaveform(isActive: viewModel.dictationPhase == .recording, tint: panelForeground)
                    .frame(height: 45)
            }
            Text(panelTitle)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(panelForeground)
            if !viewModel.displayedDictationText.isEmpty {
                ScrollView {
                    Text(viewModel.displayedDictationText)
                        .font(.system(size: 15))
                        .foregroundStyle(panelForeground)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: verticalSizeClass == .compact ? 50 : 100)
                .padding(.horizontal, 20)
                .accessibilityLabel(viewModel.dictationPhase == .ready ? "Review final transcript" : "Recent speech, provisional")
            } else if let detail = panelDetail {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(panelForeground.opacity(0.62))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, 28)
            }
        }
    }

    private var panelTitle: String {
        switch viewModel.dictationPhase {
        case .preparing: return "Starting…"
        case .processing: return "Transcribing…"
        case .failed: return "Dictation needs attention"
        case .paused: return "Paused"
        case .ready: return "Review, then tap Insert"
        case .recording: return viewModel.displayedDictationText.isEmpty ? "Listening" : "Recent speech · provisional"
        case .idle: return "Listening"
        }
    }

    private var panelDetail: String? {
        switch viewModel.dictationPhase {
        case .preparing:
            return NSLocalizedString(
                "Getting the microphone ready",
                comment: "Keyboard dictation panel detail while preparing"
            )
        case .paused:
            return "Tap play to continue this recording."
        case .recording:
            if !viewModel.isModelWarm, let progress = viewModel.modelProgress { return progress }
            return NSLocalizedString(
                "On-device microphone",
                comment: "Keyboard dictation panel detail while listening"
            )
        case .processing:
            if !viewModel.isModelWarm, let progress = viewModel.modelProgress { return progress }
            return NSLocalizedString(
                "Turning speech into text",
                comment: "Keyboard dictation panel detail while transcribing"
            )
        case .idle, .ready:
            return nil
        case .failed:
            return viewModel.handoffError ?? "Tap the arrow to try again."
        }
    }

    private var panelFooter: some View {
        HStack(spacing: 12) {
            if viewModel.showGlobeKey {
                Button {
                    viewModel.advanceToNextInputMode()
                } label: {
                    Image(systemName: "globe")
                        .font(.system(size: 17))
                        .foregroundStyle(panelForeground.opacity(0.55))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next keyboard")
            }

            if viewModel.dictationPhase == .ready {
                Button("Edit") { viewModel.editPendingDictation() }
                    .font(.system(size: 13, weight: .medium))
                    .accessibilityHint("Opens the transcript editor in Murmur before insertion")
            }
            Spacer(minLength: 0)

            HStack(spacing: 5) {
                Image(systemName: "waveform")
                    .font(.system(size: 10, weight: .semibold))
                Text("Murmur")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(panelForeground.opacity(0.4))
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 6)
        .frame(height: 38)
    }

    private func panelControl(
        systemImage: String,
        isPrimary: Bool,
        enabled: Bool,
        label: String,
        hint: String,
        action: @escaping () -> Void
    ) -> some View {
        let diameter: CGFloat = verticalSizeClass == .compact ? 38 : 46
        return Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: diameter * 0.36, weight: .semibold))
                .foregroundStyle(controlGlyphColor(isPrimary: isPrimary))
                .frame(width: diameter, height: diameter)
                .background {
                    chromeSurface(
                        Circle(),
                        tint: controlTint(isPrimary: isPrimary)
                    )
                }
                .contentShape(Circle())
        }
        .buttonStyle(PanelControlPressStyle())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
    }

    private func controlTint(isPrimary: Bool) -> Color {
        isPrimary ? .white : Color(red: 0.13, green: 0.13, blue: 0.14)
    }

    private func controlGlyphColor(isPrimary: Bool) -> Color {
        isPrimary ? .black : .white
    }

    private var panelForeground: Color {
        isDarkMode
            ? Color.white.opacity(0.92)
            : Color(red: 0.22, green: 0.22, blue: 0.24)
    }

    /// On iOS 26 the system already draws the keyboard's Liquid Glass plate, so
    /// we paint nothing there and let Apple's surface (and its edge) be the
    /// only one on screen. Earlier systems get a translucent material.
    @ViewBuilder
    private var keyboardBackdrop: some View {
        if #available(iOS 26.0, *) {
            Color.clear
        } else {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(
                    isDarkMode
                        ? Color.black.opacity(0.42)
                        : Color.white.opacity(0.20)
                )
        }
    }

    // MARK: - Palette

    /// Use solid charcoal in dark mode so bright content behind the tray
    /// cannot wash out the key labels.
    private var letterKeyBackground: Color {
        isDarkMode
            ? Color(white: 0.30)
            : Color.white.opacity(0.62)
    }

    /// Shared Liquid Glass chrome for the microphone, panel controls and other
    /// small controls, so they read as the same material as the tray.
    @ViewBuilder
    private func chromeSurface<S: Shape>(
        _ shape: S,
        tint: Color
    ) -> some View {
        if #available(iOS 26.0, *) {
            shape
                .fill(.clear)
                .glassEffect(
                    .regular
                        .tint(tint)
                        .interactive(),
                    in: shape
                )
        } else {
            shape.fill(tint)
        }
    }
}

// MARK: - Listening Waveform

/// Bars driven by the microphone loudness the app shares while recording.
private struct ListeningWaveform: View {
    let isActive: Bool
    let tint: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let barWidth: CGFloat = 7
    private let barSpacing: CGFloat = 6
    private let stripHeight: CGFloat = 56

    var body: some View {
        TimelineView(
            .animation(minimumInterval: reduceMotion ? 0.25 : 1.0 / 30.0, paused: !isActive)
        ) { timeline in
            let levels = isActive
                ? SharedDefaults.microphoneLevel?.read()?.visibleLevels(at: timeline.date.timeIntervalSince1970)
                : nil
            HStack(alignment: .center, spacing: barSpacing) {
                ForEach(0..<MicrophoneLevelHistory.count, id: \.self) { index in
                    Capsule(style: .continuous)
                        .fill(tint)
                        .frame(width: barWidth, height: 7 + CGFloat(levels?[index] ?? 0) * (stripHeight - 7))
                }
            }
            .frame(height: stripHeight)
            .animation(reduceMotion ? nil : .linear(duration: 0.08), value: levels)
        }
        .frame(height: stripHeight)
        .accessibilityHidden(true)
    }
}

// MARK: - Press Styles

private struct DictationButtonPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.snappy(duration: 0.12), value: configuration.isPressed)
    }
}

private struct PanelControlPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.snappy(duration: 0.12), value: configuration.isPressed)
    }
}
