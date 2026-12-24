import GameController
import SwiftUI
import UIKit

enum RemoteFocus: Equatable { case none, hardware, software }

struct RemoteKeyboardResponderView: UIViewRepresentable {
    let keyboard: RemoteKeyboard
    let focus: RemoteFocus
    let generation: UInt64
    let epoch: UInt64
    let onWindow: (Bool) -> Void
    let onInput: () -> Bool
    var close: () -> Void = {}

    func makeUIView(context: Context) -> RemoteResponderHost { RemoteResponderHost(keyboard: keyboard) }

    func updateUIView(_ view: RemoteResponderHost, context: Context) {
        view.onWindow = onWindow
        view.onInput = onInput
        view.software.close = close
        view.reconcileFocus(focus, generation: generation, epoch: epoch)
    }

    static func dismantleUIView(_ view: RemoteResponderHost, coordinator: Void) {
        view.detach()
    }
}

final class RemoteResponderHost: UIView {
    let hardware: HardwareKeyView
    let software: RemoteKeyField
    let keyboard: RemoteKeyboard
    var onWindow: (Bool) -> Void = { _ in }
    var onInput: () -> Bool = { true }
    private var focus = RemoteFocus.none
    private var generation: UInt64 = 0
    private var epoch: UInt64 = 0
    private var retry: Task<Void, Never>?

    init(keyboard: RemoteKeyboard) {
        self.keyboard = keyboard
        hardware = HardwareKeyView(keyboard: keyboard)
        software = RemoteKeyField(keyboard: keyboard)
        super.init(frame: .zero)
        for child in [hardware as UIView, software] {
            child.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
            addSubview(child)
        }
        hardware.pressInput = { [weak self] in self?.onInput() ?? false }
        software.pressInput = { [weak self] in self?.onInput() ?? false }
        software.onInput = { [weak self] in _ = self?.onInput() }
        accessibilityElementsHidden = true
        NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)),
                                               name: UIWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)),
                                               name: UIWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardDisconnected),
                                               name: .GCKeyboardDidDisconnect, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        reportWindow()
        applyFocus()
    }

    @objc private func windowChanged(_ notification: Notification) {
        guard (notification.object as? UIWindow) === window else { return }
        reportWindow()
        applyFocus()
    }

    @objc private func keyboardDisconnected() { keyboard.releaseAll() }

    private func reportWindow() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            onWindow(window?.isKeyWindow == true)
        }
    }

    func reconcileFocus(_ desired: RemoteFocus, generation: UInt64, epoch: UInt64) {
        if self.generation != generation {
            keyboard.abandonRetiredGeneration()
        } else if self.epoch != epoch || (focus != desired && focus != .none) {
            keyboard.releaseAll()
        }
        let changed = focus != desired || self.generation != generation || self.epoch != epoch
        focus = desired
        self.generation = generation
        self.epoch = epoch
        if changed { applyFocus() }
    }

    private func applyFocus() {
        retry?.cancel()
        if !applyOnce() {
            retry = Task { [weak self] in
                await Task.yield()
                if !Task.isCancelled { _ = self?.applyOnce() }
            }
        }
    }

    private func applyOnce() -> Bool {
        let desired = window?.isKeyWindow == true && window?.windowScene?.activationState == .foregroundActive
            ? focus : .none
        hardware.wantsFocus = desired == .hardware
        software.wantsFocus = desired == .software
        if !hardware.wantsFocus, hardware.isFirstResponder { _ = hardware.resignFirstResponder() }
        if !software.wantsFocus, software.isFirstResponder { _ = software.resignFirstResponder() }
        guard desired != .none, let window else { return true }
        if let responder = firstResponder(in: window), responder !== hardware, responder !== software { return false }
        if window.rootViewController?.presentedViewController?.isBeingDismissed == true { return false }
        if desired == .hardware { return hardware.isFirstResponder || hardware.becomeFirstResponder() }
        software.fitAccessory()
        return software.isFirstResponder || software.becomeFirstResponder()
    }

    private func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for child in view.subviews {
            if let responder = firstResponder(in: child) { return responder }
        }
        return nil
    }

    func detach() {
        NotificationCenter.default.removeObserver(self)
        retry?.cancel()
        focus = .none
        _ = applyOnce()
        keyboard.releaseAll()
    }
}

@MainActor
private final class PhysicalPresses {
    let keyboard: RemoteKeyboard
    private var captured: [UInt32] = []

    init(_ keyboard: RemoteKeyboard) { self.keyboard = keyboard }

    func began(_ presses: Set<UIPress>, acceptsText: Bool, permit: () -> Bool) -> Set<UIPress> {
        // A rejected batch may cancel a sensitive operation. Keep the whole batch local.
        guard !presses.isEmpty, permit() else { return [] }
        var remaining = presses
        let translated = presses.compactMap { press -> (UIPress, UIKey, UInt32)? in
            guard let key = press.key else { return nil }
            let usage = UInt32(key.keyCode.rawValue)
            let symbol = key.characters.unicodeScalars.count > 1 && usage < 0x28 ? 0
                : MacKeyMapping.symbol(usage: usage, characters: key.characters,
                                       ignoringModifiers: key.charactersIgnoringModifiers, flags: key.modifierFlags)
            guard symbol != 0 || (acceptsText && key.characters.unicodeScalars.count > 1) else { return nil }
            let physical = symbol >= 0xff00 && symbol <= 0xffff
            guard acceptsText || physical || !key.modifierFlags.intersection([.command, .control, .alternate]).isEmpty
            else { return nil }
            return (press, key, symbol)
        }.sorted { RemoteKeyboard.isModifier($0.2) && !RemoteKeyboard.isModifier($1.2) }
        for (press, key, symbol) in translated {
            remaining.remove(press)
            let usage = UInt32(key.keyCode.rawValue)
            guard !captured.contains(usage) else { continue }
            captured.append(usage)
            if symbol == 0 { keyboard.commit(key.characters) }
            else { keyboard.hardwareDown(usage: usage, symbol: symbol, flags: key.modifierFlags) }
        }
        return remaining
    }

    func ended(_ presses: Set<UIPress>) -> Set<UIPress> {
        var capturedPresses: [UInt32: UIPress] = [:]
        for press in presses {
            if let key = press.key { capturedPresses[UInt32(key.keyCode.rawValue)] = press }
        }
        var remaining = presses
        for usage in captured.reversed() {
            guard let press = capturedPresses[usage] else { continue }
            remaining.remove(press)
            keyboard.hardwareUp(usage: usage)
            captured.removeAll { $0 == usage }
        }
        return remaining
    }

    func cancel() {
        captured.removeAll()
        keyboard.releaseAll()
    }
}

final class HardwareKeyView: UIView {
    private let keys: PhysicalPresses
    var wantsFocus = false
    var pressInput: () -> Bool = { true }
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    override var canBecomeFirstResponder: Bool { wantsFocus }

    init(keyboard: RemoteKeyboard) {
        keys = PhysicalPresses(keyboard)
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = keys.began(presses, acceptsText: true, permit: pressInput)
        if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = keys.ended(presses)
        if !remaining.isEmpty { super.pressesEnded(remaining, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = keys.ended(presses)
        keys.cancel()
        if !remaining.isEmpty { super.pressesCancelled(remaining, with: event) }
    }

    override func resignFirstResponder() -> Bool {
        keys.cancel()
        return super.resignFirstResponder()
    }
}

final class RemoteKeyField: UITextField, UITextFieldDelegate {
    private let keyboard: RemoteKeyboard
    private let keys: PhysicalPresses
    private var updatingComposition = false
    var close: () -> Void = {}
    var onInput: () -> Void = {}
    var pressInput: () -> Bool = { true }
    var wantsFocus = false
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    override var canBecomeFirstResponder: Bool { wantsFocus }

    init(keyboard: RemoteKeyboard) {
        self.keyboard = keyboard
        keys = PhysicalPresses(keyboard)
        super.init(frame: .zero)
        delegate = self
        let accessory = RemoteInputAccessory(keyboard: keyboard, onInput: { [weak self] in self?.onInput() },
                                             close: { [weak self] in self?.close() })
        accessory.onHeightChange = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, isFirstResponder else { return }
                reloadInputViews()
            }
        }
        inputAccessoryView = accessory
        // Leave keyboard presentation to UIKit, including when a hardware keyboard is attached.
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

    func fitAccessory() {
        if let window, let accessory = inputAccessoryView as? RemoteInputAccessory, accessory.window == nil {
            accessory.fit(width: window.bounds.width, insets: window.safeAreaInsets)
        }
    }

    override func resignFirstResponder() -> Bool {
        keys.cancel()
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
        keyboard.commit(text)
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
        guard markedTextRange == nil else { super.pressesBegan(presses, with: event); return }
        let remaining = keys.began(presses, acceptsText: textInputMode?.primaryLanguage?.hasPrefix("en") == true,
                                   permit: pressInput)
        if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = keys.ended(presses)
        if !remaining.isEmpty { super.pressesEnded(remaining, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = keys.ended(presses)
        keys.cancel()
        if !remaining.isEmpty { super.pressesCancelled(remaining, with: event) }
    }
}

/// UIKit positions the accessory above the system keyboard and its IME candidate strip.
private final class RemoteInputAccessory: UIInputView {
    private lazy var height = heightAnchor.constraint(equalToConstant: barHeight)
    private var barHeight: CGFloat = 99
    var onHeightChange: (() -> Void)?

    init(keyboard: RemoteKeyboard, onInput: @escaping () -> Void, close: @escaping () -> Void) {
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 99), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        height.priority = .defaultHigh
        height.isActive = true
        backgroundColor = UIColor(white: 0.10, alpha: 1)
        let content = UIHostingConfiguration {
            KeyboardAccessoryBar(keyboard: keyboard, onInput: onInput, close: close)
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
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: barHeight)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
