import Foundation

struct KeyboardSuggestion: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// The word exactly as typed.
        case literal
        /// The replacement that committing the word will apply.
        case correction
        case completion
        case nextWord
    }

    let text: String
    let kind: Kind
}

/// On-device autocorrection and prediction.
///
/// Exact corrections and the user's own vocabulary win first. Unknown words
/// are then matched against a bundled frequency-weighted lexicon using a
/// keyboard-aware edit distance.
@MainActor
final class KeyboardAutocorrector {
    var policy = KeyboardTypingPolicy() {
        didSet { clearCache() }
    }
    var lexicon: KeyboardLexicon? {
        didSet { clearCache() }
    }

    private var rejected: Set<String> = []
    private var cache: [String: String?] = [:]
    private var lastCandidates: (key: String, value: [Candidate])?

    /// Stops correcting a word the user chose to keep.
    func reject(_ word: String) {
        if rejected.count >= 200 { rejected.removeAll() }
        rejected.insert(word.lowercased())
        clearCache()
    }

    private func clearCache() {
        cache.removeAll()
        lastCandidates = nil
    }


    // MARK: - Correction

    func correction(for word: String, previous: String? = nil, sentenceStart: Bool = false) -> String? {
        let lower = word.lowercased()
        guard !rejected.contains(lower) else { return nil }
        let key = "\(word)\u{1}\(previous?.lowercased() ?? "")\u{1}\(sentenceStart)"
        if let cached = cache[key] { return cached }
        let result = computeCorrection(for: word, lower: lower, previous: previous?.lowercased(), sentenceStart: sentenceStart)
        if cache.count >= 256 { cache.removeAll() }
        cache[key] = .some(result)
        return result
    }

    private func computeCorrection(for word: String, lower: String, previous: String?, sentenceStart: Bool) -> String? {
        if let exact = policy.correction(for: word) { return exact }
        guard !policy.isUserWord(word), word.unicodeScalars.allSatisfy(\.isASCII),
              !word.dropFirst().contains(where: \.isUppercase)
        else { return nil }
        if let fixed = Self.contractions[lower] ?? Self.typos[lower] {
            return KeyboardInputRules.applyCase(of: word, to: fixed)
        }
        if word == lower, let cased = Self.properNouns[lower] { return cased }
        guard let lexicon, word.count >= 3, word.count <= KeyboardTypingPolicy.maximumWordLength else { return nil }

        // A capitalized word mid-sentence is likely a name.
        let capitalized = word.first?.isUppercase == true
        if capitalized && !sentenceStart { return nil }
        guard lower.utf8.allSatisfy({ $0 >= 97 && $0 <= 122 }) else { return nil }

        if let entry = lexicon.entry(for: lower) {
            // Only an obscure short word gives way to a very common neighbor.
            guard lexicon.weight(at: entry) < 15, word.count <= 5 else { return nil }
            guard let best = rankedCandidates(for: lower, previous: previous, lexicon: lexicon).first,
                  best.cost <= 0.7, best.weight >= 120 else { return nil }
            return KeyboardInputRules.applyCase(of: word, to: Self.display(best.word))
        }

        let candidates = rankedCandidates(for: lower, previous: previous, lexicon: lexicon)
        guard let best = candidates.first else { return nil }
        guard best.cost <= Self.maximumCost(for: word.count), best.weight >= 50 else { return nil }
        // Distant guesses need a common word behind them.
        if best.cost > 1.2, best.weight < 95 { return nil }
        if word.count <= 3, best.weight < 100 { return nil }
        if best.word.count < 3, word.count > 2 { return nil }
        if candidates.count > 1, best.score - candidates[1].score < 0.1, best.cost > 1 { return nil }
        return KeyboardInputRules.applyCase(of: word, to: Self.display(best.word))
    }

    private static func maximumCost(for length: Int) -> Double {
        switch length {
        case 3: return 0.95
        case 4: return 1.1
        case 5...6: return 1.4
        default: return 1.9
        }
    }

    private struct Candidate {
        let word: String
        let cost: Double
        let weight: Int
        let score: Double
    }

    private func rankedCandidates(for word: String, previous: String?, lexicon: KeyboardLexicon) -> [Candidate] {
        let key = "\(word)\u{1}\(previous ?? "")"
        if let lastCandidates, lastCandidates.key == key { return lastCandidates.value }
        let value = computeCandidates(for: word, previous: previous, lexicon: lexicon)
        lastCandidates = (key, value)
        return value
    }

    private func computeCandidates(for word: String, previous: String?, lexicon: KeyboardLexicon) -> [Candidate] {
        let input = Array(word.utf8)
        var found = Set<Int>()
        Self.forEachNeighbor(of: input) { neighbor in
            if let entry = lexicon.entry(for: neighbor) { found.insert(entry) }
        }
        if input.count >= 5, !found.contains(where: { lexicon.weight(at: $0) >= 90 }) {
            for entry in lexicon.entries(withinTwoEditsOf: input) { found.insert(entry) }
        }

        let followers = previous.flatMap { KeyboardNextWords.table[$0] } ?? []
        var candidates: [Candidate] = []
        candidates.reserveCapacity(found.count)
        for entry in found {
            let candidate = lexicon.word(at: entry)
            guard candidate != word, !Self.hidden.contains(candidate) else { continue }
            let weight = lexicon.weight(at: entry)
            let cost = Self.editCost(from: input, to: Array(candidate.utf8))
            var score = Double(weight) / 14 - cost * 3.2
            if followers.contains(where: { $0.lowercased() == candidate }) { score += 1.5 }
            candidates.append(Candidate(word: candidate, cost: cost, weight: weight, score: score))
        }
        candidates.sort { $0.score == $1.score ? $0.word < $1.word : $0.score > $1.score }
        return candidates
    }

    // MARK: - Suggestions

    func suggestions(for word: String, previous: String? = nil, sentenceStart: Bool = false) -> [KeyboardSuggestion] {
        let lower = word.lowercased()
        let fix = correction(for: word, previous: previous, sentenceStart: sentenceStart)
        var result = [KeyboardSuggestion(text: word, kind: .literal)]
        var seen: Set<String> = [lower]

        func add(_ text: String, _ kind: KeyboardSuggestion.Kind) {
            let key = text.lowercased()
            guard result.count < 3, seen.insert(key).inserted else { return }
            result.append(KeyboardSuggestion(text: text, kind: kind))
        }

        if let fix {
            result.append(KeyboardSuggestion(text: fix, kind: .correction))
            seen.insert(fix.lowercased())
        }
        guard let lexicon else { return fix == nil ? [] : result }

        if let previous = previous?.lowercased(), let followers = KeyboardNextWords.table[previous] {
            for follower in followers where follower.lowercased().hasPrefix(lower) && follower.count > word.count {
                add(KeyboardInputRules.applyCase(of: word, to: follower), .completion)
            }
        }
        for entry in lexicon.completions(of: lower, limit: 6) {
            let completion = lexicon.word(at: entry)
            guard lexicon.weight(at: entry) >= 60, !Self.hidden.contains(completion) else { continue }
            add(KeyboardInputRules.applyCase(of: word, to: Self.display(completion)), .completion)
        }
        if result.count < 3, word.count >= 3, word.unicodeScalars.allSatisfy(\.isASCII),
           fix != nil || !lexicon.contains(lower) {
            for candidate in rankedCandidates(for: lower, previous: previous?.lowercased(), lexicon: lexicon).prefix(4)
            where candidate.cost <= 1.2 && candidate.weight >= 90 {
                add(KeyboardInputRules.applyCase(of: word, to: Self.display(candidate.word)), .completion)
            }
        }
        if result.count < 3, let fix {
            for entry in lexicon.completions(of: fix.lowercased(), limit: 3) {
                let completion = lexicon.word(at: entry)
                guard lexicon.weight(at: entry) >= 60, !Self.hidden.contains(completion) else { continue }
                add(KeyboardInputRules.applyCase(of: word, to: Self.display(completion)), .completion)
            }
        }
        return result.count > 1 ? result : []
    }

    func nextWords(after previous: String?, sentenceStart: Bool) -> [KeyboardSuggestion] {
        let words: [String]
        if sentenceStart {
            words = KeyboardNextWords.sentenceStarters
        } else if let previous = previous?.lowercased() {
            words = KeyboardNextWords.table[previous] ?? KeyboardNextWords.fallback
        } else {
            return []
        }
        return words.prefix(3).map { KeyboardSuggestion(text: $0, kind: .nextWord) }
    }

    static func display(_ word: String) -> String {
        if word == "i" || word.hasPrefix("i'") { return "I" + word.dropFirst() }
        return properNouns[word] ?? word
    }

    // MARK: - Edit model

    private static let alphabet = Array("abcdefghijklmnopqrstuvwxyz'".utf8)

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

    nonisolated static func areAdjacent(_ a: UInt8, _ b: UInt8) -> Bool {
        guard a >= 97, a <= 122, b >= 97, b <= 122 else { return false }
        return adjacencyTable[Int(a - 97)][Int(b - 97)]
    }

    nonisolated private static let adjacencyTable: [[Bool]] = {
        var table = [[Bool]](repeating: [Bool](repeating: false, count: 26), count: 26)
        for a in 0..<26 {
            for b in 0..<26 where a != b {
                let p = KeyboardLayout.letterPositions[UInt8(97 + a)]!
                let q = KeyboardLayout.letterPositions[UInt8(97 + b)]!
                table[a][b] = abs(p.x - q.x) <= 1.01 && abs(p.y - q.y) <= 1.01
            }
        }
        return table
    }()

    /// Weighted Damerau-Levenshtein distance from what was typed to a candidate.
    nonisolated static func editCost(from typed: [UInt8], to target: [UInt8]) -> Double {
        let n = typed.count
        let m = target.count
        guard n > 0, m > 0 else { return Double(max(n, m)) }
        let width = m + 1
        var table = [Double](repeating: 0, count: (n + 1) * width)

        func removal(_ i: Int) -> Double {
            let c = typed[i]
            if (i > 0 && typed[i - 1] == c) || (i + 1 < n && typed[i + 1] == c) { return 0.6 }
            if (i > 0 && areAdjacent(typed[i - 1], c)) || (i + 1 < n && areAdjacent(typed[i + 1], c)) { return 0.85 }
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
                let substitution: Double = a == b ? 0 : (areAdjacent(a, b) ? 0.6 : 1.1)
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
            cost += areAdjacent(typed[0], target[0]) ? 0.4 : 0.8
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
        "fuck", "fucking", "fucked", "fucker", "shit", "shitty", "bitch", "bitches",
        "ass", "asshole", "damn", "crap", "dick", "cock", "pussy", "cunt", "bastard",
        "slut", "whore", "piss", "porn", "sex", "sexy", "rape", "raped", "nazi",
        "penis", "vagina", "boobs", "tits", "anal", "anus", "orgasm", "erotic",
        "nude", "naked", "suicide", "kill", "killing", "murder",
    ]
}

/// Conversational next-word predictions.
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
