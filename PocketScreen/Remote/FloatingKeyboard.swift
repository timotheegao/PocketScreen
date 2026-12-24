import SwiftUI

/// Keep the keyboard inside the available window, including during Stage Manager resizes.
/// An anchor is a fraction of the *available travel*, so a keyboard parked at an edge
/// stays at that edge even when the keyboard itself changes size.
struct FloatingKeyboardLayout {
    let bounds: CGRect
    let size: CGSize
    let inset: CGFloat
    let header: CGFloat
    let row: CGFloat

    init(window: CGSize, safeArea: EdgeInsets, field: CGPoint? = nil) {
        let wide = window.width > 520
        let low = window.height < 520
        let margin: CGFloat = wide ? 12 : 5
        let left = safeArea.leading + margin
        let top = safeArea.top + 5
        bounds = CGRect(x: left, y: top,
                        width: max(0, window.width - left - safeArea.trailing - margin),
                        height: max(0, window.height - top - safeArea.bottom - margin))
        let width = min(bounds.width, low ? 650 : 842)
        let preferredHeight: CGFloat = low ? 201 : wide ? 274 : 254
        var height = min(preferredHeight, bounds.height, window.height * (low ? 0.53 : 0.47))
        if let field, low {
            // In landscape a centered search field can overlap both ends of
            // the keyboard's travel. Keep a usable row height on small phones.
            let room = max(field.y - bounds.minY, bounds.maxY - field.y) - 22
            height = min(height, max(150, room))
        }
        size = CGSize(width: width, height: height)
        inset = min(width / 80, height / 32)
        header = min(height * 0.17, 44)
        row = max(0, height - header - inset) / 4
    }

    func moved(_ anchor: CGPoint, by delta: CGSize) -> CGPoint {
        func axis(_ fraction: CGFloat, _ movement: CGFloat, _ travel: CGFloat) -> CGFloat {
            travel > 0 ? min(1, max(0, fraction + movement / travel)) : fraction
        }
        return CGPoint(x: axis(anchor.x, delta.width, bounds.width - size.width),
                       y: axis(anchor.y, delta.height, bounds.height - size.height))
    }

    func center(_ anchor: CGPoint) -> CGPoint {
        CGPoint(x: bounds.minX + size.width / 2 + (bounds.width - size.width) * anchor.x,
                y: bounds.minY + size.height / 2 + (bounds.height - size.height) * anchor.y)
    }

    /// Keep the preferred position unless the keyboard would obscure the new focus.
    /// Moving for a field is temporary and never changes the saved drag position.
    func avoiding(_ field: CGPoint?, from anchor: CGPoint) -> CGPoint {
        guard let field else { return anchor }
        let position = center(anchor)
        guard abs(position.x - field.x) < size.width / 2 + 18,
              abs(position.y - field.y) < size.height / 2 + 28 else { return anchor }
        let other = CGPoint(x: anchor.x, y: field.y > bounds.midY ? 0 : 1)
        return abs(center(other).y - field.y) > abs(position.y - field.y) ? other : anchor
    }
}

struct FloatingKeyboard: View {
    let keyboard: RemoteKeyboard
    let focusPoint: CGPoint?
    let onInput: () -> Void
    let useSystemKeyboard: () -> Void
    let close: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @SceneStorage("remote.keyboard.x") private var x = 0.5
    @SceneStorage("remote.keyboard.y") private var y = -1.0
    @GestureState private var translation = CGSize.zero
    @State private var positionedByUser = false
    @State private var page = Page.letters
    @State private var chinese = false
    @State private var composer = PinyinComposer()
    @State private var index: PinyinIndex?

    private enum Page { case letters, numbers, symbols }

    private func anchor(in layout: FloatingKeyboardLayout, field: CGPoint?) -> CGPoint {
        let travel = layout.bounds.height - layout.size.height
        // On tablets leave room for the Dock, until the user parks the keyboard.
        let home = layout.bounds.width > 600 && travel > 290 ? 1 - 48 / travel : 1
        let preferred = CGPoint(x: x, y: y < 0 ? home : y)
        return positionedByUser ? preferred : layout.avoiding(field, from: preferred)
    }
    private var shifted: Bool { keyboard.armed.contains(.shift) || keyboard.locked.contains(.shift) }
    private var composing: Bool { !composer.draft.isEmpty }
    private var acceptsPinyin: Bool {
        chinese && keyboard.armed.isEmpty && keyboard.locked.isEmpty && !keyboard.hasPhysicalKeys
    }

    var body: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            let field = focusPoint.map { CGPoint(x: $0.x - origin.x, y: $0.y - origin.y) }
            let layout = FloatingKeyboardLayout(window: proxy.size, safeArea: proxy.safeAreaInsets, field: field)
            let shape = RoundedRectangle(cornerRadius: layout.size.width > 520 ? 22 : 16, style: .continuous)
            let anchor = anchor(in: layout, field: field)
            let moved = layout.moved(anchor, by: translation)
            VStack(spacing: 0) {
                toolbar(layout, anchor: anchor).frame(height: layout.header)
                rows(layout)
            }
            .padding(.horizontal, layout.inset)
            .padding(.bottom, layout.inset)
            .frame(width: layout.size.width, height: layout.size.height)
            .background(.ultraThinMaterial, in: shape)
            .background(shape.fill(.white.opacity(0.3)).shadow(color: .black.opacity(0.28), radius: 14, y: 5))
            .overlay(shape.strokeBorder(.white.opacity(0.6), lineWidth: 0.8).allowsHitTesting(false))
            .contentShape(shape)
            .environment(\.colorScheme, .light)
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .position(layout.center(moved))
        }
        .task { index = await PinyinIndex.shared.value }
    }

    private func toolbar(_ layout: FloatingKeyboardLayout, anchor: CGPoint) -> some View {
        let expanded = layout.size.width > 520
        return HStack(spacing: 0) {
            if composing {
                handle(layout, anchor: anchor)
                candidateStrip
            } else {
                tool("escape", name: "Escape", title: "esc") { keyboard.tap(0xff1b) }
                if expanded {
                    tool("tab", name: "Tab", icon: "arrow.right.to.line") { keyboard.tap(0xff09) }
                }
                modifier(.control)
                modifier(.option)
                modifier(.command)
                handle(layout, anchor: anchor)
                if !expanded {
                    tool("tab", name: "Tab", icon: "arrow.right.to.line") { keyboard.tap(0xff09) }
                }
                tool("undo", name: "Undo", icon: "arrow.uturn.backward") {
                    keyboard.chord(0x7a, modifiers: [.command])
                }
                if expanded {
                    tool("copy", name: "Copy on Mac", icon: "doc.on.doc") {
                        keyboard.chord(0x63, modifiers: [.command])
                    }
                    tool("paste", name: "Paste Current Mac Clipboard", icon: "doc.on.clipboard") {
                        keyboard.chord(0x76, modifiers: [.command])
                    }
                }
                tool("system", name: "System Keyboard", icon: "keyboard", action: useSystemKeyboard)
            }
            tool("close", name: "Hide Keyboard", icon: "keyboard.chevron.compact.down", action: close)
                .frame(width: composing ? 44 : nil)
        }
        .font(.system(size: expanded ? 17 : 15, weight: .medium))
        .buttonStyle(.plain)
    }

    private func handle(_ layout: FloatingKeyboardLayout, anchor: CGPoint) -> some View {
        Capsule()
            .fill(.black.opacity(translation == .zero ? 0.24 : 0.52))
            .frame(width: layout.size.width > 520 ? 52 : 36, height: 5)
            .frame(width: composing ? min(72, layout.size.width * 0.16) : layout.size.width * 0.16,
                   height: layout.header)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($translation) { value, translation, _ in translation = value.translation }
                .onEnded { value in
                    let result = layout.moved(anchor, by: value.translation)
                    positionedByUser = true
                    x = result.x
                    y = result.y
                })
            .onTapGesture(count: 2) {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.23)) {
                    positionedByUser = true
                    x = 0.5
                    y = -1
                }
            }
            .accessibilityElement()
            .accessibilityLabel(Text("Move Keyboard"))
            .accessibilityIdentifier("floating.drag")
            .accessibilityAdjustableAction { direction in
                positionedByUser = true
                y = min(1, max(0, anchor.y + (direction == .increment ? -0.25 : 0.25)))
            }
    }

    private func tool(_ id: String, name: LocalizedStringKey, title: String = "", icon: String? = nil,
                      action: @escaping () -> Void) -> some View {
        Button {
            onInput()
            action()
        } label: {
            Group {
                if let icon { Image(systemName: icon) }
                else { Text(verbatim: title) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(name))
        .accessibilityIdentifier("floating.\(id)")
    }

    private func modifier(_ key: RemoteModifier) -> some View {
        let locked = keyboard.locked.contains(key)
        let active = locked || keyboard.armed.contains(key)
        return Button {
            onInput()
            keyboard.toggle(key)
        } label: {
            Group {
                if key == .shift {
                    Image(systemName: locked ? "capslock.fill" : active ? "shift.fill" : "shift")
                } else {
                    Text(verbatim: key.rawValue)
                        .font(.system(size: 19, weight: .medium))
                        .frame(width: 32, height: 28)
                        .foregroundStyle(active ? Color.white : .primary)
                        .background(active ? Color.blue : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(alignment: .topTrailing) {
                            if locked { Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(.white) }
                        }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(String(localized: String.LocalizationValue(key.label)))
        .accessibilityValue(locked ? String(localized: "Locked") : active ? String(localized: "Use Once") : "")
        .accessibilityHint(Text("Tap once to use for the next key. Tap twice to lock."))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityAction(named: Text(locked ? "Release Modifier" : "Lock Modifier")) {
            keyboard.setLocked(key, !locked)
        }
        .accessibilityIdentifier("floating.modifier.\(key.label)")
    }

    private var candidateStrip: some View {
        let choices = index?.candidates(for: composer.draft) ?? []
        return HStack(spacing: 6) {
            Button {
                onInput()
                keyboard.commit(composer.takeLiteral())
            } label: {
                Text(verbatim: composer.draft).truncationMode(.head)
                    .foregroundStyle(.blue).padding(.horizontal, 6)
                    .frame(maxWidth: 112, maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("floating.literal")
            Divider().padding(.vertical, 8)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(choices.indices, id: \.self) { position in
                        let choice = choices[position]
                        Button { commit(choice) } label: {
                            Text(verbatim: choice.text)
                                .font(.system(size: 19, weight: position == 0 ? .semibold : .regular))
                                .padding(.horizontal, 10)
                                .frame(minWidth: 44, maxHeight: .infinity)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("floating.candidate.\(position)")
                    }
                }
            }
            .scrollIndicators(.hidden)
            .id(composer.draft)
        }
    }

    private func commit(_ choice: PinyinComposer.Candidate) {
        guard let selected = composer.select(choice) else { return }
        onInput()
        keyboard.commit(selected)
    }

    private func key(_ letter: Character) -> some View {
        let title = String(letter)
        return Button {
            onInput()
            if composing && !letter.isLetter {
                // A punctuation tap confirms a complete phrase in one operation. Don't
                // insert punctuation ahead of an unfinished local composition.
                guard let choice = index?.candidates(for: composer.draft).first,
                      choice.spelling == composer.draft, let selected = composer.select(choice) else { return }
                keyboard.commit(selected + title)
            } else if acceptsPinyin && letter.isLetter {
                composer.append(letter)
            } else {
                keyboard.commit(title)
            }
        } label: {
            Text(verbatim: shifted ? title.uppercased() : title)
        }
        .accessibilityIdentifier("floating.key.\(title)")
    }

    @ViewBuilder
    private func rows(_ layout: FloatingKeyboardLayout) -> some View {
        let unit = (layout.size.width - 2 * layout.inset) / 10
        let letters = page == .letters
        let second = page == .numbers
        let regular = KeyCapStyle(layout: layout, kind: .regular, reduceMotion: reduceMotion)
        let special = KeyCapStyle(layout: layout, kind: .special, reduceMotion: reduceMotion)
        let font = Font.system(size: min(21, layout.row * 0.43))
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                characters(letters ? "qwertyuiop" : second ? "1234567890" : "[]{}#%^*+=")
            }
            HStack(spacing: 0) {
                characters(letters ? "asdfghjkl" : second ? "-/:;()$&@\"" : "_\\|~<>€£¥•")
            }
            .padding(.horizontal, letters ? unit * 0.5 : 0)
            HStack(spacing: 0) {
                Group {
                    if letters {
                        if composing {
                            Button { composer = PinyinComposer() } label: { Image(systemName: "xmark") }
                                .accessibilityIdentifier("floating.cancel")
                                .accessibilityLabel(Text("Cancel"))
                        } else {
                            modifier(.shift)
                        }
                    } else {
                        Button(second ? "#+=" : "123") { page = second ? .symbols : .numbers }
                            .font(.system(size: 14, weight: .medium))
                            .accessibilityIdentifier("floating.symbols")
                    }
                }
                .buttonStyle(special)
                .frame(width: unit * 1.5)
                characters(letters ? "zxcvbnm" : ".,?!'`@")
                // A repeat started in the local draft must never delete Mac text.
                Group {
                    if composing {
                        Button { onInput(); composer.delete() } label: { Image(systemName: "delete.left") }
                    } else {
                        Button { onInput(); keyboard.tap(0xff08) } label: { Image(systemName: "delete.left") }
                            .buttonRepeatBehavior(.enabled)
                    }
                }
                .buttonStyle(special)
                .frame(width: unit * 1.5)
                .accessibilityLabel(Text("Delete"))
                .accessibilityIdentifier("floating.delete")
            }
            bottomRow(unit: unit, regular: regular, special: special, layout: layout)
        }
        .buttonStyle(regular)
        .font(font)
    }

    private func characters(_ string: String) -> some View {
        ForEach(Array(string), id: \.self) { character in key(character) }
    }

    private func bottomRow(unit: CGFloat, regular: KeyCapStyle, special: KeyCapStyle,
                           layout: FloatingKeyboardLayout) -> some View {
        let letters = page == .letters
        let punctuation = chinese && letters
        return HStack(spacing: 0) {
            Button(letters ? "123" : "ABC") {
                composer = PinyinComposer()
                page = letters ? .numbers : .letters
            }
            .frame(width: unit * 1.25)
            .accessibilityLabel(letters ? Text("Numbers and Symbols") : Text("Letters"))
            .accessibilityIdentifier("floating.numbers")
            Button {
                // Release software modifiers in order without interrupting a
                // pending chord or dropping the user's external keyboard state.
                keyboard.clear()
                for key in keyboard.locked { keyboard.setLocked(key, false) }
                chinese.toggle()
                page = .letters
                composer = PinyinComposer()
            } label: {
                Text(verbatim: chinese ? "En" : "中")
            }
            .frame(width: unit)
            .accessibilityLabel(chinese ? Text("English") : Text("Pinyin"))
            .accessibilityIdentifier("floating.language")
            arrow("left", name: "Left Arrow", code: 0xff51).frame(width: unit)
            arrow("right", name: "Right Arrow", code: 0xff53).frame(width: unit)
            if letters { key(punctuation ? "，" : ",").frame(width: unit).buttonStyle(regular) }
            Button {
                if composing {
                    if let choice = index?.candidates(for: composer.draft).first { commit(choice) }
                } else {
                    onInput()
                    keyboard.tap(32)
                }
            } label: {
                Text(chinese ? "Pinyin" : "Space")
            }
            .buttonStyle(regular)
            .accessibilityIdentifier("floating.space")
            if letters { key(punctuation ? "。" : ".").frame(width: unit).buttonStyle(regular) }
            Button {
                onInput()
                if composing { keyboard.commit(composer.takeLiteral()) }
                else { keyboard.tap(0xff0d) }
            } label: { Image(systemName: "return").font(.system(size: 18, weight: .medium)) }
            .buttonStyle(KeyCapStyle(layout: layout, kind: .primary, reduceMotion: reduceMotion))
            .frame(width: unit * 1.65)
            .accessibilityLabel(Text("Return Key"))
            .accessibilityIdentifier("floating.return")
        }
        .buttonStyle(special)
        .font(.system(size: min(16, layout.row * 0.38), weight: .medium))
    }

    private func arrow(_ direction: String, name: LocalizedStringKey, code: UInt32) -> some View {
        Button { onInput(); keyboard.tap(code) } label: { Image(systemName: "arrow.\(direction)") }
            .accessibilityLabel(Text(name))
            .accessibilityIdentifier("floating.\(direction)")
            .buttonRepeatBehavior(.enabled)
    }
}

private struct KeyCapStyle: ButtonStyle {
    enum Kind { case regular, special, primary }
    let layout: FloatingKeyboardLayout
    let kind: Kind
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let shape = RoundedRectangle(cornerRadius: layout.size.width > 520 ? 8 : 6, style: .continuous)
        let fill = switch kind {
        case .regular: Color.white.opacity(pressed ? 0.42 : 0.80)
        case .special: Color(red: 0.52, green: 0.55, blue: 0.62).opacity(pressed ? 0.6 : 0.32)
        case .primary: Color.blue.opacity(pressed ? 0.68 : 0.96)
        }
        return configuration.label
            .foregroundStyle(kind == .primary ? Color.white : .primary)
            .frame(maxWidth: .infinity)
            .frame(height: max(0, layout.row - 6))
            .background(shape.fill(fill).shadow(color: .black.opacity(pressed ? 0 : 0.18), radius: 0.5, y: 1))
            .scaleEffect(pressed && !reduceMotion ? 0.94 : 1)
            .padding(.vertical, 3)
            .padding(.horizontal, layout.size.width > 520 ? 3 : 2)
            .contentShape(Rectangle())
    }
}
