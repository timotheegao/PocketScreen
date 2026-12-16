import SwiftUI

struct KeyboardAccessoryBar: View {
    let keyboard: RemoteKeyboard
    let onInput: () -> Void
    var close: (() -> Void)?
    @State private var group = Group.common

    private enum Group: String, CaseIterable {
        case common, edit, system, function, clipboard

        var title: LocalizedStringKey {
            switch self {
            case .common: "Common Keys"
            case .edit: "Editing"
            case .system: "System Shortcuts"
            case .function: "Function Keys"
            case .clipboard: "Clipboard"
            }
        }
    }

    private struct Key: Identifiable {
        let label: String
        let name: LocalizedStringKey
        let symbol: UInt32
        var modifiers: [RemoteModifier] = []
        var action: String?
        var id: String { action.map { "key.chord.\($0)" } ?? "key.\(String(symbol, radix: 16))" }
    }

    var body: some View {
        GeometryReader { geometry in
            SwiftUI.Group {
                if geometry.size.width >= 534 {
                    HStack(spacing: 8) { modifierKeys; keys }
                } else {
                    VStack(spacing: 3) { modifierKeys; keys }
                }
            }
            .padding(.horizontal, 4)
        }
        .buttonStyle(.plain)
        .environment(\.colorScheme, .dark)
    }

    private var modifierKeys: some View {
        HStack(spacing: 4) {
            ForEach(RemoteModifier.allCases, id: \.self) { modifier in
                let locked = keyboard.locked.contains(modifier)
                let selected = locked || keyboard.armed.contains(modifier)
                Button {
                    onInput()
                    keyboard.toggle(modifier)
                } label: {
                    cap(modifier.rawValue, selected: selected)
                        .overlay(alignment: .topTrailing) {
                            if locked {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 10, weight: .bold))
                                    .padding(3)
                            }
                        }
                }
                .accessibilityLabel(String(localized: String.LocalizationValue(modifier.label)))
                .accessibilityValue(locked ? String(localized: "Locked") : selected ? String(localized: "Use Once") : "")
                .accessibilityHint(Text("Tap once to use for the next key. Tap twice to lock."))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityAction(named: Text(locked ? "Release Modifier" : "Lock Modifier")) {
                    keyboard.setLocked(modifier, !locked)
                }
                .accessibilityIdentifier("key.modifier.\(modifier.label)")
            }
            Menu {
                ForEach(Group.allCases, id: \.self) { option in
                    Button {
                        group = option
                    } label: { Text(option.title) }
                    .accessibilityIdentifier("key.group.\(option.rawValue)")
                }
            } label: {
                Image(systemName: "square.grid.2x2").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(Text(group.title))
            .accessibilityIdentifier("key.groups")
            if let close {
                Button(action: close) {
                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Hide Shortcuts"))
                .accessibilityIdentifier("key.close")
            }
        }
    }

    private var keys: some View {
        ScrollView(.horizontal) {
            if group == .clipboard {
                ClipboardControls(keyboard: keyboard)
            } else {
                HStack(spacing: 4) {
                    ForEach(options) { key in
                        Button {
                            onInput()
                            if key.modifiers.isEmpty { keyboard.tap(key.symbol) }
                            else { keyboard.chord(key.symbol, modifiers: key.modifiers) }
                        } label: { cap(key.label) }
                        .accessibilityLabel(Text(key.name))
                        .accessibilityIdentifier(key.id)
                    }
                }
                .padding(.trailing, 12)
            }
        }
        .id(group)
        .scrollIndicators(.hidden)
    }

    private var options: [Key] {
        switch group {
        case .common:
            [.init(label: "Esc", name: "Escape", symbol: 0xff1b), .init(label: "Tab", name: "Tab", symbol: 0xff09),
             .init(label: "⌫", name: "Delete", symbol: 0xff08), .init(label: "⏎", name: "Return Key", symbol: 0xff0d),
             .init(label: "←", name: "Left Arrow", symbol: 0xff51), .init(label: "↑", name: "Up Arrow", symbol: 0xff52),
             .init(label: "↓", name: "Down Arrow", symbol: 0xff54), .init(label: "→", name: "Right Arrow", symbol: 0xff53),
             .init(label: "Home", name: "Home", symbol: 0xff50), .init(label: "End", name: "End", symbol: 0xff57),
             .init(label: "Pg↑", name: "Page Up", symbol: 0xff55), .init(label: "Pg↓", name: "Page Down", symbol: 0xff56),
             .init(label: "⌦", name: "Forward Delete", symbol: 0xffff)]
        case .edit:
            [command("A", "Select All", 0x61), command("C", "Copy on Mac", 0x63, action: "copy"),
             command("X", "Cut on Mac", 0x78), command("V", "Paste Current Mac Clipboard", 0x76, action: "paste"),
             command("Z", "Undo", 0x7a), command("Z", "Redo", 0x7a, shift: true, action: "redo"),
             command("F", "Find", 0x66), command("S", "Save on Mac", 0x73)]
        case .system:
            [command("Tab", "Switch Apps", 0xff09, action: "switcher"),
             command("Tab", "Switch Apps in Reverse", 0xff09, shift: true, action: "reverseSwitcher"),
             command("Space", "Spotlight ⌘Space", 32, action: "spotlight"),
             command("W", "Close Window", 0x77), command("M", "Minimize Window", 0x6d),
             command("H", "Hide App", 0x68),
             .init(label: "⌃↑", name: "Mission Control", symbol: 0xff52, modifiers: [.control]),
             .init(label: "⌃↓", name: "App Windows", symbol: 0xff54, modifiers: [.control])]
        case .function:
            (1...12).map { .init(label: "F\($0)", name: LocalizedStringKey("F\($0)"), symbol: MacKeyMapping.function($0)) }
        case .clipboard: []
        }
    }

    private func command(_ label: String, _ name: LocalizedStringKey, _ symbol: UInt32,
                         shift: Bool = false, action: String? = nil) -> Key {
        .init(label: (shift ? "⇧⌘" : "⌘") + label, name: name, symbol: symbol,
              modifiers: shift ? [.shift, .command] : [.command], action: action)
    }

    private func cap(_ title: String, selected: Bool = false) -> some View {
        Text(title).foregroundStyle(.white).font(.system(size: 14, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 6)
            .frame(minWidth: 44, minHeight: 40, idealHeight: 44)
            .background(selected ? .blue : .white.opacity(0.13), in: RoundedRectangle(cornerRadius: 7))
    }
}

struct ClipboardControls: View {
    let keyboard: RemoteKeyboard

    var body: some View {
        let clipboard = keyboard.clipboard
        HStack(spacing: 10) {
            if clipboard.canPaste {
                pasteControl(.pasteToMac, title: "Paste to Mac")
            }
            pasteControl(.sendOnly, title: "Send Only")
            Button {
                clipboard.getFromMac()
            } label: {
                Label("Get Mac Clipboard", systemImage: "arrow.down.document")
                    .font(.caption).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .disabled(!clipboard.canGet)
            .accessibilityIdentifier("clipboard.get")
            Button {
                keyboard.chord(0x76, modifiers: [.command])
            } label: { Text("⌘V").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
            .accessibilityLabel(Text("Paste Current Mac Clipboard"))
        }
        .foregroundStyle(.white)
    }

    private func pasteControl(_ intent: ClipboardIntent, title: LocalizedStringKey) -> some View {
        HStack(spacing: 4) {
            RemotePasteControl(clipboard: keyboard.clipboard, intent: intent)
            Text(title).font(.caption).fixedSize()
        }
    }
}
