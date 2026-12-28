import Foundation

struct KeyboardSuggestion: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// The word exactly as typed.
        case literal
        /// The replacement that committing the word will apply.
        case correction
        case completion
        case nextWord
        /// The spelling an autocorrection replaced.
        case revert
    }

    let text: String
    let kind: Kind
}

/// On-device autocorrection and prediction.
///
/// Exact corrections and the user's own vocabulary win first. Other words are
/// matched against a bundled frequency-weighted lexicon using a keyboard-aware
/// edit distance, where the taps landed, and the word before.
@MainActor
final class KeyboardAutocorrector {
    var policy = KeyboardTypingPolicy() {
        didSet { clearCache() }
    }
    var lexicon: KeyboardLexicon? {
        didSet { clearCache() }
    }
    var bigrams: KeyboardBigrams? {
        didSet { clearCache() }
    }

    private var rejected: [String] = []
    private var rejectedSet: Set<String> = []
    /// Unknown words the user kept typing as they are.
    private var kept: [String: Int] = [:]
    private var names: [String: String] = [:]
    private var sortedNames: [String] = []
    private var replacements: [String: String] = [:]
    private var cache: [String: String?] = [:]
    private var lastCandidates: (key: String, taps: [KeyboardTap?]?, value: [Candidate])?

    static let rejectionLimit = 300

    /// Stops correcting a word the user chose to keep.
    func reject(_ word: String) {
        let lower = word.lowercased()
        guard !lower.isEmpty, rejectedSet.insert(lower).inserted else { return }
        rejected.append(lower)
        if rejected.count > Self.rejectionLimit {
            rejectedSet.remove(rejected.removeFirst())
        }
        clearCache()
    }

    func isRejected(_ word: String) -> Bool { rejectedSet.contains(word.lowercased()) }

    /// Counts a word the user committed unchanged. An unknown word typed this
    /// way more than once is treated as the user's own.
    func remember(_ word: String) {
        let lower = word.lowercased()
        guard lower.count >= 3, let lexicon, !lexicon.contains(lower), !rejectedSet.contains(lower) else { return }
        if kept.count >= 400, kept[lower] == nil { kept.removeAll() }
        kept[lower, default: 0] += 1
        if kept[lower] == 2 { clearCache() }
    }

    /// Takes the user's text replacements and contact names from the system
    /// lexicon.
    func setVocabulary(_ entries: [(input: String, replacement: String)]) {
        names = [:]
        replacements = [:]
        for entry in entries.prefix(Self.vocabularyLimit) {
            let input = entry.input
            let output = entry.replacement
            guard KeyboardTypingPolicy.trailingWord(in: input) == input, !output.isEmpty, output.count <= 200 else { continue }
            let key = input.lowercased()
            // Contact names repeat themselves. A shortcut that only changes
            // case, such as "asap" to "ASAP", is still a replacement.
            if output == input {
                if names[key] == nil { names[key] = output }
            } else if replacements[key] == nil {
                replacements[key] = output
            }
        }
        sortedNames = names.keys.sorted()
        policy = KeyboardTypingPolicy(protecting: replacements.values)
    }

    nonisolated static let vocabularyLimit = 4_000

    private func clearCache() {
        cache.removeAll()
        lastCandidates = nil
    }

    // MARK: - Correction

    func correction(
        for word: String,
        previous: String? = nil,
        sentenceStart: Bool = false,
        taps: [KeyboardTap?]? = nil
    ) -> String? {
        let lower = word.lowercased()
        guard !rejectedSet.contains(lower) else { return nil }
        let key = "\(word)\u{1}\(previous?.lowercased() ?? "")\u{1}\(sentenceStart)"
        if taps == nil, let cached = cache[key] { return cached }
        let result = computeCorrection(
            for: word, lower: lower, previous: previous?.lowercased(), sentenceStart: sentenceStart, taps: taps
        )
        if taps == nil {
            if cache.count >= 256 { cache.removeAll() }
            cache[key] = .some(result)
        }
        return result
    }

    private func computeCorrection(
        for word: String, lower: String, previous: String?, sentenceStart: Bool, taps: [KeyboardTap?]?
    ) -> String? {
        if let replacement = replacements[lower] {
            let cased = KeyboardInputRules.applyCase(of: word, to: replacement)
            return cased == word ? nil : cased
        }
        if let name = names[lower], lower != "i" {
            guard let lexicon else { return nil }
            if let entry = lexicon.entry(for: lower), !lexicon.isCapitalized(at: entry) {
                // Contacts include everyday words, which stay as typed.
                if Self.properNouns[lower] == nil { return nil }
            } else {
                guard word == lower, name != lower, name.first?.isUppercase == true else { return nil }
                return name
            }
        }
        if let spelling = policy.protectedSpelling(of: word) {
            // Protection keeps the spelling, but a lowercase typing of a
            // capitalized one still takes its capitals.
            let cased = lower == "i" ? "I" : Self.properNouns[lower]
            return word == lower && cased == spelling ? spelling : nil
        }
        if let exact = policy.correction(for: word) { return exact }
        guard !policy.isUserWord(word), word.unicodeScalars.allSatisfy(\.isASCII),
              !word.dropFirst().contains(where: \.isUppercase)
        else { return nil }
        if let fixed = Self.contractions[lower] ?? Self.typos[lower] {
            return KeyboardInputRules.applyCase(of: word, to: fixed)
        }
        if word == lower, let cased = Self.properNouns[lower] { return cased }
        guard let lexicon, word.count >= 2, word.count <= KeyboardTypingPolicy.maximumWordLength else { return nil }
        if kept[lower, default: 0] >= 2 { return nil }

        // A capitalized word mid-sentence is likely a name.
        let capitalized = word.first?.isUppercase == true
        if capitalized && !sentenceStart { return nil }
        guard lower.utf8.allSatisfy({ $0 >= 97 && $0 <= 122 }) else { return nil }

        let context = Context(previous: previous, lexicon: lexicon, bigrams: bigrams)
        if let entry = lexicon.entry(for: lower) {
            return realWordCorrection(word: word, lower: lower, entry: entry, context: context, taps: taps, lexicon: lexicon)
        }
        if word.count == 2 {
            return shortCorrection(word: word, lower: lower, context: context, taps: taps, lexicon: lexicon)
        }

        let candidates = rankedCandidates(for: lower, previous: previous, taps: taps, lexicon: lexicon)
        let plausible = candidates.filter { isPlausible($0, length: word.count) }
        if let split = splitCorrection(for: lower, context: context, taps: taps, lexicon: lexicon) {
            let rival = plausible.first
            let droppedPronoun = rival.map { lower == "i" + $0.word || lower == "a" + $0.word } ?? false
            if droppedPronoun || split.score > (rival?.score ?? -.infinity) + 2.5 {
                return KeyboardInputRules.applyCase(of: word, to: split.text)
            }
        }
        guard let best = plausible.first else { return nil }
        if plausible.count > 1, best.score - plausible[1].score < 0.1, best.cost > 1 { return nil }
        return KeyboardInputRules.applyCase(of: word, to: display(best.word))
    }

    private func isPlausible(_ best: Candidate, length: Int) -> Bool {
        guard best.cost <= Self.maximumCost(for: length) + min(best.lift, 2) * 0.1 else { return false }
        let minimumWeight: Int
        switch length {
        case ...3: minimumWeight = 100
        case 4: minimumWeight = 60
        case 5...6: minimumWeight = 45
        default: minimumWeight = 25
        }
        guard Double(best.weight) + best.lift * 14 >= Double(minimumWeight) else { return false }
        // Distant guesses need a common word behind them.
        if best.cost > 1.2, Double(best.weight) + best.lift * 14 < (length >= 8 ? 60 : 95) { return false }
        if best.word.count < 3, length > 3 { return false }
        if best.word.count < 2 { return false }
        return true
    }

    /// Two-letter fragments are corrected only when the word before strongly
    /// expects the result.
    private func shortCorrection(
        word: String, lower: String, context: Context, taps: [KeyboardTap?]?, lexicon: KeyboardLexicon
    ) -> String? {
        guard context.isKnown else { return nil }
        let input = Array(lower.utf8)
        var best: Candidate?
        for (entry, lift) in context.lifts where lift >= 1.5 {
            let length = lexicon.length(at: entry)
            guard length == 3, lexicon.weight(at: entry) >= 120 else { continue }
            let candidate = lexicon.word(at: entry)
            guard !Self.hidden.contains(candidate) else { continue }
            let cost = Self.editCost(from: input, to: Array(candidate.utf8), taps: taps)
            guard cost <= 0.95 else { continue }
            let weight = lexicon.weight(at: entry)
            let score = Double(weight) / 14 + lift - cost * Self.costScale
            if score > (best?.score ?? -.infinity) {
                best = Candidate(word: candidate, cost: cost, weight: weight, lift: lift, score: score)
            }
        }
        return best.map { KeyboardInputRules.applyCase(of: word, to: display($0.word)) }
    }

    /// A real word gives way only to a much likelier neighbor that the taps or
    /// the word before support.
    private func realWordCorrection(
        word: String, lower: String, entry: Int, context: Context, taps: [KeyboardTap?]?, lexicon: KeyboardLexicon
    ) -> String? {
        let weight = lexicon.weight(at: entry)
        guard word.count >= 3, weight < 70, !Self.hidden.contains(lower) else { return nil }
        let ownLift = context.lift(of: entry)
        guard ownLift < 1 else { return nil }
        let candidates = rankedCandidates(for: lower, previous: context.previous, taps: taps, lexicon: lexicon)
        guard let best = candidates.first(where: { $0.cost <= 0.95 }), best.weight >= 120 else { return nil }
        // Inflections such as "nicer" are deliberate.
        guard !lower.hasPrefix(best.word), !best.word.hasPrefix(lower) || best.lift >= 1.5 else { return nil }
        let literal = Double(weight) / 14 + ownLift
        let margin = best.score - literal
        if weight < 30, word.count <= 5, best.weight >= 130 { return KeyboardInputRules.applyCase(of: word, to: display(best.word)) }
        let supported = best.lift >= 1.2 || best.cost <= 0.45
        guard supported, word.count <= 6, margin >= 2.5 else { return nil }
        return KeyboardInputRules.applyCase(of: word, to: display(best.word))
    }

    private static func maximumCost(for length: Int) -> Double {
        switch length {
        case 3: return 1.05
        case 4: return 1.15
        case 5...6: return 1.45
        default: return 1.95
        }
    }

    private static let costScale = 5.0

    private struct Candidate {
        let word: String
        let cost: Double
        let weight: Int
        let lift: Double
        let score: Double
    }

    /// The words expected after the previous one.
    private struct Context {
        let previous: String?
        let lifts: [Int: Double]

        var isKnown: Bool { !lifts.isEmpty }

        init(previous: String?, lexicon: KeyboardLexicon, bigrams: KeyboardBigrams?) {
            self.previous = previous
            var lifts: [Int: Double] = [:]
            if let previous {
                if let bigrams, let entry = lexicon.entry(for: previous) {
                    for follower in bigrams.followers(of: entry) {
                        lifts[Int(follower.entry)] = min(Double(follower.lift) / 14, 4) * 0.8
                    }
                }
                if let table = KeyboardNextWords.table[previous] {
                    for (rank, next) in table.enumerated() {
                        guard let entry = lexicon.entry(for: next.lowercased()) else { continue }
                        lifts[entry] = max(lifts[entry] ?? 0, 2.2 - Double(rank) * 0.3)
                    }
                }
            }
            self.lifts = lifts
        }

        func lift(of entry: Int) -> Double { lifts[entry] ?? 0 }
    }

    private func rankedCandidates(
        for word: String, previous: String?, taps: [KeyboardTap?]?, lexicon: KeyboardLexicon
    ) -> [Candidate] {
        let key = "\(word)\u{1}\(previous ?? "")"
        if let lastCandidates, lastCandidates.key == key, lastCandidates.taps == taps { return lastCandidates.value }
        let value = computeCandidates(for: word, previous: previous, taps: taps, lexicon: lexicon)
        lastCandidates = (key, taps, value)
        return value
    }

    private func computeCandidates(
        for word: String, previous: String?, taps: [KeyboardTap?]?, lexicon: KeyboardLexicon
    ) -> [Candidate] {
        let input = Array(word.utf8)
        guard !input.isEmpty, input.count <= KeyboardTypingPolicy.maximumWordLength else { return [] }
        let context = Context(previous: previous, lexicon: lexicon, bigrams: bigrams)
        var found = Set<Int>()
        Self.forEachNeighbor(of: input) { neighbor in
            if let entry = lexicon.entry(for: neighbor) { found.insert(entry) }
        }
        if input.count >= 5, !found.contains(where: { lexicon.weight(at: $0) >= 90 }) {
            for entry in lexicon.entries(withinTwoEditsOf: input) { found.insert(entry) }
        }
        for (entry, lift) in context.lifts where lift >= 1 && abs(lexicon.length(at: entry) - input.count) <= 1 {
            found.insert(entry)
        }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(found.count)
        for entry in found {
            let candidate = lexicon.word(at: entry)
            guard candidate != word, !Self.hidden.contains(candidate) else { continue }
            let weight = lexicon.weight(at: entry)
            let cost = Self.editCost(from: input, to: Array(candidate.utf8), taps: taps)
            guard cost <= 2.4 else { continue }
            let lift = context.lift(of: entry)
            var score = Double(weight) / 14 + lift - cost * Self.costScale
            if lexicon.isCapitalized(at: entry) { score -= 0.6 }
            candidates.append(Candidate(word: candidate, cost: cost, weight: weight, lift: lift, score: score))
        }
        for key in sortedNames where abs(key.utf8.count - input.count) <= 1 && key.utf8.first == input.first {
            guard key != word, lexicon.entry(for: key) == nil, key.unicodeScalars.allSatisfy(\.isASCII) else { continue }
            let cost = Self.editCost(from: input, to: Array(key.utf8), taps: taps)
            guard cost <= 1 else { continue }
            candidates.append(Candidate(word: key, cost: cost, weight: 100, lift: 0, score: 100 / 14 - cost * Self.costScale))
        }
        candidates.sort { $0.score == $1.score ? $0.word < $1.word : $0.score > $1.score }
        return candidates
    }

    // MARK: - Missed spaces

    /// Two words typed without the space between them, or with a key above the
    /// space bar in its place.
    private func splitCorrection(
        for word: String, context: Context, taps: [KeyboardTap?]?, lexicon: KeyboardLexicon
    ) -> (text: String, score: Double)? {
        let input = Array(word.utf8)
        guard input.count >= 4 else { return nil }
        var best: (text: String, score: Double)?

        func part(_ range: Range<Int>) -> (entry: Int, word: String)? {
            let bytes = Array(input[range])
            guard let entry = lexicon.entry(for: bytes), lexicon.weight(at: entry) >= 100 else { return nil }
            let text = lexicon.word(at: entry)
            guard !Self.hidden.contains(text), !lexicon.isCapitalized(at: entry) else { return nil }
            if bytes.count == 1, text != "a", text != "i" { return nil }
            if bytes.count == 2, lexicon.weight(at: entry) < 140 { return nil }
            return (entry, text)
        }

        func consider(_ cut: Int, skip: Int, cost: Double) {
            guard let left = part(0..<cut), let right = part((cut + skip)..<input.count) else { return }
            let between = pairLift(left, right)
            guard between >= (input.count == 4 ? 1.5 : 0.8) else { return }
            let score = Double(lexicon.weight(at: left.entry)) / 14 + context.lift(of: left.entry)
                + (Double(lexicon.weight(at: right.entry)) / 14 - 8) * 0.5 + between - cost * Self.costScale
            if score > (best?.score ?? -.infinity) {
                best = (display(left.word) + " " + display(right.word), score)
            }
        }

        for cut in 1..<input.count {
            consider(cut, skip: 0, cost: 1.1)
            if cut + 1 < input.count, Self.aboveSpace.contains(input[cut]) {
                let tap = taps?[cut]
                let low = (tap?.dy ?? 0) > 0.2
                consider(cut, skip: 1, cost: low ? 0.8 : 1.2)
            }
        }
        return best
    }

    private func pairLift(_ left: (entry: Int, word: String), _ right: (entry: Int, word: String)) -> Double {
        var lift = 0.0
        if let follower = bigrams?.followers(of: left.entry).first(where: { Int($0.entry) == right.entry }) {
            lift = min(Double(follower.lift) / 14, 4) * 0.8
        }
        if let rank = KeyboardNextWords.table[left.word]?.firstIndex(where: { $0.lowercased() == right.word }) {
            lift = max(lift, 2.2 - Double(rank) * 0.3)
        }
        if left.word == "i", Self.pronounVerbs.contains(right.word) { lift = max(lift, 2) }
        return lift
    }

    private static let pronounVerbs: Set<String> = [
        "am", "was", "have", "had", "want", "need", "know", "think", "love", "like", "will", "would",
        "can", "could", "should", "did", "do", "got", "get", "feel", "hope", "mean", "guess", "saw",
        "see", "went", "go", "miss", "hate", "said", "say", "just", "really", "also", "still",
    ]

    private static let aboveSpace: Set<UInt8> = Set("cvbnm".utf8)

    // MARK: - Suggestions

    func suggestions(
        for word: String,
        previous: String? = nil,
        sentenceStart: Bool = false,
        taps: [KeyboardTap?]? = nil,
        appliesCorrection: Bool = true
    ) -> [KeyboardSuggestion] {
        let lower = word.lowercased()
        let fix = correction(for: word, previous: previous, sentenceStart: sentenceStart, taps: taps)
        var result = [KeyboardSuggestion(text: word, kind: .literal)]
        var seen: Set<String> = [lower]

        func add(_ text: String, _ kind: KeyboardSuggestion.Kind) {
            let key = text.lowercased()
            guard result.count < 3, seen.insert(key).inserted else { return }
            result.append(KeyboardSuggestion(text: text, kind: kind))
        }

        if let fix {
            result.append(KeyboardSuggestion(text: fix, kind: appliesCorrection ? .correction : .completion))
            seen.insert(fix.lowercased())
        }
        guard let lexicon else { return fix == nil ? [] : result }

        let context = Context(previous: previous?.lowercased(), lexicon: lexicon, bigrams: bigrams)
        var completions: [(word: String, score: Double)] = []
        var pooled = Set<Int>()
        for (entry, lift) in context.lifts {
            let completion = lexicon.word(at: entry)
            guard completion.count > lower.count, completion.hasPrefix(lower), !Self.hidden.contains(completion) else { continue }
            pooled.insert(entry)
            completions.append((completion, Double(lexicon.weight(at: entry)) / 14 + lift * 1.3))
        }
        for entry in lexicon.completions(of: lower, limit: 6) where !pooled.contains(entry) {
            let completion = lexicon.word(at: entry)
            guard lexicon.weight(at: entry) >= 60, !Self.hidden.contains(completion) else { continue }
            let penalty = lexicon.isCapitalized(at: entry) ? 0.8 : 0
            completions.append((completion, Double(lexicon.weight(at: entry)) / 14 - penalty))
        }
        for key in namesStarting(with: lower) where lexicon.entry(for: key) == nil {
            completions.append((key, 90 / 14))
        }
        completions.sort { $0.score == $1.score ? $0.word < $1.word : $0.score > $1.score }
        for completion in completions {
            add(KeyboardInputRules.applyCase(of: word, to: display(completion.word)), .completion)
        }
        if result.count < 3, word.count >= 3, word.unicodeScalars.allSatisfy(\.isASCII),
           fix != nil || !lexicon.contains(lower) {
            for candidate in rankedCandidates(for: lower, previous: previous?.lowercased(), taps: taps, lexicon: lexicon).prefix(4)
            where candidate.cost <= 1.2 && candidate.weight >= 90 {
                add(KeyboardInputRules.applyCase(of: word, to: display(candidate.word)), .completion)
            }
        }
        if result.count < 3, let fix {
            for entry in lexicon.completions(of: fix.lowercased(), limit: 3) {
                let completion = lexicon.word(at: entry)
                guard lexicon.weight(at: entry) >= 60, !Self.hidden.contains(completion) else { continue }
                add(KeyboardInputRules.applyCase(of: word, to: display(completion)), .completion)
            }
        }
        return result.count > 1 ? result : []
    }

    /// The bar shown on returning to a corrected word: the typed spelling first.
    func revertSuggestions(original: String, replacement: String, previous: String? = nil) -> [KeyboardSuggestion] {
        var result = [KeyboardSuggestion(text: original, kind: .revert)]
        var seen: Set<String> = [original.lowercased(), replacement.lowercased()]
        func add(_ text: String) {
            guard result.count < 3, seen.insert(text.lowercased()).inserted else { return }
            result.append(KeyboardSuggestion(text: text, kind: .completion))
        }
        for suggestion in suggestions(for: replacement, previous: previous, appliesCorrection: false)
        where suggestion.kind != .literal {
            add(suggestion.text)
        }
        if result.count < 3, let lexicon {
            for source in [original, replacement] where result.count < 3 && source.unicodeScalars.allSatisfy(\.isASCII) {
                for candidate in rankedCandidates(for: source.lowercased(), previous: previous?.lowercased(), taps: nil, lexicon: lexicon).prefix(6)
                where candidate.weight >= 80 {
                    add(KeyboardInputRules.applyCase(of: replacement, to: display(candidate.word)))
                }
            }
            if result.count < 3 {
                let context = Context(previous: previous?.lowercased(), lexicon: lexicon, bigrams: bigrams)
                let initial = replacement.lowercased().first
                let likely = context.lifts
                    .filter { lexicon.word(at: $0.key).first == initial }
                    .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                for (entry, _) in likely.prefix(6) where !Self.hidden.contains(lexicon.word(at: entry)) {
                    add(KeyboardInputRules.applyCase(of: replacement, to: display(lexicon.word(at: entry))))
                }
            }
        }
        if result.count < 3 { result.append(KeyboardSuggestion(text: replacement, kind: .completion)) }
        return result
    }

    private func namesStarting(with prefix: String) -> [String] {
        guard !sortedNames.isEmpty else { return [] }
        var low = 0
        var high = sortedNames.count
        while low < high {
            let middle = (low + high) / 2
            if sortedNames[middle] < prefix { low = middle + 1 } else { high = middle }
        }
        var result: [String] = []
        while low < sortedNames.count, sortedNames[low].hasPrefix(prefix), result.count < 2 {
            if sortedNames[low].count > prefix.count { result.append(sortedNames[low]) }
            low += 1
        }
        return result
    }

    func nextWords(after previous: String?, sentenceStart: Bool) -> [KeyboardSuggestion] {
        var words: [String]
        if sentenceStart {
            words = KeyboardNextWords.sentenceStarters
        } else if let previous = previous?.lowercased() {
            words = KeyboardNextWords.table[previous] ?? []
            if words.isEmpty, let lexicon, let bigrams, let entry = lexicon.entry(for: previous) {
                for follower in bigrams.followers(of: entry) where words.count < 3 {
                    let next = lexicon.word(at: Int(follower.entry))
                    guard lexicon.weight(at: Int(follower.entry)) >= 90, !Self.hidden.contains(next),
                          !lexicon.isCapitalized(at: Int(follower.entry)) || next == "i" else { continue }
                    words.append(display(next))
                }
            }
            if words.isEmpty { words = KeyboardNextWords.fallback }
        } else {
            return []
        }
        return words.prefix(3).map { KeyboardSuggestion(text: $0, kind: .nextWord) }
    }

    func display(_ word: String) -> String {
        if word == "i" || word.hasPrefix("i'") { return "I" + word.dropFirst() }
        if let cased = replacements[word], cased.lowercased() == word { return cased }
        if let cased = Self.properNouns[word] { return cased }
        if let name = names[word], name.first?.isUppercase == true,
           lexicon?.entry(for: word).map({ lexicon?.isCapitalized(at: $0) ?? false }) ?? true {
            return name
        }
        if lexicon?.isCapitalized(word) == true { return word.prefix(1).uppercased() + word.dropFirst() }
        return word
    }

    // MARK: - Edit model

    private static func forEachNeighbor(of word: [UInt8], _ visit: ([UInt8]) -> Void) {
        let n = word.count
        var buffer = word
        for i in 0..<n {
            var deleted = word
            deleted.remove(at: i)
            visit(deleted)
        }
        if n > 1 {
            for i in 0..<(n - 1) where word[i] != word[i + 1] {
                buffer.swapAt(i, i + 1)
                visit(buffer)
                buffer.swapAt(i, i + 1)
            }
        }
        for i in 0..<n {
            let original = buffer[i]
            for letter in alphabet where letter != original {
                buffer[i] = letter
                visit(buffer)
            }
            buffer[i] = original
        }
        var inserted = word
        inserted.append(0)
        for i in 0...n {
            for j in 0..<i { inserted[j] = word[j] }
            for j in i..<n { inserted[j + 1] = word[j] }
            for letter in alphabet {
                inserted[i] = letter
                visit(inserted)
            }
        }
    }

    private static let alphabet = Array("abcdefghijklmnopqrstuvwxyz'".utf8)

    nonisolated static func areAdjacent(_ a: UInt8, _ b: UInt8) -> Bool {
        guard a >= 97, a <= 122, b >= 97, b <= 122 else { return false }
        return adjacencyTable[Int(a - 97)][Int(b - 97)]
    }

    nonisolated private static let positions: [(x: Double, y: Double)] = (0..<26).map {
        KeyboardLayout.letterPositions[UInt8(97 + $0)]!
    }

    nonisolated private static let adjacencyTable: [[Bool]] = {
        var table = [[Bool]](repeating: [Bool](repeating: false, count: 26), count: 26)
        for a in 0..<26 {
            for b in 0..<26 where a != b {
                let p = positions[a]
                let q = positions[b]
                table[a][b] = abs(p.x - q.x) <= 1.01 && abs(p.y - q.y) <= 1.01
            }
        }
        return table
    }()

    /// The cost of reading a tap on `typed` as `target`. A tap near the edge
    /// shared with `target` is cheap; one dead center is dearer.
    nonisolated static func substitutionCost(from typed: UInt8, to target: UInt8, tap: KeyboardTap?) -> Double {
        guard areAdjacent(typed, target) else { return 1.1 }
        guard let tap, tap.letter == typed else { return 0.6 }
        let p = positions[Int(typed - 97)]
        let q = positions[Int(target - 97)]
        let x = p.x + tap.dx
        let y = p.y + tap.dy
        let own = (x - p.x) * (x - p.x) + (y - p.y) * (y - p.y)
        let other = (x - q.x) * (x - q.x) + (y - q.y) * (y - q.y)
        return min(0.85, max(0.3, 0.3 + (other - own) * 0.4))
    }

    /// Weighted Damerau-Levenshtein distance from what was typed to a candidate.
    nonisolated static func editCost(from typed: [UInt8], to target: [UInt8], taps: [KeyboardTap?]? = nil) -> Double {
        let n = typed.count
        let m = target.count
        guard n > 0, m > 0 else { return Double(max(n, m)) }
        let taps = taps?.count == n ? taps : nil
        let width = m + 1
        var table = [Double](repeating: 0, count: (n + 1) * width)

        func removal(_ i: Int) -> Double {
            let c = typed[i]
            if (i > 0 && typed[i - 1] == c) || (i + 1 < n && typed[i + 1] == c) { return 0.6 }
            if (i > 0 && areAdjacent(typed[i - 1], c)) || (i + 1 < n && areAdjacent(typed[i + 1], c)) { return 0.8 }
            return 1
        }
        func insertion(_ j: Int) -> Double {
            let c = target[j]
            if c == 39 { return 0.3 }
            if (j > 0 && target[j - 1] == c) || (j + 1 < m && target[j + 1] == c) { return 0.6 }
            return 0.9
        }

        for i in 1...n { table[i * width] = table[(i - 1) * width] + removal(i - 1) }
        for j in 1...m { table[j] = table[j - 1] + insertion(j - 1) }
        for i in 1...n {
            for j in 1...m {
                let a = typed[i - 1]
                let b = target[j - 1]
                let substitution: Double = a == b ? 0 : substitutionCost(from: a, to: b, tap: taps?[i - 1])
                var value = min(
                    table[(i - 1) * width + j - 1] + substitution,
                    table[(i - 1) * width + j] + removal(i - 1),
                    table[i * width + j - 1] + insertion(j - 1)
                )
                if i > 1, j > 1, a == target[j - 2], typed[i - 2] == b {
                    value = min(value, table[(i - 2) * width + j - 2] + 0.6)
                }
                table[i * width + j] = value
            }
        }
        var cost = table[n * width + m]
        if typed[0] != target[0], !(n > 1 && m > 1 && typed[0] == target[1] && typed[1] == target[0]) {
            if m == n + 1, typed[0] == target[1] {
                cost += 0.15
            } else if n == m + 1, typed[1] == target[0] {
                cost += 0.15
            } else {
                cost += areAdjacent(typed[0], target[0]) ? 0.2 : 0.5
            }
        }
        return cost
    }

    // MARK: - Word tables

    private static let contractions: [String: String] = [
        "im": "I'm", "hes": "he's", "shes": "she's", "whos": "who's",
        "wheres": "where's", "whens": "when's", "whys": "why's", "hows": "how's",
        "theres": "there's", "heres": "here's", "youd": "you'd", "theyd": "they'd",
        "itll": "it'll", "thatll": "that'll", "whatll": "what'll", "aint": "ain't",
        "yall": "y'all", "couldve": "could've", "wouldve": "would've",
        "shouldve": "should've", "mightve": "might've", "mustve": "must've",
        "oclock": "o'clock", "maam": "ma'am", "cmon": "c'mon", "neednt": "needn't",
        "shant": "shan't", "whatre": "what're", "howre": "how're", "whered": "where'd",
        "whatd": "what'd", "howd": "how'd", "whyd": "why'd", "wholl": "who'll",
        "whod": "who'd", "whove": "who've", "whatve": "what've", "thatd": "that'd",
        "itd": "it'd", "thered": "there'd", "therell": "there'll", "thereve": "there've",
    ]

    private static let typos: [String: String] = [
        "wierd": "weird", "wher": "where", "tht": "that", "tme": "time", "yhe": "the",
        "hwo": "how", "tonite": "tonight", "probly": "probably",
        "wut": "what", "wat": "what",
        "helo": "hello", "iam": "I am", "isthat": "is that", "beback": "be back",
        "onmyway": "on my way", "letmeknow": "let me know", "iloveyou": "I love you",
        "accross": "across", "acheive": "achieve", "adress": "address",
        "agressive": "aggressive", "apparantly": "apparently", "arguement": "argument",
        "basicly": "basically", "begining": "beginning", "beleive": "believe",
        "buisness": "business", "calender": "calendar", "catagory": "category",
        "cemetary": "cemetery", "collegue": "colleague", "comming": "coming",
        "commited": "committed", "concious": "conscious", "curiousity": "curiosity",
        "dissapoint": "disappoint", "dissapointed": "disappointed", "embarass": "embarrass",
        "enviroment": "environment", "existance": "existence", "experiance": "experience",
        "familar": "familiar", "finaly": "finally", "foriegn": "foreign",
        "fourty": "forty", "freind": "friend", "goverment": "government",
        "grammer": "grammar", "guarentee": "guarantee", "happend": "happened",
        "harrass": "harass", "immediatly": "immediately", "independant": "independent",
        "knowlege": "knowledge", "liason": "liaison", "libary": "library",
        "maintainance": "maintenance", "millenium": "millennium", "neccessary": "necessary",
        "necesary": "necessary", "noticable": "noticeable", "occassion": "occasion",
        "occurence": "occurrence", "persue": "pursue", "posession": "possession",
        "prefered": "preferred", "priviledge": "privilege", "probaly": "probably",
        "pronounciation": "pronunciation", "publically": "publicly", "recomend": "recommend",
        "refered": "referred", "relevent": "relevant", "religous": "religious",
        "remeber": "remember", "resistence": "resistance", "restaraunt": "restaurant",
        "resturant": "restaurant", "rythm": "rhythm", "scedule": "schedule",
        "sieze": "seize", "similiar": "similar", "sincerly": "sincerely",
        "speach": "speech", "succesful": "successful", "suprise": "surprise",
        "tommorow": "tomorrow", "tommorrow": "tomorrow", "tomorow": "tomorrow",
        "tounge": "tongue", "truely": "truly", "unfortunatly": "unfortunately",
        "usualy": "usually", "vaccum": "vacuum", "wether": "whether", "writting": "writing",
    ]

    private static let properNouns: [String: String] = [
        "monday": "Monday", "tuesday": "Tuesday", "wednesday": "Wednesday",
        "thursday": "Thursday", "friday": "Friday", "saturday": "Saturday", "sunday": "Sunday",
        "january": "January", "february": "February", "april": "April", "june": "June",
        "july": "July", "september": "September", "october": "October",
        "november": "November", "december": "December",
        "english": "English", "iphone": "iPhone", "ipad": "iPad", "ios": "iOS",
        "macos": "macOS", "imessage": "iMessage", "facetime": "FaceTime",
        "youtube": "YouTube", "whatsapp": "WhatsApp", "tiktok": "TikTok",
        "linkedin": "LinkedIn", "paypal": "PayPal", "airpods": "AirPods",
        "chatgpt": "ChatGPT", "macbook": "MacBook", "icloud": "iCloud", "imac": "iMac",
        "github": "GitHub", "xcode": "Xcode", "swiftui": "SwiftUI", "google": "Google", "facebook": "Facebook",
        "instagram": "Instagram", "netflix": "Netflix", "spotify": "Spotify",
        "gmail": "Gmail", "christmas": "Christmas", "halloween": "Halloween",
        "thanksgiving": "Thanksgiving", "america": "America", "american": "American",
        "canada": "Canada", "london": "London", "paris": "Paris", 
        "japan": "Japan", "india": "India", "mexico": "Mexico", "europe": "Europe",
        "spanish": "Spanish", "french": "French", "german": "German", "chinese": "Chinese",
        "japanese": "Japanese", "italian": "Italian", "korean": "Korean",
    ]

    /// Recognized words that are never offered as suggestions.
    private static let hidden: Set<String> = [
        "tit", "tue", "thu", "fri", "feb", "apr", "jun", "jul", "aug", "sep", "sept",
        "oct", "nov", "dec", "auth", "wat", "tat", "hwy", "cal", "ii", "iii", "iv",
        "st", "cd", "co", "de", "re", "pc", "pm", "mm", "la", "al",
        "jk", "fr", "rn", "dm", "dms", "tho", "ya", "omg", "btw", "idk", "tbh", "lmk", "fyi",
        "brb", "nvm", "thx", "pls", "imo", "imho", "irl", "diy", "faq", "eta", "pov", "smh",
        "afk", "ikr", "wyd", "hbu", "ttyl", "lmao", "rofl", "ngl", "ily", "xoxo", "cuz",
        "probs", "def", "imma", "finna", "outta", "lotta", "sorta", "mhm", "uh", "um",
        "xxx", "xx", "api", "apis", "sdk", "sdks", "css", "html", "json", "yaml", "xml", "sql", "http", "https",
        "uri", "func", "var", "const", "bool", "int", "str", "enum", "enums", "struct", "structs", "init",
        "nil", "wip", "mvp", "saas", "kpi", "okr", "roi", "ceo", "cto", "cfo", "vp", "dev", "devs",
        "devops", "npm", "ssh", "vpn", "dns", "ip", "tcp", "udp", "usb", "hdmi", "led", "lcd", "oled",
        "gpu", "cpu", "ram", "ssd", "hdd", "ai", "ml", "llm", "llms", "gpt", "nlp", "ar", "vr", "xr",
        "pdf", "csv", "jpg", "jpeg", "png", "svg", "mp", "wav", "lte", "esim", "imei", "otp", "faq",
        "faqs", "rsvp", "msg", "msgs", "txt", "est", "pst", "cst", "mst", "gmt", "utc", "nft", "nfts",
        "defi", "qa", "pr", "ci", "ui", "ux", "hr", "ps", "sh", "hm", "ow", "oy", "ew", "ho", "ha",
        "jr", "sr", "eh", "aw", "yea",
        "adhd", "gps", "sms", "suv", "dvd", "vip", "bbq", "nyc", "gpa", "mri", "irs", "fbi", "cia",
        "nasa", "nfl", "nba", "mlb", "nhl", "espn", "cnn", "bbc", "omw", "wfh", "pto", "ootd",
        "fomo", "yolo", "bae", "bruh", "rizz", "yeet", "welp", "imdb", "ad", "ex", "ma", "pa", "yo",
        "fuck", "fucking", "fucked", "fucker", "shit", "shitty", "bitch", "bitches",
        "ass", "asshole", "damn", "crap", "dick", "cock", "pussy", "cunt", "bastard",
        "slut", "whore", "piss", "porn", "sex", "sexy", "rape", "raped", "nazi",
        "penis", "vagina", "boobs", "tits", "anal", "anus", "orgasm", "erotic",
        "nude", "naked", "suicide", "kill", "killing", "murder",
    ]
}


enum KeyboardNextWords {
    static let sentenceStarters = ["I", "The", "I'm"]
    static let fallback = ["the", "to", "and"]

    static let table: [String: [String]] = [
        "i": ["am", "have", "think"], "i'm": ["going", "not", "so"], "i'll": ["be", "see", "let"],
        "i've": ["been", "got", "never"], "i'd": ["like", "love", "be"],
        "you": ["are", "can", "have"], "you're": ["welcome", "right", "going"],
        "we": ["are", "can", "have"], "we're": ["going", "here", "not"], "we'll": ["see", "be", "have"],
        "they": ["are", "were", "have"], "they're": ["going", "not", "all"],
        "he": ["is", "was", "has"], "she": ["is", "was", "has"], "he's": ["going", "not", "a"],
        "she's": ["going", "not", "a"], "it": ["is", "was", "will"], "it's": ["a", "not", "been"],
        "this": ["is", "was", "one"], "that": ["is", "was", "I"], "that's": ["a", "great", "what"],
        "there": ["is", "are", "was"], "there's": ["a", "no", "nothing"], "here's": ["the", "a", "my"],
        "what": ["are", "is", "do"], "what's": ["up", "going", "the"], "how": ["are", "is", "much"],
        "how's": ["it", "everything", "your"], "where": ["are", "is", "do"], "where's": ["the", "my", "your"],
        "when": ["are", "is", "you"], "why": ["are", "is", "did"], "who": ["is", "are", "was"],
        "the": ["same", "best", "first"], "a": ["lot", "little", "few"], "an": ["hour", "idea", "email"],
        "to": ["the", "be", "do"], "of": ["the", "my", "course"], "in": ["the", "a", "my"],
        "on": ["the", "my", "your"], "for": ["the", "you", "me"], "at": ["the", "home", "least"],
        "with": ["the", "you", "me"], "from": ["the", "my", "you"], "about": ["it", "the", "that"],
        "and": ["I", "the", "then"], "but": ["I", "it", "the"], "or": ["not", "something", "the"],
        "so": ["I", "much", "many"], "if": ["you", "I", "it"], "because": ["I", "it", "of"],
        "is": ["a", "the", "not"], "are": ["you", "we", "they"], "was": ["a", "just", "going"],
        "were": ["you", "going", "there"], "am": ["I", "going", "not"], "be": ["there", "able", "a"],
        "been": ["a", "so", "trying"], "have": ["a", "to", "you"], "has": ["been", "a", "to"],
        "had": ["a", "to", "the"], "do": ["you", "it", "we"], "does": ["it", "that", "this"],
        "did": ["you", "it", "I"], "don't": ["know", "think", "want"], "doesn't": ["matter", "work", "make"],
        "didn't": ["know", "see", "get"], "can": ["you", "I", "we"], "can't": ["wait", "believe", "find"],
        "could": ["you", "be", "have"], "will": ["be", "you", "do"], "won't": ["be", "let", "take"],
        "would": ["you", "be", "like"], "should": ["be", "I", "we"], "isn't": ["it", "that", "working"],
        "my": ["phone", "friend", "mom"], "your": ["phone", "help", "time"], "our": ["house", "team", "plans"],
        "me": ["know", "a", "to"], "let": ["me", "us", "you"], "let's": ["go", "do", "see"],
        "thank": ["you", "goodness", "them"], "thanks": ["for", "so", "again"],
        "please": ["let", "send", "call"], "sorry": ["for", "about", "I"], "good": ["morning", "night", "luck"],
        "great": ["job", "idea", "to"], "happy": ["birthday", "to", "new"], "hello": ["there", "everyone", "again"],
        "hi": ["there", "everyone", "guys"], "hey": ["there", "guys", "how"],
        "see": ["you", "if", "the"], "love": ["you", "it", "this"], "like": ["to", "that", "this"],
        "want": ["to", "it", "a"], "need": ["to", "a", "some"], "going": ["to", "on", "home"],
        "go": ["to", "back", "home"], "come": ["over", "back", "to"], "get": ["it", "a", "back"],
        "got": ["it", "a", "to"], "make": ["sure", "it", "a"], "take": ["care", "a", "it"],
        "give": ["me", "it", "you"], "tell": ["me", "you", "them"], "call": ["me", "you", "back"],
        "text": ["me", "you", "back"], "send": ["me", "it", "you"], "know": ["what", "if", "how"],
        "think": ["I", "it", "so"], "look": ["at", "for", "like"], "looking": ["forward", "for", "at"],
        "looks": ["like", "good", "great"], "sounds": ["good", "like", "great"], "feel": ["like", "free", "better"],
        "help": ["me", "you", "with"], "hope": ["you", "to", "it"], "try": ["to", "it", "again"], "find": ["out", "it", "a"],
        "talk": ["to", "about", "soon"], "meet": ["you", "up", "at"], "wait": ["for", "a", "until"],
        "just": ["wanted", "got", "a"], "really": ["good", "want", "like"], "very": ["much", "good", "nice"],
        "too": ["much", "late", "many"], "not": ["sure", "going", "a"], "no": ["problem", "worries", "one"],
        "yes": ["I", "please", "it"], "yeah": ["I", "it", "that"], "okay": ["I", "sounds", "thanks"],
        "ok": ["I", "sounds", "thanks"], "sure": ["I", "thing", "you"], "maybe": ["we", "I", "next"],
        "all": ["the", "of", "right"], "some": ["of", "time", "more"], "any": ["time", "questions", "other"],
        "more": ["than", "time", "of"], "lot": ["of", "more", "to"], "lots": ["of", "more", "to"],
        "little": ["bit", "more", "late"], "much": ["more", "better", "as"], "many": ["people", "times", "of"],
        "one": ["of", "more", "day"], "next": ["week", "time", "to"], "last": ["night", "week", "time"],
        "right": ["now", "there", "away"], "back": ["to", "home", "in"], "out": ["of", "there", "to"],
        "up": ["to", "for", "with"], "down": ["the", "to", "there"], "here": ["is", "for", "to"],
        "now": ["I", "that", "and"], "today": ["I", "and", "at"], "tomorrow": ["morning", "night", "at"],
        "tonight": ["at", "and", "for"], "time": ["to", "for", "off"], "way": ["to", "home", "back"],
        "as": ["well", "soon", "a"], "by": ["the", "now", "then"], "into": ["the", "a", "my"],
        "after": ["the", "work", "that"], "before": ["I", "you", "the"], "over": ["the", "there", "here"],
        "same": ["time", "thing", "here"], "other": ["day", "one", "than"], "another": ["one", "day", "time"],
        "new": ["one", "phone", "year"], "best": ["of", "way", "friend"], "nice": ["to", "day", "one"],
        "having": ["a", "fun", "trouble"], "getting": ["ready", "late", "better"],
        "coming": ["home", "back", "to"], "doing": ["well", "good", "today"], "working": ["on", "from", "late"],
        "thinking": ["about", "of", "I"], "waiting": ["for", "on", "to"], "trying": ["to", "my", "it"],
        "wanted": ["to", "it", "a"], "needed": ["to", "a", "some"], "able": ["to", "and", "for"],
        "ready": ["to", "for", "when"], "gonna": ["be", "go", "do"], "wanna": ["go", "come", "do"],
        "gotta": ["go", "get", "be"], "kinda": ["like", "weird", "funny"],
    ]
}
