import SwiftUI
import UIKit

/// Visual description of a single key cap.
struct KeyboardKeyStyle: Equatable {
    var title: String = ""
    var symbolName: String?
    var font: UIFont = .systemFont(ofSize: 24, weight: .light)
    var symbolPointSize: CGFloat = 16
    var symbolWeight: UIImage.SymbolWeight = .medium
    var glyphColor: UIColor = .label
    var capColor: UIColor = .clear
    var pressedCapColor: UIColor = .clear
    var cornerRadius: CGFloat = 14
    var showsPopup: Bool = false
    var alternatives: [String] = []
    var insertText: String?
    var isEnabled: Bool = true
    var isDarkMode: Bool = false
    var accessibilityLabel: String?
    var accessibilityHint: String?
}

/// A keyboard key cap drawn by UIKit. `KeyboardPlaneView` owns the touches.
@MainActor
final class MurmurKeyCapView: UIView {
    var action: KeyboardKeyAction = .space
    var onActivate: ((KeyboardKeyAction) -> Void)?

    private let capView = UIView()
    private let label = UILabel()
    private let symbolView = UIImageView()

    private(set) var style = KeyboardKeyStyle()
    private var hasAppliedStyle = false
    private var isHighlighted = false
    private var isTrackpad = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        isUserInteractionEnabled = false

        capView.isUserInteractionEnabled = false
        capView.layer.cornerCurve = .continuous
        addSubview(capView)

        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.7
        label.isUserInteractionEnabled = false
        capView.addSubview(label)

        symbolView.contentMode = .center
        symbolView.isUserInteractionEnabled = false
        capView.addSubview(symbolView)

        isAccessibilityElement = true
        accessibilityTraits = .keyboardKey
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(_ style: KeyboardKeyStyle) {
        KeyboardPerformance.measure("KeyViewApply") { applyChangedStyle(style) }
    }

    private func applyChangedStyle(_ style: KeyboardKeyStyle) {
        guard !hasAppliedStyle || self.style != style else { return }
        hasAppliedStyle = true
        self.style = style

        label.text = style.title
        label.font = style.font
        label.textColor = style.glyphColor

        if let symbolName = style.symbolName {
            let configuration = UIImage.SymbolConfiguration(
                pointSize: style.symbolPointSize,
                weight: style.symbolWeight
            )
            symbolView.image = UIImage(systemName: symbolName, withConfiguration: configuration)
            symbolView.tintColor = style.glyphColor
            symbolView.isHidden = false
            label.isHidden = true
        } else {
            symbolView.image = nil
            symbolView.isHidden = true
            label.isHidden = false
        }

        capView.layer.cornerRadius = style.cornerRadius
        accessibilityLabel = style.accessibilityLabel ?? (style.title.isEmpty ? nil : style.title)
        accessibilityHint = style.accessibilityHint
        accessibilityTraits = style.insertText == nil ? .button : .keyboardKey
        if !style.isEnabled { accessibilityTraits.insert(.notEnabled) }
        updateAppearance()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        capView.frame = bounds
        capView.layer.cornerRadius = style.cornerRadius
        label.frame = bounds
        symbolView.frame = bounds
    }

    override func accessibilityActivate() -> Bool {
        guard style.isEnabled else { return false }
        onActivate?(action)
        return true
    }

    func setHighlighted(_ highlighted: Bool) {
        guard isHighlighted != highlighted else { return }
        isHighlighted = highlighted
        updateAppearance()
    }

    func setTrackpad(_ active: Bool) {
        guard isTrackpad != active else { return }
        isTrackpad = active
        updateAppearance()
    }

    private func updateAppearance() {
        let glyphAlpha: CGFloat = isTrackpad ? 0 : (style.isEnabled ? 1 : 0.4)
        label.alpha = glyphAlpha
        symbolView.alpha = glyphAlpha
        capView.backgroundColor = isHighlighted && !isTrackpad ? style.pressedCapColor : style.capColor
        capView.alpha = isTrackpad ? 0.55 : 1
    }
}

// MARK: - Popup

/// The magnified key bubble Apple shows while a character key is held.
@MainActor
final class KeyPopupView: UIView {

    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.22
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 2)
        isUserInteractionEnabled = false

        label.textAlignment = .center
        label.font = .systemFont(ofSize: 30, weight: .regular)
        addSubview(label)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(text: String, glyphColor: UIColor, isDarkMode: Bool) {
        label.text = text
        label.textColor = glyphColor
        backgroundColor = isDarkMode
            ? UIColor(red: 0.26, green: 0.26, blue: 0.28, alpha: 1)
            : .white
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds
    }
}

// MARK: - Accent palette

/// The strip of accented variants Apple expands the popup into on a long press.
/// Dragging horizontally while it is open picks a variant; lifting inserts it.
@MainActor
final class KeyPaletteView: UIView {

    static let padding: CGFloat = 4
    static let height: CGFloat = 52

    private let selectionView = UIView()
    private var labels: [UILabel] = []
    private(set) var items: [String] = []
    private var itemWidth: CGFloat = 34

    var intrinsicSize: CGSize {
        CGSize(width: Self.padding * 2 + itemWidth * CGFloat(max(items.count, 1)), height: Self.height)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 5
        layer.shadowOffset = CGSize(width: 0, height: 2)
        isUserInteractionEnabled = false

        selectionView.layer.cornerRadius = 8
        selectionView.layer.cornerCurve = .continuous
        selectionView.isHidden = true
        addSubview(selectionView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(layout: KeyboardPaletteLayout, font: UIFont, glyphColor: UIColor, isDarkMode: Bool) {
        items = layout.items
        itemWidth = layout.itemWidth
        labels.forEach { $0.removeFromSuperview() }
        labels = items.map { item in
            let label = UILabel()
            label.text = item
            label.font = font
            label.textColor = glyphColor
            label.textAlignment = .center
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.5
            addSubview(label)
            return label
        }

        backgroundColor = isDarkMode
            ? UIColor(red: 0.26, green: 0.26, blue: 0.28, alpha: 1)
            : .white
        selectionView.backgroundColor = isDarkMode
            ? UIColor.white.withAlphaComponent(0.22)
            : UIColor.black.withAlphaComponent(0.10)
        selectionView.isHidden = true
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for (index, label) in labels.enumerated() {
            label.frame = CGRect(x: Self.padding + CGFloat(index) * itemWidth, y: 0, width: itemWidth, height: bounds.height)
        }
    }

    func select(index: Int) {
        guard items.indices.contains(index) else {
            selectionView.isHidden = true
            return
        }
        selectionView.isHidden = false
        selectionView.frame = CGRect(
            x: Self.padding + CGFloat(index) * itemWidth + 1,
            y: Self.padding,
            width: itemWidth - 2,
            height: bounds.height - Self.padding * 2
        )
    }

    func index(at point: CGPoint) -> Int {
        guard !items.isEmpty else { return -1 }
        let column = Int(((point.x - Self.padding) / itemWidth).rounded(.down))
        return min(max(column, 0), items.count - 1)
    }
}
