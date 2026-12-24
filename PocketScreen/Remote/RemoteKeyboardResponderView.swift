import SwiftUI
import UIKit
import GameController

struct RemoteKeyboardResponderView: UIViewRepresentable {
    let keyboard: RemoteKeyboard
    let visible: Bool
    let onInput: () -> Void
    var acceptsHardwareInput = false
    var onAccessoryOverlap: (CGFloat) -> Void = { _ in }

    func makeUIView(context: Context) -> RemoteKeyField {
        RemoteKeyField(keyboard: keyboard)
    }

    func updateUIView(_ view: RemoteKeyField, context: Context) {
        view.onInput = onInput
        view.onAccessoryOverlap = onAccessoryOverlap
        view.configureFocus(requested: visible, allowsHardware: acceptsHardwareInput)
    }

    static func dismantleUIView(_ view: RemoteKeyField, coordinator: Void) {
        view.onAccessoryOverlap = { _ in }
        view.configureFocus(requested: false, allowsHardware: false)
    }
}

final class RemoteKeyField: UITextField, UITextFieldDelegate {
    private struct HeldKey {
        let symbol: UInt32
        let modifiers: [UInt32]
    }

    private let keyboard: RemoteKeyboard
    private var updatingComposition = false
    private var pressed: [UIKeyboardHIDUsage: HeldKey] = [:]
    private var pressOrder: [UIKeyboardHIDUsage] = []
    var onInput: () -> Void = {}
    var wantsFocus = false
    var onAccessoryOverlap: (CGFloat) -> Void = { _ in }
    private var pendingMeasurement = false
    private var lastOverlap: CGFloat = 0
    private var softwareRequested = false
    private var capturesHardware = false
    private var hardwareOnly = false
    private var shortcutBar: RemoteInputAccessory?
    private let suppressedKeyboard = UIView(frame: .zero)

    init(keyboard: RemoteKeyboard) {
        self.keyboard = keyboard
        super.init(frame: .zero)
        delegate = self
        let accessory = RemoteInputAccessory(keyboard: keyboard) { [weak self] in self?.onInput() }
        accessory.onHeightChange = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, isFirstResponder else { return }
                reloadInputViews()
            }
        }
        accessory.onLayout = { [weak self] in self?.scheduleMeasurement() }
        for name in [UIResponder.keyboardDidChangeFrameNotification, UIResponder.keyboardDidShowNotification,
                     UIResponder.keyboardDidHideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardFrameChanged), name: name, object: nil)
        }
        shortcutBar = accessory
        inputAccessoryView = accessory
        for name in [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged), name: name, object: nil)
        }
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        autocorrectionType = .no
        spellCheckingType = .no
        autocapitalizationType = .none
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        textColor = .clear
        tintColor = .clear
        accessibilityElementsHidden = true
        isAccessibilityElement = false
        addTarget(self, action: #selector(commitText), for: .editingChanged)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        applyFocus()
    }

    @objc nonisolated private func keyboardFrameChanged() {
        Task { @MainActor [weak self] in self?.scheduleMeasurement() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scheduleMeasurement()
    }

    // Some iPad rotations update the SwiftUI keyboard safe area before UIKit
    // repositions the accessory. Reconcile only the residual overlap, never a
    // second full keyboard height, and leave floating keyboards alone.
    static func dockedOverlap(bottom: CGFloat, bar: CGRect, windowBounds: CGRect) -> CGFloat {
        guard !bar.isEmpty, bar.intersection(windowBounds).width >= windowBounds.width * 0.9,
              bar.minY > windowBounds.minY, bar.minY < bottom else { return 0 }
        return min(bar.height, (bottom - bar.minY).rounded(.up))
    }

    private func scheduleMeasurement() {
        guard !pendingMeasurement else { return }
        pendingMeasurement = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            pendingMeasurement = false
            var overlap: CGFloat = 0
            if softwareRequested, isFirstResponder, let window, let bar = shortcutBar,
               let keyboardWindow = bar.window, !bar.isHidden {
                let rect = bar.convert(bar.bounds, to: keyboardWindow)
                let frame = window.convert(rect, from: keyboardWindow)
                let bottom = convert(bounds, to: window).maxY
                overlap = Self.dockedOverlap(bottom: bottom, bar: frame, windowBounds: window.bounds)
            }
            if overlap != lastOverlap {
                lastOverlap = overlap
                onAccessoryOverlap(overlap)
            }
        }
    }

    @objc nonisolated private func keyboardChanged() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.configureFocus(requested: self.softwareRequested, allowsHardware: self.capturesHardware)
        }
    }

    func configureFocus(requested: Bool, allowsHardware: Bool,
                        attached: Bool = GCKeyboard.coalesced != nil) {
        softwareRequested = requested
        capturesHardware = allowsHardware
        let capture = !requested && allowsHardware && attached
        // A connected keyboard should not force the on-screen accessory or
        // steal focus from sheets. Tear down held keys when changing paths.
        if hardwareOnly != capture {
            if isFirstResponder { _ = resignFirstResponder() }
            hardwareOnly = capture
            inputView = capture ? suppressedKeyboard : nil
            inputAccessoryView = capture ? nil : shortcutBar
        }
        wantsFocus = requested || capture
        applyFocus()
        scheduleMeasurement()
    }

    func applyFocus() {
        guard let window else { return }
        // UIKit can host a floating keyboard in a narrower window than the app.
        // Once attached, its own layout pass determines the accessory width.
        if let accessory = inputAccessoryView as? RemoteInputAccessory, accessory.window == nil {
            accessory.fit(width: window.bounds.width, insets: window.safeAreaInsets)
        }
        if wantsFocus, !isFirstResponder { becomeFirstResponder() }
        if !wantsFocus, isFirstResponder { _ = resignFirstResponder() }
    }

    override func resignFirstResponder() -> Bool {
        for usage in pressOrder.reversed() { release(usage) }
        updatingComposition = true
        defer { updatingComposition = false }
        text = ""
        return super.resignFirstResponder()
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }

    @objc private func commitText() {
        // UITextField keeps marked text local to the IME until composition commits.
        guard wantsFocus, !updatingComposition, markedTextRange == nil, let text, !text.isEmpty else { return }
        self.text = ""
        onInput()
        for scalar in text.unicodeScalars {
            if let symbol = RemoteKeyboard.keysym(scalar) { keyboard.tap(symbol) }
        }
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        updatingComposition = true
        super.setMarkedText(markedText, selectedRange: selectedRange)
        updatingComposition = false
    }

    override func insertText(_ text: String) {
        guard wantsFocus else { return }
        super.insertText(text)
        commitText()
    }

    override func unmarkText() {
        super.unmarkText()
        commitText()
    }

    override func deleteBackward() {
        guard wantsFocus else { return }
        if markedTextRange != nil || hasText {
            super.deleteBackward()
        } else {
            onInput()
            keyboard.tap(0xff08)
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        guard wantsFocus, markedTextRange == nil else { return false }
        commitText()
        onInput()
        keyboard.tap(0xff0d)
        return false
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var remaining = presses
        let keys = presses.compactMap { press -> (UIPress, UIKey, UInt32)? in
            guard let key = press.key, let symbol = hardwareSymbol(key) else { return nil }
            return (press, key, symbol)
        }.sorted { Self.isModifier($0.2) && !Self.isModifier($1.2) }

        for (press, key, symbol) in keys {
            remaining.remove(press)
            if pressed[key.keyCode] != nil { continue }
            onInput()
            let modifiers = Self.isModifier(symbol) ? [] : keyboard.consumeModifiers()
            let produced = modifiers.contains(RemoteModifier.shift.keysym) ? RemoteKeyboard.shifted(symbol) : symbol
            pressed[key.keyCode] = HeldKey(symbol: produced, modifiers: modifiers)
            pressOrder.append(key.keyCode)
            keyboard.transition(produced, down: true)
        }
        if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = end(presses)
        if !remaining.isEmpty { super.pressesEnded(remaining, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = end(presses)
        if !remaining.isEmpty { super.pressesCancelled(remaining, with: event) }
    }

    private func end(_ presses: Set<UIPress>) -> Set<UIPress> {
        let captured = presses.compactMap { press -> UIKeyboardHIDUsage? in
            guard let usage = press.key?.keyCode, pressed[usage] != nil else { return nil }
            return usage
        }
        for usage in pressOrder.reversed() where captured.contains(usage) { release(usage) }
        return presses.filter { press in
            guard let usage = press.key?.keyCode else { return true }
            return !captured.contains(usage)
        }
    }

    private func release(_ usage: UIKeyboardHIDUsage) {
        guard let key = pressed.removeValue(forKey: usage) else { return }
        pressOrder.removeAll { $0 == usage }
        keyboard.transition(key.symbol, down: false)
        keyboard.releaseModifiers(key.modifiers)
    }

    private static func isModifier(_ symbol: UInt32) -> Bool { (0xffe1...0xffee).contains(symbol) }

    private func hardwareSymbol(_ key: UIKey) -> UInt32? {
        switch key.keyCode {
        case .keyboardLeftShift: return 0xffe1
        case .keyboardRightShift: return 0xffe2
        case .keyboardLeftControl: return 0xffe3
        case .keyboardRightControl: return 0xffe4
        case .keyboardLeftAlt: return 0xffe7
        case .keyboardRightAlt: return 0xffe8
        case .keyboardLeftGUI: return 0xffeb
        case .keyboardRightGUI: return 0xffec
        case .keyboardEscape: return 0xff1b
        case .keyboardTab: return 0xff09
        default: break
        }
        guard markedTextRange == nil else { return nil }
        switch key.keyCode {
        case .keyboardReturnOrEnter, .keypadEnter: return 0xff0d
        case .keyboardDeleteOrBackspace: return 0xff08
        case .keyboardDeleteForward: return 0xffff
        case .keyboardLeftArrow: return 0xff51
        case .keyboardUpArrow: return 0xff52
        case .keyboardRightArrow: return 0xff53
        case .keyboardDownArrow: return 0xff54
        case .keyboardHome: return 0xff50
        case .keyboardEnd: return 0xff57
        case .keyboardPageUp: return 0xff55
        case .keyboardPageDown: return 0xff56
        default: break
        }
        let shortcut = !key.modifierFlags.intersection([.command, .control, .alternate]).isEmpty
        let english = textInputMode?.primaryLanguage?.hasPrefix("en") == true
        guard shortcut || english else { return nil }
        let characters = shortcut ? key.charactersIgnoringModifiers : key.characters
        guard characters.unicodeScalars.count == 1, let scalar = characters.unicodeScalars.first else { return nil }
        return RemoteKeyboard.keysym(scalar)
    }
}

/// UIKit positions the accessory above the system keyboard and its IME candidate strip.
private final class RemoteInputAccessory: UIInputView {
    private lazy var height = heightAnchor.constraint(equalToConstant: barHeight)
    private var barHeight: CGFloat = 99
    var onHeightChange: (() -> Void)?
    var onLayout: (() -> Void)?

    init(keyboard: RemoteKeyboard, onInput: @escaping () -> Void) {
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 99), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        height.priority = .defaultHigh
        height.isActive = true
        backgroundColor = UIColor(white: 0.10, alpha: 1)
        let content = UIHostingConfiguration {
            KeyboardAccessoryBar(keyboard: keyboard, onInput: onInput)
        }.margins(.all, 0).makeContentView()
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    func fit(width: CGFloat, insets: UIEdgeInsets) {
        let available = width - insets.left - insets.right
        let next: CGFloat = available >= 534 ? 52 : 99
        let changedHeight = barHeight != next
        guard bounds.width != width || changedHeight else { return }
        barHeight = next
        height.constant = next
        frame.size = CGSize(width: width, height: next)
        invalidateIntrinsicContentSize()
        if changedHeight { onHeightChange?() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width > 0 { fit(width: bounds.width, insets: safeAreaInsets) }
        onLayout?()
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: barHeight)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
