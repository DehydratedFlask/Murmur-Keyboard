import CoreGraphics
import Foundation

/// The page of keys the plane is showing.
enum KeyboardPage: Equatable, Sendable {
    case letters
    case numbers
    case symbols
    case numberPad(decimal: Bool)
    case phonePad(symbols: Bool)

    /// Whether a character key is one of the digits dimmed behind the phone symbols.
    func dims(_ character: String) -> Bool {
        self == .phonePad(symbols: true) && character.allSatisfy(\.isNumber)
    }

    var isPad: Bool {
        switch self {
        case .numberPad, .phonePad: true
        case .letters, .numbers, .symbols: false
        }
    }
}

/// The shortcut keys Apple places beside the space bar for some fields.
enum KeyboardBottomRow: Equatable, Sendable {
    case standard
    case webSearch
    case email
}

enum KeyboardKeyAction: Hashable, Sendable {
    case letter(String)
    case character(String)
    case shift
    case delete
    case toggleNumbers
    case toggleSymbols
    case space
    case returnKey
    case nextKeyboard
}

struct KeyboardLayoutKey: Equatable, Sendable {
    let action: KeyboardKeyAction
    let frame: CGRect
    let row: Int
}

/// Shared sizing for the toolbar and the key plane, so the height requested
/// from the system always matches what is drawn.
struct KeyboardMetrics: Equatable, Sendable {
    let isCompact: Bool
    let keySpacing: CGFloat
    let rowSpacing: CGFloat
    let keyHeight: CGFloat
    let edgePadding: CGFloat
    let topPadding: CGFloat
    let bottomPadding: CGFloat
    let toolbarHeight: CGFloat

    static func metrics(compact: Bool) -> KeyboardMetrics {
        compact
            ? KeyboardMetrics(
                isCompact: true, keySpacing: 6, rowSpacing: 7, keyHeight: 36,
                edgePadding: 6, topPadding: 6, bottomPadding: 3, toolbarHeight: 42
            )
            : KeyboardMetrics(
                isCompact: false, keySpacing: 6, rowSpacing: 10, keyHeight: 46,
                edgePadding: 6, topPadding: 8, bottomPadding: 3, toolbarHeight: 48
            )
    }

    var planeHeight: CGFloat {
        topPadding + keyHeight * 4 + rowSpacing * 3 + bottomPadding
    }

    var keyboardHeight: CGFloat { toolbarHeight + planeHeight }
}

/// Proportional key geometry on a ten-column grid, like Apple's keyboard.
enum KeyboardLayout {
    static let letterRows: [[String]] = [
        characters("qwertyuiop"),
        characters("asdfghjkl"),
        characters("zxcvbnm"),
    ]
    static let numberRows: [[String]] = [
        characters("1234567890"),
        ["-", "/", ":", ";", "(", ")", "$", "&", "@", "\""],
        [".", ",", "?", "!", "'"],
    ]
    static let symbolRows: [[String]] = [
        ["[", "]", "{", "}", "#", "%", "^", "*", "+", "="],
        ["_", "\\", "|", "~", "<", ">", "€", "£", "¥", "•"],
        [".", ",", "?", "!", "'"],
    ]

    /// Apple's phone symbols take the places of 4, 6, 7 and 9, and + takes 0.
    static let phoneSymbols = ["1", "2", "3", ",", "5", ";", "*", "8", "#"]

    /// The label Apple shows for a phone symbol key.
    static func phoneSymbolTitle(_ symbol: String) -> String? {
        switch symbol {
        case ",": "pause"
        case ";": "wait"
        default: nil
        }
    }

    private static func characters(_ text: String) -> [String] {
        text.map { String($0) }
    }

    static func keys(
        page: KeyboardPage,
        size: CGSize,
        metrics: KeyboardMetrics,
        showsGlobe: Bool = false,
        bottomRow: KeyboardBottomRow = .standard
    ) -> [KeyboardLayoutKey] {
        guard size.width > 0, size.height > 0 else { return [] }
        let grid = Grid(size: size, metrics: metrics)
        switch page {
        case .numberPad(let decimal):
            return pad(grid: grid, accessory: decimal ? .character(".") : nil, showsGlobe: showsGlobe)
        case .phonePad(let symbols):
            return pad(
                grid: grid,
                characters: symbols ? phoneSymbols : digits,
                bottom: symbols ? "+" : "0",
                accessory: .toggleSymbols,
                showsGlobe: showsGlobe
            )
        case .letters, .numbers, .symbols:
            return fullKeyboard(page: page, grid: grid, metrics: metrics, showsGlobe: showsGlobe, bottomRow: bottomRow)
        }
    }

    private struct Grid {
        let size: CGSize
        let left: CGFloat
        let spacing: CGFloat
        let pitch: CGFloat
        let keyHeight: CGFloat
        let rowPitch: CGFloat
        let top: CGFloat

        init(size: CGSize, metrics: KeyboardMetrics) {
            self.size = size
            left = metrics.edgePadding
            spacing = metrics.keySpacing
            let inner = max(size.width - metrics.edgePadding * 2, 1)
            pitch = (inner + metrics.keySpacing) / 10
            // Shrink rows only when the system grants less height than asked.
            let available = size.height - metrics.topPadding - metrics.bottomPadding
            let ideal = metrics.keyHeight * 4 + metrics.rowSpacing * 3
            let scale = min(1, max(available, 1) / ideal)
            keyHeight = metrics.keyHeight * scale
            rowPitch = (metrics.keyHeight + metrics.rowSpacing) * scale
            top = metrics.topPadding
        }

        func frame(column: CGFloat, span: CGFloat = 1, row: Int) -> CGRect {
            CGRect(
                x: left + column * pitch,
                y: top + CGFloat(row) * rowPitch,
                width: max(span * pitch - spacing, 1),
                height: keyHeight
            )
        }

        func key(_ action: KeyboardKeyAction, column: CGFloat, span: CGFloat = 1, row: Int) -> KeyboardLayoutKey {
            KeyboardLayoutKey(action: action, frame: frame(column: column, span: span, row: row), row: row)
        }
    }

    private static func fullKeyboard(
        page: KeyboardPage,
        grid: Grid,
        metrics: KeyboardMetrics,
        showsGlobe: Bool,
        bottomRow: KeyboardBottomRow
    ) -> [KeyboardLayoutKey] {
        var keys: [KeyboardLayoutKey] = []
        let modifierSpan: CGFloat = 1.3

        switch page {
        case .letters:
            for (index, letter) in letterRows[0].enumerated() {
                keys.append(grid.key(.letter(letter), column: CGFloat(index), row: 0))
            }
            for (index, letter) in letterRows[1].enumerated() {
                keys.append(grid.key(.letter(letter), column: 0.5 + CGFloat(index), row: 1))
            }
            keys.append(grid.key(.shift, column: 0, span: modifierSpan, row: 2))
            for (index, letter) in letterRows[2].enumerated() {
                keys.append(grid.key(.letter(letter), column: 1.5 + CGFloat(index), row: 2))
            }
        case .numbers, .symbols:
            let rows = page == .numbers ? numberRows : symbolRows
            for row in 0..<2 {
                for (index, character) in rows[row].enumerated() {
                    keys.append(grid.key(.character(character), column: CGFloat(index), row: row))
                }
            }
            keys.append(grid.key(.toggleSymbols, column: 0, span: modifierSpan, row: 2))
            let span: CGFloat = 7 / CGFloat(rows[2].count)
            for (index, character) in rows[2].enumerated() {
                keys.append(grid.key(.character(character), column: 1.5 + CGFloat(index) * span, span: span, row: 2))
            }
        case .numberPad, .phonePad:
            break
        }
        keys.append(grid.key(.delete, column: 10 - modifierSpan, span: modifierSpan, row: 2))

        let sideSpan: CGFloat = metrics.isCompact ? 2 : 2.5
        if showsGlobe {
            let half = sideSpan / 2
            keys.append(grid.key(.toggleNumbers, column: 0, span: half, row: 3))
            keys.append(grid.key(.nextKeyboard, column: half, span: half, row: 3))
        } else {
            keys.append(grid.key(.toggleNumbers, column: 0, span: sideSpan, row: 3))
        }
        var shortcuts: [(String, CGFloat)] = []
        var returnSpan = sideSpan
        switch bottomRow {
        case .standard:
            break
        case .webSearch:
            // Apple keeps the period on every page and narrows return to fit it.
            shortcuts = [(".", metrics.isCompact ? 0.8 : 1)]
            returnSpan = metrics.isCompact ? 1.4 : 1.75
        case .email:
            // The numbers and symbols pages already carry both characters.
            if page == .letters {
                shortcuts = [("@", sideSpan / 2), (".", sideSpan / 2)]
            }
        }
        var column = 10 - returnSpan - shortcuts.reduce(0) { $0 + $1.1 }
        keys.append(grid.key(.space, column: sideSpan, span: column - sideSpan, row: 3))
        for (character, span) in shortcuts {
            keys.append(grid.key(.character(character), column: column, span: span, row: 3))
            column += span
        }
        keys.append(grid.key(.returnKey, column: 10 - returnSpan, span: returnSpan, row: 3))
        return keys
    }

    private static let digits = characters("123456789")

    private static func pad(
        grid: Grid,
        characters: [String] = digits,
        bottom: String = "0",
        accessory: KeyboardKeyAction?,
        showsGlobe: Bool
    ) -> [KeyboardLayoutKey] {
        let span: CGFloat = 10 / 3
        var keys: [KeyboardLayoutKey] = []
        for (index, character) in characters.enumerated() {
            keys.append(grid.key(.character(character), column: CGFloat(index % 3) * span, span: span, row: index / 3))
        }
        if showsGlobe, let accessory {
            keys.append(grid.key(.nextKeyboard, column: 0, span: span / 2, row: 3))
            keys.append(grid.key(accessory, column: span / 2, span: span / 2, row: 3))
        } else if showsGlobe {
            keys.append(grid.key(.nextKeyboard, column: 0, span: span, row: 3))
        } else if let accessory {
            keys.append(grid.key(accessory, column: 0, span: span, row: 3))
        }
        keys.append(grid.key(.character(bottom), column: span, span: span, row: 3))
        keys.append(grid.key(.delete, column: span * 2, span: span, row: 3))
        return keys
    }

    /// The key whose cap is closest to `point`. Every point on the plane
    /// resolves to a key, so the gaps between caps are never dead.
    static func nearestKey(to point: CGPoint, in keys: [KeyboardLayoutKey]) -> Int? {
        var best: Int?
        var bestDistance = CGFloat.infinity
        var bestCenter = CGFloat.infinity
        for (index, key) in keys.enumerated() {
            let frame = key.frame
            let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
            let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
            let distance = dx * dx + dy * dy
            if distance == 0 { return index }
            let cx = point.x - frame.midX
            let cy = point.y - frame.midY
            let center = cx * cx + cy * cy
            if distance < bestDistance || (distance == bestDistance && center < bestCenter) {
                best = index
                bestDistance = distance
                bestCenter = center
            }
        }
        return best
    }

    /// Column and row of a letter on the QWERTY grid, for typo weighting.
    static let letterPositions: [UInt8: (x: Double, y: Double)] = {
        var positions: [UInt8: (x: Double, y: Double)] = [:]
        let offsets = [0.0, 0.5, 1.5]
        for (row, letters) in letterRows.enumerated() {
            for (column, letter) in letters.enumerated() {
                positions[letter.utf8.first!] = (offsets[row] + Double(column), Double(row))
            }
        }
        return positions
    }()
}

/// Places the accent palette so the base character sits over the held key.
struct KeyboardPaletteLayout: Equatable {
    let items: [String]
    let baseIndex: Int
    let originX: CGFloat
    let itemWidth: CGFloat

    static func make(
        alternatives: [String],
        keyMidX: CGFloat,
        containerWidth: CGFloat,
        preferredItemWidth: CGFloat = 34,
        padding: CGFloat = 4,
        margin: CGFloat = 3
    ) -> KeyboardPaletteLayout {
        guard let base = alternatives.first else {
            return KeyboardPaletteLayout(items: [], baseIndex: 0, originX: margin, itemWidth: preferredItemWidth)
        }
        let count = CGFloat(alternatives.count)
        let usable = max(containerWidth - margin * 2 - padding * 2, 1)
        let itemWidth = min(preferredItemWidth, usable / count)
        let width = itemWidth * count + padding * 2
        let maxX = max(containerWidth - margin - width, margin)

        let rightOrigin = keyMidX - padding - itemWidth / 2
        if rightOrigin >= margin && rightOrigin <= maxX {
            return KeyboardPaletteLayout(items: alternatives, baseIndex: 0, originX: rightOrigin, itemWidth: itemWidth)
        }
        let last = alternatives.count - 1
        let leftOrigin = keyMidX - padding - itemWidth * (CGFloat(last) + 0.5)
        if leftOrigin >= margin && leftOrigin <= maxX {
            return KeyboardPaletteLayout(items: alternatives.reversed(), baseIndex: last, originX: leftOrigin, itemWidth: itemWidth)
        }

        // Split around the base character, filling the side with more room.
        let originX = min(max(rightOrigin, margin), maxX)
        let baseIndex = min(max(Int(((keyMidX - originX - padding) / itemWidth).rounded(.down)), 0), last)
        let aligned = min(max(keyMidX - padding - itemWidth * (CGFloat(baseIndex) + 0.5), margin), maxX)
        let rest = Array(alternatives.dropFirst())
        let rightCount = last - baseIndex
        let right = Array(rest.prefix(rightCount))
        let left = Array(rest.dropFirst(rightCount).reversed())
        return KeyboardPaletteLayout(items: left + [base] + right, baseIndex: baseIndex, originX: aligned, itemWidth: itemWidth)
    }
}
