import Foundation

struct ModelSelection: Equatable, Sendable {
    let engine: TranscriptionEngine
    let whisperModel: WhisperModel

    static let choices = TranscriptionEngine.allCases.flatMap { engine in
        (engine == .whisper ? WhisperModel.allCases : [.tiny]).map {
            ModelSelection(engine: engine, whisperModel: $0)
        }
    }

    var label: String {
        engine == .whisper ? "Whisper \(whisperModel.rawValue.capitalized)" : engine.displayName
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.engine == rhs.engine && (lhs.engine != .whisper || lhs.whisperModel == rhs.whisperModel)
    }

    var languageCodes: [String] {
        switch engine {
        case .moonshineTiny, .moonshineSmall, .moonshineMedium: return ["en"]
        case .senseVoice: return ["en", "zh", "yue", "ja", "ko"]
        case .parakeet:
            return "en es fr de it pt ro nl da sv fi hu et lv lt mt pl cs sk sl hr ru uk bg el".components(separatedBy: " ")
        case .whisper:
            // Multilingual Tiny, Base and Small predate the Cantonese token in large-v3.
            return Self.whisperLanguages
        }
    }

    private static let whisperLanguages = """
    en zh de es ru ko fr ja pt tr pl ca nl ar sv it id hi fi vi he uk el ms cs ro da hu ta no th ur hr bg lt \
    la mi ml cy sk te fa lv bn sr az sl kn et mk br eu is hy ne mn bs kk sq sw gl mr pa si km sn yo so af oc \
    ka be tg sd gu am yi lo uz fo ht ps tk nn mt sa lb my bo tl mg as tt haw ln ha ba jw su
    """.components(separatedBy: " ")

    func supportedLanguage(_ requested: String?) -> String? {
        if languageCodes.count == 1 { return languageCodes.first }
        guard let requested, languageCodes.contains(requested) else { return nil }
        return requested
    }

    // Query IDs defined by SenseVoiceSmall's language embedding table.
    static func senseVoiceLanguage(_ code: String?) -> Int32 {
        switch code {
        case "zh": 3
        case "en": 4
        case "yue": 7
        case "ja": 11
        case "ko": 12
        default: 0
        }
    }
}

enum ModelReadinessStage: String, Sendable {
    case unloaded, checkingCache, downloading, compiling, loading, ready, failed

    var title: String {
        switch self {
        case .unloaded: return "Not loaded"
        case .checkingCache: return "Checking downloaded model"
        case .downloading: return "Downloading model"
        case .compiling: return "Preparing model for this device"
        case .loading: return "Loading model"
        case .ready: return "Ready on device"
        case .failed: return "Model unavailable"
        }
    }
}

struct ModelRuntimeProgress: Sendable {
    let stage: ModelReadinessStage
    var fraction: Double? = nil
}

/// The service is the sole scheduler; the backend is the sole SDK resource owner.
/// Every SDK call completes before the scheduler admits another operation. In
/// particular an actor suspension never permits a second load or decode.
protocol ModelRuntimeBackend: Sendable {
    func load(_ selection: ModelSelection, progress: @escaping @Sendable (ModelRuntimeProgress) -> Void) async throws
    func unload() async
    func transcribe(audioURL: URL, languageCode: String?, prompt: String?) async throws -> String
    func cachedBytes() async -> Int64
}
