import Foundation

/// One transcription to send to a cloud provider.
struct CloudTranscriptionRequest: Sendable {
    let provider: CloudProvider
    let apiKey: String
    let model: String
    let audio: Data
    var languageCode: String? = nil
    var vocabulary: [String] = []
    var region: String? = nil

    var language: String? {
        CloudLanguages.code(languageCode, for: provider, model: model)
    }
}

/// Sends audio to a cloud provider and returns the transcript.
struct CloudTranscriptionClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    var transport: Transport = { try await URLSession.shared.data(for: $0) }
    // AssemblyAI allows 60 status checks per minute for each transcript.
    var pollInterval: Duration = .milliseconds(1_100)
    var pollTimeout: Duration = .seconds(90)

    func transcribe(_ request: CloudTranscriptionRequest) async throws -> String {
        let text: String
        switch request.provider {
        case .groq:
            text = try await whisperCompatible(request, url: "https://api.groq.com/openai/v1/audio/transcriptions")
        case .deepinfra:
            text = try await whisperCompatible(request, url: "https://api.deepinfra.com/v1/openai/audio/transcriptions")
        case .together:
            text = try await whisperCompatible(request, url: "https://api.together.ai/v1/audio/transcriptions")
        case .openai:
            text = try await openAI(request)
        case .deepgram:
            text = try await deepgram(request)
        case .elevenlabs:
            text = try await elevenLabs(request)
        case .mistral:
            text = try await mistral(request)
        case .xai:
            text = try await xai(request)
        case .gemini:
            text = try await gemini(request)
        case .assemblyai:
            text = try await assemblyAI(request)
        case .soniox:
            text = try await soniox(request)
        case .gladia:
            text = try await gladia(request)
        case .speechmatics:
            text = try await speechmatics(request)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Single-request providers

    private func whisperCompatible(_ request: CloudTranscriptionRequest, url: String) async throws -> String {
        var form = MultipartForm()
        form.add("model", request.model)
        form.add("response_format", "json")
        if let language = request.language {
            form.add("language", language)
        } else if request.provider == .together {
            // Together's API reference documents English as the default.
            form.add("language", "auto")
        }
        let terms = CloudVocabulary.terms(request.vocabulary, maxTotalCharacters: 400)
        if !terms.isEmpty { form.add("prompt", terms.joined(separator: ", ")) }
        form.addAudio(request.audio)
        return try await textResponse(formRequest(url, form, auth: bearer(request)))
    }

    private func openAI(_ request: CloudTranscriptionRequest) async throws -> String {
        var form = MultipartForm()
        form.add("model", request.model)
        form.add("response_format", "json")
        if let language = request.language { form.add("languages[]", language) }
        for term in CloudVocabulary.terms(request.vocabulary, excluding: "<>") {
            form.add("keywords[]", term)
        }
        form.addAudio(request.audio)
        return try await textResponse(formRequest("https://api.openai.com/v1/audio/transcriptions", form, auth: bearer(request)))
    }

    private func deepgram(_ request: CloudTranscriptionRequest) async throws -> String {
        var model = request.model
        var language = request.language
        // Nova-3 covers fewer languages than Whisper, so route the rest to Whisper Large.
        if model == "nova-3", language == nil, let requested = request.languageCode?.lowercased(),
           let whisperLanguage = CloudLanguages.whisper[requested] {
            model = "whisper-large"
            language = whisperLanguage
        }

        var items = [URLQueryItem(name: "model", value: model), URLQueryItem(name: "smart_format", value: "true")]
        if let language {
            items.append(URLQueryItem(name: "language", value: language))
        } else if model == "nova-3" {
            items.append(URLQueryItem(name: "language", value: "multi"))
        } else {
            items.append(URLQueryItem(name: "detect_language", value: "true"))
        }
        if model == "nova-3" {
            let terms = CloudVocabulary.terms(request.vocabulary, limit: 50, maxTotalCharacters: 800)
            items += terms.map { URLQueryItem(name: "keyterm", value: $0) }
        }

        var components = URLComponents(string: "https://api.deepgram.com/v1/listen")!
        components.queryItems = items
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        let urlRequest = makeRequest(components.url!, method: "POST", auth: ("Authorization", "Token \(request.apiKey)"),
                                     contentType: "audio/wav", body: request.audio)

        struct Response: Decodable {
            struct Results: Decodable { let channels: [Channel] }
            struct Channel: Decodable { let alternatives: [Alternative] }
            struct Alternative: Decodable { let transcript: String }
            let results: Results
        }
        let response: Response = try await json(urlRequest)
        return response.results.channels.compactMap { $0.alternatives.first?.transcript }.joined(separator: " ")
    }

    private func elevenLabs(_ request: CloudTranscriptionRequest) async throws -> String {
        var form = MultipartForm()
        form.add("model_id", request.model)
        form.add("tag_audio_events", "false")
        form.add("timestamps_granularity", "none")
        if let language = request.language { form.add("language_code", language) }
        let terms = CloudVocabulary.terms(request.vocabulary, maxLength: 50, maxWords: 5, excluding: "<>{}[]\\")
        for term in terms { form.add("keyterms", term) }
        form.addAudio(request.audio)
        return try await textResponse(formRequest("https://api.elevenlabs.io/v1/speech-to-text", form,
                                                  auth: ("xi-api-key", request.apiKey)))
    }

    private func mistral(_ request: CloudTranscriptionRequest) async throws -> String {
        var form = MultipartForm()
        form.add("model", request.model)
        if let language = request.language { form.add("language", language) }
        for term in CloudVocabulary.terms(request.vocabulary) { form.add("context_bias", term) }
        form.addAudio(request.audio)
        return try await textResponse(formRequest("https://api.mistral.ai/v1/audio/transcriptions", form, auth: bearer(request)))
    }

    private func xai(_ request: CloudTranscriptionRequest) async throws -> String {
        var form = MultipartForm()
        form.add("model", request.model)
        if let language = request.language {
            form.add("language", language)
            form.add("format", "true")
        }
        for term in CloudVocabulary.terms(request.vocabulary, maxLength: 50) { form.add("keyterm", term) }
        // xAI requires the file to be the last form field.
        form.addAudio(request.audio)
        return try await textResponse(formRequest("https://api.grok.com/v1/stt", form, auth: bearer(request)))
    }

    private func gemini(_ request: CloudTranscriptionRequest) async throws -> String {
        var config: [String: Any] = [:]
        if let language = request.language { config["languageCodes"] = [language] }
        let terms = CloudVocabulary.terms(request.vocabulary)
        if !terms.isEmpty { config["customVocabulary"] = terms }

        let audio: [String: Any] = ["mimeType": "audio/wav", "data": request.audio.base64EncodedString()]
        var body: [String: Any] = ["contents": [["parts": [["inlineData": audio]]]]]
        if !config.isEmpty { body["generationConfig"] = ["audioTranscriptionConfig": config] }

        struct Response: Decodable {
            struct Candidate: Decodable { let content: Content? }
            struct Content: Decodable { let parts: [Part]? }
            struct Part: Decodable { let text: String?; let audioTranscription: Transcription? }
            struct Transcription: Decodable { let text: String? }
            let candidates: [Candidate]?
        }
        let url = "https://generativelanguage.googleapis.com/v1beta/models/\(request.model):generateContent"
        let response: Response = try await json(jsonRequest(url, body, auth: ("x-goog-api-key", request.apiKey)))
        let parts = response.candidates?.first?.content?.parts ?? []
        return parts.compactMap { $0.audioTranscription?.text ?? $0.text }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: - Job-based providers

    private func assemblyAI(_ request: CloudTranscriptionRequest) async throws -> String {
        let base = "https://api.assemblyai.com/v2"
        let auth = ("authorization", request.apiKey)

        struct Upload: Decodable { let upload_url: String }
        struct Job: Decodable { let id: String; let status: String; let text: String?; let error: String? }

        let upload: Upload = try await json(makeRequest(URL(string: "\(base)/upload")!, method: "POST", auth: auth,
                                                        contentType: "application/octet-stream", body: request.audio))
        var body: [String: Any] = [
            "audio_url": upload.upload_url,
            "speech_models": request.model == "universal-2" ? ["universal-2"] : [request.model, "universal-2"],
            "disfluencies": false,
        ]
        if let language = request.language {
            body["language_code"] = language
        } else {
            body["language_detection"] = true
            body["language_detection_options"] = ["on_no_speech_detected": "fallback", "fallback_language": "en"]
        }
        let terms = CloudVocabulary.terms(request.vocabulary, maxWords: 6)
        if !terms.isEmpty { body["keyterms_prompt"] = terms }

        let job: Job = try await json(jsonRequest("\(base)/transcript", body, auth: auth))
        let jobURL = "\(base)/transcript/\(job.id)"
        return try await cleaningUp([deleteRequest(jobURL, auth: auth)]) {
            try await poll {
                let current: Job = try await json(getRequest(jobURL, auth: auth))
                switch current.status {
                case "completed": return current.text ?? ""
                case "error": throw CloudTranscriptionError.jobFailed(current.error ?? "Transcription failed.")
                default: return nil
                }
            }
        }
    }

    private func soniox(_ request: CloudTranscriptionRequest) async throws -> String {
        let base = "https://api.soniox.com/v1"
        let auth = bearer(request)

        struct File: Decodable { let id: String }
        struct Job: Decodable { let id: String; let status: String; let error_message: String? }

        var form = MultipartForm()
        form.addAudio(request.audio)
        let file: File = try await json(formRequest("\(base)/files", form, auth: auth))
        return try await cleaningUp([deleteRequest("\(base)/files/\(file.id)", auth: auth)]) {
            var body: [String: Any] = ["model": request.model, "file_id": file.id]
            if let language = request.language { body["language_hints"] = [language] }
            let terms = CloudVocabulary.terms(request.vocabulary)
            if !terms.isEmpty { body["context"] = ["terms": terms] }

            let job: Job = try await json(jsonRequest("\(base)/transcriptions", body, auth: auth))
            let jobURL = "\(base)/transcriptions/\(job.id)"
            return try await cleaningUp([deleteRequest(jobURL, auth: auth)]) {
                try await poll {
                    let current: Job = try await json(getRequest(jobURL, auth: auth))
                    switch current.status {
                    case "completed": return try await textResponse(getRequest("\(jobURL)/transcript", auth: auth))
                    case "error", "failed": throw CloudTranscriptionError.jobFailed(current.error_message ?? "Transcription failed.")
                    default: return nil
                    }
                }
            }
        }
    }

    private func gladia(_ request: CloudTranscriptionRequest) async throws -> String {
        let region = request.provider.supportedRegionID(request.region) ?? "eu"
        let base = "https://\(region).api.gladia.io/v2"
        let auth = ("x-gladia-key", request.apiKey)

        struct Upload: Decodable { let audio_url: String }
        struct Created: Decodable { let id: String }
        struct Job: Decodable {
            struct Result: Decodable { let transcription: Transcription? }
            struct Transcription: Decodable { let full_transcript: String? }
            let status: String
            let result: Result?
        }

        var form = MultipartForm()
        form.addAudio(request.audio, name: "audio")
        let upload: Upload = try await json(formRequest("\(base)/upload", form, auth: auth))

        var model = request.model
        var language = request.language
        if model == "solaria-3", language == nil, let requested = request.languageCode?.lowercased(),
           let solaria1Language = CloudLanguages.gladia[requested] {
            model = "solaria-1"
            language = solaria1Language
        }

        var body: [String: Any] = ["audio_url": upload.audio_url, "model": model]
        if let language { body["language_config"] = ["languages": [language]] }
        let terms = CloudVocabulary.terms(request.vocabulary, limit: 50, maxWords: 6)
        if !terms.isEmpty {
            body["custom_vocabulary"] = true
            body["custom_vocabulary_config"] = ["vocabulary": terms]
            if model == "solaria-3" { body["keyterms_prompt"] = terms }
        }

        let created: Created = try await json(jsonRequest("\(base)/pre-recorded", body, auth: auth))
        let jobURL = "\(base)/pre-recorded/\(created.id)"
        return try await cleaningUp([deleteRequest(jobURL, auth: auth)]) {
            try await poll {
                let current: Job = try await json(getRequest(jobURL, auth: auth))
                switch current.status {
                case "done": return current.result?.transcription?.full_transcript ?? ""
                case "error": throw CloudTranscriptionError.jobFailed("Transcription failed.")
                default: return nil
                }
            }
        }
    }

    private func speechmatics(_ request: CloudTranscriptionRequest) async throws -> String {
        let base = "https://eu1.asr.api.speechmatics.com/v2/jobs"
        let auth = bearer(request)

        struct Created: Decodable { let id: String; let status: String?; let txt: String? }
        struct Status: Decodable {
            struct Job: Decodable { let status: String }
            let job: Job
        }

        var transcription: [String: Any] = ["model": request.model, "language": "multi"]
        if let language = request.language { transcription["language_hints"] = [language] }
        let terms = CloudVocabulary.terms(request.vocabulary, maxWords: 6)
            .filter { $0.split(separator: " ").allSatisfy { $0.count <= 32 } }
        if !terms.isEmpty { transcription["additional_vocab"] = terms.map { ["content": $0] } }

        let config = try JSONSerialization.data(withJSONObject: ["type": "transcription", "transcription_config": transcription])
        var form = MultipartForm()
        form.addAudio(request.audio, name: "data_file")
        form.add("config", String(decoding: config, as: UTF8.self))

        let created: Created = try await json(formRequest("\(base)?wait=30&format=txt", form, auth: auth))
        let jobURL = "\(base)/\(created.id)"
        return try await cleaningUp([deleteRequest("\(jobURL)?force=true", auth: auth)]) {
            if created.status == "done", let text = created.txt { return text }
            if created.status == "rejected" { throw CloudTranscriptionError.jobFailed("Transcription was rejected.") }
            return try await poll {
                let current: Status = try await json(getRequest("\(jobURL)?wait=10", auth: auth))
                switch current.job.status {
                case "done":
                    let data = try await send(getRequest("\(jobURL)/transcript?format=txt", auth: auth))
                    return String(decoding: data, as: UTF8.self)
                case "rejected", "deleted", "expired":
                    throw CloudTranscriptionError.jobFailed("Transcription was \(current.job.status).")
                default:
                    return nil
                }
            }
        }
    }

    // MARK: - Jobs

    private func poll(_ check: () async throws -> String?) async throws -> String {
        let clock = ContinuousClock()
        let deadline = clock.now + pollTimeout
        while true {
            try Task.checkCancellation()
            if let text = try await check() { return text }
            guard clock.now < deadline else {
                throw CloudTranscriptionError.networkError("Transcription timed out.")
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    /// Deletes provider-side jobs and uploads whether or not `work` succeeds.
    private func cleaningUp(_ requests: [URLRequest], _ work: () async throws -> String) async throws -> String {
        let result: Result<String, Error>
        do {
            result = .success(try await work())
        } catch {
            result = .failure(error)
        }
        let transport = self.transport
        // A detached task still runs when the transcription itself was cancelled.
        await Task.detached {
            for request in requests { _ = try? await transport(request) }
        }.value
        return try result.get()
    }

    // MARK: - Requests

    private typealias Auth = (field: String, value: String)

    private func bearer(_ request: CloudTranscriptionRequest) -> Auth {
        ("Authorization", "Bearer \(request.apiKey)")
    }

    private func makeRequest(_ url: URL, method: String, auth: Auth, contentType: String? = nil,
                             body: Data? = nil, timeout: TimeInterval = 60) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(auth.value, forHTTPHeaderField: auth.field)
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        request.httpBody = body
        request.timeoutInterval = timeout
        return request
    }

    private func formRequest(_ url: String, _ form: MultipartForm, auth: Auth) -> URLRequest {
        makeRequest(URL(string: url)!, method: "POST", auth: auth, contentType: form.contentType, body: form.finished)
    }

    private func jsonRequest(_ url: String, _ body: [String: Any], auth: Auth) throws -> URLRequest {
        makeRequest(URL(string: url)!, method: "POST", auth: auth, contentType: "application/json",
                    body: try JSONSerialization.data(withJSONObject: body))
    }

    private func getRequest(_ url: String, auth: Auth) -> URLRequest {
        makeRequest(URL(string: url)!, method: "GET", auth: auth, timeout: 30)
    }

    private func deleteRequest(_ url: String, auth: Auth) -> URLRequest {
        makeRequest(URL(string: url)!, method: "DELETE", auth: auth, timeout: 5)
    }

    // MARK: - Responses

    private func textResponse(_ request: URLRequest) async throws -> String {
        struct Response: Decodable { let text: String }
        let response: Response = try await json(request)
        return response.text
    }

    private func json<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data = try await send(request)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw CloudTranscriptionError.decodingError(String(decoding: data.prefix(200), as: UTF8.self))
        }
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request)
        } catch let error as URLError {
            switch error.code {
            case .cancelled:
                throw CancellationError()
            case .notConnectedToInternet, .networkConnectionLost:
                throw CloudTranscriptionError.networkError("No internet connection.")
            case .timedOut:
                throw CloudTranscriptionError.networkError("Request timed out.")
            default:
                throw CloudTranscriptionError.networkError(error.localizedDescription)
            }
        }
        guard let http = response as? HTTPURLResponse else {
            throw CloudTranscriptionError.networkError("Invalid response")
        }
        switch http.statusCode {
        case 200..<300:
            return data
        case 401, 403:
            throw CloudTranscriptionError.unauthorized
        case 402:
            throw CloudTranscriptionError.paymentRequired
        case 429:
            throw CloudTranscriptionError.rateLimited
        case 400 where Self.reportsInvalidKey(data):
            throw CloudTranscriptionError.unauthorized
        default:
            throw CloudTranscriptionError.invalidResponse(http.statusCode)
        }
    }

    /// Some providers answer an invalid API key with HTTP 400.
    private static func reportsInvalidKey(_ data: Data) -> Bool {
        let body = String(decoding: data.prefix(2_000), as: UTF8.self).lowercased()
        return ["invalid_api_key", "api_key_invalid", "incorrect api key", "invalid api key", "api key not valid"]
            .contains { body.contains($0) }
    }
}

// MARK: - Vocabulary

enum CloudVocabulary {
    /// Keeps dictionary terms within a provider's limits.
    static func terms(_ vocabulary: [String], limit: Int = 100, maxLength: Int = 80, maxWords: Int = 10,
                      maxTotalCharacters: Int = 1_500, excluding forbidden: String = "") -> [String] {
        let banned = CharacterSet(charactersIn: forbidden).union(.newlines)
        var result: [String] = []
        var total = 0
        for raw in vocabulary {
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, term.count <= maxLength,
                  term.rangeOfCharacter(from: banned) == nil,
                  term.split(whereSeparator: \.isWhitespace).count <= maxWords else { continue }
            guard result.count < limit, total + term.count <= maxTotalCharacters else { break }
            result.append(term)
            total += term.count
        }
        return result
    }
}

// MARK: - Multipart

struct MultipartForm {
    let boundary = "Boundary-\(UUID().uuidString)"
    private var body = Data()

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    var finished: Data {
        var data = body
        data.append(Data("--\(boundary)--\r\n".utf8))
        return data
    }

    mutating func add(_ name: String, _ value: String) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }

    mutating func addAudio(_ audio: Data, name: String = "file") {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n".utf8))
    }
}
