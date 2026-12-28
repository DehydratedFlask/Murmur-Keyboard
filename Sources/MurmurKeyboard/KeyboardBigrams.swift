import Foundation

/// How strongly one word predicts the next, as a lift over that word's
/// overall frequency. Each line reads `word:next=lift next=lift`, likeliest
/// first, and is resolved to lexicon entries once at load.
final class KeyboardBigrams: Sendable {
    struct Follower: Sendable {
        let entry: Int32
        let lift: UInt8
    }

    private let contexts: [Int32]
    private let starts: [Int32]
    private let followers: [Follower]

    var count: Int { followers.count }

    init(data: Data, lexicon: KeyboardLexicon) {
        var groups: [(context: Int32, followers: [Follower])] = []
        var total = 0
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var index = 0
            let end = raw.count
            var word: [UInt8] = []
            word.reserveCapacity(KeyboardTypingPolicy.maximumWordLength)

            func readWord(until stops: (UInt8) -> Bool) {
                word.removeAll(keepingCapacity: true)
                while index < end, !stops(raw[index]) {
                    word.append(raw[index])
                    index += 1
                }
            }

            while index < end {
                readWord { $0 == 58 || $0 == 10 }
                guard index < end, raw[index] == 58 else { index += 1; continue }
                let context = lexicon.entry(for: word)
                index += 1
                var list: [Follower] = []
                while index < end, raw[index] != 10 {
                    readWord { $0 == 61 || $0 == 10 }
                    guard index < end, raw[index] == 61 else { break }
                    let next = lexicon.entry(for: word)
                    index += 1
                    var lift = 0
                    while index < end, raw[index] >= 48, raw[index] <= 57 {
                        lift = lift * 10 + Int(raw[index] - 48)
                        index += 1
                    }
                    if index < end, raw[index] == 32 { index += 1 }
                    if let next { list.append(Follower(entry: Int32(next), lift: UInt8(clamping: lift))) }
                }
                index += 1
                if let context, !list.isEmpty {
                    groups.append((Int32(context), list))
                    total += list.count
                }
            }
        }
        groups.sort { $0.context < $1.context }
        var contexts: [Int32] = []
        var starts: [Int32] = [0]
        var followers: [Follower] = []
        contexts.reserveCapacity(groups.count)
        starts.reserveCapacity(groups.count + 1)
        followers.reserveCapacity(total)
        for group in groups {
            contexts.append(group.context)
            followers.append(contentsOf: group.followers)
            starts.append(Int32(followers.count))
        }
        self.contexts = contexts
        self.starts = starts
        self.followers = followers
    }

    func followers(of context: Int) -> ArraySlice<Follower> {
        var low = 0
        var high = contexts.count
        let key = Int32(context)
        while low < high {
            let middle = (low + high) / 2
            if contexts[middle] < key { low = middle + 1 } else { high = middle }
        }
        guard low < contexts.count, contexts[low] == key else { return [] }
        return followers[Int(starts[low])..<Int(starts[low + 1])]
    }
}
