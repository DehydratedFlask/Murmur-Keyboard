import Foundation

// MARK: - Cloud Provider

/// Supported cloud speech-to-text providers.
/// Raw values are persisted, so existing cases must keep their names.
enum CloudProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case groq
    case gemini
    case elevenlabs
    case deepgram
    case speechmatics
    case assemblyai
    case gladia
    case openai
    case xai
    case soniox
    case mistral
    case deepinfra
    case together

    var id: String { rawValue }

    /// Picker order: providers with a free offering first, then paid-only providers.
    static var pickerOrder: [CloudProvider] {
        allCases.filter(\.hasFreeOffering) + allCases.filter { !$0.hasFreeOffering }
    }

    var displayName: String { details.name }

    /// Name shown in the provider picker, including any free offering.
    var pickerLabel: String {
        guard let offering = details.freeOffering else { return displayName }
        return "\(displayName) (\(offering.label))"
    }

    var hasFreeOffering: Bool { details.freeOffering != nil }

    /// URL where the user can sign up / get an API key.
    var apiKeyURL: URL { URL(string: details.signUpURL)! }

    /// Short call-to-action text for the API key link.
    var apiKeyCTA: String {
        hasFreeOffering ? "Sign up free with \(displayName)" : "Sign up with \(displayName)"
    }

    /// How much free credit or free transcription the provider gives.
    var freeAllowance: String { details.freeAllowance }

    /// Cost of usage beyond any free allowance for the given model.
    func usageCost(for modelID: String) -> String {
        let model = models.first { $0.id == modelID } ?? models[0]
        guard let note = details.usageNote else { return model.cost }
        return "\(model.cost). \(note)"
    }

    /// Provider-specific data handling the user should know about.
    var privacyNote: String? { details.privacyNote }

    /// Keychain service key for storing this provider's API key.
    var keychainService: String {
        "com.murmur.apikey.\(rawValue)"
    }

    /// Legacy UserDefaults key from when disclosure was accepted per provider.
    var legacyDisclosureAcceptedKey: String {
        "cloudDisclosureAccepted_\(rawValue)"
    }

    /// UserDefaults key for the user's selected model for this provider.
    var selectedModelKey: String {
        "cloudSelectedModel_\(rawValue)"
    }

    /// The preferred default model ID for this provider.
    var defaultModelID: String { models[0].id }

    /// Models offered for this provider, default first.
    var models: [CloudModel] { details.models }

    /// Account regions for providers whose API keys only work in one region.
    var regions: [CloudRegion] { details.regions }

    var selectedRegionKey: String {
        "cloudSelectedRegion_\(rawValue)"
    }

    /// Returns `regionID` when valid, otherwise the first region.
    func supportedRegionID(_ regionID: String?) -> String? {
        guard let regionID, regions.contains(where: { $0.id == regionID }) else { return regions.first?.id }
        return regionID
    }

    /// Returns `modelID` when this provider still offers it, otherwise the default.
    func supportedModelID(_ modelID: String?) -> String {
        guard let modelID, models.contains(where: { $0.id == modelID }) else { return defaultModelID }
        return modelID
    }
}

// MARK: - Cloud Model

/// A model available from a cloud provider for audio transcription.
struct CloudModel: Identifiable, Equatable, Hashable, Sendable {
    /// The model ID sent to the API (e.g. "whisper-large-v3").
    let id: String
    /// A human-readable display name.
    let displayName: String
    /// Published usage price for this model.
    let cost: String
}

struct CloudRegion: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let displayName: String
}

// MARK: - Catalog

enum CloudFreeOffering: Sendable {
    case limitedTier
    case credits

    var label: String {
        switch self {
        case .limitedTier: return "Free limited"
        case .credits: return "Free credits"
        }
    }
}

private struct CloudProviderDetails: Sendable {
    let name: String
    let signUpURL: String
    var freeOffering: CloudFreeOffering? = nil
    let freeAllowance: String
    let models: [CloudModel]
    var regions: [CloudRegion] = []
    var usageNote: String? = nil
    var privacyNote: String? = nil
}

extension CloudProvider {
    /// Date the published pricing below was checked.
    static let pricingCheckedDate = "December 28, 2026"

    private var details: CloudProviderDetails {
        Self.catalog[self]!
    }

    private static let catalog: [CloudProvider: CloudProviderDetails] = [
        .groq: CloudProviderDetails(
            name: "Groq",
            signUpURL: "https://console.groq.com/keys",
            freeOffering: .limitedTier,
            freeAllowance: "Free plan: 2 hours of audio per day (30 minutes per hour) and 100 requests per day.",
            models: [
                CloudModel(id: "whisper-large-v3", displayName: "Whisper Large V3", cost: "$0.111 per hour"),
                CloudModel(id: "whisper-large-v3-turbo", displayName: "Whisper Large V3 Turbo", cost: "$0.04 per hour"),
            ],
            usageNote: "Paid Developer plan. Each request is billed for at least 10 seconds."
        ),
        .gemini: CloudProviderDetails(
            name: "Gemini",
            signUpURL: "https://aistudio.google.com/apikey",
            freeOffering: .limitedTier,
            freeAllowance: "Free tier: 300 requests per day, up to 30 per minute.",
            models: [
                CloudModel(id: "gemini-transcribe-1", displayName: "Gemini Transcribe 1", cost: "About $0.19 per hour ($0.0032 per minute)"),
            ],
            usageNote: "Paid tier, billed by tokens.",
            privacyNote: "On Gemini's free tier, Google may use your audio to improve its products."
        ),
        .elevenlabs: CloudProviderDetails(
            name: "ElevenLabs",
            signUpURL: "https://elevenlabs.io/app/sign-up?platform=api",
            freeOffering: .limitedTier,
            freeAllowance: "Free plan: 5 hours of transcription per month.",
            models: [
                CloudModel(id: "scribe_v3", displayName: "Scribe v3", cost: "$0.20 per hour"),
                CloudModel(id: "scribe_v2", displayName: "Scribe v2", cost: "$0.20 per hour"),
            ],
            usageNote: "Custom vocabulary adds $0.05 per hour."
        ),
        .deepgram: CloudProviderDetails(
            name: "Deepgram",
            signUpURL: "https://console.deepgram.com/signup?jump=keys",
            freeOffering: .credits,
            freeAllowance: "$200 in free credits with no expiration. No credit card required.",
            models: [
                CloudModel(id: "nova-3", displayName: "Nova-3", cost: "$0.0043 per minute, or $0.0052 for multilingual. Custom vocabulary adds $0.0013 per minute."),
                CloudModel(id: "whisper-large", displayName: "Whisper Large", cost: "$0.0048 per minute"),
            ]
        ),
        .speechmatics: CloudProviderDetails(
            name: "Speechmatics",
            signUpURL: "https://portal.speechmatics.com/signup",
            freeOffering: .credits,
            freeAllowance: "$100 in free credits, valid for 12 months. No credit card required.",
            models: [
                CloudModel(id: "melia-1", displayName: "Melia 1", cost: "$0.24 per hour"),
            ],
            usageNote: "33% less if you opt in to model training."
        ),
        .assemblyai: CloudProviderDetails(
            name: "AssemblyAI",
            signUpURL: "https://www.assemblyai.com/dashboard/signup",
            freeOffering: .credits,
            freeAllowance: "$50 in free credits with no expiration. No credit card required.",
            models: [
                CloudModel(id: "assemblyai-stt-3-7", displayName: "AssemblyAI-STT-3.7", cost: "$0.21 per hour, plus $0.05 for custom vocabulary"),
                CloudModel(id: "universal-2", displayName: "Universal-2", cost: "$0.15 per hour"),
            ]
        ),
        .gladia: CloudProviderDetails(
            name: "Gladia",
            signUpURL: "https://eu.app.gladia.io/signup",
            freeOffering: .credits,
            freeAllowance: "€50 in free credits, valid for one year.",
            models: [
                CloudModel(id: "solaria-1", displayName: "Solaria-1", cost: "€0.28 per hour. Covers 99 languages."),
                CloudModel(id: "solaria-3", displayName: "Solaria-3", cost: "€0.17 per hour. Covers 43 languages; other chosen languages use Solaria-1."),
            ],
            regions: [
                CloudRegion(id: "eu", displayName: "Europe"),
                CloudRegion(id: "us", displayName: "United States"),
            ],
            privacyNote: "Gladia uses audio for model training by default. You can opt out in your Gladia account settings."
        ),
        .openai: CloudProviderDetails(
            name: "OpenAI",
            signUpURL: "https://platform.openai.com/api-keys",
            freeAllowance: "No free tier. Eligible ChatGPT Pro and Business subscribers can claim API credits.",
            models: [
                CloudModel(id: "gpt-transcribe", displayName: "GPT Transcribe", cost: "$0.0045 per minute"),
            ]
        ),
        .xai: CloudProviderDetails(
            name: "xAI Grok",
            signUpURL: "https://console.x.ai/login?mode=sign-up",
            freeAllowance: "No free tier. Buy prepaid credits to start.",
            models: [
                CloudModel(id: "grok-voice-transcribe-2.0", displayName: "Grok Voice Transcribe 2.0", cost: "$0.10 per hour"),
            ]
        ),
        .soniox: CloudProviderDetails(
            name: "Soniox",
            signUpURL: "https://console.soniox.com/signup",
            freeAllowance: "No free tier. Add funds in the Soniox Console to start.",
            models: [
                CloudModel(id: "stt-async-v6", displayName: "Soniox STT v6", cost: "About $0.10 per hour"),
            ],
            usageNote: "Billed by tokens."
        ),
        .mistral: CloudProviderDetails(
            name: "Mistral",
            signUpURL: "https://console.mistral.ai/api-keys",
            freeAllowance: "No free API usage. Add prepaid credits or choose a paid plan.",
            models: [
                CloudModel(id: "voxtral-mini-transcribe-3", displayName: "Voxtral Mini Transcribe 3", cost: "$0.0035 per minute"),
                CloudModel(id: "voxtral-small-transcribe-3", displayName: "Voxtral Small Transcribe 3", cost: "$0.004 per minute"),
            ],
            privacyNote: "These Mistral models are in public preview, which doesn't allow opting out of data collection."
        ),
        .deepinfra: CloudProviderDetails(
            name: "DeepInfra",
            signUpURL: "https://deepinfra.com/dash/keys",
            freeAllowance: "No free tier. Add a card or prepay to start.",
            models: [
                CloudModel(id: "openai/whisper-large-v3", displayName: "Whisper Large V3", cost: "$0.00045 per minute"),
                CloudModel(id: "openai/whisper-large-v3-turbo", displayName: "Whisper Large V3 Turbo", cost: "$0.0002 per minute"),
            ]
        ),
        .together: CloudProviderDetails(
            name: "Together AI",
            signUpURL: "https://api.together.ai/settings/projects/~current/api-keys",
            freeAllowance: "No free tier. A first credit purchase of at least $15 is required.",
            models: [
                CloudModel(id: "openai/whisper-large-v3", displayName: "Whisper Large V3", cost: "$0.0015 per minute"),
            ]
        ),
    ]
}
