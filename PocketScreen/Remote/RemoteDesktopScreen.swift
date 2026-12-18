import SwiftUI

struct RemoteDesktopScreen: View {
    let client: any RemoteSessionClient
    let profile: MacProfile
    let credentials: any CredentialStoring
    let fixture: RecordingMockSessionClient?
    let close: () -> Void
    let savePreferences: (SessionPreferences) throws -> Void
    let run: RemoteSessionRun?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var authenticator: any BiometricAuthenticating
    @State private var authenticationMethod = AuthenticationMethod.unavailable
    @State private var unlockPhase = UnlockPhase.offered
    @State private var unlockMessage: String?
    @State private var dismissedEpisode: UInt64?
    @State private var attached = false
    @State private var keyWindow = false
    @State private var inputEpoch: UInt64 = 0
    @State private var showMore = false
    @State private var showShortcuts = false
    @State private var wideShortcuts = false
    @State private var showReconnectPassword = false
    @State private var modalTransition = false
    @State private var pendingPassword: PendingPassword?
    @State private var pendingSpotlight = false
    @State private var preferenceError = false
    @State private var notice: Notice?

    private struct Notice {
        let id = UUID()
        let message: String
    }

    @MainActor private final class PendingPassword {
        let value: String
        let remember: Bool
        init(_ value: String, remember: Bool = false) {
            self.value = value
            self.remember = remember
        }
    }
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var mode: InputMode
    @State private var keyboard: RemoteKeyboard
    @State private var keyboardVisible = false
    @State private var controlsVisible = true
    @State private var toolbarWidth: CGFloat = 390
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
         fixture: RecordingMockSessionClient?, run: RemoteSessionRun? = nil,
         savePreferences: @escaping (SessionPreferences) throws -> Void = { _ in },
         close: @escaping () -> Void) {
        self.client = client
        self.profile = profile
        self.credentials = credentials
        self.fixture = fixture
        self.close = close
        self.savePreferences = savePreferences
        self.run = run
        let authentication: any BiometricAuthenticating
        if let fixture { authentication = FixtureBiometricAuthenticator(client: fixture) }
        else { authentication = LocalBiometricAuthenticator() }
        _authenticator = State(initialValue: authentication)
        _mode = State(initialValue: profile.preferredInputMode)
        _keyboard = State(initialValue: RemoteKeyboard(client: client))
    }

    var body: some View {
        VStack(spacing: 0) {
            header.fixedSize(horizontal: false, vertical: true)
            GeometryReader { available in
                ZStack {
                    RemoteCanvasView(client: client, presentation: client.presentation, generation: client.attemptGeneration, mode: mode,
                                     resetCounter: resetCounter, allowsInput: canvasInput,
                                     coveredBelow: keyboardVisible || unlockVisible || showShortcuts,
                                     fillingPassword: fill != nil, onInteraction: cancelFill)
                    if scenePhase == .active, !client.isInputReady, let backdrop = client.disconnectedBackdrop {
                        Image(decorative: backdrop, scale: 1)
                            .resizable().scaledToFill()
                            .frame(width: available.size.width, height: available.size.height)
                            .clipped().allowsHitTesting(false)
                    }
                    if scenePhase != .active {
                        Color(red: 0.055, green: 0.065, blue: 0.09)
                    }
                    if !client.isInputReady && client.state == .connected && !isSwitching && scenePhase == .active {
                        ProgressView(String(localized: "Waiting for Mac Desktop…")).tint(.white).foregroundStyle(.white)
                    }
                    if showsConnectionIssue && scenePhase == .active {
                        VStack(spacing: 14) {
                            Label(connectionIssue.title, systemImage: "bolt.horizontal.circle")
                                .font(.headline)
                            Text(connectionIssue.suggestion)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            if let run {
                                Button(needsCredential ? String(localized: "Reenter Password") : String(localized: "Reconnect")) {
                                    run.retry(.user)
                                }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("remote.reconnect")
                                if let error = run.error { Text(error).font(.footnote) }
                            }
                            if connectionIssue.offersSettings, let url = URL(string: UIApplication.openSettingsURLString) {
                                Link("Open Settings", destination: url)
                            }
                            Button(String(localized: "Back to My Macs"), action: disconnect)
                                .buttonStyle(.bordered).accessibilityIdentifier("remote.back")
                        }
                        .padding(24)
                        .frame(maxWidth: 340)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                        .padding(.horizontal, 16)
                    }
                }
                .frame(width: available.size.width, height: available.size.height)
                .clipped()
                .overlay(alignment: .top) {
                    if cardVisible {
                        UnlockCard(method: authenticationMethod, phase: unlockPhase, message: unlockMessage,
                                   unlock: { beginSavedFill(automatic: true) },
                                   manual: { cancelFill(); keyboardVisible = false; unlockVisible = true; refreshInput() },
                                   dismiss: { dismissedEpisode = client.lockSignal.episode; cancelFill() })
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    } else if isSwitching && scenePhase == .active {
                        Label(reconnectingTitle, systemImage: "arrow.triangle.2.circlepath")
                            .accessibilityIdentifier("remote.reconnecting")
                            .font(.footnote)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: cardVisible || isSwitching ? .bottom : .top) {
                    if let notice, scenePhase == .active, !blockingPresentation {
                        Text(notice.message)
                            .font(.subheadline.weight(.medium))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .background(.black.opacity(0.85), in: Capsule())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 36)
                            .allowsHitTesting(false)
                            .accessibilityIdentifier("remote.notice")
                            .transition(.opacity)
                    }
                }
            }
            if showShortcuts && !keyboardVisible && !unlockVisible && client.isInputReady {
                KeyboardAccessoryBar(keyboard: keyboard, onInput: cancelFill, close: {
                    keyboard.releaseAll()
                    showShortcuts = false
                })
                .frame(height: wideShortcuts ? 52 : 99)
            }
            if unlockVisible && !keyboardVisible && client.isInputReady {
                unlockPanel.fixedSize(horizontal: false, vertical: true)
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= 534 } action: { wideShortcuts = $0 }
        .overlay(alignment: .bottom) {
            if preferenceError && scenePhase == .active {
                VStack {
                    Text("Saved for this session only. Try saving again.").font(.footnote)
                    Text("Your previous setting will still apply next time.").font(.caption)
                    Button("Try Saving Again", action: persistPreferences)
                }.padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            } else if let message = run?.error, client.isInputReady, scenePhase == .active {
                Text(message).padding().background(.regularMaterial, in: Capsule())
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
        .background(alignment: .topLeading) {
            RemoteKeyboardResponderView(keyboard: keyboard, focus: focus, generation: client.attemptGeneration,
                                        epoch: inputEpoch, onWindow: updateWindow, onInput: pressInput)
                .frame(width: 1, height: 1)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: cardVisible)
        .onAppear {
            attached = true
            run?.pageAttached = true
            client.setPageAttached(true)
            client.setCanvasActive(scenePhase == .active)
            run?.setScene(scenePhase)
            run?.sessionDidChange()
            attachClipboardKeyboard()
            refreshPasswordAvailability()
            refreshInput()
        }
        .onChange(of: client.clipboard.feedback) { _, feedback in
            if let feedback { showNotice(feedback.message) }
        }
        .onChange(of: keyboard.status) { _, message in
            if let message { showNotice(message) }
        }
        .onChange(of: client.audioState) { _, state in
            if state == .unavailable && client.isInputReady { showNotice(state.title) }
        }
        .task(id: notice?.id) {
            guard let id = notice?.id else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard notice?.id == id else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { notice = nil }
        }
        .onChange(of: scenePhase) { _, phase in
            client.setCanvasActive(phase == .active)
            run?.setScene(phase)
            if phase == .active { refreshPasswordAvailability() }
            else { cancelSensitiveInput(preservingAuthentication: phase == .inactive) }
            refreshInput()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            client.setCanvasActive(false)
            cancelSensitiveInput(preservingAuthentication: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            client.clearBackdrop()
        }
        .onChange(of: client.state) { _, state in
            if state != .connected { cancelSensitiveInput() }
            run?.sessionDidChange()
        }
        .onChange(of: client.isInputReady) { _, ready in
            if !ready {
                cancelSensitiveInput(preservingAuthentication: client.state == .connected
                    && UIApplication.shared.applicationState != .background)
            }
            refreshInput()
            run?.sessionDidChange()
        }
        .onChange(of: client.attemptGeneration) { _, _ in
            keyboard.abandonRetiredGeneration()
            cancelSensitiveInput()
            refreshInput()
        }
        .onChange(of: client.lockSignal) { old, new in
            if old.episode != new.episode || new.state == .checkingDesktop {
                cancelSensitiveInput()
                refreshPasswordAvailability()
            }
            if new.state == .desktop {
                cancelFill()
                unlockVisible = false
                dismissedEpisode = nil
                unlockMessage = nil
                refreshInput()
            }
        }
        .onChange(of: blockingPresentation) { _, _ in refreshInput() }
        .onChange(of: run?.phase) { _, phase in
            if phase == .awaitingCredential {
                beginModal()
                showReconnectPassword = true
            }
        }
        .onDisappear {
            attached = false
            run?.pageAttached = false
            client.setPageAttached(false)
            client.clipboard.paste = { false }
            cancelSensitiveInput()
        }
        .sheet(isPresented: $showDiagnostics, onDismiss: finishModal) {
            ConnectionDetailsView(client: client, profile: profile, savePreferences: savePreferences,
                                  fit: { resetCounter += 1; showDiagnostics = false }, disconnect: disconnect)
        }
        .sheet(isPresented: $showOneTime, onDismiss: finishOneTime) { oneTimeSheet }
        .sheet(isPresented: $showReconnectPassword, onDismiss: finishReconnectPassword) {
            MacPasswordSheet(profile: profile, allowsRemember: run?.canRemember == true) { password, remember in
                pendingPassword = PendingPassword(password, remember: remember)
                showReconnectPassword = false
            }
        }
        .sheet(isPresented: $showMore, onDismiss: finishMore) { moreActions }
        .alert(String(localized: "Couldn’t Fill Password"), isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button(String(localized: "OK"), role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private var statusColor: Color {
        switch client.state {
        case .connected: .green
        case .connecting, .reconnecting, .idle: .orange
        case .failed, .disconnected: .red
        }
    }

    private var connectionIssue: ConnectionIssue {
        let error: SessionError = run?.issue ?? {
            if case .failed(let error) = client.state { return error }
            return .disconnected
        }()
        return ConnectionIssue(error, profile: profile, currentRoute: client.failedRoute ?? client.diagnostics?.endpoint.kind)
    }

    private var showsConnectionIssue: Bool {
        if let run, run.phase != .disconnected && run.phase != .awaitingCredential { return false }
        switch client.state {
        case .failed, .disconnected: return true
        default: return false
        }
    }

    private var isSwitching: Bool {
        if run?.phase == .dialing { return true }
        switch client.state {
        case .connecting, .reconnecting: return true
        case .connected: return !client.isInputReady && client.presentation.path != nil
        default: return false
        }
    }

    private var reconnectingTitle: String {
        if client.presentation.path != nil && run?.phase != .dialing {
            return String(localized: "Optimizing Display…")
        }
        return String(localized: "Reconnecting")
    }

    private var modeTitle: String {
        if isSwitching { return String(localized: "Switching") }
        if client.mediaStatus.udpUnreachable && client.presentation.path == .standard {
            return String(localized: "Standard · No media")
        }
        return client.presentation.path?.capsuleTitle ?? String(localized: "Waiting for Screen")
    }

    private var header: some View {
        let available = toolbarWidth - windowControlInsets.leading - windowControlInsets.trailing
        let compact = available < 380
        return Group {
            if available < 316 {
                ScrollView(.horizontal) { toolbar(compact: true) }.scrollIndicators(.hidden)
            } else {
                toolbar(compact: compact)
            }
        }
        .padding(.horizontal, compact ? 4 : 10)
        .padding(.vertical, horizontalSizeClass == .regular ? 2 : 4)
        .padding(windowControlInsets)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { toolbarWidth = $0 }
        .background {
            if #available(iOS 26, *), UIDevice.current.userInterfaceIdiom == .pad {
                WindowControlMargins(insets: $windowControlInsets)
            }
        }
    }

    private func toolbar(compact: Bool) -> some View {
        HStack(spacing: compact ? 0 : 5) {
            Button {
                beginModal()
                showDiagnostics = true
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
                    .padding(.horizontal, compact ? 6 : 11)
                    .frame(minWidth: 44, minHeight: 31)
                    .background(.white.opacity(0.13), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .layoutPriority(1)
            .accessibilityLabel(modeTitle)
            .accessibilityHint(String(localized: "Opens Display & Connection"))
            .accessibilityIdentifier("remote.status")
            if !compact {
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
            }
            Spacer(minLength: 0)
            if controlsVisible {
                Button(action: audioAction) {
                    Image(systemName: client.audioState.icon)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(audioButtonTitle)
                .accessibilityValue(client.audioState.title)
                .accessibilityIdentifier("remote.audio")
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
                Button {
                    beginModal()
                    showMore = true
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(String(localized: "More Actions"))
            }
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { controlsVisible.toggle() }
                if !controlsVisible { unlockVisible = false; cancelFill() }
            } label: {
                Image(systemName: controlsVisible ? "chevron.left.2" : "chevron.right.2")
                    .font(.system(size: 13, weight: .semibold)).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(controlsVisible ? String(localized: "Hide Controls") : String(localized: "Show Controls"))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
    }

    private func tool(_ label: String, icon: String, id: String, selected: Bool = false, hint: String = "",
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 16, weight: .medium))
                if horizontalSizeClass == .regular {
                    Text(label).font(.system(size: 10, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            .frame(minWidth: 44, minHeight: 44)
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
                    else { beginModal(); showOneTime = true }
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
                        pendingPassword = PendingPassword(oneTimePassword)
                        oneTimePassword = ""
                        showOneTime = false
                    }.disabled(oneTimePassword.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var blockingPresentation: Bool {
        showDiagnostics || showOneTime || showMore || showReconnectPassword || error != nil || modalTransition
    }

    private var canvasInput: Bool {
        attached && keyWindow && scenePhase == .active && client.isInputReady && !blockingPresentation
    }

    private var focus: RemoteFocus {
        guard canvasInput else { return .none }
        if fill != nil { return .hardware }
        guard !unlockVisible else { return .none }
        return keyboardVisible ? .software : .hardware
    }

    private var cardVisible: Bool {
        scenePhase == .active && attached && client.isInputReady && client.lockSignal.state == .locked
            && passwordAvailable && dismissedEpisode != client.lockSignal.episode && !unlockVisible
            && !showDiagnostics && !showMore && !showReconnectPassword
    }

    private var needsCredential: Bool { run?.issue == .authentication || run?.issue == .missingPassword }

    private var audioButtonTitle: String {
        switch client.audioState {
        case .needsResume, .interrupted: String(localized: "Resume Mac Audio")
        case .standard, .locked, .unavailable: String(localized: "Mac Audio")
        case .off: String(localized: "Play Mac Audio")
        default: String(localized: "Mute Mac Audio")
        }
    }

    private func audioAction() {
        switch client.audioState {
        case .needsResume, .interrupted: client.resumeRemoteAudio()
        case .unavailable, .standard, .locked: break
        default:
            var preferences = client.preferences
            preferences.playRemoteAudio.toggle()
            guard client.apply(preferences) else {
                showNotice(String(localized: "Wait for your Mac to reconnect before applying these settings."))
                return
            }
            persistPreferences()
        }
        switch client.audioState {
        case .off: showNotice(String(localized: "Mac audio muted"))
        case .waitingForVideo, .waitingForAudio, .playing: showNotice(String(localized: "Mac audio on"))
        default: showNotice(client.audioState.title)
        }
    }

    private func showNotice(_ message: String) {
        notice = Notice(message: message)
        AccessibilityNotification.Announcement(message).post()
    }

    private func persistPreferences() {
        do {
            try savePreferences(client.preferences)
            preferenceError = false
        } catch { preferenceError = true }
    }

    private var moreActions: some View {
        NavigationStack {
            List {
                Button(String(localized: "Shortcuts"), systemImage: "keyboard") {
                    unlockVisible = false
                    showShortcuts.toggle()
                    showMore = false
                }
                Button(String(localized: "Spotlight ⌘Space"), systemImage: "magnifyingglass") {
                    pendingSpotlight = true
                    showMore = false
                }
                Button(String(localized: "Fit to Screen"), systemImage: "arrow.down.right.and.arrow.up.left") {
                    resetCounter += 1
                    showMore = false
                }
                if fixture != nil, fixtureArgument("-clipboard-fixture") != nil {
                    Button(String(localized: "Prepare Clipboard Fixture")) {
                        try? SystemClipboardWriter().write(.text("Synthetic clipboard item"))
                        showShortcuts = true
                        showMore = false
                    }
                    .accessibilityIdentifier("fixture.prepareClipboard")
                }
                if let fixture, fixtureArgument("-disconnect-fixture") != nil {
                    Button(String(localized: "Simulate Disconnect")) { fixture.simulateDisconnect(); showMore = false }
                        .accessibilityIdentifier("fixture.disconnect")
                }
                Button(String(localized: "Disconnect"), systemImage: "xmark.circle", role: .destructive, action: disconnect)
            }
            .navigationTitle(String(localized: "More Actions"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { showMore = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func attachClipboardKeyboard() {
        let keyboard = self.keyboard
        client.clipboard.paste = { [weak keyboard] in keyboard?.verifiedPaste() ?? false }
    }

    private func refreshPasswordAvailability() {
        passwordAvailable = (run?.usesSavedPassword ?? profile.rememberPassword)
            && ((try? credentials.contains(profileID: profile.id, username: profile.username)) == true)
        authenticationMethod = passwordAvailable ? authenticator.method() : .unavailable
    }

    private func beginSavedFill(automatic: Bool = false) {
        guard canvasInput, fill == nil else { return }
        guard !keyboard.hasPhysicalKeys else {
            unlockMessage = String(localized: "Release the other keys first.")
            return
        }
        preparePasswordFill()
        unlockMessage = nil
        unlockPhase = .authenticating
        let id = UUID()
        fillID = id
        let generation = client.attemptGeneration
        let episode = client.lockSignal.episode
        fill = Task {
            defer {
                if fillID == id {
                    fill = nil
                    if unlockPhase.status != nil { unlockPhase = .offered }
                    refreshInput()
                }
            }
            let result = await authenticator.authenticate(
                reason: String(localized: "Confirm your identity to send your saved password to your Mac.")
            )
            guard !Task.isCancelled, fillID == id, attached else { return }
            guard result == .success else {
                if result == .failed {
                    unlockMessage = String(localized: "Couldn’t verify your identity. Try again.")
                } else if result == .unavailable {
                    unlockMessage = String(localized: "Set a device passcode or enter your Mac password manually.")
                }
                unlockPhase = .offered
                return
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            @MainActor func identityValid() -> Bool {
                fillID == id && attached && client.attemptGeneration == generation && client.lockSignal.episode == episode
                    && !blockingPresentation && UIApplication.shared.applicationState != .background
            }
            do {
                while identityValid(), !canvasInput, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(25))
                }
                try Task.checkCancellation()
                guard identityValid(), canvasInput else { return }
                guard client.allowsSavedPasswordEntry else {
                    showUnlockMessage(String(localized: "Saved password entry requires an encrypted connection."), automatic: automatic)
                    return
                }
                guard let secret = try run?.readAuthenticatedSavedPassword() else {
                    passwordAvailable = false
                    if !automatic { beginModal(); showOneTime = true }
                    return
                }
                let epoch = inputEpoch
                @MainActor func permit() -> Bool { identityValid() && canvasInput && inputEpoch == epoch }
                fixture?.record("fill")
                if automatic {
                    try await UnlockSequencer().unlock(secret, on: client, isActive: permit) { unlockPhase = $0 }
                    unlockPhase = .checkingDesktop
                    try await Task.sleep(for: .seconds(8))
                    if permit(), client.lockSignal.isLocked {
                        unlockMessage = String(localized: "Check your Mac’s screen before trying again.")
                        unlockPhase = .needsManual
                    }
                } else {
                    unlockPhase = .entering
                    try await UnlockSequencer().fill(secret, on: client, isActive: permit, clearModifiers: {})
                }
            } catch is CancellationError {
                return
            } catch {
                guard fillID == id else { return }
                showUnlockMessage((error as? LocalizedError)?.errorDescription
                                  ?? String(localized: "Couldn’t enter the password."), automatic: automatic)
            }
        }
        refreshInput()
    }

    private func showUnlockMessage(_ message: String, automatic: Bool) {
        if automatic {
            unlockMessage = message
            unlockPhase = .needsManual
        } else { error = message }
    }

    private func preparePasswordFill() {
        keyboardVisible = false
        showShortcuts = false
        cancelInput()
    }

    private func beginFill(_ secret: String) {
        guard canvasInput, fill == nil else { return }
        preparePasswordFill()
        let id = UUID()
        fillID = id
        let generation = client.attemptGeneration
        let epoch = inputEpoch
        fixture?.record("fill")
        fill = Task {
            defer { if fillID == id { fill = nil; refreshInput() } }
            do {
                try await UnlockSequencer().fill(secret, on: client, isActive: {
                    canvasInput && fillID == id && inputEpoch == epoch && client.attemptGeneration == generation
                }, clearModifiers: {})
            } catch is CancellationError {
                return
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription ?? String(localized: "Couldn’t enter the password.")
            }
        }
        refreshInput()
    }

    private func cancelFill() {
        guard let fill else { return }
        fillID = UUID()
        fill.cancel()
        authenticator.cancel()
        self.fill = nil
        unlockPhase = .offered
        cancelInput()
        refreshInput()
    }

    private func cancelInput() {
        inputEpoch &+= 1
        keyboard.releaseAll()
    }

    private func cancelSensitiveInput(preservingAuthentication: Bool = false) {
        notice = nil
        if !preservingAuthentication || unlockPhase != .authenticating { cancelFill() }
        keyboardVisible = false
        pendingPassword = nil
        oneTimePassword = ""
        showOneTime = false
        cancelInput()
        refreshInput()
    }

    private func refreshInput() {
        run?.isBlocked = blockingPresentation || fill != nil
        client.setInputContext(.init(isKeyWindow: keyWindow, hasBlockingPresentation: blockingPresentation,
                                     isSensitive: fill != nil, epoch: inputEpoch))
    }

    private func updateWindow(_ active: Bool) {
        guard keyWindow != active else { return }
        keyWindow = active
        if !active { cancelSensitiveInput(preservingAuthentication: true) }
        refreshInput()
    }

    private func pressInput() -> Bool {
        if fill != nil { cancelFill(); return false }
        return canvasInput
    }

    private func beginModal() {
        notice = nil
        cancelFill()
        cancelInput()
        keyboardVisible = false
        modalTransition = true
        refreshInput()
    }

    private func finishModal() {
        modalTransition = false
        refreshInput()
    }

    private func finishOneTime() {
        let password = pendingPassword
        pendingPassword = nil
        oneTimePassword = ""
        finishModal()
        if let password { beginFill(password.value) }
    }

    private func finishReconnectPassword() {
        let password = pendingPassword
        pendingPassword = nil
        finishModal()
        if let password { run?.submit(password: password.value, remember: password.remember) }
        else { run?.cancelCredential() }
    }

    private func finishMore() {
        finishModal()
        if pendingSpotlight, canvasInput { keyboard.spotlight() }
        pendingSpotlight = false
    }

    private func disconnect() {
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
