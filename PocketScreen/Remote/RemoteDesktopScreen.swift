import SwiftUI

struct RemoteDesktopScreen: View {
    let client: any RemoteSessionClient
    let profile: MacProfile
    let credentials: any CredentialStoring
    let fixture: RecordingMockSessionClient?
    let close: () -> Void
    let reconnect: (() -> Void)?
    @State private var actions = DesktopActions()
    let saveModes: (ConnectionPerformanceMode, DisplaySizingMode) throws -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var mode: InputMode
    @State private var keyboard: RemoteKeyboard
    @State private var keyboardVisible = false
    @State private var accessoryOverlap: CGFloat = 0
    @State private var controlsVisible = true
    @State private var windowControlInsets = EdgeInsets()
    @State private var unlockVisible = false
    @State private var showDiagnostics = false
    @State private var showOneTime = false
    @State private var oneTimePassword = ""
    @State private var resetCounter = 0
    @State private var fill: Task<Void, Never>?
    @State private var fillID = UUID()
    @State private var error: String?
    @State private var passwordAvailable = false

    init(client: any RemoteSessionClient, profile: MacProfile, credentials: any CredentialStoring,
         fixture: RecordingMockSessionClient?,
         saveModes: @escaping (ConnectionPerformanceMode, DisplaySizingMode) throws -> Void = { _, _ in },
         reconnect: (() -> Void)? = nil, close: @escaping () -> Void) {
        self.client = client
        self.profile = profile
        self.credentials = credentials
        self.fixture = fixture
        self.close = close
        self.reconnect = reconnect
        self.saveModes = saveModes
        _mode = State(initialValue: profile.preferredInputMode)
        _keyboard = State(initialValue: RemoteKeyboard(client: client))
    }

    private var desktop: some View {
        VStack(spacing: 0) {
            if controlsVisible { header.fixedSize(horizontal: false, vertical: true) }
            GeometryReader { available in
                ZStack {
                    RemoteCanvasView(client: client, presentation: client.presentation, generation: client.attemptGeneration, mode: mode,
                                     resetCounter: resetCounter, allowsInput: readyForInteraction,
                                     coveredBelow: keyboardVisible || unlockVisible, fillingPassword: fill != nil, onInteraction: cancelFill,
                                     keyboardVisible: keyboardVisible)
                    if !client.isInputReady && client.state == .connected {
                        ProgressView(String(localized: "Waiting for Mac Desktop…")).tint(.white).foregroundStyle(.white)
                    }
                    if client.state != .connected && !isSwitching {
                        VStack(spacing: 14) {
                            Label(connectionIssue.title, systemImage: "bolt.horizontal.circle")
                                .font(.headline)
                            Text(connectionIssue.suggestion)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            if let reconnect, client.state != .failed(.authentication) {
                                Button(String(localized: "Reconnect"), action: reconnect)
                                    .buttonStyle(.borderedProminent)
                                    .accessibilityIdentifier("remote.reconnect")
                            }
                            Button(String(localized: "Back to My Macs"), action: close).buttonStyle(.bordered)
                        }
                        .padding(24)
                        .frame(maxWidth: 340)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                        .padding(.horizontal, 16)
                    }
                }
                .frame(width: available.size.width,
                       height: max(0, available.size.height - (keyboardVisible ? accessoryOverlap : 0)))
                .clipped()
                .overlay(alignment: .top) {
                    if case .reconnecting(let standard) = client.state {
                        ProgressView(standard ? String(localized: "Switching to Standard Quality") : String(localized: "Reconnecting"))
                            .font(.footnote)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                    }
                }
            }
            if unlockVisible && !keyboardVisible && client.isInputReady {
                unlockPanel.fixedSize(horizontal: false, vertical: true)
            }
        }
        .statusBarHidden(!controlsVisible)
        .overlay(alignment: .trailing) {
            if !controlsVisible {
                Button { controlsVisible = true } label: {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.bold())
                        .frame(width: 28, height: 44)
                        .background(.regularMaterial, in: Capsule())
                        .frame(width: 44, height: 52).contentShape(Rectangle())
                }
                .accessibilityLabel(String(localized: "Show Controls"))
                .accessibilityIdentifier("remote.showControls")
            }
        }
        .overlay(alignment: .top) {
            if let text = actions.message {
                Text(text).font(.footnote.weight(.medium))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 12).padding(.top, controlsVisible ? 58 : 8)
                    .allowsHitTesting(false)
            } else if actions.transferring {
                ProgressView().padding(10).background(.regularMaterial, in: Circle())
                    .padding(.top, 58).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if let fixture {
                Text(fixture.eventLog.isEmpty ? "ready" : fixture.eventLog)
                    .font(.system(size: 1)).lineLimit(1).frame(height: 2).allowsHitTesting(false)
                    .foregroundStyle(.clear)
                    .accessibilityIdentifier("fixture.events")
            }
        }
        .background(Color(red: 0.055, green: 0.065, blue: 0.09).ignoresSafeArea())
        // Anchor the measurement to the available area, outside the adjusted
        // canvas. Shrinking the canvas must not feed back into its own inset.
        .overlay(alignment: .bottomLeading) {
            RemoteKeyboardResponderView(keyboard: keyboard, visible: keyboardVisible && readyForInteraction,
                                        onInput: cancelFill, acceptsHardwareInput: readyForInteraction && !unlockVisible && fill == nil,
                                        onAccessoryOverlap: { accessoryOverlap = $0 })
                .frame(width: 1, height: 1).allowsHitTesting(false)
        }
    }

    var body: some View {
        desktop
        .onAppear {
            client.setCanvasActive(scenePhase == .active)
            refreshPasswordAvailability()
        }
        .onChange(of: scenePhase) { _, phase in
            client.setCanvasActive(phase == .active)
            if phase == .active { refreshPasswordAvailability() }
            else { cancelSensitiveInput() }
            if phase == .background { actions.cancel() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            client.setCanvasActive(false)
            cancelSensitiveInput()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)) { _ in
            cancelSensitiveInput()
        }
        .onChange(of: client.state) { _, state in
            if state != .connected {
                actions.cancel()
                cancelSensitiveInput()
                switch state {
                case .failed, .disconnected:
                    showDiagnostics = false
                    controlsVisible = true
                default: break
                }
            }
        }
        .onChange(of: client.showsLoginPrompt, initial: true) { _, locked in
            if locked {
                actions.cancel()
                cancelSensitiveInput()
                controlsVisible = true
                unlockVisible = true
            } else {
                actions.cancelAuthentication()
                cancelFill()
                unlockVisible = false
            }
        }
        .onChange(of: client.attemptGeneration) { _, _ in
            actions.cancel()
            cancelSensitiveInput()
        }
        .onDisappear {
            actions.cancel()
            cancelSensitiveInput()
        }
        .sheet(isPresented: $showDiagnostics) {
            ConnectionDetailsView(client: client, profile: profile, saveModes: saveModes,
                                  fit: { resetCounter += 1; showDiagnostics = false }, disconnect: disconnect)
        }
        .sheet(isPresented: $showOneTime, onDismiss: { oneTimePassword = "" }) { oneTimeSheet }
        .alert(String(localized: "Couldn’t Fill Password"), isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button(String(localized: "OK"), role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private var readyForInteraction: Bool {
        scenePhase == .active && client.isInputReady && !showDiagnostics && !showOneTime
            && !actions.authenticating && error == nil
    }

    private var statusColor: Color {
        switch client.state {
        case .connected: .green
        case .connecting, .reconnecting, .idle: .orange
        case .failed, .disconnected: .red
        }
    }

    private var connectionIssue: ConnectionIssue {
        let error: SessionError = if case .failed(let error) = client.state { error } else { .disconnected }
        return ConnectionIssue(error, profile: profile, currentRoute: client.diagnostics?.endpoint.kind)
    }

    private var isSwitching: Bool {
        if case .reconnecting = client.state { return true }
        return false
    }

    private var modeTitle: String {
        if isSwitching { return String(localized: "Switching") }
        return client.presentation.path?.capsuleTitle ?? String(localized: "Waiting for Screen")
    }

    private var header: some View {
        let narrowWindow = horizontalSizeClass == .compact && windowControlInsets.leading + windowControlInsets.trailing > 0
        return HStack(spacing: narrowWindow ? 3 : 5) {
            Button {
                cancelFill()
                showDiagnostics = true
                keyboardVisible = false
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        Circle().fill(statusColor).frame(width: 7, height: 7)
                        Text(modeTitle)
                    }
                    .fixedSize()
                    Image(systemName: "display")
                        .foregroundStyle(statusColor)
                }
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, narrowWindow ? 7 : 11)
                    .frame(minWidth: 44, minHeight: 31)
                    .background(.white.opacity(0.13), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .layoutPriority(1)
            .accessibilityLabel(modeTitle)
            .accessibilityHint(String(localized: "Opens Display & Connection"))
            .accessibilityIdentifier("remote.status")
            if horizontalSizeClass == .regular {
                Text(profile.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
            } else {
                ViewThatFits(in: .horizontal) {
                    Text(profile.name).font(.subheadline.weight(.medium)).fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
                .layoutPriority(-1)
            }
            Spacer(minLength: 0)
            Group {
                tool(mode.title, icon: mode.icon, id: "remote.mode", hint: mode.switchHint) {
                    cancelFill()
                    mode = mode == .trackpad ? .directTouch : .trackpad
                }
                tool(String(localized: "Keyboard"), icon: "keyboard", id: "remote.keyboard", selected: keyboardVisible,
                     hint: String(localized: "Shows or hides the onscreen keyboard and Mac shortcuts")) {
                    cancelFill()
                    keyboard.clear()
                    unlockVisible = false
                    keyboardVisible.toggle()
                }
                tool(String(localized: "Unlock"), icon: "lock.open", id: "remote.unlock", selected: unlockVisible) {
                    cancelFill()
                    keyboardVisible = false
                    keyboard.clear()
                    unlockVisible.toggle()
                }
                Menu {
                    Button(String(localized: "Spotlight ⌘Space"), systemImage: "magnifyingglass") {
                        cancelFill()
                        keyboard.spotlight()
                    }
                    Button(String(localized: "Fit to Screen"), systemImage: "arrow.down.right.and.arrow.up.left") {
                        cancelFill()
                        resetCounter += 1
                    }
                    Section(String(localized: "Clipboard Text")) {
                        Button(String(localized: "Send to Mac Clipboard"), systemImage: "arrow.up.doc") {
                            cancelFill()
                            actions.transferText(.toMac, with: client)
                        }
                        .accessibilityIdentifier("remote.clipboard.send")
                        Button(String(localized: "Copy from Mac Clipboard"), systemImage: "arrow.down.doc") {
                            cancelFill()
                            actions.transferText(.fromMac, with: client)
                        }
                        .accessibilityIdentifier("remote.clipboard.receive")
                    }
                    .disabled(!readyForInteraction || actions.transferring || unlockVisible || client.showsLoginPrompt)
                    Button(String(localized: "Disconnect"), systemImage: "xmark.circle", role: .destructive, action: disconnect)
                } label: {
                    Image(systemName: "ellipsis").frame(width: 34, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(String(localized: "More Actions"))
                .accessibilityIdentifier("remote.more")
            }
            Button {
                cancelSensitiveInput()
                unlockVisible = false
                controlsVisible = false
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13, weight: .semibold)).frame(width: 32, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(String(localized: "Hide Controls"))
            .accessibilityIdentifier("remote.hideControls")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.horizontal, narrowWindow ? 6 : 10)
        .padding(.vertical, horizontalSizeClass == .regular ? 2 : 4)
        .padding(windowControlInsets)
        .background {
            if #available(iOS 26, *), UIDevice.current.userInterfaceIdiom == .pad {
                WindowControlMargins(insets: $windowControlInsets)
            }
        }
    }

    private func tool(_ label: String, icon: String, id: String, selected: Bool = false, hint: String = "",
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 16, weight: .medium))
                Text(label).font(.system(size: 10, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(minWidth: 43, minHeight: 44)
            .contentShape(Rectangle())
            .background(selected ? Color.blue.opacity(0.48) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
        }
        .accessibilityLabel(label)
        .accessibilityHint(hint)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier(id)
    }

    private var unlockPanel: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("\(profile.name) · \(profile.username)").font(.subheadline.weight(.semibold))
            Text(String(localized: "Tap the password field on your Mac’s screen. Fill the password, then tap Return."))
                .font(.footnote).foregroundStyle(.white.opacity(0.78))
            HStack(spacing: 7) {
                Button(String(localized: "Wake Screen"), systemImage: "sun.max") {
                    cancelFill()
                    client.wake()
                }.accessibilityIdentifier("unlock.wake")
                Button(fill != nil ? String(localized: "Filling…") : String(localized: "Fill Password"), systemImage: "lock.open") {
                    if passwordAvailable { beginSavedFill() }
                    else { showOneTime = true }
                }
                .disabled(fill != nil)
                .accessibilityIdentifier("unlock.fill")
                Button(String(localized: "Return"), systemImage: "return") {
                    keyboard.clear()
                    fixture?.record("return")
                    client.tapKey(0xff0d)
                }
                .disabled(fill != nil)
                .accessibilityIdentifier("unlock.return")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .font(.footnote.weight(.semibold))
            .labelStyle(.titleOnly)
            if client.reportsLoginWindow == true && passwordAvailable {
                Button {
                    actions.verifyForSubmission(on: client) {
                        guard unlockVisible, !showDiagnostics, !showOneTime else { return }
                        beginSavedFill(submit: true)
                    }
                } label: {
                    Label(String(localized: "Verify, Fill & Press Return"), systemImage: "person.badge.key")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .disabled(fill != nil || actions.authenticating || actions.transferring)
                .accessibilityIdentifier("unlock.verify")
            }
        }
        .foregroundStyle(.white)
        .tint(.white)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        .padding(8)
    }

    private var oneTimeSheet: some View {
        NavigationStack {
            Form {
                Section("\(profile.name) · \(profile.username)") {
                    SecureField(String(localized: "One-Time Unlock Password"), text: $oneTimePassword).textContentType(.password)
                }
            }
            .navigationTitle(String(localized: "Fill Password")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(String(localized: "Cancel")) { showOneTime = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Fill")) {
                        let secret = oneTimePassword
                        oneTimePassword = ""
                        showOneTime = false
                        beginFill(secret)
                    }.disabled(oneTimePassword.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func refreshPasswordAvailability() {
        passwordAvailable = profile.rememberPassword
            && ((try? credentials.contains(profileID: profile.id, username: profile.username)) == true)
    }

    private func beginSavedFill(submit: Bool = false) {
        guard UIApplication.shared.applicationState == .active, client.isInputReady, fill == nil,
              !submit || client.reportsLoginWindow == true else { return }
        do {
            guard let secret = try credentials.password(profileID: profile.id, username: profile.username) else {
                passwordAvailable = false
                showOneTime = true
                return
            }
            beginFill(secret, submit: submit)
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? String(localized: "Couldn’t read the saved password.")
        }
    }

    private func beginFill(_ secret: String, submit: Bool = false) {
        guard UIApplication.shared.applicationState == .active, client.isInputReady, fill == nil else { return }
        let id = UUID()
        fillID = id
        let generation = client.attemptGeneration
        fixture?.record("fill")
        fill = Task {
            defer { if fillID == id { fill = nil } }
            do {
                try await UnlockSequencer().fill(secret, on: client, submit: submit, isActive: {
                    UIApplication.shared.applicationState == .active && client.attemptGeneration == generation
                        && (!submit || client.reportsLoginWindow == true)
                }, clearModifiers: keyboard.releaseAllModifiers)
            } catch is CancellationError {
                return
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription ?? String(localized: "Couldn’t enter the password.")
            }
        }
    }

    private func cancelFill() {
        guard let fill else { return }
        fillID = UUID()
        fill.cancel()
        self.fill = nil
    }

    private func cancelSensitiveInput() {
        cancelFill()
        keyboardVisible = false
        keyboard.clear()
        oneTimePassword = ""
        showOneTime = false
    }

    private func disconnect() {
        actions.cancel()
        cancelSensitiveInput()
        showDiagnostics = false
        close()
    }
}

/// The floating iPad window controls share the leading corner with our custom bar.
@available(iOS 26, *)
private struct WindowControlMargins: UIViewRepresentable {
    @Binding var insets: EdgeInsets

    final class Bar: UIView {
        var report: (EdgeInsets) -> Void = { _ in }

        override func layoutSubviews() {
            super.layoutSubviews()
            let edges = edgeInsets(for: .safeArea(cornerAdaptation: .horizontal))
            let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
            let margins = EdgeInsets(top: 0, leading: rtl ? edges.right : edges.left,
                                     bottom: 0, trailing: rtl ? edges.left : edges.right)
            report(margins)
        }
    }

    func makeUIView(context: Context) -> Bar {
        let view = Bar()
        view.isUserInteractionEnabled = false
        view.report = { margins in
            DispatchQueue.main.async {
                if insets != margins { insets = margins }
            }
        }
        return view
    }

    func updateUIView(_ uiView: Bar, context: Context) {}
}

struct KeyboardAccessoryBar: View {
    let keyboard: RemoteKeyboard
    let onInput: () -> Void

    private struct QuickKey: Identifiable {
        let label: String
        let name: String
        let id: UInt32
    }

    var body: some View {
        let keys = [
            QuickKey(label: "Esc", name: String(localized: "Escape"), id: 0xff1b), QuickKey(label: "Tab", name: String(localized: "Tab"), id: 0xff09),
            QuickKey(label: "⌫", name: String(localized: "Delete"), id: 0xff08), QuickKey(label: "⏎", name: String(localized: "Return Key"), id: 0xff0d),
            QuickKey(label: "↑", name: String(localized: "Up Arrow"), id: 0xff52), QuickKey(label: "↓", name: String(localized: "Down Arrow"), id: 0xff54),
            QuickKey(label: "←", name: String(localized: "Left Arrow"), id: 0xff51), QuickKey(label: "→", name: String(localized: "Right Arrow"), id: 0xff53)
        ]
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { modifierKeys; quickKeyRow(keys) }
            VStack(spacing: 5) {
                modifierKeys
                quickKeyRow(keys)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .buttonStyle(.plain)
        .environment(\.colorScheme, .dark)
    }

    private var modifierKeys: some View {
        HStack(spacing: 4) {
            ForEach(RemoteModifier.allCases, id: \.self) { modifier in
                Button {
                    onInput()
                    keyboard.toggle(modifier)
                } label: {
                    keyCap(modifier.rawValue, highlight: keyboard.armed.contains(modifier), width: 45)
                }
                .accessibilityLabel(String(localized: String.LocalizationValue(modifier.label)))
                .accessibilityAddTraits(keyboard.armed.contains(modifier) ? [.isSelected] : [])
                .accessibilityIdentifier("key.modifier.\(modifier.label)")
            }
        }
    }

    private func quickKeyRow(_ keys: [QuickKey]) -> some View {
        HStack(spacing: 4) {
            ForEach(keys) { key in
                Button {
                    onInput()
                    keyboard.tap(key.id)
                } label: {
                    keyCap(key.label, highlight: false, width: 36)
                }
                .accessibilityLabel(key.name)
                .accessibilityIdentifier("key.\(String(key.id, radix: 16))")
            }
        }
    }

    private func keyCap(_ title: String, highlight: Bool, width: CGFloat) -> some View {
        Text(title).foregroundStyle(.white).font(.system(size: 14, weight: .semibold, design: .monospaced))
            // UIKit gives a hardware-keyboard shortcut strip less height than a docked keyboard.
            .frame(width: width)
            .frame(minHeight: 0, idealHeight: 42, maxHeight: 42)
            .background(highlight ? .blue : .white.opacity(0.13), in: RoundedRectangle(cornerRadius: 7))
    }
}
