import SwiftUI
import UIKit

private let keyboardAlternateLetters: [String: [String]] = [
    "a": ["a", "à", "á", "â", "ä", "æ", "ã", "å", "ā"],
    "c": ["c", "ç", "ć", "č"],
    "e": ["e", "è", "é", "ê", "ë", "ē", "ė", "ę"],
    "i": ["i", "î", "ï", "í", "ī", "į", "ì"],
    "l": ["l", "ł"],
    "n": ["n", "ñ", "ń"],
    "o": ["o", "ô", "ö", "ò", "ó", "œ", "ø", "ō", "õ"],
    "s": ["s", "ß", "ś", "š"],
    "u": ["u", "û", "ü", "ù", "ú", "ū"],
    "y": ["y", "ÿ"],
    "z": ["z", "ž", "ź", "ż"],
]

struct KeyboardPlaneConfiguration: Equatable {
    var page: KeyboardPage
    var isUppercase: Bool
    var isCapsLocked: Bool
    var returnKeyType: UIReturnKeyType
    var returnKeyEnabled: Bool
    var showsGlobe: Bool
    var isDarkMode: Bool
    var isCompact: Bool
    var keyboardType: UIKeyboardType

    @MainActor
    init(model: KeyboardViewModel, isDarkMode: Bool, isCompact: Bool) {
        page = model.page
        isUppercase = model.isUppercase
        isCapsLocked = model.isCapsLocked
        returnKeyType = model.returnKeyType
        returnKeyEnabled = model.returnKeyEnabled
        showsGlobe = model.showGlobeKey
        self.isDarkMode = isDarkMode
        self.isCompact = isCompact
        keyboardType = model.keyboardType
    }

    var bottomRow: KeyboardBottomRow {
        switch keyboardType {
        case .webSearch: return .webSearch
        case .emailAddress: return .email
        default: return .standard
        }
    }
}

struct KeyboardPlane: UIViewRepresentable {
    let model: KeyboardViewModel
    let configuration: KeyboardPlaneConfiguration

    func makeUIView(context: Context) -> KeyboardPlaneView {
        let view = KeyboardPlaneView(model: model)
        view.configure(configuration)
        return view
    }

    func updateUIView(_ view: KeyboardPlaneView, context: Context) {
        view.configure(configuration)
    }
}

/// One UIKit surface for every key. Touches anywhere on it resolve to the
/// nearest key, and a single owner lets presses slide between keys and modes.
@MainActor
final class KeyboardPlaneView: UIView {
    private let model: KeyboardViewModel
    private var configuration: KeyboardPlaneConfiguration?
    private var keys: [KeyboardLayoutKey] = []
    private var caps: [MurmurKeyCapView] = []
    private var laidOutSize: CGSize = .zero
    private var presses: [ObjectIdentifier: Press] = [:]
    /// A phone symbol was typed while other fingers were still down.
    private var returnsToPhoneDigits = false
    /// UIKit's input mode list expects events from a control.
    private let globeButton = UIButton(type: .custom)

    private final class Press {
        let touch: UITouch
        let origin: KeyboardKeyAction
        let start: CGPoint
        let token = UUID()
        var current: KeyboardKeyAction?
        let originIndex: Int
        var currentIndex: Int
        var currentStyle: KeyboardKeyStyle?
        var committed = false
        var slid = false
        var holdTask: Task<Void, Never>?
        var popup: KeyPopupView?
        var palette: KeyPaletteView?
        var selectedAlternate = -1
        var trackpad: KeyboardTrackpadSession?
        var returnPage: KeyboardPage?
        var shiftWasOn = false

        init(touch: UITouch, origin: KeyboardKeyAction, index: Int, start: CGPoint) {
            self.touch = touch
            self.origin = origin
            originIndex = index
            currentIndex = index
            self.start = start
            current = origin
        }
    }

    init(model: KeyboardViewModel) {
        self.model = model
        super.init(frame: .zero)
        // Keyboard extensions drop touches on fully transparent pixels, so the
        // gaps between keys need a barely visible fill to stay tappable.
        backgroundColor = UIColor(white: 0.5, alpha: 0.01)
        isMultipleTouchEnabled = true
        clipsToBounds = false
        globeButton.isAccessibilityElement = false
        globeButton.addTarget(self, action: #selector(globeEvent(_:event:)), for: .allTouchEvents)
        globeButton.addTarget(self, action: #selector(globeDown), for: .touchDown)
        globeButton.addTarget(self, action: #selector(globeUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event) else { return nil }
        if globeButton.superview === self, let index = index(at: point), keys[index].action == .nextKeyboard {
            return globeButton
        }
        return hit
    }

    @objc private func globeEvent(_ sender: UIButton, event: UIEvent) {
        model.handleInputModeList(from: sender, with: event)
    }

    @objc private func globeDown() {
        model.triggerLightHaptic()
        cap(for: .nextKeyboard)?.setHighlighted(true)
    }

    @objc private func globeUp() {
        cap(for: .nextKeyboard)?.setHighlighted(false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(_ configuration: KeyboardPlaneConfiguration) {
        guard self.configuration != configuration else { return }
        let previous = self.configuration
        self.configuration = configuration
        if previous?.page != configuration.page
            || previous?.showsGlobe != configuration.showsGlobe
            || previous?.isCompact != configuration.isCompact
            || previous?.bottomRow != configuration.bottomRow {
            rebuildKeys()
        }
        applyStyles()
    }

    private func refreshFromModel() {
        guard let configuration else { return }
        configure(KeyboardPlaneConfiguration(
            model: model, isDarkMode: configuration.isDarkMode, isCompact: configuration.isCompact
        ))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutSize else { return }
        rebuildKeys()
        applyStyles()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            for press in Array(presses.values) { finish(press) }
        }
    }

    private func rebuildKeys() {
        guard let configuration else { return }
        laidOutSize = bounds.size
        keys = KeyboardLayout.keys(
            page: configuration.page,
            size: bounds.size,
            metrics: .metrics(compact: configuration.isCompact),
            showsGlobe: configuration.showsGlobe,
            bottomRow: configuration.bottomRow
        )
        while caps.count < keys.count {
            let cap = MurmurKeyCapView()
            cap.onActivate = { [weak self] action in self?.activate(action) }
            addSubview(cap)
            caps.append(cap)
        }
        while caps.count > keys.count {
            caps.removeLast().removeFromSuperview()
        }
        for (cap, key) in zip(caps, keys) {
            cap.action = key.action
            cap.frame = key.frame
            cap.setHighlighted(false)
        }
        if let globe = keys.first(where: { $0.action == .nextKeyboard }) {
            globeButton.frame = globe.frame
            addSubview(globeButton)
        } else {
            globeButton.removeFromSuperview()
        }
        accessibilityElements = caps
    }

    private func applyStyles() {
        guard let configuration else { return }
        for (cap, key) in zip(caps, keys) {
            cap.apply(style(for: key.action, configuration: configuration))
        }
    }

    private func cap(for action: KeyboardKeyAction?) -> MurmurKeyCapView? {
        guard let action, let index = keys.firstIndex(where: { $0.action == action }) else { return nil }
        return caps[index]
    }

    /// The cap a press is on. A page can hold the same character twice.
    private func currentCap(of press: Press) -> MurmurKeyCapView? {
        guard let action = press.current else { return nil }
        if keys.indices.contains(press.currentIndex), keys[press.currentIndex].action == action {
            return caps[press.currentIndex]
        }
        return cap(for: action)
    }

    private func index(at point: CGPoint) -> Int? {
        KeyboardLayout.nearestKey(to: point, in: keys)
    }

    // MARK: - Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        KeyboardPerformance.measure("TouchDelivery") {
            // Drop presses whose end never arrived.
            for press in Array(presses.values) {
                let phase = press.touch.phase
                let alive = phase == .began || phase == .moved || phase == .stationary
                if !alive || event?.allTouches?.contains(press.touch) != true { finish(press) }
            }
            for touch in touches { begin(touch) }
        }
    }

    private func begin(_ touch: UITouch) {
        guard !presses.values.contains(where: { $0.trackpad != nil }) else { return }
        let point = touch.location(in: self)
        guard let index = index(at: point) else { return }
        let key = keys[index]
        let style = caps[index].style
        guard style.isEnabled else { return }

        // A second thumb landing commits a held space or return first.
        for other in Array(presses.values) where other.origin == .space || other.origin == .returnKey {
            if other.current == other.origin { complete(other) }
            finish(other)
        }

        let press = Press(touch: touch, origin: key.action, index: index, start: point)
        press.currentStyle = style
        presses[ObjectIdentifier(touch)] = press
        caps[index].setHighlighted(true)

        switch key.action {
        case .letter, .character:
            model.triggerLightHaptic()
            commit(press, action: key.action, style: style)
        case .delete:
            model.startContinuousDelete()
        case .shift:
            model.triggerMediumHaptic()
            press.shiftWasOn = model.isUppercase
            model.toggleShift()
            refreshFromModel()
            cap(for: .shift)?.setHighlighted(true)
        case .toggleNumbers, .toggleSymbols:
            model.triggerLightHaptic()
            press.returnPage = model.page
            returnsToPhoneDigits = false
            if key.action == .toggleNumbers { model.toggleNumbers() } else { model.toggleSymbols() }
            refreshFromModel()
            cap(for: key.action)?.setHighlighted(true)
        case .space:
            model.triggerLightHaptic()
            scheduleTrackpad(press)
        case .returnKey:
            model.triggerMediumHaptic()
        case .nextKeyboard:
            break
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let press = presses[ObjectIdentifier(touch)] else { continue }
            move(press, touch: touch)
        }
    }

    private func move(_ press: Press, touch: UITouch) {
        let point = touch.location(in: self)

        if press.trackpad != nil {
            advanceTrackpad(press, to: point, time: touch.timestamp)
            return
        }

        if let palette = press.palette {
            let index = palette.index(at: touch.location(in: palette))
            if index != press.selectedAlternate {
                press.selectedAlternate = index
                palette.select(index: index)
                model.triggerSelectionHaptic()
            }
            return
        }

        switch press.origin {
        case .delete, .nextKeyboard:
            break
        case .letter, .character:
            retarget(press, to: point)
        case .shift, .toggleNumbers, .toggleSymbols:
            slideFromModifier(press, to: point)
        case .space, .returnKey:
            let target = index(at: point).map { keys[$0].action }
            let inside = target == press.origin && bounds.insetBy(dx: -20, dy: -20).contains(point)
            press.current = inside ? press.origin : nil
            cap(for: press.origin)?.setHighlighted(inside)
            if !inside {
                press.holdTask?.cancel()
                press.holdTask = nil
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let press = presses[ObjectIdentifier(touch)] else { continue }
            complete(press)
            finish(press)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let press = presses[ObjectIdentifier(touch)] else { continue }
            finish(press)
        }
    }

    private func complete(_ press: Press) {
        if press.trackpad != nil { return }

        if let palette = press.palette {
            if palette.items.indices.contains(press.selectedAlternate), let style = press.currentStyle {
                let choice = palette.items[press.selectedAlternate]
                if choice != style.insertText, !press.committed || model.retractKeyPress(press.token) {
                    insert(choice, for: press.current, token: press.token)
                }
            }
            return
        }

        switch press.origin {
        case .space:
            if press.current == .space { model.insertSpace() }
        case .returnKey:
            if press.current == .returnKey { model.insertReturn() }
        case .character:
            if press.committed, press.current == .character("'") { model.returnToLetters() }
        case .shift:
            if press.slid, let target = press.current, case .letter(let letter) = target {
                model.insertShiftedLetter(letter, token: press.token)
            }
        case .toggleNumbers, .toggleSymbols:
            if press.slid, let target = press.current, let style = press.currentStyle, let text = style.insertText {
                insert(text, for: target, token: press.token)
                if let page = press.returnPage, page != .phonePad(symbols: true) { model.show(page) }
            }
        case .letter, .delete, .nextKeyboard:
            break
        }
    }

    private func finish(_ press: Press) {
        guard presses.removeValue(forKey: ObjectIdentifier(press.touch)) != nil else { return }
        if var session = press.trackpad, session.crossing != nil {
            let model = self.model
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(60))
                guard let context = model.cursorContext() else { return }
                let followUp = session.resolveCrossing(before: context.before, after: context.after, timedOut: true) ?? 0
                model.moveCursor(byCharacterOffset: followUp)
            }
        }
        press.holdTask?.cancel()
        press.holdTask = nil
        dismissOverlays(press)
        if keys.indices.contains(press.originIndex), keys[press.originIndex].action == press.origin {
            caps[press.originIndex].setHighlighted(false)
        } else {
            cap(for: press.origin)?.setHighlighted(false)
        }
        currentCap(of: press)?.setHighlighted(false)
        if press.origin == .delete { model.stopContinuousDelete() }
        if press.committed, case .character = press.origin, model.page == .phonePad(symbols: true) {
            returnsToPhoneDigits = true
        }
        // Wait for every finger, so a held symbol never turns into a digit.
        if returnsToPhoneDigits, presses.isEmpty {
            returnsToPhoneDigits = false
            model.returnToPhoneDigits()
        }
        if press.trackpad != nil {
            press.trackpad = nil
            setTrackpadAppearance(false)
            model.endTrackpad()
        }
        refreshFromModel()
    }

    // MARK: - Characters

    private func insert(_ text: String, for action: KeyboardKeyAction?, token: UUID, tap: KeyboardTap? = nil) {
        if case .letter = action {
            model.insertAlternate(text, pressToken: token, tap: tap)
        } else {
            model.insertCharacter(text, pressToken: token)
        }
    }

    private func commit(_ press: Press, action: KeyboardKeyAction, style: KeyboardKeyStyle) {
        guard let text = style.insertText else { return }
        press.current = action
        press.currentStyle = style
        insert(text, for: action, token: press.token, tap: press.slid ? nil : tap(for: press))
        press.committed = true
        showPopup(press, style: style)
        schedulePalette(press, style: style)
    }

    private func tap(for press: Press) -> KeyboardTap? {
        guard case .letter(let letter) = press.current, let byte = letter.utf8.first,
              keys.indices.contains(press.currentIndex), let configuration else { return nil }
        let metrics = KeyboardMetrics.metrics(compact: configuration.isCompact)
        let frame = keys[press.currentIndex].frame
        let pitch = frame.width + metrics.keySpacing
        let rowPitch = frame.height + metrics.rowSpacing
        guard pitch > 0, rowPitch > 0 else { return nil }
        return KeyboardTap(
            letter: byte,
            dx: Double((press.start.x - frame.midX) / pitch),
            dy: Double((press.start.y - frame.midY) / rowPitch)
        )
    }

    /// Sliding onto another character key moves the typed character there.
    private func retarget(_ press: Press, to point: CGPoint) {
        let dx = point.x - press.start.x
        let dy = point.y - press.start.y
        guard press.slid || dx * dx + dy * dy > 8 * 8 else { return }

        let outside = !bounds.insetBy(dx: -24, dy: -40).contains(point)
        let targetIndex = outside ? nil : index(at: point)
        let target = targetIndex.map { keys[$0].action }
        guard target != press.current || targetIndex != press.currentIndex else { return }
        // Wait until the finger is on the new cap, so jitter in a gap is ignored.
        if let targetIndex, !keys[targetIndex].frame.insetBy(dx: -2, dy: -4).contains(point) { return }

        press.slid = true
        if press.committed {
            guard model.retractKeyPress(press.token) else { return }
            press.committed = false
        }
        press.holdTask?.cancel()
        press.holdTask = nil
        dismissOverlays(press)
        currentCap(of: press)?.setHighlighted(false)
        press.current = target
        if let targetIndex { press.currentIndex = targetIndex }

        guard let targetIndex, let target else { return }
        switch target {
        case .letter, .character:
            let style = caps[targetIndex].style
            guard style.isEnabled else { return }
            caps[targetIndex].setHighlighted(true)
            model.triggerSelectionHaptic()
            commit(press, action: target, style: style)
        default:
            break
        }
    }

    private func slideFromModifier(_ press: Press, to point: CGPoint) {
        guard let targetIndex = index(at: point) else { return }
        let target = keys[targetIndex].action
        let isCharacter: Bool
        switch target {
        case .letter, .character: isCharacter = caps[targetIndex].style.isEnabled
        default: isCharacter = false
        }
        let next: KeyboardKeyAction? = isCharacter ? target : nil
        guard next != press.current || targetIndex != press.currentIndex || !press.slid else { return }
        if !press.slid {
            guard isCharacter, keys[targetIndex].frame.contains(point) else { return }
            press.slid = true
            if press.origin == .shift, press.shiftWasOn {
                model.holdShift()
                refreshFromModel()
            }
        }
        currentCap(of: press)?.setHighlighted(false)
        press.popup?.removeFromSuperview()
        press.popup = nil
        press.current = next
        press.currentIndex = targetIndex
        press.currentStyle = next == nil ? nil : caps[targetIndex].style
        if let style = press.currentStyle {
            caps[targetIndex].setHighlighted(true)
            showPopup(press, style: style)
            model.triggerSelectionHaptic()
        }
    }

    // MARK: - Trackpad

    private func scheduleTrackpad(_ press: Press) {
        press.holdTask = Task { @MainActor [weak self, weak press] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, let press else { return }
            self.beginTrackpad(press)
        }
    }

    private func beginTrackpad(_ press: Press) {
        guard presses.count == 1, press.current == .space, let context = model.beginTrackpad() else { return }
        let point = press.touch.location(in: self)
        let lineWidth = max(bounds.width - 32, 200)
        press.trackpad = KeyboardTrackpadSession(
            before: context.before,
            after: context.after,
            origin: point,
            time: ProcessInfo.processInfo.systemUptime,
            charactersPerLine: Int(lineWidth / 8.5)
        )
        setTrackpadAppearance(true)
    }

    private func advanceTrackpad(_ press: Press, to point: CGPoint, time: TimeInterval) {
        let wasCrossing = press.trackpad?.crossing != nil
        let offset = press.trackpad?.move(to: point, time: time) ?? 0
        model.moveCursor(byCharacterOffset: offset)
        guard !wasCrossing, press.trackpad?.crossing != nil else { return }
        press.holdTask?.cancel()
        press.holdTask = Task { @MainActor [weak self, weak press] in
            for attempt in 1...8 {
                try? await Task.sleep(for: .milliseconds(15))
                guard !Task.isCancelled, let self, let press, let context = self.model.cursorContext() else { return }
                guard let followUp = press.trackpad?.resolveCrossing(
                    before: context.before, after: context.after, timedOut: attempt == 8
                ) else { continue }
                self.model.moveCursor(byCharacterOffset: followUp)
                self.advanceTrackpad(press, to: press.touch.location(in: self), time: ProcessInfo.processInfo.systemUptime)
                return
            }
        }
    }

    private func setTrackpadAppearance(_ active: Bool) {
        UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            for cap in self.caps { cap.setTrackpad(active) }
        }
    }

    // MARK: - Overlays

    private func showPopup(_ press: Press, style: KeyboardKeyStyle) {
        guard style.showsPopup, !style.title.isEmpty, let cap = currentCap(of: press) else { return }
        let popup = press.popup ?? KeyPopupView()
        popup.configure(text: style.title, glyphColor: style.glyphColor, isDarkMode: style.isDarkMode)
        press.popup = popup
        let host = overlayHost()
        if popup.superview !== host { host.addSubview(popup) }
        let size = CGSize(width: 46, height: 56)
        let keyFrame = host.convert(cap.bounds, from: cap)
        let limit = max(host.bounds.width - size.width - 3, 3)
        popup.frame = CGRect(
            x: min(max(keyFrame.midX - size.width / 2, 3), limit),
            y: max(keyFrame.minY - size.height - 6, 2),
            width: size.width, height: size.height
        )
    }

    private func schedulePalette(_ press: Press, style: KeyboardKeyStyle) {
        press.holdTask?.cancel()
        press.holdTask = nil
        guard !style.alternatives.isEmpty else { return }
        press.holdTask = Task { @MainActor [weak self, weak press] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, let press else { return }
            self.showPalette(press)
        }
    }

    private func showPalette(_ press: Press) {
        guard presses[ObjectIdentifier(press.touch)] === press, press.palette == nil,
              let style = press.currentStyle, let cap = currentCap(of: press) else { return }
        let host = overlayHost()
        let keyFrame = host.convert(cap.bounds, from: cap)
        let layout = KeyboardPaletteLayout.make(
            alternatives: style.alternatives,
            keyMidX: keyFrame.midX,
            containerWidth: host.bounds.width,
            preferredItemWidth: style.alternatives.contains { $0.count > 1 } ? 58 : 34,
            padding: KeyPaletteView.padding
        )
        let palette = KeyPaletteView()
        palette.configure(layout: layout, font: style.font, glyphColor: style.glyphColor, isDarkMode: style.isDarkMode)
        press.popup?.removeFromSuperview()
        press.popup = nil
        press.palette = palette
        host.addSubview(palette)
        let size = palette.intrinsicSize
        palette.frame = CGRect(
            x: layout.originX, y: max(keyFrame.minY - size.height - 6, 2),
            width: size.width, height: size.height
        )
        press.selectedAlternate = layout.baseIndex
        palette.select(index: layout.baseIndex)
    }

    private func overlayHost() -> UIView {
        var root: UIView = self
        while let parent = root.superview, !(parent is UIWindow) { root = parent }
        return root
    }

    private func dismissOverlays(_ press: Press) {
        press.popup?.removeFromSuperview()
        press.popup = nil
        press.palette?.removeFromSuperview()
        press.palette = nil
        press.selectedAlternate = -1
    }

    // MARK: - Accessibility

    private func activate(_ action: KeyboardKeyAction) {
        guard let cap = cap(for: action) else { return }
        switch action {
        case .letter, .character:
            if let text = cap.style.insertText {
                insert(text, for: action, token: UUID())
                model.returnToPhoneDigits()
            }
        case .shift: model.toggleShift()
        case .delete: model.deleteBackward()
        case .toggleNumbers: model.toggleNumbers()
        case .toggleSymbols: model.toggleSymbols()
        case .space: model.insertSpace()
        case .returnKey: model.insertReturn()
        case .nextKeyboard: model.advanceToNextInputMode()
        }
        refreshFromModel()
    }

    // MARK: - Styles

    private func style(for action: KeyboardKeyAction, configuration c: KeyboardPlaneConfiguration) -> KeyboardKeyStyle {
        let dark = c.isDarkMode
        let glyph: UIColor = dark ? .white : .black
        let letterCap = dark ? UIColor(white: 0.30, alpha: 1) : UIColor.white.withAlphaComponent(0.62)
        let letterPressed = dark ? UIColor(white: 0.46, alpha: 1) : UIColor.black.withAlphaComponent(0.12)
        let actionCap = dark ? UIColor(white: 0.22, alpha: 1) : UIColor.black.withAlphaComponent(0.05)
        let actionPressed = dark ? UIColor(white: 0.39, alpha: 1) : UIColor.black.withAlphaComponent(0.14)
        let radius: CGFloat = c.isCompact ? 11 : 14

        func modifier(title: String = "", symbol: String? = nil, size: CGFloat = 16, label: String, hint: String? = nil) -> KeyboardKeyStyle {
            KeyboardKeyStyle(
                title: title, symbolName: symbol, font: .systemFont(ofSize: size, weight: .medium),
                glyphColor: glyph, capColor: actionCap, pressedCapColor: actionPressed,
                cornerRadius: radius, isDarkMode: dark, accessibilityLabel: label, accessibilityHint: hint
            )
        }

        switch action {
        case .letter(let letter):
            let display = c.isUppercase ? letter.uppercased() : letter
            let alternatives = Self.alternateLetters(for: display)
            return KeyboardKeyStyle(
                title: display, font: .systemFont(ofSize: c.isCompact ? 21 : 24, weight: .light),
                glyphColor: glyph, capColor: letterCap, pressedCapColor: letterPressed,
                cornerRadius: radius, showsPopup: !c.isCompact, alternatives: alternatives,
                insertText: display, isDarkMode: dark, accessibilityLabel: display,
                accessibilityHint: alternatives.isEmpty ? nil : "Touch and hold for alternate characters."
            )
        case .character(let character):
            let isPad = c.page.isPad
            let alternatives: [String]
            if c.page == .phonePad(symbols: false), character == "0" {
                alternatives = ["0", "+"]
            } else {
                alternatives = isPad ? [] : Self.alternateSymbols(for: character, keyboardType: c.keyboardType)
            }
            let phoneTitle = c.page == .phonePad(symbols: true) ? KeyboardLayout.phoneSymbolTitle(character) : nil
            let size: CGFloat = phoneTitle != nil ? 17 : (isPad ? 26 : (c.isCompact ? 20 : 22))
            return KeyboardKeyStyle(
                title: phoneTitle ?? character, font: .systemFont(ofSize: size, weight: .regular),
                glyphColor: glyph, capColor: letterCap, pressedCapColor: letterPressed,
                cornerRadius: radius, showsPopup: !isPad && !c.isCompact, alternatives: alternatives,
                insertText: character, isEnabled: !c.page.dims(character), isDarkMode: dark,
                accessibilityLabel: phoneTitle ?? character,
                accessibilityHint: alternatives.isEmpty ? nil : "Touch and hold for alternate characters."
            )
        case .shift:
            let symbol = c.isCapsLocked ? "capslock.fill" : (c.isUppercase ? "shift.fill" : "shift")
            let label = c.isCapsLocked ? "Caps Lock on" : (c.isUppercase ? "Shift on" : "Shift")
            return modifier(symbol: symbol, label: label)
        case .delete:
            var style = modifier(symbol: "delete.left", label: "Delete", hint: "Touch and hold to delete faster.")
            if c.page.isPad {
                style.capColor = .clear
                style.symbolPointSize = 20
            }
            return style
        case .toggleNumbers:
            let onLetters = c.page == .letters
            return modifier(title: onLetters ? "123" : "ABC", label: onLetters ? "Numbers" : "Letters")
        case .toggleSymbols:
            if case .phonePad(let symbols) = c.page {
                var style = modifier(title: symbols ? "123" : "+*#", size: 17, label: symbols ? "Numbers" : "Symbols")
                style.capColor = .clear
                return style
            }
            let onSymbols = c.page == .symbols
            return modifier(title: onSymbols ? "123" : "#+=", size: 15, label: onSymbols ? "Numbers" : "Symbols")
        case .nextKeyboard:
            return modifier(symbol: "globe", label: "Next keyboard", hint: "Touch and hold to choose a keyboard.")
        case .space:
            return KeyboardKeyStyle(
                title: "Murmur", font: .systemFont(ofSize: 17), glyphColor: glyph,
                capColor: letterCap, pressedCapColor: letterPressed, cornerRadius: radius,
                isDarkMode: dark, accessibilityLabel: "Space",
                accessibilityHint: "Touch and hold, then drag to move the cursor."
            )
        case .returnKey:
            let type: UIReturnKeyType = c.keyboardType == .webSearch && c.returnKeyType == .default ? .go : c.returnKeyType
            let key = Self.returnKey(type)
            let accent = UIColor(red: 0.39, green: 0.28, blue: 0.95, alpha: 1)
            let prominent = key.prominent && c.returnKeyEnabled
            return KeyboardKeyStyle(
                symbolName: key.symbol, symbolPointSize: 17, symbolWeight: .semibold,
                glyphColor: prominent ? .white : glyph,
                capColor: prominent ? accent : actionCap,
                pressedCapColor: prominent ? accent.withAlphaComponent(0.82) : actionPressed,
                cornerRadius: radius, isEnabled: c.returnKeyEnabled, isDarkMode: dark,
                accessibilityLabel: key.label
            )
        }
    }

    private static func returnKey(_ type: UIReturnKeyType) -> (symbol: String, label: String, prominent: Bool) {
        switch type {
        case .go: return ("arrow.right", "go", true)
        case .google: return ("magnifyingglass", "Google", true)
        case .join: return ("arrow.right", "join", true)
        case .next: return ("chevron.right", "next", false)
        case .route: return ("arrow.right", "route", true)
        case .search: return ("magnifyingglass", "search", true)
        case .send: return ("arrow.up", "send", true)
        case .yahoo: return ("magnifyingglass", "Yahoo", true)
        case .done: return ("checkmark", "done", true)
        case .continue: return ("chevron.right", "continue", false)
        case .emergencyCall: return ("phone.fill", "emergency", true)
        default: return ("return", "return", false)
        }
    }

    private static func alternateLetters(for letter: String) -> [String] {
        guard let values = keyboardAlternateLetters[letter.lowercased()] else { return [] }
        guard letter == letter.uppercased() else { return values }
        return values.map { $0 == "ß" ? "ẞ" : $0.uppercased() }
    }

    private static func alternateSymbols(for symbol: String, keyboardType: UIKeyboardType) -> [String] {
        switch symbol {
        case "0": return ["0", "°"]
        case "-": return ["-", "–", "—", "•"]
        case "/": return ["/", "\\"]
        case "$": return ["$", "¢", "€", "£", "¥", "₩"]
        case "&": return ["&", "§"]
        case "\"": return ["\"", "“", "”", "„", "«", "»"]
        case ".":
            switch keyboardType {
            case .URL, .webSearch, .emailAddress: return [".", ".com", ".net", ".org", ".edu"]
            default: return [".", "…"]
            }
        case ",": return [",", "„"]
        case "?": return ["?", "¿"]
        case "!": return ["!", "¡"]
        case "'": return ["'", "’", "‘", "`"]
        case "=": return ["=", "≠", "≈"]
        case "%": return ["%", "‰"]
        default: return []
        }
    }
}
