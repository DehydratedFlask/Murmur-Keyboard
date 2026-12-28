import AppIntents
import UIKit

struct DictateToClipboardIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Dictate to Clipboard"
    static let description = IntentDescription("Start dictating, and run again to finish. Murmur inserts the text when its keyboard is open and copies it otherwise.")
    static let openAppWhenRun = false
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await toggleDictation(destination: .clipboard)
        return .result()
    }
}

struct CaptureVoiceNoteIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Capture a Voice Note"
    static let description = IntentDescription("Dictate a note saved in your local transcription history. Run again to finish.")
    static let openAppWhenRun = false
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await toggleDictation(destination: .note)
        return .result()
    }
}

struct FinishDictationIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Finish Dictation"
    static let description = IntentDescription("Finish the current Murmur recording and transcribe it.")
    static let openAppWhenRun = false
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @MainActor
    func perform() async throws -> some IntentResult {
        let result = await CaptureCoordinator.shared.finishShortcutDictation(openApp: { await openMurmur() })
        try result.throwIfFailed()
        return .result()
    }
}

@available(iOS 18.0, *)
extension DictateToClipboardIntent: AudioRecordingIntent {}
@available(iOS 18.0, *)
extension CaptureVoiceNoteIntent: AudioRecordingIntent {}

extension DictateToClipboardIntent: ForegroundContinuableIntent {}
extension CaptureVoiceNoteIntent: ForegroundContinuableIntent {}
extension FinishDictationIntent: ForegroundContinuableIntent {}

private extension ForegroundContinuableIntent {
    @MainActor
    func toggleDictation(destination: CaptureDestination) async throws {
        guard UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") else {
            _ = await openMurmur()
            throw ShortcutDictationError(message: "Finish setting up Murmur before dictating from a shortcut.")
        }
        let supportsBackgroundRecording: Bool
        if #available(iOS 18.0, *) { supportsBackgroundRecording = true } else { supportsBackgroundRecording = false }
        let result = await CaptureCoordinator.shared.toggleShortcutDictation(
            destination: destination,
            supportsBackgroundRecording: supportsBackgroundRecording,
            openApp: { await openMurmur() }
        )
        try result.throwIfFailed()
    }

    @MainActor
    func openMurmur() async -> Bool {
        if UIApplication.shared.applicationState == .active { return true }
        do {
            if #available(iOS 26.0, *) {
                guard systemContext.currentMode.canContinueInForeground else { return false }
                try await continueInForeground(alwaysConfirm: false)
            } else {
                try await requestToContinueInForeground()
            }
        } catch {
            return false
        }
        for _ in 0..<30 where UIApplication.shared.applicationState != .active {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return UIApplication.shared.applicationState == .active
    }
}

private struct ShortcutDictationError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

private extension ShortcutResult {
    @MainActor
    func throwIfFailed() throws {
        switch self {
        case .failed(let message):
            // In the foreground Murmur already shows the error.
            if UIApplication.shared.applicationState != .active { throw ShortcutDictationError(message: message) }
        case .timedOut:
            if UIApplication.shared.applicationState != .active {
                throw ShortcutDictationError(message: "Murmur is still transcribing. Open Murmur for your text.")
            }
        default:
            break
        }
    }
}

struct MurmurShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: DictateToClipboardIntent(),
            phrases: ["Dictate to clipboard with \(.applicationName)"],
            shortTitle: "Dictate to Clipboard", systemImageName: "doc.on.clipboard"
        )
        AppShortcut(
            intent: CaptureVoiceNoteIntent(),
            phrases: ["Capture a note with \(.applicationName)"],
            shortTitle: "Capture a Note", systemImageName: "mic"
        )
        AppShortcut(
            intent: FinishDictationIntent(),
            phrases: ["Finish dictation in \(.applicationName)"],
            shortTitle: "Finish Dictation", systemImageName: "stop.circle"
        )
    }
}
