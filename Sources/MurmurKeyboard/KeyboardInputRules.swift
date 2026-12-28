import Foundation

/// Field-independent typing rules shared by the view model and tests.
enum KeyboardInputRules {
    /// Whether the next letter starts a sentence.
    static func startsSentence(_ context: String) -> Bool {
        guard let last = context.last else { return true }
        if last.isNewline { return true }
        guard last.isWhitespace else { return false }
        var trimmed = context[...]
        while let tail = trimmed.last, tail.isWhitespace, !tail.isNewline { trimmed.removeLast() }
        guard let end = trimmed.last else { return true }
        if end.isNewline { return true }
        while let tail = trimmed.last, "\"')]”’".contains(tail) { trimmed.removeLast() }
        guard let mark = trimmed.last else { return false }
        return mark == "." || mark == "!" || mark == "?" || mark == "…"
    }

    /// A word that is safe to correct: it stands alone and the caret is at its end.
    static func correctableWord(before: String, after: String?) -> String? {
        guard let word = KeyboardTypingPolicy.trailingWord(in: before) else { return nil }
        if let next = after?.first, next.isLetter || next.isNumber || next == "'" || next == "’" {
            return nil
        }
        let prefix = before.dropLast(word.count)
        if let previous = prefix.last {
            guard previous.isWhitespace || "([{\"'“‘—–".contains(previous) else { return nil }
        }
        guard word.first?.isLetter == true else { return nil }
        return word
    }

    /// The word before the one being typed, or the last finished word.
    static func previousWord(before context: String, excluding current: String?) -> String? {
        var head = context[...]
        if let current { head = head.dropLast(current.count) }
        guard head.last == " " else { return nil }
        while head.last == " " { head.removeLast() }
        return KeyboardTypingPolicy.trailingWord(in: String(head.suffix(KeyboardTypingPolicy.maximumWordLength + 2)))
    }

    static func applyCase(of source: String, to replacement: String) -> String {
        if source.count > 1, source == source.uppercased(), source.contains(where: \.isLetter) {
            return replacement.uppercased()
        }
        guard source.first?.isUppercase == true else { return replacement }
        return replacement.prefix(1).uppercased() + String(replacement.dropFirst())
    }
}
