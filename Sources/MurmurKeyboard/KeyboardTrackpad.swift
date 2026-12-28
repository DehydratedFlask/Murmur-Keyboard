import CoreGraphics
import Foundation

/// Turns finger movement on the held space bar into cursor movement.
///
/// The proxy's context can lag behind `adjustTextPosition`, so the session
/// keeps its own copy of the surrounding text and moves through that copy.
/// Hosts often expose only the current paragraph, so leaving the known text
/// steps one character past its edge and waits for the host to reveal more.
struct KeyboardTrackpadSession {
    static let pointsPerCharacter: CGFloat = 7
    static let pointsPerLine: CGFloat = 24

    enum Crossing: Equatable {
        case character(forward: Bool)
        case line(forward: Bool, column: Int)
    }

    private var text: [Character]
    private var caret: Int
    private let charactersPerLine: Int
    private var lastPoint: CGPoint
    private var lastTime: TimeInterval
    private var horizontal: CGFloat = 0
    private var vertical: CGFloat = 0
    private var preferredColumn: Int?
    private var atDocumentStart = false
    private var atDocumentEnd = false
    private(set) var crossing: Crossing?

    init(before: String, after: String, origin: CGPoint, time: TimeInterval, charactersPerLine: Int) {
        let (head, tail) = Self.paragraph(before: before, after: after)
        text = head + tail
        caret = head.count
        lastPoint = origin
        lastTime = time
        self.charactersPerLine = max(charactersPerLine, 8)
    }

    /// Returns the UTF-16 offset to pass to `adjustTextPosition`.
    mutating func move(to point: CGPoint, time: TimeInterval) -> Int {
        let dx = point.x - lastPoint.x
        let dy = point.y - lastPoint.y
        let elapsed = max(time - lastTime, 1.0 / 240)
        lastPoint = point
        lastTime = time

        let speed = abs(dx) / CGFloat(elapsed)
        let gain: CGFloat = speed > 900 ? 2 : (speed > 450 ? 1.4 : 1)
        horizontal += dx * gain
        vertical += dy
        guard crossing == nil else { return 0 }

        let start = caret
        let steps = Int(horizontal / Self.pointsPerCharacter)
        if steps != 0 {
            horizontal -= CGFloat(steps) * Self.pointsPerCharacter
            preferredColumn = nil
            // Mostly horizontal drags should not drift onto another line.
            if abs(dx) > abs(dy) * 1.5 { vertical *= 0.5 }
            let target = caret + steps
            caret = min(max(target, 0), text.count)
            if target < 0, !atDocumentStart {
                return utf16Offset(from: start, to: caret) + begin(.character(forward: false))
            }
            if target > text.count, !atDocumentEnd {
                return utf16Offset(from: start, to: caret) + begin(.character(forward: true))
            }
        }
        let lines = Int(vertical / Self.pointsPerLine)
        if lines != 0 {
            let down = lines > 0
            vertical -= down ? Self.pointsPerLine : -Self.pointsPerLine
            if abs(dy) > abs(dx) * 1.5 { horizontal *= 0.5 }
            let step = moveLine(down: down)
            return utf16Offset(from: start, to: caret) + step
        }
        return utf16Offset(from: start, to: caret)
    }

    /// Adopts the context the host reported after a boundary crossing.
    /// Returns a follow-up offset, or `nil` while the host has not caught up.
    mutating func resolveCrossing(before: String, after: String, timedOut: Bool) -> Int? {
        guard let crossing else { return 0 }
        let forward: Bool
        switch crossing {
        case .character(let value), .line(let value, _): forward = value
        }
        let (head, tail) = Self.paragraph(before: before, after: after)
        let revealed = forward ? !tail.isEmpty : !head.isEmpty
        // An empty paragraph reports nothing around the caret.
        let emptyParagraph = !text.isEmpty && head.isEmpty && tail.isEmpty
        if !revealed && !emptyParagraph && !timedOut { return nil }

        self.crossing = nil
        guard revealed || emptyParagraph else {
            if forward { atDocumentEnd = true } else { atDocumentStart = true }
            return 0
        }
        text = head + tail
        caret = head.count
        atDocumentStart = false
        atDocumentEnd = false
        guard case .line(_, let column) = crossing else { return 0 }
        let start = caret
        let all = lines()
        guard let line = forward ? all.first : all.last else { return 0 }
        let limit = line.wraps ? line.end - 1 : line.end
        caret = min(line.start + column, limit)
        preferredColumn = column
        return utf16Offset(from: start, to: caret)
    }

    /// Hosts may include the neighboring newline, so keep only this paragraph.
    private static func paragraph(before: String, after: String) -> ([Character], [Character]) {
        let head = Array(before.reversed().prefix { !$0.isNewline }.reversed())
        let tail = Array(after.prefix { !$0.isNewline })
        return (head, tail)
    }

    private mutating func begin(_ next: Crossing) -> Int {
        crossing = next
        switch next {
        case .character(let forward), .line(let forward, _): return forward ? 1 : -1
        }
    }

    private func utf16Offset(from start: Int, to end: Int) -> Int {
        guard start != end else { return 0 }
        let range = min(start, end)..<max(start, end)
        let units = text[range].reduce(0) { $0 + $1.utf16.count }
        return end > start ? units : -units
    }

    private struct Line {
        let start: Int
        let end: Int
        /// A soft-wrapped line shares its end with the next line's start.
        let wraps: Bool
    }

    /// Estimates where the host wraps this paragraph.
    private func lines() -> [Line] {
        var result: [Line] = []
        var lineStart = 0
        while text.count - lineStart > charactersPerLine {
            var breakAt = lineStart + charactersPerLine
            var probe = breakAt
            while probe > lineStart + charactersPerLine / 2, !text[probe - 1].isWhitespace { probe -= 1 }
            if text[probe - 1].isWhitespace { breakAt = probe }
            result.append(Line(start: lineStart, end: breakAt, wraps: true))
            lineStart = breakAt
        }
        result.append(Line(start: lineStart, end: text.count, wraps: false))
        return result
    }

    private mutating func moveLine(down: Bool) -> Int {
        let all = lines()
        guard let index = all.lastIndex(where: { $0.start <= caret }) else { return 0 }
        let target = index + (down ? 1 : -1)
        let column = preferredColumn ?? (caret - all[index].start)
        preferredColumn = column
        guard all.indices.contains(target) else {
            caret = down ? text.count : 0
            if down ? atDocumentEnd : atDocumentStart { return 0 }
            return begin(.line(forward: down, column: column))
        }
        let line = all[target]
        let limit = line.wraps ? line.end - 1 : line.end
        caret = min(line.start + column, limit)
        return 0
    }
}
