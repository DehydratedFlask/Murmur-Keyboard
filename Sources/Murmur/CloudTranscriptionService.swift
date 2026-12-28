import Foundation

// MARK: - Connection Status

enum CloudConnectionStatus: Equatable {
    case notConfigured
    case connected
    case invalidKey
    case testing
    case error(String)

    var displayText: String {
        switch self {
        case .notConfigured: return "Not configured"
        case .connected: return "Connected"
        case .invalidKey: return "Invalid key"
        case .testing: return "Testing…"
        case .error(let msg): return msg
        }
    }

    var symbolName: String {
        switch self {
        case .notConfigured: return "minus.circle"
        case .connected: return "checkmark.circle.fill"
        case .invalidKey: return "xmark.circle.fill"
        case .testing: return "arrow.trianglehead.2.clockwise"
        case .error: return "exclamationmark.triangle.fill"
        }
    }
}

// MARK: - Cloud Transcription Errors

enum CloudTranscriptionError: LocalizedError, Equatable {
    case invalidResponse(Int)
    case rateLimited
    case networkError(String)
    case decodingError(String)
    case unauthorized
    case paymentRequired
    case jobFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse(let code):
            return "Server returned an error (HTTP \(code))."
        case .rateLimited:
            return "Rate limited. Please wait and try again."
        case .networkError(let msg):
            return "Network error: \(msg)"
        case .decodingError(let msg):
            return "Failed to parse response: \(msg)"
        case .unauthorized:
            return "Invalid API key. Please check your key in Settings."
        case .paymentRequired:
            return "Add credits or billing with this provider."
        case .jobFailed(let msg):
            return "Provider error: \(msg)"
        }
    }
}

// MARK: - Cloud Settings

/// Persisted cloud dictation choices. API keys live in the Keychain.
struct CloudSettings {
    static let enabledKey = "cloudDictationEnabled"
    static let providerKey = "cloudProvider"
    static let disclosureAcceptedKey = "cloudDisclosureAccepted"
    static let apiKeyDidChange = Notification.Name("cloudAPIKeyDidChange")

    let defaults: UserDefaults
    var loadKey: (CloudProvider) -> String? = { KeychainHelper.load(service: $0.keychainService) }
    var saveKey: (String?, CloudProvider) -> Bool = { key, provider in
        guard let key else { return KeychainHelper.delete(service: provider.keychainService) }
        return KeychainHelper.save(key, service: provider.keychainService)
    }

    var isEnabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    var provider: CloudProvider {
        get { defaults.string(forKey: Self.providerKey).flatMap(CloudProvider.init(rawValue:)) ?? .groq }
        nonmutating set {
            // A provider restored from iCloud must respect this device's consent.
            if isEnabled && !hasConsent(for: newValue) { isEnabled = false }
            defaults.set(newValue.rawValue, forKey: Self.providerKey)
        }
    }

    /// Older notices named one recipient. Only the new notice covers all providers.
    func hasConsent(for provider: CloudProvider) -> Bool {
        defaults.bool(forKey: Self.disclosureAcceptedKey)
            || defaults.bool(forKey: provider.legacyDisclosureAcceptedKey)
    }

    var isDisclosureAccepted: Bool { hasConsent(for: provider) }

    /// Turns cloud dictation on when the disclosure was already accepted.
    /// Returns false when the disclosure has to be shown first.
    func enableIfDisclosureAccepted() -> Bool {
        guard isDisclosureAccepted else { return false }
        isEnabled = true
        return true
    }

    func acceptDisclosureAndEnable() {
        defaults.set(true, forKey: Self.disclosureAcceptedKey)
        isEnabled = true
    }

    func apiKey(for provider: CloudProvider) -> String? {
        guard let key = loadKey(provider)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            return nil
        }
        return key
    }

    @discardableResult
    func setAPIKey(_ key: String, for provider: CloudProvider) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = saveKey(trimmed.isEmpty ? nil : trimmed, provider)
        NotificationCenter.default.post(name: Self.apiKeyDidChange, object: nil)
        return saved
    }

    func model(for provider: CloudProvider) -> String {
        provider.supportedModelID(defaults.string(forKey: provider.selectedModelKey))
    }

    func setModel(_ modelID: String, for provider: CloudProvider) {
        defaults.set(provider.supportedModelID(modelID), forKey: provider.selectedModelKey)
    }

    func region(for provider: CloudProvider) -> String? {
        provider.supportedRegionID(defaults.string(forKey: provider.selectedRegionKey))
    }

    func setRegion(_ regionID: String, for provider: CloudProvider) {
        defaults.set(provider.supportedRegionID(regionID), forKey: provider.selectedRegionKey)
    }

    var route: TranscriptionRoute {
        let provider = self.provider
        guard isEnabled, hasConsent(for: provider) else { return .onDevice }
        guard let key = apiKey(for: provider) else { return .missingAPIKey(provider) }
        return .cloud(provider, apiKey: key, model: model(for: provider))
    }
}

enum TranscriptionRoute: Equatable {
    case onDevice
    /// Cloud dictation is on, but the selected provider has no API key.
    case missingAPIKey(CloudProvider)
    case cloud(CloudProvider, apiKey: String, model: String)
}

// MARK: - Cloud Transcription Service

/// Handles sending audio to cloud providers for transcription.
/// This is a stateless utility — configuration lives in UserDefaults
/// and Keychain, read on demand.
enum CloudTranscriptionService {

    static var settings: CloudSettings { CloudSettings(defaults: .standard) }

    // MARK: - Transcription

    /// Transcribes with the selected cloud provider when it is configured,
    /// and otherwise with the on-device model.
    @MainActor
    static func transcribe(
        audioURL: URL,
        languageCode: String?,
        route: TranscriptionRoute = settings.route,
        vocabulary: [String] = PersonalDictionary.terms,
        region: (CloudProvider) -> String? = { settings.region(for: $0) },
        client: CloudTranscriptionClient = CloudTranscriptionClient(),
        onDevice: () async throws -> String
    ) async throws -> (text: String, didFallback: Bool) {
        guard case let .cloud(provider, apiKey, model) = route else {
            return (try await onDevice(), false)
        }
        do {
            let request = CloudTranscriptionRequest(
                provider: provider, apiKey: apiKey, model: model,
                audio: try Data(contentsOf: audioURL), languageCode: languageCode, vocabulary: vocabulary,
                region: region(provider)
            )
            return (try await client.transcribe(request), false)
        } catch {
            try Task.checkCancellation()
            return (try await onDevice(), true)
        }
    }

    /// Tests the connection by sending a minimal audio payload.
    static func testConnection(
        for provider: CloudProvider,
        apiKey: String? = nil,
        model: String? = nil,
        region: String? = nil,
        client: CloudTranscriptionClient = CloudTranscriptionClient()
    ) async -> CloudConnectionStatus {
        guard let key = apiKey ?? settings.apiKey(for: provider), !key.isEmpty else {
            return .notConfigured
        }
        let request = CloudTranscriptionRequest(
            provider: provider,
            apiKey: key,
            model: provider.supportedModelID(model ?? settings.model(for: provider)),
            audio: generateSilentWAV(durationSeconds: 0.5, sampleRate: 16000),
            // Pin a language so providers don't try to detect one from silence.
            languageCode: "en",
            region: region ?? settings.region(for: provider)
        )
        do {
            _ = try await client.transcribe(request)
        } catch CloudTranscriptionError.unauthorized {
            return .invalidKey
        } catch CloudTranscriptionError.rateLimited {
            // Rate limited but the key IS valid
        } catch {
            return .error(error.localizedDescription)
        }
        return .connected
    }

    // MARK: - Test Audio Generator

    /// Generates a minimal silent WAV file in memory for connection testing.
    static func generateSilentWAV(durationSeconds: Double, sampleRate: Int) -> Data {
        let numSamples = Int(durationSeconds * Double(sampleRate))
        let dataSize = numSamples * 2 // 16-bit samples
        let fileSize = 44 + dataSize  // WAV header is 44 bytes

        var wav = Data(capacity: fileSize)

        // RIFF header
        wav.append(contentsOf: "RIFF".utf8)
        wav.appendLittleEndian(UInt32(fileSize - 8))
        wav.append(contentsOf: "WAVE".utf8)

        // fmt chunk
        wav.append(contentsOf: "fmt ".utf8)
        wav.appendLittleEndian(UInt32(16))         // chunk size
        wav.appendLittleEndian(UInt16(1))          // PCM format
        wav.appendLittleEndian(UInt16(1))          // mono
        wav.appendLittleEndian(UInt32(sampleRate)) // sample rate
        wav.appendLittleEndian(UInt32(sampleRate * 2)) // byte rate
        wav.appendLittleEndian(UInt16(2))          // block align
        wav.appendLittleEndian(UInt16(16))         // bits per sample

        // data chunk
        wav.append(contentsOf: "data".utf8)
        wav.appendLittleEndian(UInt32(dataSize))

        // Silent samples (all zeros)
        wav.append(Data(count: dataSize))

        return wav
    }
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt32) {
        var v = value.littleEndian
        append(Data(bytes: &v, count: 4))
    }

    mutating func appendLittleEndian(_ value: UInt16) {
        var v = value.littleEndian
        append(Data(bytes: &v, count: 2))
    }
}
