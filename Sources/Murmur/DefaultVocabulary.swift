import Foundation
import NaturalLanguage

/// Built-in corrections for common misrecognitions of AI, tech, internet and
/// slang terms. The entries live in `DefaultVocabulary.json` and are never
/// stored with, or shown beside, the user's personal dictionary.
struct DefaultVocabulary: Sendable {
    struct File: Decodable, Sendable {
        let contexts: [String: [String]]
        let entries: [Entry]
        let casual: [CasualForm]
    }

    struct Entry: Decodable, Sendable {
        let term: String
        let category: String
        /// Misrecognitions that are always corrected.
        var heard: [String]? = nil
        /// When set, the term's own spelling is only applied in these contexts.
        var context: [String]? = nil
        /// Contexts in which the term is left as heard.
        var avoid: [String]? = nil
        /// When either is set, a context cue also needs one of these neighbors.
        var precededBy: [String]? = nil
        var followedBy: [String]? = nil
        var ambiguous: [Ambiguous]? = nil
        /// How a following version number is joined to the term.
        var version: VersionStyle? = nil
    }

    struct Ambiguous: Decodable, Sendable {
        let heard: [String]
        let context: [String]
        var avoid: [String]? = nil
        /// A following version number is enough evidence on its own.
        var versioned: Bool? = nil
        var precededBy: [String]? = nil
        var followedBy: [String]? = nil
    }

    enum VersionStyle: String, Decodable, Sendable {
        case hyphen
        case decimalAttached
    }

    struct CasualForm: Decodable, Sendable {
        let casual: String
        let formal: String
    }

    private struct Pattern: Sendable {
        let tokens: [String]
        let entry: Int
        let context: [String]
        let avoid: [String]
        let versioned: Bool
        let dotted: Bool
        /// Offsets of tokens joined to the previous one by an apostrophe, as in "what's app".
        let contractions: Set<Int>
        let precededBy: Set<String>
        let followedBy: Set<String>

        var isAmbiguous: Bool { !context.isEmpty || !avoid.isEmpty }
    }

    struct Token {
        let range: Range<String.Index>
        let key: String
        /// Whether only spaces or a hyphen separate this token from the previous one.
        let joinsPrevious: Bool
        let followsDot: Bool
        /// The detached "s" of a possessive or contraction.
        let followsApostrophe: Bool
        let sentence: Int
    }

    struct Result: Sendable {
        let text: String
        /// Default terms found in this transcript, for the formatter prompt.
        let candidates: [String]
        var changed = false
    }

    static let shared: DefaultVocabulary = {
        guard let url = Bundle.main.url(forResource: "DefaultVocabulary", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let vocabulary = try? DefaultVocabulary(data: data) else {
            return DefaultVocabulary(file: File(contexts: [:], entries: [], casual: []))
        }
        return vocabulary
    }()

    static let maximumPromptCandidates = 6
    private static let contextRadius = 10

    let file: File
    private let index: [String: [Pattern]]
    private let termKeys: [String]
    private let cues: [String: Set<String>]
    private let phraseCues: [String: [(tokens: [String], context: String)]]

    init(data: Data) throws {
        self.init(file: try JSONDecoder().decode(File.self, from: data))
    }

    init(file: File) {
        self.file = file
        self.termKeys = file.entries.map { Self.compact($0.term) }
        var index: [String: [Pattern]] = [:]
        for (number, entry) in file.entries.enumerated() {
            var seen = Set<[String]>()
            func add(_ form: String, context: [String], avoid: [String], versioned: Bool,
                     precededBy: [String]? = nil, followedBy: [String]? = nil) {
                let parts = Self.tokenize(form)
                let tokens = parts.map(\.key)
                guard let first = tokens.first, seen.insert(tokens).inserted else { return }
                index[first, default: []].append(Pattern(
                    tokens: tokens, entry: number, context: context, avoid: avoid, versioned: versioned,
                    dotted: entry.term.contains(".") || (tokens.count > 1 && tokens.allSatisfy { $0.count == 1 }),
                    contractions: Set(parts.indices.filter { parts[$0].followsApostrophe }),
                    precededBy: Set((precededBy ?? []).map { $0.lowercased() }),
                    followedBy: Set((followedBy ?? []).map { $0.lowercased() })
                ))
            }
            add(entry.term, context: entry.context ?? [], avoid: entry.avoid ?? [], versioned: entry.version != nil,
                precededBy: entry.precededBy, followedBy: entry.followedBy)
            for form in entry.heard ?? [] { add(form, context: [], avoid: [], versioned: false) }
            for rule in entry.ambiguous ?? [] {
                for form in rule.heard {
                    add(form, context: rule.context, avoid: rule.avoid ?? entry.avoid ?? [], versioned: rule.versioned ?? false,
                        precededBy: rule.precededBy, followedBy: rule.followedBy)
                }
            }
        }
        self.index = index.mapValues { $0.sorted { $0.tokens.count > $1.tokens.count } }

        var cues: [String: Set<String>] = [:]
        var phraseCues: [String: [(tokens: [String], context: String)]] = [:]
        for (name, words) in file.contexts {
            for word in words {
                let tokens = Self.keys(word)
                guard let first = tokens.first else { continue }
                if tokens.count == 1 { cues[first, default: []].insert(name) }
                else { phraseCues[first, default: []].append((tokens, name)) }
            }
        }
        self.cues = cues
        self.phraseCues = phraseCues
    }

    // MARK: - Applying

    func apply(to text: String, dictionary: [PersonalDictionaryEntry], languageCode: String? = nil) -> Result {
        guard !index.isEmpty, !text.isEmpty else { return Result(text: text, candidates: []) }
        if let languageCode, !languageCode.lowercased().hasPrefix("en") {
            return Result(text: text, candidates: [])
        }
        let tokens = Self.tokenize(text)
        guard tokens.contains(where: { index[$0.key] != nil || Self.attachedVersion($0.key, in: index) != nil }) else {
            return Result(text: text, candidates: [])
        }

        struct Match {
            let start: Int
            let count: Int
            let pattern: Pattern
            let attached: String?
        }
        var matches: [Match] = []
        var position = 0
        while position < tokens.count {
            let key = tokens[position].key
            if let pattern = index[key]?.first(where: {
                Self.matches($0.tokens, tokens, at: position, dotted: $0.dotted, contractions: $0.contractions)
            }) {
                matches.append(Match(start: position, count: pattern.tokens.count, pattern: pattern, attached: nil))
                position += pattern.tokens.count
                continue
            }
            if let (pattern, suffix) = Self.attachedVersion(key, in: index), file.entries[pattern.entry].version != nil {
                matches.append(Match(start: position, count: 1, pattern: pattern, attached: suffix))
            }
            position += 1
        }
        guard !matches.isEmpty else { return Result(text: text, candidates: []) }
        if languageCode == nil, !Self.looksEnglish(text) { return Result(text: text, candidates: []) }
        let user = UserOverrides(dictionary)

        var contextMap: [Int: Set<String>] = [:]
        if matches.contains(where: \.pattern.isAmbiguous) {
            for (i, token) in tokens.enumerated() {
                if let found = cues[token.key] { contextMap[i, default: []].formUnion(found) }
                for cue in phraseCues[token.key] ?? [] where Self.matches(cue.tokens, tokens, at: i) {
                    for offset in 0..<cue.tokens.count { contextMap[i + offset, default: []].insert(cue.context) }
                }
            }
            for match in matches where !match.pattern.isAmbiguous {
                contextMap[match.start, default: []].insert(file.entries[match.pattern.entry].category)
            }
        }

        var output = ""
        output.reserveCapacity(text.utf8.count)
        var cursor = text.startIndex
        var candidates: [String] = []

        for match in matches {
            let entry = file.entries[match.pattern.entry]
            let end = match.start + match.count
            let heard = match.pattern.tokens.joined()
            let termKey = termKeys[match.pattern.entry]
            let override = user.spelling(for: termKey)
            if user.claimsAlias(heard) { continue }
            if heard != termKey, user.spelling(for: heard) != nil { continue }

            var version: String? = match.attached
            var consumed = end
            var spelled = false
            if version == nil, entry.version != nil, end < tokens.count, tokens[end].joinsPrevious,
               end + 1 == tokens.count || !Self.quantityUnits.contains(tokens[end + 1].key) {
                let next = tokens[end].key
                if Self.isVersion(next) {
                    version = String(text[tokens[end].range])
                    consumed = end + 1
                } else if let digit = Self.spelledVersions[next] {
                    version = digit
                    consumed = end + 1
                    spelled = true
                }
            }

            if match.pattern.isAmbiguous {
                guard supports(match.pattern, start: match.start, end: end, tokens: tokens,
                               contextMap: contextMap, hasVersion: version != nil && !spelled) else { continue }
            }

            let range = tokens[match.start].range.lowerBound..<tokens[consumed - 1].range.upperBound
            if user.protects(tokens: tokens, start: match.start, end: consumed, except: termKey) { continue }

            let term = override ?? entry.term
            var replacement = term
            if let version, let style = entry.version {
                switch style {
                case .hyphen: replacement += "-" + version
                case .decimalAttached: replacement += (version.contains(".") ? "" : " ") + version
                }
            }
            let original = text[range]
            if override == nil, term.first?.isLowercase == true, !term.contains(where: \.isUppercase),
               original.first?.isUppercase == true, isSentenceStart(match.start, tokens: tokens) {
                replacement = replacement.prefix(1).uppercased() + replacement.dropFirst()
            }
            output += text[cursor..<range.lowerBound]
            output += replacement
            cursor = range.upperBound
            if override == nil, candidates.count < Self.maximumPromptCandidates, !candidates.contains(term) {
                candidates.append(term)
            }
        }
        output += text[cursor...]
        return Result(text: output, candidates: candidates, changed: cursor != text.startIndex)
    }

    private func isSentenceStart(_ i: Int, tokens: [Token]) -> Bool {
        i == 0 || tokens[i - 1].sentence != tokens[i].sentence
    }

    private func supports(_ pattern: Pattern, start: Int, end: Int, tokens: [Token],
                          contextMap: [Int: Set<String>], hasVersion: Bool) -> Bool {
        let sentence = tokens[start].sentence
        let lower = max(0, start - Self.contextRadius)
        let upper = min(tokens.count, end + Self.contextRadius)
        var positive = 0
        var negative = 0
        for i in lower..<upper where (i < start || i >= end) && tokens[i].sentence == sentence {
            guard let found = contextMap[i] else { continue }
            if pattern.context.contains(where: found.contains) { positive += 1 }
            if pattern.avoid.contains(where: found.contains) { negative += 1 }
        }
        if negative > 0 { return false }
        if pattern.context.isEmpty || (pattern.versioned && hasVersion) { return true }
        guard positive > 0 else { return false }
        if pattern.precededBy.isEmpty && pattern.followedBy.isEmpty { return true }
        let before = start > 0 && tokens[start].joinsPrevious && pattern.precededBy.contains(tokens[start - 1].key)
        let after = end < tokens.count && tokens[end].joinsPrevious && pattern.followedBy.contains(tokens[end].key)
        return before || after
    }

    // MARK: - Casual speech

    /// Keeps spoken casual forms in conversational styles and writes them out in formal ones.
    func applyCasualSpeech(to text: String, source: String, surface: DictationSurface,
                           dictionary: [PersonalDictionaryEntry]) -> String {
        let present = Set(Self.keys(source)).union(text == source ? [] : Self.keys(text))
        let forms = file.casual.filter { present.contains($0.casual.lowercased()) }
        guard !forms.isEmpty else { return text }
        let user = UserOverrides(dictionary)
        var result = text
        for form in forms {
            let casual = form.casual.lowercased()
            if let mine = user.spelling(for: Self.compact(casual)), !user.claimsAlias(Self.compact(casual)),
               user.spelling(for: Self.compact(form.formal)) == nil, surface != .verbatim {
                // A user entry keeps its casual spelling even when the formatter expands it.
                let spoken = Self.count(casual, in: source)
                let kept = Self.count(casual, in: result)
                if spoken > kept, Self.count(form.formal, in: source) == 0,
                   Self.count(form.formal, in: result) >= spoken - kept {
                    result = Self.replaceWord(form.formal, with: mine, in: result, limit: spoken - kept)
                }
                continue
            }
            if user.claimsAlias(Self.compact(casual)) || user.spelling(for: Self.compact(casual)) != nil
                || user.spelling(for: Self.compact(form.formal)) != nil { continue }
            switch surface {
            case .email:
                if casual == "gotta" {
                    result = result.replacingOccurrences(
                        of: #"(?i)(\b(?:have|has|had)|['’]ve)\s+gotta\b"#, with: "$1 got to", options: .regularExpression)
                }
                result = Self.replaceWord(casual, with: form.formal, in: result)
            case .automatic, .general, .chat, .notes, .search, .coding:
                let spoken = Self.count(casual, in: source)
                let kept = Self.count(casual, in: result)
                guard spoken > kept else { continue }
                let formalBefore = Self.count(form.formal, in: source)
                let formalAfter = Self.count(form.formal, in: result)
                // Only undo an expansion the formatter introduced.
                guard formalAfter - formalBefore >= spoken - kept, formalBefore == 0 else { continue }
                result = Self.replaceWord(form.formal, with: form.casual, in: result, limit: spoken - kept)
            case .verbatim:
                break
            }
        }
        return result
    }

    // MARK: - Tokens

    static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var i = text.startIndex
        var previousEnd = text.startIndex
        var sentence = 0
        while i < text.endIndex {
            guard text[i].isLetter || text[i].isNumber else {
                i = text.index(after: i)
                continue
            }
            let start = i
            var end = text.index(after: i)
            while end < text.endIndex {
                let c = text[end]
                if c.isLetter || c.isNumber {
                    end = text.index(after: end)
                    continue
                }
                let next = text.index(after: end)
                if (c == "'" || c == "’"), next < text.endIndex, text[next].isLetter {
                    // Keep possessives outside the token so "OpenAI's" still matches.
                    let after = text.index(after: next)
                    if text[next] == "s" || text[next] == "S", after == text.endIndex || !text[after].isLetter { break }
                    end = next
                    continue
                }
                if c == ".", next < text.endIndex, text[next].isNumber, text[text.index(before: end)].isNumber {
                    end = next
                    continue
                }
                break
            }
            let gap = text[previousEnd..<start]
            if !tokens.isEmpty, gap.contains(where: { ".!?\n".contains($0) }) { sentence += 1 }
            let joins = !tokens.isEmpty && (gap == "-" || (!gap.isEmpty && gap.allSatisfy { $0 == " " || $0 == "\u{00A0}" }))
            let followsDot = !tokens.isEmpty && (gap == "." || gap == ". ")
            let key = normalize(text[start..<end])
            let followsApostrophe = !tokens.isEmpty && key == "s" && (gap == "'" || gap == "’")
            tokens.append(Token(range: start..<end, key: key, joinsPrevious: joins, followsDot: followsDot,
                                followsApostrophe: followsApostrophe, sentence: sentence))
            previousEnd = end
            i = end
        }
        return tokens
    }

    private static func normalize(_ word: Substring) -> String {
        let lower = word.lowercased()
        return lower.contains("’") ? lower.replacingOccurrences(of: "’", with: "'") : lower
    }

    static func keys(_ form: String) -> [String] { tokenize(form).map(\.key) }

    static func compact(_ form: String) -> String { keys(form).joined() }

    private static func matches(_ pattern: [String], _ tokens: [Token], at start: Int, dotted: Bool = false,
                                contractions: Set<Int> = []) -> Bool {
        guard start + pattern.count <= tokens.count else { return false }
        for offset in 1..<max(1, pattern.count) {
            let token = tokens[start + offset]
            guard token.key == pattern[offset] else { return false }
            let joined = contractions.contains(offset)
                ? token.followsApostrophe
                : token.joinsPrevious || (dotted && token.followsDot)
            guard joined else { return false }
        }
        return true
    }

    private static let spelledVersions = [
        "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9",
    ]

    private static let quantityUnits: Set<String> = [
        "years", "year", "months", "weeks", "days", "hours", "minutes", "seconds", "times", "people",
        "percent", "dollars", "o'clock", "am", "pm", "miles", "feet", "kids", "children",
        "hundred", "thousand", "million", "billion", "trillion", "dozen",
    ]

    private static func isVersion(_ key: String) -> Bool {
        guard let first = key.first, first.isNumber, key.count <= 6 else { return false }
        return key.allSatisfy { $0.isNumber || $0 == "." || $0 == "o" || $0 == "b" }
    }

    private static func attachedVersion(_ key: String, in index: [String: [Pattern]]) -> (Pattern, String)? {
        guard let first = key.first, first.isLetter, let last = key.last, last.isNumber,
              let split = key.firstIndex(where: \.isNumber) else { return nil }
        let head = String(key[..<split])
        let tail = String(key[split...])
        guard isVersion(tail), let pattern = index[head]?.first(where: { $0.tokens.count == 1 }) else { return nil }
        return (pattern, tail)
    }

    /// Used only when the dictation language was auto-detected.
    private static func looksEnglish(_ text: String) -> Bool {
        var accented = false
        for scalar in text.unicodeScalars where !scalar.isASCII && CharacterSet.letters.contains(scalar) {
            guard isLatin(scalar) else { return false }
            accented = true
        }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 3)
        guard let top = hypotheses.max(by: { $0.value < $1.value }) else { return !accented }
        // Accented names and loanwords are fine once the text reads as English.
        return top.key == .english || (!accented && top.value < 0.6)
    }

    private static func isLatin(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00AA, 0x00BA, 0x00C0...0x024F, 0x0300...0x036F, 0x1E00...0x1EFF, 0x2C60...0x2C7F, 0xA720...0xA7FF, 0xFB00...0xFB06:
            return true
        default:
            return false
        }
    }

    private static func wordPattern(_ word: String) -> String {
        "(?i)(?<![\\p{L}\\p{N}'])\(NSRegularExpression.escapedPattern(for: word))(?![\\p{L}\\p{N}'])"
    }

    private static func count(_ word: String, in text: String) -> Int {
        guard let regex = try? NSRegularExpression(pattern: wordPattern(word)) else { return 0 }
        return regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func replaceWord(_ word: String, with replacement: String, in text: String, limit: Int = .max) -> String {
        guard let regex = try? NSRegularExpression(pattern: wordPattern(word)) else { return text }
        let found = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).prefix(limit)
        var result = text
        for match in found.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let original = result[range]
            let value = original.first?.isUppercase == true
                ? replacement.prefix(1).uppercased() + replacement.dropFirst()
                : replacement
            result.replaceSubrange(range, with: value)
        }
        return result
    }

    private struct UserOverrides {
        private var spellings: [String: String] = [:]
        private var claimed = Set<String>()
        private var phrases: [[String]] = []

        init(_ dictionary: [PersonalDictionaryEntry]) {
            for entry in dictionary where entry.isEnabled {
                let key = DefaultVocabulary.compact(entry.phrase)
                guard !key.isEmpty else { continue }
                spellings[key] = entry.phrase
                phrases.append(DefaultVocabulary.keys(entry.phrase))
                for alias in entry.spokenAliases { claimed.insert(DefaultVocabulary.compact(alias)) }
            }
        }

        func spelling(for key: String) -> String? { spellings[key] }

        func claimsAlias(_ key: String) -> Bool { claimed.contains(key) }

        /// Whether another user phrase overlaps the matched words.
        func protects(tokens: [Token], start: Int, end: Int, except termKey: String) -> Bool {
            for phrase in phrases where phrase.joined() != termKey {
                let from = max(0, start - phrase.count + 1)
                for i in from..<end where i + phrase.count <= tokens.count {
                    if (0..<phrase.count).allSatisfy({ tokens[i + $0].key == phrase[$0] }) { return true }
                }
            }
            return false
        }
    }
}
