import SwiftUI
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Accent colour

/// Clears the floating tab bar so the last rows stay visible and tappable.
private let murmurTabBarClearanceHeight: CGFloat = 88

extension View {
    func murmurTabBarClearance() -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear
                .frame(height: murmurTabBarClearanceHeight)
                .accessibilityHidden(true)
        }
    }
}

private let murmurAccent = Color(red: 0.39, green: 0.28, blue: 0.95)
private let murmurAccentSecondary = Color(red: 0.53, green: 0.44, blue: 1.0)
private let murmurCardShadow = Color.black.opacity(0.16)

private func murmurSurface(_ scheme: ColorScheme) -> Color {
    scheme == .dark ? Color(red: 0.15, green: 0.15, blue: 0.18) : Color(.secondarySystemGroupedBackground)
}

private func murmurSurfaceElevated(_ scheme: ColorScheme) -> Color {
    scheme == .dark ? Color(red: 0.18, green: 0.18, blue: 0.21) : Color(.secondarySystemGroupedBackground)
}

private func murmurBorder(_ scheme: ColorScheme, opacity: Double = 0.08) -> Color {
    scheme == .dark ? Color.white.opacity(opacity) : Color.primary.opacity(opacity)
}

// MARK: - Cached formatters

private let cachedTimeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.timeStyle = .short
    return f
}()

private let cachedNumberFormatter: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    return f
}()

private let cachedSectionDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = DateFormatter.dateFormat(fromTemplate: "MMMMd", options: 0, locale: Locale.current)
    return f
}()

private struct ShareableString: Identifiable {
    let id = UUID()
    let text: String
}

private enum MurmurTab: Hashable { case dictate, history, settings }

// MARK: - ContentView

struct ContentView: View {

    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @EnvironmentObject private var capture: CaptureCoordinator
    @State private var editorEntry: TranscriptionEntry?
    @State private var draftToDiscard: RecordingDraft?
    @State private var keyboardIsEnabled = false
    @State private var fullAccessGranted = false
    @State private var shareItem: ShareableString?
    @State private var searchText = ""
    @State private var selectedTab = MurmurTab.dictate
    private var recorder: AudioRecorder { capture.recorder }
    private var transcriptionService: TranscriptionService { capture.transcriptionService }
    private var store: TranscriptionStore { capture.store }
    private var draftStore: RecordingDraftStore { capture.draftStore }

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                DictateView(capture: capture, showHistory: { selectedTab = .history },
                            showSettings: { selectedTab = .settings })
                    .navigationTitle("Dictate")
                    .navigationBarTitleDisplayMode(.inline)
            }
            .tabItem { Label("Dictate", systemImage: "mic") }
            .tag(MurmurTab.dictate)

            NavigationStack {
                transcriptionList
                    .navigationTitle("History")
                    .toolbar {
                        if recorder.isRecording || capture.isProcessing {
                            Button("Current dictation", systemImage: "waveform") { selectedTab = .dictate }
                        }
                    }
            }
            .tabItem { Label("History", systemImage: "clock") }
            .tag(MurmurTab.history)

            NavigationStack {
                SettingsView(transcriptionService: transcriptionService, store: store,
                             snippetStore: capture.snippetStore, iCloudSync: capture.iCloudSync)
            }
            .tabItem { Label("Settings", systemImage: "gearshape") }
            .tag(MurmurTab.settings)
        }
        .tint(murmurAccent)
        .overlay {
            if capture.isDictationFromKeyboard {
                keyboardDictationScreen
                    .background(Color(.systemGroupedBackground).ignoresSafeArea())
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let message = capture.errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if !draftStore.drafts.isEmpty {
                            Button("View saved recordings") {
                                if capture.isDictationFromKeyboard, !recorder.isRecording {
                                    capture.cancelKeyboardDictationFromScreen()
                                }
                                selectedTab = .history
                            }
                        } else if transcriptionService.modelState.isError {
                            Button("Retry model") { Task { await transcriptionService.loadModel() } }
                        } else {
                            Button("Try microphone again") { capture.retryAfterError() }
                                .disabled(recorder.isRecording || capture.isProcessing || capture.captureStartPending)
                        }
                        Spacer()
                        Button("Dismiss") { capture.clearErrorMessage() }
                    }
                    .font(.subheadline.weight(.semibold))
                }
                .padding()
                .background(Color(.secondarySystemGroupedBackground))
                .accessibilityElement(children: .contain)
            }
        }
        .overlay(alignment: .top) {
            if capture.showCopiedToast { copiedToast.allowsHitTesting(false) }
            if capture.showCloudFallbackToast { cloudFallbackToast.allowsHitTesting(false) }
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(text: item.text)
        }
        .sheet(item: $editorEntry) { entry in
            TranscriptEditorView(entry: entry, store: store)
        }
        .confirmationDialog("Discard this recording?", isPresented: Binding(
            get: { draftToDiscard != nil },
            set: { if !$0 { draftToDiscard = nil } }
        ), titleVisibility: .visible) {
            if let draft = draftToDiscard {
                Button("Discard recording", role: .destructive) {
                    do { try draftStore.discard(draft) }
                    catch { capture.presentError(error.localizedDescription) }
                    draftToDiscard = nil
                }
            }
        } message: {
            Text("This permanently deletes the saved audio from this iPhone.")
        }
        .alert("Microphone Access Required", isPresented: $capture.showMicPermissionAlert) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Please enable microphone access in Settings to use Murmur.")
        }
        .task {
            capture.bootstrap()
            checkKeyboardEnabled()
            openRequestedEditor()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            checkKeyboardEnabled()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // Immediate check on activation
            checkKeyboardEnabled()
            capture.finishClipboardDeliveryIfPossible()
            ReviewPromptPresenter.considerPresenting()
            if capture.isShortcutCapture { selectedTab = .dictate }
            openRequestedEditor()
            // Restore model-ready flag for the keyboard extension
            if transcriptionService.modelState == .loaded {
                SharedDefaults.setModelReady(true, progressText: nil)
            }
            // Delayed re-check: activeInputModes can lag briefly after returning from Settings
            Task {
                try? await Task.sleep(for: .milliseconds(600))
                checkKeyboardEnabled()
            }
        }
        .onChange(of: appState.editEntryID) { openRequestedEditor() }
        .onChange(of: capture.isShortcutCapture) { _, active in
            if active { selectedTab = .dictate }
        }
        .onChange(of: store.entries.count) { openRequestedEditor() }
        .onReceive(store.$lastError) { error in
            if let error {
                capture.presentError(error.localizedDescription)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: capture.showCopiedToast)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: capture.showCloudFallbackToast)
    }

    private var keyboardDictationScreen: some View {
        NavigationStack {
            GeometryReader { geometry in
                ScrollView {
                    VStack(spacing: 18) {
                        if recorder.isRecording {
                            Text("Swipe back to your app")
                                .font(.system(.largeTitle, design: .serif, weight: .bold))
                                .multilineTextAlignment(.center)
                                .accessibilityAddTraits(.isHeader)

                            if geometry.size.height >= 480 {
                                swipeBackIllustration(height: min(240, geometry.size.height * 0.29))
                            }

                            Label("Swipe right along the bottom bar", systemImage: "arrow.right")
                                .font(.headline)
                                .multilineTextAlignment(.center)
                                .labelStyle(.titleAndIcon)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .padding(.horizontal, 12)
                                .background(murmurSurface(colorScheme), in: RoundedRectangle(cornerRadius: 16))

                            Text(recorder.isPaused
                                 ? "Recording is paused. Tap play on the keyboard to resume."
                                 : capture.isShortcutCapture
                                 ? "Murmur keeps recording in the background. Run the shortcut again to finish."
                                 : "Murmur keeps recording in the background. Tap the checkmark on the keyboard to finish.")
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            if capture.standby.isActive {
                                Text("After this, Dictate on the keyboard works without opening Murmur for \(MurmurPreferences.sessionDuration.title).")
                                    .font(.footnote).foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            CaptureControlsView(capture: capture)
                        } else {
                            ProgressView(capture.isProcessing ? "Finishing your text…" : "Starting microphone…")
                            if !capture.isProcessing { ModelStatusView(service: transcriptionService) }
                        }
                    }
                    .frame(maxWidth: 520)
                    .padding(20)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Keyboard dictation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { capture.cancelKeyboardDictationFromScreen() }
                        .accessibilityLabel("Cancel dictation")
                        .accessibilityHint("Stops dictation and inserts nothing.")
                }
            }
        }
    }

    private func swipeBackIllustration(height: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(murmurSurface(colorScheme))

            GeometryReader { geo in
                let width = geo.size.width
                let height = geo.size.height

                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(.primary, lineWidth: 6)
                    .frame(width: width * 0.78, height: height * 1.1)
                    .position(x: width / 2, y: height * 0.68)
            }
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))

            Capsule()
                .fill(.primary)
                .frame(width: 150, height: 4)
                .offset(y: height * 0.22)

            Circle()
                .fill(
                    RadialGradient(
                        colors: [murmurAccentSecondary.opacity(0.78), .clear],
                        center: .center,
                        startRadius: 2,
                        endRadius: 46
                    )
                )
                .frame(width: 92, height: 92)
                .offset(x: min(74, height * 0.33), y: height * 0.23)
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipped()
        .accessibilityHidden(true)
    }

    // MARK: - Search

    private var searchQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredEntries: [TranscriptionEntry] {
        guard !searchQuery.isEmpty else { return store.entries }
        return store.entries.filter {
            $0.text.localizedCaseInsensitiveContains(searchQuery)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("Search transcriptions", text: $searchText)
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            murmurSurface(colorScheme),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .padding(.horizontal, 20)
    }

    private var noMatchesState: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary.opacity(0.6))
            Text("No matches")
                .font(.headline)
                .foregroundStyle(.primary)
            Text("Nothing found for “\(searchQuery)”.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 36)
    }

    // MARK: - Transcription List

    @ViewBuilder
    private var savedDrafts: some View {
        if let message = draftStore.lastError {
            Text(message).font(.caption).foregroundStyle(.orange).padding(.horizontal, 20)
        }
        ForEach(draftStore.drafts.filter { $0.id != capture.activeDraft?.id }) { draft in
            VStack(alignment: .leading, spacing: 10) {
                Label("Saved recording", systemImage: "waveform.badge.exclamationmark")
                    .font(.headline)
                Text(draft.createdAt, style: .date).font(.caption).foregroundStyle(.secondary)
                Text(draft.message).font(.subheadline).foregroundStyle(.secondary)
                if let raw = draft.rawText {
                    Text(raw).font(.caption).lineLimit(3).textSelection(.enabled)
                }
                HStack {
                    Button("Retry transcription") { capture.retryDraft(draft) }
                        .buttonStyle(.borderedProminent)
                        .disabled(capture.isProcessing || recorder.isRecording || recorder.isStarting || capture.captureStartPending)
                    Menu {
                        Button("Keep for later") {
                            do { try draftStore.update(draft, message: "Kept for later. Retry when you are ready.") }
                            catch { capture.presentError(error.localizedDescription) }
                        }
                        ShareLink(item: draftStore.audioURL(for: draft)) {
                            Label("Export recording", systemImage: "square.and.arrow.up")
                        }
                        Button("Discard", role: .destructive) { draftToDiscard = draft }
                            .disabled(capture.isProcessing)
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(murmurSurface(colorScheme), in: RoundedRectangle(cornerRadius: 20))
            .padding(.horizontal, 20)
        }
    }

    private var transcriptionList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if draftStore.drafts.contains(where: { $0.id != capture.activeDraft?.id }) {
                    sectionHeader("Saved recordings")
                    savedDrafts
                }
                if !store.entries.isEmpty { searchBar }
                if store.entries.isEmpty {
                    ContentUnavailableView {
                        Label("Your words, kept here", systemImage: "text.bubble")
                    } description: {
                        Text("Finished dictations appear here. Saved recordings stay available until you finish or discard them.")
                    } actions: {
                        Button("Start a dictation") { selectedTab = .dictate }
                    }
                } else if filteredEntries.isEmpty {
                    noMatchesState
                } else {
                    ForEach(groupedEntries(), id: \.0) { group in
                        VStack(alignment: .leading, spacing: 12) {
                            sectionHeader(group.0)
                            ForEach(group.1) { entry in entryRow(entry) }
                        }
                    }
                }
            }
            .padding(.vertical, 16)
        }
        .background(Color(.systemGroupedBackground))
        .murmurTabBarClearance()
    }

    private func sectionHeader(_ title: String) -> some View {
        HStack {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .kerning(1.0)
            Spacer()
        }
        .padding(.horizontal, 20)
    }

    private func entryRow(_ entry: TranscriptionEntry) -> some View {
        let titleText = previewTitle(for: entry.text)

        return Button { editorEntry = entry } label: {
            VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(murmurAccent.opacity(0.1))
                        .frame(width: 40, height: 40)
                    Image(systemName: "text.quote")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(murmurAccent)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(titleText)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text(timeString(entry.timestamp))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }

            Text(entry.text)
                .font(.subheadline)
                .lineSpacing(5)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(murmurSurface(colorScheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 20)
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityLabel("Edit transcription: \(titleText)")
        .accessibilityHint("Opens the transcript, original words, and correction tools")
        .contextMenu {
            Button { editorEntry = entry } label: {
                Label("Edit", systemImage: "pencil")
            }
            Button {
                capture.copyText(entry.text)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }

            Button {
                shareItem = ShareableString(text: entry.text)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }

            Button(role: .destructive) {
                withAnimation {
                    store.delete(entry)
                }
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    // MARK: - Date grouping helpers

    private func groupedEntries() -> [(String, [TranscriptionEntry])] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let yesterday = cal.date(byAdding: .day, value: -1, to: today)!

        var groups: [(String, [TranscriptionEntry])] = []
        var dict: [String: [TranscriptionEntry]] = [:]
        var order: [String] = []

        for entry in filteredEntries {
            let entryDay = cal.startOfDay(for: entry.timestamp)
            let key: String
            if entryDay == today {
                key = NSLocalizedString("Today", comment: "Section header for today's entries")
            } else if entryDay == yesterday {
                key = NSLocalizedString("Yesterday", comment: "Section header for yesterday's entries")
            } else {
                key = cachedSectionDateFormatter.string(from: entry.timestamp)
            }
            if dict[key] == nil {
                dict[key] = []
                order.append(key)
            }
            dict[key]!.append(entry)
        }

        for key in order {
            if let items = dict[key] {
                groups.append((key, items))
            }
        }

        return groups
    }

    private func timeString(_ date: Date) -> String {
        cachedTimeFormatter.string(from: date)
    }

    /// Generate a clean preview title from transcription text.
    /// Uses word-count-based truncation with an ellipsis instead of sentence-splitting.
    private func previewTitle(for text: String) -> String {
        let maxChars = 60
        if text.count <= maxChars {
            return text
        }
        // Truncate at word boundary
        let truncated = String(text.prefix(maxChars))
        if let lastSpace = truncated.lastIndex(of: " ") {
            return String(truncated[..<lastSpace]) + "…"
        }
        return truncated + "…"
    }

    // MARK: - Copied Toast

    private var copiedToast: some View {
        VStack {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Copied to clipboard")
                    .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(murmurSurfaceElevated(colorScheme), in: Capsule())
            .overlay(
                Capsule().stroke(murmurBorder(colorScheme, opacity: 0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.12), radius: 12, y: 6)
            .padding(.top, 66)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Cloud Fallback Toast

    private var cloudFallbackToast: some View {
        VStack {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.icloud")
                    .foregroundStyle(.orange)
                Text("Cloud unavailable — used on-device")
                    .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(murmurSurfaceElevated(colorScheme), in: Capsule())
            .overlay(
                Capsule().stroke(murmurBorder(colorScheme, opacity: 0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.12), radius: 12, y: 6)
            .padding(.top, 66)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Helpers

    private func checkKeyboardEnabled() {
        // iOS 27 exposes third-party modes only by primary language (for Murmur,
        // simply "en-US"), so activeInputModes cannot reliably identify the
        // extension. Use the extension's App Group handshake, which is set only
        // after iOS has actually loaded Murmur as a keyboard.
        // This state can change twice during foreground activation while iOS
        // refreshes input modes. Animating the LazyVStack insertion/removal
        // briefly overlaps the banner, stats card, and first section header.
        keyboardIsEnabled = SharedDefaults.isKeyboardActive()
        fullAccessGranted = SharedDefaults.isFullAccessGranted()
    }

    private func openKeyboardSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private func openRequestedEditor() {
        guard let id = appState.editEntryID else { return }
        if let entry = store.entries.first(where: { $0.id == id }) {
            editorEntry = entry
            appState.editEntryID = nil
        }
    }


}

struct SettingsView: View {
    @ObservedObject var transcriptionService: TranscriptionService
    @ObservedObject var store: TranscriptionStore
    @AppStorage("appearanceMode") private var appearanceMode: String = AppearanceMode.auto.rawValue
    @AppStorage("cloudDictationEnabled") private var cloudDictationEnabled = false
    @AppStorage("cloudProvider") private var cloudProviderRaw: String = CloudProvider.groq.rawValue
    @AppStorage("dictationAutoDetectLanguage", store: SharedDefaults.suite) private var autoDetectLanguage = true
    @AppStorage("historyRetentionDays") private var historyRetentionRaw = 0
    @AppStorage("aiCleanupEnabled") private var aiCleanupEnabled = true
    @AppStorage("formattingSurface", store: SharedDefaults.suite) private var formattingSurfaceRaw = DictationSurface.automatic.rawValue
    @AppStorage("recordingSilenceMode") private var silenceModeRaw = RecordingSilenceMode.thinkingTime.rawValue
    @AppStorage("livePreviewEnabled") private var livePreviewEnabled = false
    @AppStorage("reviewBeforeInsertion", store: SharedDefaults.suite) private var reviewBeforeInsertion = false
    @AppStorage("dictationSessionDuration") private var sessionDurationRaw = DictationSessionDuration.fiveMinutes.rawValue
    @State private var keyHapticsEnabled = SharedDefaults.isKeyHapticsEnabled()
    @ObservedObject var snippetStore: SnippetStore
    let iCloudSync: ICloudSync
    @State private var selectedLanguageCodes: [String] = MurmurPreferences.selectedLanguageCodes
    @Environment(\.openURL) private var openURL

    private var selectedProvider: CloudProvider {
        CloudProvider(rawValue: cloudProviderRaw) ?? .groq
    }

    private var appVersion: String {
        Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "—"
    }

    private var appleIntelligenceAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return SystemLanguageModel.default.availability == .available
        }
        #endif
        return false
    }

    private var cleanupFooterText: String {
        guard appleIntelligenceAvailable else {
            return "Apple Intelligence is unavailable. Murmur uses built-in punctuation and capitalization."
        }
        return aiCleanupEnabled
            ? "Apple Intelligence removes filler words and formats your speech on this iPhone."
            : "Murmur uses built-in punctuation and capitalization."
    }

    private var historyRetention: HistoryRetention {
        HistoryRetention(rawValue: historyRetentionRaw) ?? .forever
    }

    private var appearanceModeDisplay: String {
        (AppearanceMode(rawValue: appearanceMode) ?? .auto).displayName
    }

    private var languageSummary: String {
        if autoDetectLanguage && SharedDefaults.languageNames.count > 1 { return "Auto detect" }
        let names = selectedLanguageCodes.compactMap { DictationLanguage.named($0)?.name }
        if names.isEmpty { return "English" }
        return names.count == 1 ? names[0] : "\(names[0]) +\(names.count - 1)"
    }

    private func settingsRow(
        icon: String,
        color: Color,
        title: String,
        value: String? = nil
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 29, height: 29)
                .background(color.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
            if let value {
                LabeledContent {
                    Text(value)
                } label: {
                    Text(title)
                }
            } else {
                Text(title)
            }
        }
    }

    var body: some View {
        List {
            ICloudSyncSection(
                sync: iCloudSync,
                syncLabel: settingsRow(icon: "icloud.fill", color: .cyan, title: "Sync settings with iCloud"),
                apiKeyLabel: settingsRow(icon: "key.fill", color: .gray, title: "Include cloud API keys")
            )

            Section {
                NavigationLink {
                    LanguageView()
                } label: {
                    settingsRow(
                        icon: "globe",
                        color: .orange,
                        title: "Language",
                        value: languageSummary
                    )
                }
                NavigationLink {
                    FormattingSurfaceView()
                } label: {
                    settingsRow(
                        icon: "text.alignleft",
                        color: .purple,
                        title: "Formatting style",
                        value: DictationSurface(rawValue: formattingSurfaceRaw)?.title ?? "Automatic"
                    )
                }
                Picker(selection: $silenceModeRaw) {
                    ForEach(RecordingSilenceMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                } label: {
                    settingsRow(icon: "timer", color: .blue, title: "Auto-stop")
                }
                Toggle(isOn: $livePreviewEnabled) {
                    settingsRow(icon: "waveform", color: .teal, title: "Live transcript preview")
                }
                .accessibilityHint("Uses the on-device model. The final text may differ.")
            } header: {
                Text("Dictation")
            } footer: {
                Text("After silence, Quick message waits 2 seconds and Thinking time waits 10 seconds.")
            }

            Section("Keyboard") {
                NavigationLink {
                    SessionDurationView()
                } label: {
                    settingsRow(icon: "mic.circle.fill", color: .indigo, title: "Session duration",
                                value: (DictationSessionDuration(rawValue: sessionDurationRaw) ?? .fiveMinutes).title)
                }
                Toggle(isOn: $keyHapticsEnabled) {
                    settingsRow(
                        icon: "hand.tap.fill",
                        color: .teal,
                        title: "Key haptics"
                    )
                }
                .onChange(of: keyHapticsEnabled) {
                    SharedDefaults.setKeyHapticsEnabled(keyHapticsEnabled)
                }
                Toggle(isOn: $reviewBeforeInsertion) {
                    settingsRow(icon: "text.magnifyingglass", color: .purple, title: "Review before inserting")
                }
                DisclosureGroup {
                    Text("Add Murmur in Settings → General → Keyboard → Keyboards. Allow Full Access for dictation and recent messages.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Open keyboard settings", systemImage: "keyboard") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                } label: {
                    settingsRow(icon: "keyboard", color: .gray, title: "Keyboard setup")
                }
            }

            Section {
                NavigationLink {
                    ModelSettingsView(transcriptionService: transcriptionService)
                } label: {
                    settingsRow(icon: "cpu", color: .indigo, title: "On-device models",
                                value: transcriptionService.selection.label)
                }
                NavigationLink {
                    CloudSettingsView()
                } label: {
                    settingsRow(icon: "cloud.fill", color: .blue, title: "Cloud dictation",
                                value: cloudDictationEnabled ? selectedProvider.displayName : "Off")
                }
            } header: {
                Text("Recognition")
            } footer: {
                if cloudDictationEnabled {
                    Text("Cloud dictation sends audio to \(selectedProvider.displayName) when configured. Your on-device model is the fallback.")
                } else {
                    Text("Audio stays on this iPhone when cloud dictation is off.")
                }
            }

            Section {
                NavigationLink {
                    PersonalDictionaryView()
                } label: {
                    settingsRow(
                        icon: "book.closed.fill",
                        color: .green,
                        title: "Vocabulary",
                        value: "\(PersonalDictionary.enabledEntries.count)"
                    )
                }

                NavigationLink {
                    SnippetsView(store: snippetStore)
                } label: {
                    settingsRow(
                        icon: "textformat",
                        color: .indigo,
                        title: "Snippets",
                        value: "\(snippetStore.snippets.count)"
                    )
                }
                Toggle(isOn: $aiCleanupEnabled) {
                    settingsRow(
                        icon: "wand.and.stars",
                        color: .pink,
                        title: "Apple Intelligence cleanup"
                    )
                }
            } header: {
                Text("Writing")
            } footer: {
                Text(cleanupFooterText)
            }

            Section("App") {
                NavigationLink {
                    ThemeView()
                } label: {
                    settingsRow(
                        icon: "paintpalette.fill",
                        color: .purple,
                        title: "App theme",
                        value: appearanceModeDisplay
                    )
                }
                NavigationLink {
                    HistoryRetentionView(store: store)
                } label: {
                    settingsRow(
                        icon: "clock.arrow.circlepath",
                        color: .blue,
                        title: "Dictation history",
                        value: historyRetention.title
                    )
                }
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("In iPhone Settings, open Action Button, choose Shortcut, and pick Dictate to Clipboard or Capture a Note under Murmur. Press once to start dictating and again to finish.")
                        Text("With the Murmur keyboard open, Dictate to Clipboard inserts your text. Anywhere else, Murmur opens and copies it so you can go back and paste.")
                        Text("If you add one of these to your own shortcut, turn off Open When Run so dictation starts in the app you are using.")
                        Text("Keep Live Activities on for Murmur so dictation can start without opening the app.")
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                } label: {
                    settingsRow(icon: "bolt.fill", color: .orange, title: "Action Button & Shortcuts")
                }
            }

            Section {
                Button {
                    if let url = URL(string: "https://buymeacoffee.com/tgn5dq5j8xs") {
                        openURL(url)
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "cup.and.saucer.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Buy Me a Coffee")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("Support Murmur's development")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            } footer: {
                Text("Murmur v\(appVersion)")
            }
        }
        .listSectionSpacing(.compact)
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .tint(murmurAccent)
        .murmurTabBarClearance()
        .onAppear { selectedLanguageCodes = MurmurPreferences.selectedLanguageCodes }
        .onChange(of: transcriptionService.selectedEngine) { selectedLanguageCodes = MurmurPreferences.selectedLanguageCodes }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            selectedLanguageCodes = MurmurPreferences.selectedLanguageCodes
        }
        .onReceive(NotificationCenter.default.publisher(for: .murmurPreferencesRestored)) { _ in
            selectedLanguageCodes = MurmurPreferences.selectedLanguageCodes
            keyHapticsEnabled = SharedDefaults.isKeyHapticsEnabled()
        }
    }
}

private struct ModelSettingsView: View {
    @EnvironmentObject private var capture: CaptureCoordinator
    @ObservedObject var transcriptionService: TranscriptionService
    @State private var modelToDelete: DownloadedModel?
    @State private var deletionError: String?

    private var isModelBusy: Bool {
        transcriptionService.modelState == .loading || transcriptionService.isTranscribing || capture.recorder.isRecording || capture.captureStartPending || capture.isProcessing
    }

    var body: some View {
        List {
            Section {
                ModelChoices(selection: transcriptionService.selection) { choice in
                    transcriptionService.install(choice)
                }

                if transcriptionService.isModelSwitchDeferred {
                    Label("Your new model will be used after this dictation finishes.", systemImage: "clock")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Choose a model to download for offline dictation. Whisper also uses your vocabulary hints during recognition.")
            }

            DownloadedModelsSection(service: transcriptionService, isBusy: isModelBusy) { modelToDelete = $0 }

            Section("Model status") {
                ModelStatusView(service: transcriptionService)
                Button("Reload Model") {
                    Task {
                        await transcriptionService.unloadModel()
                        await transcriptionService.loadModel()
                    }
                }
                .disabled(isModelBusy)
            }
        }
        .navigationTitle("On-device models")
        .navigationBarTitleDisplayMode(.inline)
        .murmurTabBarClearance()
        .task { await transcriptionService.refreshStorage() }
        .alert(
            "Delete \(modelToDelete?.selection.label ?? "model")?",
            isPresented: Binding(get: { modelToDelete != nil }, set: { if !$0 { modelToDelete = nil } }),
            presenting: modelToDelete
        ) { model in
            Button("Delete", role: .destructive) {
                Task {
                    do { try await transcriptionService.deleteDownloadedModel(model.selection) }
                    catch { deletionError = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { model in
            Text("This frees \(ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file)) on this iPhone. You can download \(model.selection.label) again by selecting it.")
        }
        .background {
            Color.clear.alert(
                "Couldn’t delete model",
                isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } }),
                presenting: deletionError
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
        }
    }
}

private struct CloudSettingsView: View {
    @Environment(\.openURL) private var openURL
    @AppStorage(CloudSettings.enabledKey) private var cloudDictationEnabled = false
    @AppStorage(CloudSettings.providerKey) private var cloudProviderRaw: String = CloudProvider.groq.rawValue
    // Cloud dictation UI state
    @State private var apiKeyInput: String = ""
    @State private var cloudStatus: CloudConnectionStatus = .notConfigured
    @State private var showPrivacyDisclosure = false
    @State private var pendingProvider: CloudProvider?
    @State private var testTask: Task<Void, Never>?
    @State private var selectedCloudModelID: String = CloudProvider.groq.defaultModelID
    @State private var selectedCloudRegionID: String?
    @State private var loadedProvider: CloudProvider?

    private var settings: CloudSettings { CloudTranscriptionService.settings }

    private var selectedProvider: CloudProvider {
        CloudProvider(rawValue: cloudProviderRaw) ?? .groq
    }

    private var hasAPIKey: Bool {
        !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        List {
            Section {
                Toggle("Use Cloud Dictation", isOn: Binding(
                    get: { cloudDictationEnabled },
                    set: { newValue in
                        if !newValue {
                            cloudDictationEnabled = false
                        } else if !settings.enableIfDisclosureAccepted() {
                            showPrivacyDisclosure = true
                        }
                    }
                ))
            } footer: {
                Text("Cloud dictation is generally faster and often more accurate than on-device models. Your audio leaves this iPhone, so it is less private than local models.")
            }

            if cloudDictationEnabled {
                providerSection
                apiKeySection
            }
        }
        .navigationTitle("Cloud dictation")
        .navigationBarTitleDisplayMode(.inline)
        .murmurTabBarClearance()
        .onAppear {
            if loadedProvider != selectedProvider { loadState(for: selectedProvider) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .murmurPreferencesRestored)) { notification in
            if SyncedPreferences.restoredCloudSettings(notification) { loadState(for: settings.provider) }
        }
        .onDisappear {
            if cloudStatus == .testing {
                testTask?.cancel()
                cloudStatus = .notConfigured
            }
        }
        .sheet(isPresented: $showPrivacyDisclosure, onDismiss: { pendingProvider = nil }) {
            CloudPrivacyDisclosureSheet(
                onAccept: {
                    if let pendingProvider {
                        settings.provider = pendingProvider
                        loadState(for: pendingProvider)
                    }
                    settings.acceptDisclosureAndEnable()
                    showPrivacyDisclosure = false
                },
                onCancel: {
                    showPrivacyDisclosure = false
                }
            )
        }
    }

    private var providerSection: some View {
        Section {
            NavigationLink {
                CloudProviderPicker(selection: Binding(
                    get: { selectedProvider },
                    set: { newProvider in
                        guard newProvider != selectedProvider else { return }
                        guard settings.hasConsent(for: newProvider) else {
                            pendingProvider = newProvider
                            showPrivacyDisclosure = true
                            return
                        }
                        settings.provider = newProvider
                        loadState(for: newProvider)
                    }
                ))
            } label: {
                LabeledContent("Provider", value: selectedProvider.pickerLabel)
            }

            if selectedProvider.models.count > 1 {
                Picker("Model", selection: Binding(
                    get: { selectedProvider.supportedModelID(selectedCloudModelID) },
                    set: { modelID in
                        selectedCloudModelID = modelID
                        settings.setModel(modelID, for: selectedProvider)
                    }
                )) {
                    ForEach(selectedProvider.models) { model in
                        Text(model.displayName).tag(model.id)
                    }
                }
            }

            pricingRow(title: "Free allowance", value: selectedProvider.freeAllowance,
                       icon: selectedProvider.hasFreeOffering ? "gift.fill" : "gift",
                       color: selectedProvider.hasFreeOffering ? .green : .secondary)
            pricingRow(title: selectedProvider.hasFreeOffering ? "Cost after free allowance" : "Cost",
                       value: selectedProvider.usageCost(for: selectedCloudModelID),
                       icon: "dollarsign.circle.fill", color: .secondary)

            if let note = selectedProvider.privacyNote {
                pricingRow(title: "Data use", value: note, icon: "exclamationmark.shield.fill", color: .orange)
            }

            Button {
                openURL(selectedProvider.apiKeyURL)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(murmurAccent)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selectedProvider.apiKeyCTA)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(murmurAccent)
                        Text(selectedProvider.apiKeyURL.host() ?? "")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "arrow.up.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } header: {
            Text("Cloud provider")
        } footer: {
            Text("Pricing as published by each provider on \(CloudProvider.pricingCheckedDate).")
        }
    }

    private var apiKeySection: some View {
        Section {
            if let region = selectedProvider.supportedRegionID(selectedCloudRegionID) {
                Picker("Account region", selection: Binding(
                    get: { region },
                    set: { regionID in
                        selectedCloudRegionID = regionID
                        settings.setRegion(regionID, for: selectedProvider)
                        testTask?.cancel()
                        cloudStatus = .notConfigured
                    }
                )) {
                    ForEach(selectedProvider.regions) { option in
                        Text(option.displayName).tag(option.id)
                    }
                }
            }

            SecureField("API Key", text: Binding(
                get: { apiKeyInput },
                set: { newValue in
                    apiKeyInput = newValue
                    settings.setAPIKey(newValue, for: selectedProvider)
                    testTask?.cancel()
                    cloudStatus = .notConfigured
                }
            ))
            .textContentType(.password)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)

            HStack {
                Button {
                    testConnection()
                } label: {
                    HStack(spacing: 6) {
                        if cloudStatus == .testing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        Text("Test Connection")
                    }
                }
                .disabled(!hasAPIKey || cloudStatus == .testing)

                Spacer()

                HStack(spacing: 4) {
                    Image(systemName: cloudStatus.symbolName)
                        .foregroundStyle(colorForStatus(cloudStatus))
                    Text(cloudStatus.displayText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("\(selectedProvider.displayName) API key")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if !selectedProvider.regions.isEmpty {
                    Text("Choose the region you picked when signing up for \(selectedProvider.displayName).")
                }
                if hasAPIKey {
                    Text("Audio is sent to \(selectedProvider.displayName) for transcription. Falls back to on-device if cloud fails. Your key stays in Keychain and can sync through iCloud Keychain if you turn on Include cloud API keys.")
                } else {
                    Text("No \(selectedProvider.displayName) API key yet. Dictation uses your on-device model until you add one.")
                }
            }
        }
    }

    private func pricingRow(title: String, value: String, icon: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Cloud Dictation Helpers

    private func loadState(for provider: CloudProvider) {
        testTask?.cancel()
        loadedProvider = provider
        apiKeyInput = settings.apiKey(for: provider) ?? ""
        selectedCloudModelID = settings.model(for: provider)
        selectedCloudRegionID = settings.region(for: provider)
        cloudStatus = .notConfigured
    }

    private func testConnection() {
        testTask?.cancel()
        cloudStatus = .testing
        let provider = selectedProvider
        testTask = Task {
            let status = await CloudTranscriptionService.testConnection(for: provider)
            guard !Task.isCancelled else { return }
            cloudStatus = status
        }
    }

    private func colorForStatus(_ status: CloudConnectionStatus) -> Color {
        switch status {
        case .notConfigured: return .secondary
        case .connected: return .green
        case .invalidKey: return .red
        case .testing: return murmurAccent
        case .error: return .orange
        }
    }
}

private struct CloudProviderPicker: View {
    @Binding var selection: CloudProvider
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section("Free offerings") {
                ForEach(CloudProvider.pickerOrder.filter(\.hasFreeOffering), content: row)
            }
            Section("Paid only") {
                ForEach(CloudProvider.pickerOrder.filter { !$0.hasFreeOffering }, content: row)
            }
        }
        .navigationTitle("Provider")
        .navigationBarTitleDisplayMode(.inline)
        .murmurTabBarClearance()
    }

    private func row(_ provider: CloudProvider) -> some View {
        Button {
            selection = provider
            dismiss()
        } label: {
            HStack {
                Text(provider.pickerLabel)
                    .foregroundStyle(.primary)
                Spacer()
                if provider == selection {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(murmurAccent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(provider == selection ? .isSelected : [])
    }
}

// MARK: - Personal Dictionary

struct PersonalDictionaryView: View {
    @State private var entries = PersonalDictionary.entries
    @State private var preferredSpelling = ""
    @State private var spokenAliases = ""
    @State private var editingEntry: PersonalDictionaryEntry?

    private var canAdd: Bool {
        !preferredSpelling.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        List {
            Section {
                TextField("Preferred spelling", text: $preferredSpelling)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()

                TextField("Sounds like (optional)", text: $spokenAliases)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Button {
                    addEntry()
                } label: {
                    Label("Add to Dictionary", systemImage: "plus.circle.fill")
                }
                .disabled(!canAdd)
            } header: {
                Text("New Entry")
            } footer: {
                Text("Add comma-separated pronunciations or common mishearings, such as “shiv on” for “Siobhan.”")
            }

            Section {
                if entries.isEmpty {
                    ContentUnavailableView(
                        "No Dictionary Entries",
                        systemImage: "text.book.closed",
                        description: Text("Add words Murmur should recognize and spell consistently.")
                    )
                } else {
                    ForEach(entries) { entry in
                        Button {
                            editingEntry = entry
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.phrase)
                                        .foregroundStyle(.primary)
                                    if !entry.spokenAliases.isEmpty {
                                        Text(entry.spokenAliases.joined(separator: ", "))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                Spacer()

                                Toggle(
                                    "Enabled",
                                    isOn: Binding(
                                        get: { entry.isEnabled },
                                        set: { setEnabled(entry.id, $0) }
                                    )
                                )
                                .labelsHidden()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .onDelete(perform: deleteEntries)
                }
            } header: {
                Text("Words & Phrases")
            } footer: {
                if !entries.isEmpty {
                    Text("Tap an entry to edit it. Swipe left to delete.")
                }
            }
        }
        .navigationTitle("Personal Dictionary")
        .navigationBarTitleDisplayMode(.inline)
        .tint(murmurAccent)
        .onReceive(NotificationCenter.default.publisher(for: .murmurPreferencesRestored)) { _ in
            entries = PersonalDictionary.entries
        }
        .sheet(item: $editingEntry) { entry in
            NavigationStack {
                PersonalDictionaryEntryEditor(entry: entry) { updatedEntry in
                    guard let index = entries.firstIndex(where: { $0.id == updatedEntry.id }) else {
                        return
                    }
                    entries[index] = updatedEntry
                    save()
                }
            }
        }
    }

    private func addEntry() {
        let aliases = spokenAliases
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        entries.append(
            PersonalDictionaryEntry(
                phrase: preferredSpelling,
                spokenAliases: aliases
            )
        )
        save()
        preferredSpelling = ""
        spokenAliases = ""
    }

    private func setEnabled(_ id: UUID, _ enabled: Bool) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].isEnabled = enabled
        save()
    }

    private func deleteEntries(at offsets: IndexSet) {
        entries.remove(atOffsets: offsets)
        save()
    }

    private func save() {
        PersonalDictionary.save(entries)
        entries = PersonalDictionary.entries
    }
}

struct PersonalDictionaryEntryEditor: View {
    @State private var phrase: String
    @State private var aliases: String
    @State private var isEnabled: Bool

    let entry: PersonalDictionaryEntry
    let onSave: (PersonalDictionaryEntry) -> Void

    @Environment(\.dismiss) private var dismiss

    init(entry: PersonalDictionaryEntry, onSave: @escaping (PersonalDictionaryEntry) -> Void) {
        self.entry = entry
        self.onSave = onSave
        _phrase = State(initialValue: entry.phrase)
        _aliases = State(initialValue: entry.spokenAliases.joined(separator: ", "))
        _isEnabled = State(initialValue: entry.isEnabled)
    }

    var body: some View {
        Form {
            Section {
                TextField("Preferred spelling", text: $phrase)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                TextField("Sounds like", text: $aliases)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Toggle("Enabled", isOn: $isEnabled)
            } footer: {
                Text("Use comma-separated pronunciations or common mishearings.")
            }
        }
        .navigationTitle("Edit Entry")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    var updated = entry
                    updated.phrase = phrase
                    updated.spokenAliases = aliases
                        .split(separator: ",")
                        .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    updated.isEnabled = isEnabled
                    onSave(updated)
                    dismiss()
                }
                .disabled(phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}

// MARK: - Privacy Disclosure Sheet

struct CloudPrivacyDisclosureSheet: View {
    let onAccept: () -> Void
    let onCancel: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Icon
                    HStack {
                        Spacer()
                        ZStack {
                            Circle()
                                .fill(Color.orange.opacity(0.12))
                                .frame(width: 72, height: 72)
                            Image(systemName: "lock.shield.fill")
                                .font(.system(size: 32, weight: .semibold))
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                    }
                    .padding(.top, 8)

                    Text("Cloud Dictation Privacy Notice")
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)

                    Text("Cloud Dictation sends each recording to your selected provider for transcription. Murmur may also send enabled spellings from your personal dictionary to improve recognition.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineSpacing(4)

                    Text("Murmur stores API keys in Keychain on this iPhone. If you turn on Include cloud API keys, iCloud Keychain also shares them across your devices. Murmur does not receive your audio or keys on its own servers.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineSpacing(4)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("By continuing, you acknowledge that:")
                            .font(.subheadline.weight(.semibold))

                        BulletPoint("Your voice recordings will be transmitted over the internet")
                        BulletPoint("This choice covers any provider you select, including one restored through iCloud. That provider’s privacy policy applies.")
                        BulletPoint("You are responsible for your own API key and usage")
                    }

                    Text("This feature is optional. On-device transcription remains available at all times.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineSpacing(3)
                        .padding(.top, 4)

                    Spacer(minLength: 20)

                    VStack(spacing: 12) {
                        Button(action: onAccept) {
                            Text("I Understand & Agree")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(murmurAccent)

                        Button("Cancel", role: .cancel, action: onCancel)
                            .font(.subheadline)
                    }
                    .padding(.bottom, 16)
                }
                .padding(.horizontal, 24)
            }
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled()
        }
    }
}

private struct BulletPoint: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text("•")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Share Sheet

struct ShareSheet: UIViewControllerRepresentable {
    let text: String
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Preview

#Preview {
    ContentView()
        .environmentObject(AppState())
}



// MARK: - Theme

private struct ThemeView: View {
    @AppStorage("appearanceMode") private var appearanceMode: String = AppearanceMode.auto.rawValue

    private var current: AppearanceMode {
        AppearanceMode(rawValue: appearanceMode) ?? .auto
    }

    var body: some View {
        List {
            Section {
                ForEach(AppearanceMode.allCases) { mode in
                    Button {
                        appearanceMode = mode.rawValue
                    } label: {
                        HStack {
                            Text(mode.displayName)
                                .foregroundStyle(.primary)
                            Spacer()
                            if current == mode {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(murmurAccent)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("Auto follows your system setting. The keyboard always follows iOS.")
            }
        }
        .navigationTitle("Theme")
        .navigationBarTitleDisplayMode(.inline)
        .tint(murmurAccent)
    }
}

// MARK: - Snippets

private struct SnippetsView: View {
    @ObservedObject var store: SnippetStore
    @State private var searchText = ""
    @State private var trigger = ""
    @State private var expansion = ""

    private var filtered: [Snippet] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.snippets }
        return store.snippets.filter {
            $0.trigger.localizedCaseInsensitiveContains(query)
                || $0.expansion.localizedCaseInsensitiveContains(query)
        }
    }

    private var canAdd: Bool {
        !trigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        List {
            Section {
                Text("Snippets expand a short trigger into longer text while you dictate.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                TextField("Trigger (e.g. omw)…", text: $trigger)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Expansion text…", text: $expansion)
                Button {
                    store.add(trigger: trigger, expansion: expansion)
                    trigger = ""
                    expansion = ""
                } label: {
                    Label("Add snippet", systemImage: "plus.circle.fill")
                }
                .disabled(!canAdd)
            }

            Section {
                if filtered.isEmpty {
                    VStack(spacing: 8) {
                        Text("Aa")
                            .font(.system(size: 44, weight: .light))
                            .foregroundStyle(.secondary.opacity(0.5))
                        Text(searchText.isEmpty ? "No snippets yet" : "No matches")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } else {
                    ForEach(filtered) { snippet in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(snippet.trigger)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(murmurAccent)
                            Text(snippet.expansion)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                        }
                    }
                    .onDelete { offsets in
                        let targets = filtered
                        for index in offsets where targets.indices.contains(index) {
                            store.delete(targets[index])
                        }
                    }
                }
            } header: {
                Text("\(filtered.count) Snippet\(filtered.count == 1 ? "" : "s")")
            }
        }
        .searchable(text: $searchText, prompt: "Search snippets")
        .navigationTitle("Snippets")
        .navigationBarTitleDisplayMode(.inline)
        .tint(murmurAccent)
        .murmurTabBarClearance()
    }
}

// MARK: - Language

private struct LanguageView: View {
    @EnvironmentObject private var transcription: TranscriptionService
    @AppStorage("dictationAutoDetectLanguage", store: SharedDefaults.suite) private var autoDetect = true
    @State private var selected: [String] = MurmurPreferences.selectedLanguageCodes
    @State private var search = ""

    private var filtered: [DictationLanguage] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return DictationLanguage.available }
        return DictationLanguage.available.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            if SharedDefaults.languageNames.count > 1 {
                Section {
                    Toggle("Auto-detect language", isOn: $autoDetect)
                } footer: {
                    Text("Only languages supported by your on-device model are shown.")
                }
            }

            Section {
                ForEach(filtered) { language in
                    Button {
                        toggle(language)
                    } label: {
                        HStack(spacing: 10) {
                            Text(language.flag)
                            Text(language.name)
                                .foregroundStyle(.primary)
                            Spacer()
                            if selected.contains(language.code) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(murmurAccent)
                            } else {
                                Image(systemName: "plus.circle")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("Supported languages")
            } footer: {
                if autoDetect && SharedDefaults.languageNames.count > 1 {
                    Text("Murmur picks the language automatically. Turn auto-detect off to prefer the languages selected here.")
                }
            }
        }
        .searchable(text: $search, prompt: "Search languages")
        .navigationTitle("Language")
        .navigationBarTitleDisplayMode(.inline)
        .tint(murmurAccent)
        .murmurTabBarClearance()
        .onAppear { selected = MurmurPreferences.selectedLanguageCodes }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            selected = MurmurPreferences.selectedLanguageCodes
        }
        .onChange(of: transcription.selectedEngine) { selected = MurmurPreferences.selectedLanguageCodes }
        .onReceive(NotificationCenter.default.publisher(for: .murmurPreferencesRestored)) { _ in
            selected = MurmurPreferences.selectedLanguageCodes
        }
    }

    private func toggle(_ language: DictationLanguage) {
        if let index = selected.firstIndex(of: language.code) {
            // Keep at least one language so the pipeline always has a hint.
            guard selected.count > 1 else { return }
            selected.remove(at: index)
        } else {
            selected.append(language.code)
        }
        MurmurPreferences.selectedLanguageCodes = selected
    }
}

// MARK: - Session Duration

private struct SessionDurationView: View {
    @EnvironmentObject private var capture: CaptureCoordinator
    @AppStorage("dictationSessionDuration") private var durationRaw = DictationSessionDuration.fiveMinutes.rawValue

    private var selected: DictationSessionDuration {
        DictationSessionDuration(rawValue: durationRaw) ?? .fiveMinutes
    }

    var body: some View {
        List {
            Section {
                ForEach(DictationSessionDuration.allCases) { option in
                    Button {
                        durationRaw = option.rawValue
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: option.symbolName)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(selected == option ? murmurAccent : .secondary)
                                .frame(width: 22)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(option.title)
                                    .foregroundStyle(.primary)
                                Text(option.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Spacer(minLength: 8)

                            if selected == option {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(murmurAccent)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("How long Murmur keeps the microphone ready after a keyboard dictation. During that time, Dictate works without opening Murmur. Audio is saved only while you dictate. Low Power Mode or a warm iPhone limits this to 5 minutes. After 20 idle minutes, Murmur frees the speech model’s memory and reloads it on your next dictation. A call or low memory can end a session early.")
            }
        }
        .navigationTitle("Session duration")
        .navigationBarTitleDisplayMode(.inline)
        .tint(murmurAccent)
        .onChange(of: durationRaw) {
            SharedDefaults.setDictationSessionDurationMinutes(max(1, selected.minutes))
            capture.standbyDurationChanged()
        }
        .onAppear {
            SharedDefaults.setDictationSessionDurationMinutes(max(1, selected.minutes))
        }
    }
}

// MARK: - History Retention

private struct HistoryRetentionView: View {
    @ObservedObject var store: TranscriptionStore
    @AppStorage("historyRetentionDays") private var retentionRaw = 0
    @State private var showDeleteConfirmation = false

    private var selected: HistoryRetention {
        HistoryRetention(rawValue: retentionRaw) ?? .forever
    }

    var body: some View {
        List {
            Section {
                ForEach(HistoryRetention.allCases) { option in
                    Button {
                        retentionRaw = option.rawValue
                    } label: {
                        HStack {
                            Text(option.title)
                                .foregroundStyle(.primary)
                            Spacer()
                            if selected == option {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(murmurAccent)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("Keep history for")
            } footer: {
                Text("This setting also applies to the five recent messages on your keyboard. The pending Insert button expires after 15 minutes.")
            }

            Section {
                Button(role: .destructive) {
                    showDeleteConfirmation = true
                } label: {
                    Text("Delete all history")
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("Dictation history")
        .navigationBarTitleDisplayMode(.inline)
        .tint(murmurAccent)
        .onChange(of: retentionRaw) {
            MurmurPreferences.historyRetention = selected
            store.applyRetentionPolicy()
        }
        .alert("Delete all history?", isPresented: $showDeleteConfirmation) {
            Button("Delete", role: .destructive) {
                store.deleteAll()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes every transcription and resets your lifetime word total.")
        }
    }
}

// MARK: - Formatting Surface

/// Picks the shape the formatter gives dictated text. Automatic follows the
/// field the keyboard was in, which is what Amical does by reading the active
/// app; the explicit styles force one shape everywhere.
private struct FormattingSurfaceView: View {
    @AppStorage("formattingSurface", store: SharedDefaults.suite) private var surfaceRaw = DictationSurface.automatic.rawValue

    private var selected: DictationSurface {
        DictationSurface(rawValue: surfaceRaw) ?? .automatic
    }

    var body: some View {
        List {
            Section {
                ForEach(DictationSurface.allCases) { option in
                    Button {
                        surfaceRaw = option.rawValue
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(option.title)
                                    .foregroundStyle(.primary)
                                Text(option.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if option == selected {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(murmurAccent)
                            }
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("Automatic reads the kind of field you are typing in — a message field gets a chat reply, an email field keeps its greeting. Picking a style always formats that way, including dictation started from the Murmur app.")
            }
        }
        .navigationTitle("Formatting style")
        .navigationBarTitleDisplayMode(.inline)
        .tint(murmurAccent)
    }
}
