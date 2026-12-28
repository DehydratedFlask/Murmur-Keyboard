import Foundation

/// A compact, sorted English word list with frequency weights.
///
/// Words live in one byte buffer so tens of thousands of entries fit in a
/// keyboard extension's memory budget.
final class KeyboardLexicon: Sendable {
    private let bytes: [UInt8]
    private let offsets: [Int32]
    private let weights: [UInt8]
    private let capitals: [Bool]
    /// The most frequent words, grouped by length, for wider searches.
    private let commonByLength: [[CommonEntry]]

    private struct CommonEntry {
        let entry: Int32
        let letters: UInt32
    }

    var count: Int { weights.count }

    init(data: Data) {
        var bytes: [UInt8] = []
        var offsets: [Int32] = [0]
        var weights: [UInt8] = []
        var capitals: [Bool] = []
        capitals.reserveCapacity(data.count / 10)
        bytes.reserveCapacity(data.count)
        offsets.reserveCapacity(data.count / 10)
        weights.reserveCapacity(data.count / 10)

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var index = 0
            let total = raw.count
            while index < total {
                let start = index
                while index < total, raw[index] != 32, raw[index] != 10 { index += 1 }
                guard index < total, raw[index] == 32, index > start else {
                    while index < total, raw[index] != 10 { index += 1 }
                    index += 1
                    continue
                }
                let end = index
                index += 1
                var weight = 0
                while index < total, raw[index] >= 48, raw[index] <= 57 {
                    weight = weight * 10 + Int(raw[index] - 48)
                    index += 1
                }
                let capital = index + 1 < total && raw[index] == 32 && raw[index + 1] == 99
                while index < total, raw[index] != 10 { index += 1 }
                index += 1
                capitals.append(capital)
                bytes.append(contentsOf: raw[start..<end])
                offsets.append(Int32(bytes.count))
                weights.append(UInt8(clamping: weight))
            }
        }
        self.bytes = bytes
        self.offsets = offsets
        self.weights = weights
        self.capitals = capitals

        var grouped = [[CommonEntry]](repeating: [], count: KeyboardTypingPolicy.maximumWordLength + 1)
        for entry in weights.indices where weights[entry] >= Self.commonWeight {
            let start = Int(offsets[entry])
            let end = Int(offsets[entry + 1])
            guard end - start < grouped.count else { continue }
            var letters: UInt32 = 0
            for index in start..<end { letters |= Self.bit(bytes[index]) }
            grouped[end - start].append(CommonEntry(entry: Int32(entry), letters: letters))
        }
        commonByLength = grouped
    }

    static let commonWeight: UInt8 = 75

    private static func bit(_ byte: UInt8) -> UInt32 {
        byte >= 97 && byte <= 122 ? 1 << UInt32(byte - 97) : 1 << 26
    }

    func word(at entry: Int) -> String {
        String(decoding: bytes[Int(offsets[entry])..<Int(offsets[entry + 1])], as: UTF8.self)
    }

    func weight(at entry: Int) -> Int { Int(weights[entry]) }

    /// Whether the word is a name or other proper noun.
    func isCapitalized(at entry: Int) -> Bool { capitals[entry] }

    func isCapitalized(_ word: String) -> Bool { entry(for: word).map(isCapitalized(at:)) ?? false }

    func length(at entry: Int) -> Int { Int(offsets[entry + 1] - offsets[entry]) }

    func entry(for word: String) -> Int? { entry(for: Array(word.utf8)) }

    func entry(for word: [UInt8]) -> Int? {
        let candidate = lowerBound(word)
        guard candidate < count, length(at: candidate) == word.count, hasPrefix(candidate, word) else { return nil }
        return candidate
    }

    func weight(of word: String) -> Int? { entry(for: word).map(weight(at:)) }

    func contains(_ word: String) -> Bool { entry(for: word) != nil }

    /// Common words at most two edits away from `input`.
    func entries(withinTwoEditsOf input: [UInt8]) -> [Int] {
        let n = input.count
        guard n >= 2, n <= KeyboardTypingPolicy.maximumWordLength else { return [] }
        var letters: UInt32 = 0
        for byte in input { letters |= Self.bit(byte) }
        var result: [Int] = []
        let capacity = KeyboardTypingPolicy.maximumWordLength + 1
        withUnsafeTemporaryAllocation(of: Int.self, capacity: capacity * 2) { rows in
            bytes.withUnsafeBufferPointer { storage in
                for length in max(1, n - 2)...min(commonByLength.count - 1, n + 2) {
                    for common in commonByLength[length] {
                        guard (common.letters & ~letters).nonzeroBitCount <= 2,
                              (letters & ~common.letters).nonzeroBitCount <= 2 else { continue }
                        let entry = Int(common.entry)
                        let start = Int(offsets[entry])
                        let first = storage[start]
                        guard first == input[0] || first == input[1]
                                || KeyboardAutocorrector.areAdjacent(first, input[0]) else { continue }
                        var previous = 0
                        var current = capacity
                        for j in 0...length { rows[j] = j }
                        var viable = true
                        for i in 1...n {
                            rows[current] = i
                            var rowMinimum = i
                            let a = input[i - 1]
                            for j in 1...length {
                                let substitution = rows[previous + j - 1] + (a == storage[start + j - 1] ? 0 : 1)
                                let value = min(substitution, rows[previous + j] + 1, rows[current + j - 1] + 1)
                                rows[current + j] = value
                                if value < rowMinimum { rowMinimum = value }
                            }
                            if rowMinimum > 2 { viable = false; break }
                            swap(&previous, &current)
                        }
                        if viable, rows[previous + length] <= 2 { result.append(entry) }
                    }
                }
            }
        }
        return result
    }

    /// The most frequent words that extend `prefix`.
    func completions(of prefix: String, limit: Int) -> [Int] {
        let key = Array(prefix.utf8)
        guard !key.isEmpty, limit > 0 else { return [] }
        var best: [Int] = []
        var entry = lowerBound(key)
        while entry < count, hasPrefix(entry, key) {
            if length(at: entry) > key.count {
                let value = weights[entry]
                if best.count < limit || value > weights[best[best.count - 1]] {
                    let slot = best.firstIndex { weights[$0] < value } ?? best.count
                    best.insert(entry, at: slot)
                    if best.count > limit { best.removeLast() }
                }
            }
            entry += 1
        }
        return best
    }

    private func hasPrefix(_ entry: Int, _ prefix: [UInt8]) -> Bool {
        let start = Int(offsets[entry])
        guard Int(offsets[entry + 1]) - start >= prefix.count else { return false }
        for index in prefix.indices where bytes[start + index] != prefix[index] { return false }
        return true
    }

    private func lowerBound(_ key: [UInt8]) -> Int {
        var low = 0
        var high = count
        while low < high {
            let middle = (low + high) / 2
            if precedes(middle, key) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private func precedes(_ entry: Int, _ key: [UInt8]) -> Bool {
        let start = Int(offsets[entry])
        let size = Int(offsets[entry + 1]) - start
        let shared = min(size, key.count)
        var index = 0
        while index < shared {
            let left = bytes[start + index]
            let right = key[index]
            if left != right { return left < right }
            index += 1
        }
        return size < key.count
    }
}
