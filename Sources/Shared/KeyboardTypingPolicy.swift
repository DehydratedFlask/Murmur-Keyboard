import CryptoKit
import Foundation

/// Bounded, deterministic typing policy. No platform spell checker or I/O.
struct KeyboardTypingPolicy {
    static let maximumVocabularyEntries = 256
    static let maximumWordLength = 24

    private var vocabulary: [String: String] = [:]
    private var protectedWords: Set<String> = []
    private var protectedSpellings: [String: String] = [:]

    /// Prepare outside touch delivery. First entry wins, so duplicate aliases
    /// have a stable result, and contacts / user spellings remain authoritative.
    init(vocabulary entries: [(input: String, replacement: String)] = []) {
        for entry in entries.prefix(Self.maximumVocabularyEntries) {
            guard Self.isWord(entry.input), Self.isWord(entry.replacement) else { continue }
            let key = entry.input.lowercased()
            if vocabulary[key] == nil { vocabulary[key] = entry.replacement }
            protectedWords.insert(entry.replacement.lowercased())
        }
    }

    /// Keeps the spellings the user's text replacements produce.
    init(protecting words: some Sequence<String>) {
        for word in words where Self.isWord(word) {
            let key = word.lowercased()
            if protectedWords.insert(key).inserted { protectedSpellings[key] = word }
        }
    }

    /// The spelling a replacement produces for this word.
    func protectedSpelling(of word: String) -> String? {
        protectedSpellings[word.lowercased()]
    }

    func correction(for word: String) -> String? {
        guard Self.isWord(word) else { return nil }
        let lower = word.lowercased()
        guard !protectedWords.contains(lower) else { return nil }
        if let replacement = vocabulary[lower], replacement != word {
            return Self.applyCase(of: word, to: replacement)
        }
        if lower == "i" { return word == "I" ? nil : "I" }
        // Preserve camelCase, names and non-ASCII words. There is deliberately
        // no guessed correction for words absent from the prepared mapping.
        guard word.unicodeScalars.allSatisfy(\.isASCII),
              word == word.uppercased() || !word.dropFirst().contains(where: \.isUppercase),
              let replacement = Self.knownCorrections[lower]
        else { return nil }
        return Self.applyCase(of: word, to: replacement)
    }

    /// Whether the user's own vocabulary claims this spelling.
    func isUserWord(_ word: String) -> Bool {
        let lower = word.lowercased()
        return protectedWords.contains(lower) || vocabulary[lower] != nil
    }

    static func trailingWord(in context: String) -> String? {
        // A long token is never corrected; scan at most one more than the cap.
        let letters = context.reversed().prefix(maximumWordLength + 1)
            .prefix { $0.isLetter || $0 == "'" || $0 == "’" }
        guard !letters.isEmpty, letters.count <= maximumWordLength else { return nil }
        return String(letters.reversed())
    }

    private static func isWord(_ word: String) -> Bool {
        !word.isEmpty && word.prefix(maximumWordLength + 1).count <= maximumWordLength &&
            word.allSatisfy { $0.isLetter || $0 == "'" || $0 == "’" }
    }

    private static func applyCase(of source: String, to replacement: String) -> String {
        if source.count > 1, source == source.uppercased() { return replacement.uppercased() }
        guard source.first?.isUppercase == true else { return replacement }
        return replacement.prefix(1).uppercased() + String(replacement.dropFirst())
    }

    private static let knownCorrections: [String: String] = [
        "teh": "the", "hte": "the", "thsi": "this", "tihs": "this",
        "thta": "that", "adn": "and", "nad": "and",
        "jsut": "just", "juts": "just", "waht": "what", "taht": "that",
        "yuo": "you", "yuor": "your",
        "thier": "their", "recieve": "receive",
        "seperate": "separate", "definately": "definitely",
        "occured": "occurred", "untill": "until", "wich": "which",
        "becuase": "because", "beacuse": "because", "alot": "a lot",
        "dont": "don't", "cant": "can't", "wont": "won't", "isnt": "isn't",
        "arent": "aren't", "wasnt": "wasn't", "werent": "weren't",
        "didnt": "didn't", "doesnt": "doesn't", "hadnt": "hadn't",
        "hasnt": "hasn't", "havent": "haven't", "couldnt": "couldn't",
        "wouldnt": "wouldn't", "shouldnt": "shouldn't", "mustnt": "mustn't",
        "ive": "I've", "youre": "you're", "youve": "you've",
        "youll": "you'll", "theyre": "they're", "theyve": "they've",
        "theyll": "they'll", "weve": "we've", "thats": "that's",
        "whats": "what's",
    ]

}

/// Only the latest insertion can be retracted. Overlapping keys must never
/// remove another press's text, even when both keys typed the same character.
struct KeyboardPressCommit: Equatable {
    let token: UUID
    let text: String
    let documentID: UUID

    func canRetract(token: UUID, documentID: UUID, context: String) -> Bool {
        self.token == token && self.documentID == documentID && context.hasSuffix(text)
    }
}

/// Context is held only in memory to validate a delayed candidate; never logged.
struct KeyboardSuggestionContext: Equatable {
    let before: String?
    let after: String?
    let documentID: UUID
    var selectedText: String? = nil
}

extension KeyboardSuggestionContext {
    /// The controller's fallback UUID is shared by every unidentified field.
    /// It is useful for immediate typing, but cannot authorize delayed edits.
    func dictationLocation(missingDocumentID: UUID, hasText: @autoclosure () -> Bool) -> Self? {
        guard documentID != missingDocumentID else { return nil }
        if before?.isEmpty != false && after?.isEmpty != false && hasText() { return nil }
        return self
    }

    /// Never use a word suffix alone to authorize destructive or delayed edits.
    func matchesCaret(_ current: Self?) -> Bool {
        selectedText == nil && self == current
    }
}

/// Survives the app switch even if iOS recreates the keyboard. Store only a
/// session-specific fingerprint, never the field text or document identifier.
struct DictationDestination: Codable {
    let sessionID: String
    private var fingerprint: Data?
    var isValid: Bool { fingerprint != nil }

    init(sessionID: String, origin: KeyboardSuggestionContext?) {
        self.sessionID = sessionID
        fingerprint = Self.fingerprint(sessionID: sessionID, context: origin)
    }

    private static func fingerprint(sessionID: String, context: KeyboardSuggestionContext?) -> Data? {
        guard let context, context.selectedText?.isEmpty != false else { return nil }
        // A host can report either nil or "" at the same empty boundary.
        // Encode separate strings to distinguish a caret move from no change.
        let parts = [sessionID, context.documentID.uuidString, context.before ?? "", context.after ?? ""]
        guard let data = try? JSONEncoder().encode(parts) else { return nil }
        return Data(SHA256.hash(data: data))
    }

    mutating func observe(_ current: KeyboardSuggestionContext?) {
        // UIKit briefly withholds the proxy during app switches. Unknown is
        // not a new destination. Wait for positive proof before inserting.
        guard isValid, let current else { return }
        if fingerprint != Self.fingerprint(sessionID: sessionID, context: current) {
            fingerprint = nil
        }
    }

    mutating func allowsAutomaticInsertion(session: String, current: KeyboardSuggestionContext?, review: Bool) -> Bool {
        guard session == sessionID else { return false }
        if review {
            fingerprint = nil
            return false
        }
        guard let current else { return false }
        observe(current)
        return isValid
    }
}
