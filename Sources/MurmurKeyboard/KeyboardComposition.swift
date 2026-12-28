import Foundation

/// Where a tap landed relative to the center of the key it hit, in key widths
/// and row heights.
struct KeyboardTap: Equatable, Sendable {
    let letter: UInt8
    let dx: Double
    let dy: Double
}

/// Follows the word being typed, so autocorrection only touches a word the
/// user is writing fresh. A word the caret went back into stays as edited.
struct KeyboardComposition: Sendable {
    private enum State: Equatable, Sendable {
        case idle
        case composing
        case editing
    }

    private var state: State = .idle
    private var text = ""
    /// The text ahead of the word being followed.
    private var anchor = ""
    private var taps: [KeyboardTap?] = []
    /// The spelling a revisited correction replaced.
    private(set) var revisitedOriginal: String?
    private var revisitedAnchor: String?
    private var revisitedReplacement = ""
    /// The word before the latest delete, which a lagging host may still report.
    private var deletedFrom: String?

    var isComposing: Bool { state == .composing }

    mutating func reset() {
        state = .idle
        text = ""
        anchor = ""
        taps = []
        revisitedOriginal = nil
        revisitedAnchor = nil
        revisitedReplacement = ""
        deletedFrom = nil
    }

    /// Records a character typed by the keyboard. `before` is the text before
    /// the caret ahead of the insertion, when it is known.
    mutating func type(_ character: String, tap: KeyboardTap? = nil, before: @autoclosure () -> String? = nil) {
        guard character.count == 1, let c = character.first, Self.isWordCharacter(c) else {
            reset()
            return
        }
        if state == .editing {
            let context = before() ?? ""
            if let last = context.last, Self.isWordCharacter(last) {
                follow(context, last: last)
            } else {
                state = .idle
            }
        }
        if state == .idle {
            let context = before() ?? ""
            if let last = context.last, Self.isWordCharacter(last) {
                state = .editing
                follow(context, last: last)
            } else {
                if let revisitedAnchor, KeyboardCorrectionHistory.anchor(context) != revisitedAnchor {
                    revisitedOriginal = nil
                    self.revisitedAnchor = nil
                    revisitedReplacement = ""
                }
                state = .composing
                text = ""
                anchor = KeyboardCorrectionHistory.anchor(context)
                taps = []
            }
        }
        text.append(c)
        deletedFrom = nil
        if state == .composing { taps.append(tap) }
        if text.count > KeyboardTypingPolicy.maximumWordLength {
            state = .editing
            taps = []
        }
    }

    private mutating func follow(_ context: String, last: Character) {
        text = KeyboardTypingPolicy.trailingWord(in: context) ?? String(last)
        anchor = KeyboardCorrectionHistory.anchor(String(context.dropLast(text.count)))
    }

    /// Takes back a character that a sliding press moved elsewhere.
    mutating func retract(_ character: String) {
        guard state != .idle, text.hasSuffix(character) else { return }
        removeLast()
    }

    /// Records a delete. `before` is the text before the caret ahead of it.
    mutating func delete(before: String) {
        guard let last = before.last else { reset(); return }
        if Self.isWordCharacter(last) {
            if state == .idle || !before.hasSuffix(text) {
                state = .editing
                follow(before, last: last)
                taps = []
            }
            removeLast()
            return
        }
        // Deleting the separator reopens the word before it.
        let rest = String(before.dropLast())
        if isInsideRevisitedReplacement(rest) {
            clearWord()
        } else {
            reset()
        }
        if let word = KeyboardTypingPolicy.trailingWord(in: rest), let last = word.last {
            state = .editing
            follow(rest, last: last)
        }
    }

    /// Whether `text` ends partway through a revisited correction of several
    /// words, such as the first half of "thank you".
    private func isInsideRevisitedReplacement(_ text: String) -> Bool {
        guard let revisitedAnchor, revisitedReplacement.count > 1 else { return false }
        for length in 1..<revisitedReplacement.count {
            let part = revisitedReplacement.prefix(length)
            guard text.hasSuffix(part) else { continue }
            if KeyboardCorrectionHistory.anchor(String(text.dropLast(length))) == revisitedAnchor { return true }
        }
        return false
    }

    private mutating func clearWord() {
        state = .idle
        text = ""
        anchor = ""
        taps = []
        deletedFrom = nil
    }

    private mutating func removeLast() {
        guard !text.isEmpty else { reset(); return }
        let previous = text
        text.removeLast()
        if state == .composing, !taps.isEmpty { taps.removeLast() }
        if text.isEmpty {
            clearWord()
        } else {
            deletedFrom = previous
        }
    }

    /// Notes that the caret is back on a word that was corrected.
    mutating func revisit(original: String, replacement: String = "", anchor: String? = nil) {
        revisitedOriginal = original
        revisitedReplacement = replacement
        revisitedAnchor = anchor
    }

    /// Drops a word the caret has left. Hosts that lag behind report a prefix
    /// of what was typed, which still counts as the same word.
    mutating func observe(before: String) {
        guard state != .idle else { return }
        let word = KeyboardTypingPolicy.trailingWord(in: before) ?? ""
        if word == text {
            deletedFrom = nil
            return
        }
        if word.isEmpty {
            // Only the text ahead of this word can be a host lagging behind it.
            if KeyboardCorrectionHistory.anchor(before) != anchor { reset() }
            return
        }
        if text.hasPrefix(word) || word == deletedFrom { return }
        reset()
    }

    func allowsCorrection(of word: String) -> Bool {
        state == .composing && text == word
    }

    func taps(for word: String) -> [KeyboardTap?]? {
        guard allowsCorrection(of: word), taps.count == word.utf8.count, taps.contains(where: { $0 != nil }) else { return nil }
        return taps
    }

    private static func isWordCharacter(_ c: Character) -> Bool {
        c.isLetter || c == "'" || c == "’"
    }
}

/// Recent corrections in the current field, so going back to one can offer
/// the spelling that was typed.
struct KeyboardCorrectionHistory: Sendable {
    struct Entry: Equatable, Sendable {
        let original: String
        let replacement: String
        let anchor: String
    }

    private(set) var entries: [Entry] = []

    mutating func record(original: String, replacement: String, before: String) {
        let anchor = Self.anchor(before)
        entries.removeAll { $0.anchor == anchor }
        entries.append(Entry(original: original, replacement: replacement, anchor: anchor))
        if entries.count > 24 { entries.removeFirst() }
    }

    /// The correction that ends at the caret.
    func entry(endingAt context: String) -> Entry? {
        entries.last { entry in
            guard context.hasSuffix(entry.replacement) else { return false }
            let head = String(context.dropLast(entry.replacement.count))
            return Self.anchor(head) == entry.anchor
        }
    }

    /// Forgets a correction once a new word is committed in its place.
    mutating func forget(after before: String) {
        let anchor = Self.anchor(before)
        entries.removeAll { $0.anchor == anchor }
    }

    mutating func remove(_ entry: Entry) {
        entries.removeAll { $0 == entry }
    }

    mutating func reset() { entries = [] }

    static func anchor(_ text: String) -> String { String(text.suffix(24)) }
}
