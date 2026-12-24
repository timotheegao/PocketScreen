import SwiftUI

/// A small edge target stays outside the menu bar and Dock. The panel lives in
/// the safe area, independently of the edge-to-edge video surface underneath.
struct DesktopControls: View {
    let name: String
    let status: String
    let color: Color
    let mode: InputMode
    let audio: RemoteAudioState
    let audioTitle: String
    let keyboardVisible: Bool
    let unlockVisible: Bool
    let fillsScreen: Bool
    @Binding var expanded: Bool
    @Binding var automaticKeyboard: Bool
    let action: (Action) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var edgePosition: CGFloat = 0.28
    @GestureState private var travel: CGFloat = 0

    enum Action {
        case details, input, audio, keyboard, unlock, shortcuts, more, scale, desktop(DesktopGesture)
    }

    var body: some View {
        GeometryReader { area in
            let height = max(0, area.size.height - 76)
            // The departing material scrim must stop intercepting touches on
            // the very frame the panel closes, even while it is fading out.
            ZStack {
                if expanded {
                    Color.black.opacity(0.08)
                        .transition(.identity)
                        .ignoresSafeArea()
                        .onTapGesture { expanded = false }
                        .accessibilityHidden(true)
                    panel
                        .padding(12)
                        .frame(maxWidth: 368)
                        .background(.regularMaterial, in: .rect(cornerRadius: 29, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 29, style: .continuous)
                                .strokeBorder(.white.opacity(0.35), lineWidth: 0.75)
                        }
                        .shadow(color: .black.opacity(0.22), radius: 24, x: 0, y: 9)
                        .padding(10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.88, anchor: .topTrailing).combined(with: .opacity))
                }
            }
            .allowsHitTesting(expanded)
            .accessibilityHidden(!expanded)
            if !expanded {
                Capsule()
                    .fill(.thinMaterial)
                    .overlay { Capsule().strokeBorder(.white.opacity(0.65), lineWidth: 0.7) }
                    .overlay {
                        Capsule().fill(.primary.opacity(0.48)).frame(width: 2, height: 19)
                    }
                    .frame(width: 9, height: 43)
                    .shadow(color: .black.opacity(0.28), radius: 4, y: 2)
                    .opacity(reduceTransparency || travel != 0 ? 1 : 0.76)
                    .padding(.trailing, 4)
                    .frame(width: 40, height: 62, alignment: .trailing)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { expanded = true }
                    .accessibilityIdentifier("remote.controls")
                    .accessibilityLabel(Text("Show Controls"))
                    .accessibilityHint(Text("Tap with three fingers anywhere on the desktop to open controls."))
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .updating($travel) { drag, state, _ in state = drag.translation.height }
                        .onEnded { drag in
                            let delta = drag.translation
                            if hypot(delta.width, delta.height) < 7 || delta.width < -32 && abs(delta.width) > abs(delta.height) {
                                expanded = true
                                return
                            }
                            edgePosition = min(1, max(0, edgePosition + drag.translation.height / max(1, height)))
                        })
                    .position(x: area.size.width - 20, y: 38 + min(height, max(0, edgePosition * height + travel)))
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion || !expanded ? nil : .snappy(duration: 0.20), value: expanded)
        .ignoresSafeArea(.container, edges: expanded ? [] : .horizontal)
    }

    private var panel: some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                Button { action(.details) } label: {
                    HStack(spacing: 11) {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 20, weight: .medium))
                            .frame(width: 36, height: 36)
                            .background(.primary.opacity(0.07), in: .circle)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name).font(.subheadline.weight(.semibold)).lineLimit(1)
                            HStack(spacing: 5) {
                                Circle().fill(color).frame(width: 7, height: 7)
                                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("remote.status")
                .accessibilityLabel(status)
                .accessibilityHint(Text("Opens Display & Connection"))
                Button { expanded = false } label: {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .semibold))
                        .frame(width: 30, height: 30).background(.primary.opacity(0.08), in: .circle)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Hide Controls"))
                .accessibilityIdentifier("remote.hide")
            }
            .padding(.leading, 4)
            HStack(spacing: 7) {
                tile("Keyboard", "keyboard", "keyboard", .keyboard, active: keyboardVisible)
                tile(LocalizedStringKey(mode.title), mode.icon, "mode", .input, active: mode == .directTouch)
                    .accessibilityHint(mode.switchHint)
                tile("Shortcuts", "command", "shortcuts", .shortcuts)
                tile("Mac Audio", audio.icon, "audio", .audio, active: audio == .playing)
                    .accessibilityLabel(audioTitle).accessibilityValue(audio.title)
            }
            HStack(spacing: 7) {
                tile("Unlock", "lock.open", "unlock", .unlock, active: unlockVisible)
                tile(fillsScreen ? "Fit to Screen" : "Fill Screen", fillsScreen ? "arrow.down.right.and.arrow.up.left" :
                    "arrow.up.left.and.arrow.down.right", "scale", .scale)
                tile("Auto Keyboard", "keyboard.badge.ellipsis", "automatic", nil, active: automaticKeyboard)
                tile("More Actions", "ellipsis", "more", .more)
            }
            HStack(spacing: 0) {
                space(.previousSpace, icon: "chevron.left", title: "Previous Desktop", id: "previous")
                Divider().frame(height: 20)
                space(.missionControl, icon: "rectangle.3.group", title: "Mission Control", id: "mission", showTitle: true)
                Divider().frame(height: 20)
                space(.nextSpace, icon: "chevron.right", title: "Next Desktop", id: "next")
            }
            .background(.primary.opacity(0.07), in: .rect(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityAction(.escape) { expanded = false }
    }

    private func tile(_ title: LocalizedStringKey, _ icon: String, _ id: String,
                      _ command: Action?, active: Bool = false) -> some View {
        Button {
            if let command { action(command) }
            else { automaticKeyboard.toggle() }
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(height: 21)
                Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.72)
            }
            .padding(.horizontal, 3)
            .frame(maxWidth: .infinity, minHeight: 58)
            .foregroundStyle(active ? Color.white : Color.primary)
            .background(active ? Color.accentColor : Color.primary.opacity(0.07), in: .rect(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("remote.\(id)")
    }

    private func space(_ direction: DesktopGesture, icon: String, title: LocalizedStringKey,
                       id: String, showTitle: Bool = false) -> some View {
        Button { action(.desktop(direction)) } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 15, weight: .medium))
                if showTitle { Text(title).font(.subheadline.weight(.medium)).lineLimit(1) }
            }
            .frame(minWidth: 56, maxWidth: showTitle ? .infinity : 56, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(title))
        .accessibilityIdentifier("remote.\(id)")
    }
}
