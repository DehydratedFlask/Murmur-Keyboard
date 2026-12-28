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

struct DownloadedModel: Identifiable, Equatable, Sendable {
    let selection: ModelSelection
    let bytes: Int64

    var id: String { selection.label }
}

struct ModelStorageSnapshot: Equatable, Sendable {
    var models: [DownloadedModel] = []
    var totalBytes: Int64 = 0
}

enum ModelDeletionError: LocalizedError, Equatable {
    case inUse(String)
    case busy

    var errorDescription: String? {
        switch self {
        case .inUse(let label):
            return "\(label) is in use. Choose another model before deleting it."
        case .busy:
            return "Another model is being deleted. Try again in a moment."
        }
    }
}

/// The service is the sole scheduler; the backend is the sole SDK resource owner.
/// Every SDK call completes before the scheduler admits another operation. In
/// particular an actor suspension never permits a second load or decode.
protocol ModelRuntimeBackend: Sendable {
    func load(_ selection: ModelSelection, progress: @escaping @Sendable (ModelRuntimeProgress) -> Void) async throws
    func unload() async
    func transcribe(audioURL: URL, languageCode: String?, prompt: String?) async throws -> String
    func cachedBytes() async -> Int64
    func storage() async -> ModelStorageSnapshot
    func deleteModel(_ selection: ModelSelection) async throws
}

extension ModelRuntimeBackend {
    func storage() async -> ModelStorageSnapshot { ModelStorageSnapshot(totalBytes: await cachedBytes()) }
    func deleteModel(_ selection: ModelSelection) async throws { throw CocoaError(.featureUnsupported) }
}

/// On-disk layout of the downloaded speech models. Each model owns its own
/// folders, so removing one leaves the others intact.
struct ModelStorage {
    let moonshineRoot: URL
    let whisperCacheRoot: URL
    /// Roots that may hold WhisperKit's earlier default Hub cache.
    let legacyWhisperRoots: [URL]
    let parakeetFolder: URL
    let senseVoiceFolder: URL
    let defaults: UserDefaults
    /// Core ML's per-app cache of compiled programs, which can rival the
    /// size of the downloaded weights.
    var compiledCacheRoot: URL? = nil
    var containerRoot = URL(fileURLWithPath: NSHomeDirectory())

    static func whisperFolderKey(_ model: WhisperModel) -> String { "whisperModelFolder.\(model.rawValue)" }

    func snapshot() -> ModelStorageSnapshot {
        let whisper = whisperFolders()
        let compiled = compiledBundles()
        var all = [whisperCacheRoot, moonshineRoot, parakeetFolder, senseVoiceFolder]
        let models = ModelSelection.choices.compactMap { choice -> DownloadedModel? in
            let owned = folders(for: choice, whisper: whisper, compiled: compiled)
            all += owned
            let bytes = Self.size(of: owned)
            return bytes > 0 ? DownloadedModel(selection: choice, bytes: bytes) : nil
        }
        return ModelStorageSnapshot(models: models, totalBytes: Self.size(of: all))
    }

    func delete(_ selection: ModelSelection) throws {
        let whisper = selection.engine == .whisper ? whisperFolders() : [:]
        for folder in folders(for: selection, whisper: whisper, compiled: compiledBundles())
        where FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        if selection.engine == .whisper {
            defaults.removeObject(forKey: Self.whisperFolderKey(selection.whisperModel))
        }
    }

    private func folders(for selection: ModelSelection, whisper: [WhisperModel: [URL]], compiled: [CompiledBundle]) -> [URL] {
        let downloads: [URL] = switch selection.engine {
        case .moonshineTiny, .moonshineSmall, .moonshineMedium: [moonshineRoot.appending(path: selection.engine.rawValue)]
        case .senseVoice: [senseVoiceFolder]
        case .parakeet: [parakeetFolder]
        case .whisper: whisper[selection.whisperModel] ?? []
        }
        guard !compiled.isEmpty else { return downloads }
        let markers = downloads.map(marker)
        return downloads + compiled.filter { bundle in markers.contains { bundle.manifest.range(of: $0) != nil } }.map(\.url)
    }

    private struct CompiledBundle {
        let url: URL
        let manifest: Data
    }

    /// Each compiled bundle records the source model's path in its manifest.
    private func compiledBundles() -> [CompiledBundle] {
        guard let compiledCacheRoot,
              let enumerator = FileManager.default.enumerator(at: compiledCacheRoot, includingPropertiesForKeys: nil) else { return [] }
        var bundles: [CompiledBundle] = []
        for case let url as URL in enumerator where url.pathExtension == "bundle" {
            enumerator.skipDescendants()
            guard let contents = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) else { continue }
            var manifest = Data()
            for case let file as URL in contents where file.pathExtension == "e5" {
                if let data = try? Data(contentsOf: file) { manifest.append(data) }
            }
            if !manifest.isEmpty { bundles.append(CompiledBundle(url: url, manifest: manifest)) }
        }
        return bundles
    }

    /// Container-relative, because iOS can move the app's container on update.
    private func marker(for folder: URL) -> Data {
        let path = Self.key(folder)
        let root = Self.key(containerRoot)
        let relative = path.hasPrefix(root + "/")
            ? String(path.dropFirst(root.count))
            : "/" + folder.standardizedFileURL.pathComponents.suffix(3).joined(separator: "/")
        return Data((relative + "/").utf8)
    }

    /// Weights, the Hub's download metadata and partial files, and the
    /// variant's own tokenizer. Incomplete downloads are included.
    private func whisperFolders() -> [WhisperModel: [URL]] {
        var found: [WhisperModel: [URL]] = [:]
        var seen = Set<String>()
        func add(_ folder: URL, for model: WhisperModel) {
            guard seen.insert(Self.key(folder)).inserted else { return }
            found[model, default: []].append(folder)
        }

        for root in [whisperCacheRoot] + legacyWhisperRoots {
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            for case let folder as URL in enumerator {
                guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
                if let model = Self.whisperModel(owning: folder) {
                    add(folder, for: model)
                    enumerator.skipDescendants()
                } else if folder.pathExtension == "mlmodelc" {
                    enumerator.skipDescendants()
                }
            }
        }

        for model in WhisperModel.allCases {
            guard let path = defaults.string(forKey: Self.whisperFolderKey(model)) else { continue }
            let folder = URL(fileURLWithPath: path)
            if folder.lastPathComponent == model.whisperKitName, FileManager.default.fileExists(atPath: folder.path) {
                add(folder, for: model)
            }
        }
        return found
    }

    private static func whisperModel(owning folder: URL) -> WhisperModel? {
        let name = folder.lastPathComponent
        if let model = WhisperModel.allCases.first(where: { $0.whisperKitName == name }) { return model }
        let parent = folder.deletingLastPathComponent()
        guard parent.lastPathComponent == "openai",
              parent.deletingLastPathComponent().lastPathComponent == "models" else { return nil }
        return WhisperModel.allCases.first { "whisper-\($0.rawValue)" == name }
    }

    private static func key(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        return path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
    }

    private static func size(of directories: [URL]) -> Int64 {
        var seen = Set<String>()
        var total: Int64 = 0
        for directory in directories {
            guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { continue }
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true,
                      seen.insert(key(url)).inserted else { continue }
                total += Int64(values.fileSize ?? 0)
            }
        }
        return total
    }
}
