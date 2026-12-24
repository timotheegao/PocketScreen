import Observation
import UIKit
import RFBProtocol
import rootshellVNC

@MainActor @Observable
final class RootshellSessionClient: RemoteSessionClient {
    private let routes: RouteOrchestrator
    private let firstPictureTimeout: Duration
    private let reconnectTimeout: Duration
    private var session: VNCSession?
    private var endpoint: RouteEndpoint?
    private var status = RemoteConnectionState.idle
    @ObservationIgnored private var connecting: Task<Void, Error>?
    @ObservationIgnored private var retiring: Task<Void, Never>?
    @ObservationIgnored private var pointerPosition = CGPoint.zero
    @ObservationIgnored private var pointerMask: UInt8 = 0
    @ObservationIgnored private var heldKeys: [UInt32] = []
    @ObservationIgnored private var scrollStream = PreciseScroll()
    @ObservationIgnored private var recovery = SessionRecovery()
    @ObservationIgnored private var networkRetry = NetworkRetryBudget()
    @ObservationIgnored private var pendingNetworkRetry = false
    @ObservationIgnored private var connectionID = UUID()
    private var canvasActive = true
    @ObservationIgnored private var viewportTarget: RemoteDisplaySize?
    @ObservationIgnored private var displayCheck: Task<Void, Never>?
    @ObservationIgnored private var reconnectDeadline: Task<Void, Never>?
    @ObservationIgnored private var mediaDeadline: Task<Void, Never>?
    @ObservationIgnored private var approvedTarget: RemoteDisplaySize?
    @ObservationIgnored private var lockIndicated = false
    @ObservationIgnored private var lastCheck: DisplayCheck?
    private(set) var attemptGeneration: UInt64 = 0
    private(set) var performanceMode = ConnectionPerformanceMode.autoHighPerformance
    private(set) var displaySizingMode = DisplaySizingMode.matchClient
    private(set) var presentation = CanvasPresentation()

    init(routes: RouteOrchestrator = RouteOrchestrator(), firstPictureTimeout: Duration = .seconds(14),
         reconnectTimeout: Duration = .seconds(18)) {
        self.routes = routes
        self.firstPictureTimeout = firstPictureTimeout
        self.reconnectTimeout = reconnectTimeout
    }

    var state: RemoteConnectionState { status }
    var reportsLoginWindow: Bool? { session?.reportsLoginWindow }
    var showsLoginPrompt: Bool { reportsLoginWindow == true || session?.loginPasswordPromptPending == true }
    var isInputReady: Bool {
        guard canvasActive, status == .connected, let session else { return false }
        return session.isHighPerformanceMode
            ? session.transportPicture == .video && presentation.path == .video
            : session.transportPicture == .standard && presentation.path == .standard
    }

    var diagnostics: SessionDiagnostics? {
        guard let session, let endpoint else { return nil }
        let encryption = switch session.negotiatedContentEncryption {
        case .some(.appleComCryption): "Apple ComCryption"
        case .some(.tlsX509): "TLS"
        case .some(.none): String(localized: "Unencrypted (RFB)")
        case nil: String(localized: "Negotiating")
        }
        return SessionDiagnostics(endpoint: endpoint,
                                  securityType: session.getDiagnostics().selectedSecurityType?.rawValue,
                                  encryption: encryption)
    }

    var framebufferSize: CGSize {
        presentation.region.size
    }

    var framebufferLayer: CALayer? {
        switch presentation.path {
        case .video: session?.videoBandRenderer.containerLayer
        case .standard: session?.standardFramebufferRenderer.containerLayer
        case nil: nil
        }
    }
    var snapshot: CGImage? { session?.currentImage }

    var cursor: CanvasCursor {
        let cursor = session?.remoteCursor
        return CanvasCursor(image: cursor?.image, shape: cursor?.shapePath,
                            hotspot: CGPoint(x: cursor?.hotspotX ?? 0, y: cursor?.hotspotY ?? 0),
                            hidden: session?.remoteCursorPresence == .hidden)
    }

    func layoutFramebuffer(in bounds: CGRect, scale: CGFloat) {
        switch presentation.path {
        case .video:
            session?.videoBandRenderer.setPixelScale(scale)
            session?.videoBandRenderer.setViewBounds(bounds)
        case .standard:
            session?.standardFramebufferRenderer.setPixelScale(scale)
            session?.standardFramebufferRenderer.setViewBounds(bounds)
        case nil: break
        }
    }

    func diagnosticSnapshot() async -> SessionSnapshot? {
        guard let session, state == .connected else { return nil }
        let generation = attemptGeneration
        let statistics = await session.currentStatistics()
        guard self.session === session, generation == attemptGeneration, state == .connected else { return nil }
        return .init(path: session.transportPicture.map { $0 == .video ? .video : .standard },
                     framebuffer: CGSize(width: session.framebufferWidth, height: session.framebufferHeight),
                     region: presentation.region, statistics: statistics)
    }

    func connect(to profile: MacProfile, password: @escaping @MainActor () throws -> String) async throws {
        try Task.checkCancellation()
        disconnect()
        status = .connecting
        performanceMode = profile.performanceMode
        displaySizingMode = profile.displaySizingMode
        let generation = connectionID
        let task = Task {
            try await routes.connect(profile, isCurrent: { self.connectionID == generation }, password: password) {
                endpoint, policy, secret in
                try await self.establish(endpoint, policy: policy, username: profile.username,
                                         password: secret, generation: generation)
            }
        }
        connecting = task
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
            guard connectionID == generation else { throw CancellationError() }
            connecting = nil
            guard let session else { throw SessionError.disconnected }
            _ = session.addConnectionStateObserver { [weak self, weak session] wire in
                if let session { self?.transition(wire, session: session) }
            }
            switch session.connectionState {
            case .connected, .reconnecting: transition(session.connectionState, session: session)
            default: throw Self.handshakeError(session.lastError, fallback: nil)
            }
            observePresentation(session)
        } catch {
            guard connectionID == generation else { throw CancellationError() }
            disconnect()
            if let error = error as? SessionError { status = .failed(error) }
            throw error
        }
    }

    private func transition(_ wire: VNCConnectionState, session active: VNCSession) {
        guard session === active else { return }
        let authFailed = if case .authenticationFailed = active.lastError { true } else { false }
        if wire == .disconnected, state == .connected, networkRetry.claim(after: active.lastError) {
            // The dead socket has already retired its input queue. Drop local
            // holds as well and invalidate unlock tasks before any redial.
            releaseInput(active)
            invalidateTransport()
            status = .reconnecting(toStandard: false)
            pendingNetworkRetry = true
            if canvasActive { redial(active) }
            return
        }
        let next = SessionRecovery.state(for: wire, standardTarget: active.configuration.videoQualityMode == .standard,
                                         authenticationFailed: authFailed)
        switch next {
        case .failed, .disconnected:
            // A failed initial/replacement handshake may still have queued library
            // events. Drop ownership before retiring it so they cannot re-enter.
            retireSession(terminal: next)
        case .reconnecting:
            if case .reconnecting = status { return }
            invalidateTransport()
            status = next
            armReconnectDeadline(active)
        case .connected:
            reconnectDeadline?.cancel()
            status = next
            armMediaDeadline(active)
        case .connecting, .idle: status = next
        }
    }

    private func redial(_ active: VNCSession) {
        pendingNetworkRetry = false
        guard active.retryConnection() else {
            retireSession(terminal: .disconnected)
            return
        }
        armReconnectDeadline(active)
    }

    private func armReconnectDeadline(_ active: VNCSession) {
        reconnectDeadline?.cancel()
        guard canvasActive else { return }
        let timeout = reconnectTimeout
        reconnectDeadline = Task { [weak self, weak active] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, let active, self.session === active,
                  case .reconnecting = self.state else { return }
            self.retireSession(terminal: .failed(.timeout))
        }
    }

    private func invalidateTransport() {
        reconnectDeadline?.cancel()
        networkRetry.replacingTransport()
        attemptGeneration &+= 1
        displayCheck?.cancel()
        mediaDeadline?.cancel()
        lastCheck = nil
        approvedTarget = nil
        lockIndicated = false
    }

    private func observePresentation(_ active: VNCSession) {
        guard session === active else { return }
        let facts = withObservationTracking {
            _ = active.connectionState
            return (active.transportPicture, active.isHighPerformanceMode,
             active.presentedFramebufferRegion ?? CGRect(origin: .zero, size: active.presentedFramebufferSize),
             active.reportsLoginWindow, active.loginPasswordPromptPending,
             active.supportsExtendedDesktopSize, active.serverCapabilities)
        } onChange: { [weak self, weak active] in
            Task { @MainActor in
                if let active { self?.observePresentation(active) }
            }
        }
        guard state == .connected, active.connectionState.isConnected else { return }
        var next = presentation
        next.receive(highPerformance: facts.1, picture: facts.0, region: facts.2)
        if next != presentation { presentation = next }
        let lock = facts.3 == true || facts.4
        if lock && !lockIndicated {
            approvedTarget = nil
            active.cancelPendingDisplayResize()
            displayCheck?.cancel()
            lastCheck = nil
        }
        lockIndicated = lock
        if lock, active.configuration.videoQualityMode == .adaptive {
            if reconnectStandard(active) { recovery.fellBackForLock() }
            return
        }
        if isInputReady {
            networkRetry.receivedPicture()
            mediaDeadline?.cancel()
            mediaDeadline = nil
        } else if mediaDeadline == nil {
            armMediaDeadline(active)
        }
        scheduleDisplayCheck(active)
    }

    private func armMediaDeadline(_ active: VNCSession) {
        mediaDeadline?.cancel()
        guard canvasActive, !isInputReady else { mediaDeadline = nil; return }
        mediaDeadline = Task { [weak self, weak active] in
            try? await Task.sleep(for: self?.firstPictureTimeout ?? .seconds(14))
            guard !Task.isCancelled, let self, let active, self.session === active,
                  self.canvasActive, active.connectionState.isConnected, !self.isInputReady else { return }
            if active.configuration.videoQualityMode == .adaptive {
                self.mediaFailed(active)
            } else {
                self.retireSession(terminal: .failed(.timeout))
            }
        }
    }

    private func mediaFailed(_ active: VNCSession) {
        guard session === active, active.configuration.videoQualityMode == .adaptive else { return }
        if reconnectStandard(active) {
            recovery.fellBackForMedia()
        } else if active.connectionState.isConnected {
            retireSession(terminal: .failed(.timeout))
        }
    }

    private func reconnectStandard(_ active: VNCSession) -> Bool {
        var config = active.configuration
        config.enableHighPerformanceMode = false
        config.videoQualityMode = .standard
        return active.reconnect(with: config)
    }

    var canRetryHighPerformance: Bool {
        performanceMode.prefersVideo && isInputReady && !showsLoginPrompt &&
            session?.configuration.videoQualityMode == .standard
    }

    private func retryVideo(on active: VNCSession) -> Bool {
        var config = active.configuration
        performanceMode.configureVideo(&config)
        return active.reconnect(with: config)
    }

    @discardableResult
    func retryHighPerformance() -> Bool {
        guard let session, canRetryHighPerformance, retryVideo(on: session) else { return false }
        // A deliberate retry supersedes any outstanding unlock probe.
        recovery.fellBackForMedia()
        return true
    }

    @discardableResult
    func setModes(performance: ConnectionPerformanceMode, sizing: DisplaySizingMode) -> Bool {
        guard let active = session, state == .connected, active.connectionState.isConnected else { return false }
        guard performance != performanceMode || sizing != displaySizingMode else { return true }
        var config = active.configuration
        if performance != performanceMode {
            performance.configureVideo(&config, locked: showsLoginPrompt)
        }
        config.displaySizingMode = sizing == .physical ? .remoteDisplay : .matchClient
        let locked = showsLoginPrompt
        guard active.reconnect(with: config) else { return false }
        if performance != performanceMode {
            recovery = SessionRecovery()
            if performance.prefersVideo && locked { recovery.fellBackForLock() }
        }
        performanceMode = performance
        displaySizingMode = sizing
        return true
    }

    private struct DisplayCheck: Equatable {
        let target: RemoteDisplaySize?
        let reportedLock: Bool?
        let picture: VNCSession.PicturePath
        let prompted: Bool
    }

    func setCanvasActive(_ active: Bool) {
        guard let session, canvasActive != active else { return }
        canvasActive = active
        session.cancelPendingDisplayResize()
        approvedTarget = nil
        lastCheck = nil
        displayCheck?.cancel()
        if active {
            session.reconcileDisplayPresentation()
            session.suspendsRemoteDisplaySizeUpdates = false
            if pendingNetworkRetry {
                redial(session)
                return
            }
            if isInputReady { networkRetry.receivedPicture() }
            scheduleDisplayCheck(session)
            if case .reconnecting = state { armReconnectDeadline(session) }
            else if state == .connected && !isInputReady { armMediaDeadline(session) }
        } else {
            reconnectDeadline?.cancel()
            releaseInput(session)
            session.suspendsDisplayPresentation = true
            session.suspendsRemoteDisplaySizeUpdates = true
            mediaDeadline?.cancel()
            mediaDeadline = nil
        }
    }

    func updateViewport(_ size: CGSize, scene: UIWindowScene?) {
        session?.setHostScene(scene)
        let target = MatchClientViewport.target(for: size, isPad: scene?.traitCollection.userInterfaceIdiom == .pad)
        guard target != viewportTarget else { return }
        viewportTarget = target
        if let approvedTarget, approvedTarget != target {
            self.approvedTarget = nil
            session?.cancelPendingDisplayResize()
        }
        if let session { scheduleDisplayCheck(session) }
    }

    private func supportsResize(_ active: VNCSession) -> Bool {
        active.supportsExtendedDesktopSize || active.serverCapabilities?.supportsServerCommand(
            AppleServerCapabilities.displayConfigurationCommand) == true
    }

    private func scheduleDisplayCheck(_ active: VNCSession, force: Bool = false) {
        guard canvasActive, state == .connected, active.connectionState.isConnected,
              active.reportsLoginWindow != true, let picture = active.transportPicture else { return }
        let target = displaySizingMode == .matchClient && supportsResize(active)
            ? viewportTarget : nil
        guard active.loginPasswordPromptPending || recovery.mayUpgradeAfterUnlock ||
              (target != nil && approvedTarget != target) else { return }
        let check = DisplayCheck(target: target, reportedLock: active.reportsLoginWindow, picture: picture,
                                 prompted: active.loginPasswordPromptPending)
        guard force || check != lastCheck else { return }
        lastCheck = check
        displayCheck?.cancel()
        displayCheck = Task { [weak self, weak active] in
            // Let rotation, unlock animation and the first decoded frame settle.
            for delay in [Duration.milliseconds(650), .seconds(2)] {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, let active, self.session === active,
                      active.reportsLoginWindow != true, active.connectionState.isConnected,
                      let evidence = DesktopEvidence(active.presentedFrame) else { return }
                let visible = await Task.detached(priority: .utility) { evidence.hasMenuBar() }.value
                guard !Task.isCancelled else { return }
                if visible { self.applyDesktopConfirmation(active); return }
            }
        }
    }

    func confirmVisibleDesktop() {
        guard let session else { return }
        applyDesktopConfirmation(session)
    }

    private func applyDesktopConfirmation(_ active: VNCSession) {
        guard canvasActive, session === active, state == .connected, active.connectionState.isConnected,
              active.reportsLoginWindow != true, active.transportPicture != nil else { return }
        // A visual login hint may outlive the lock. Only clear it after a
        // positive desktop check or explicit user confirmation. This sends no input.
        if active.loginPasswordPromptPending { active.consumeLoginPasswordPromptRequest() }
        if performanceMode.prefersVideo, recovery.takeUnlockUpgrade(), retryVideo(on: active) { return }
        if displaySizingMode == .matchClient, supportsResize(active),
           let target = viewportTarget {
            approvedTarget = target
            active.updateRemoteDisplaySize(target)
        }
    }

    private func establish(
        _ endpoint: RouteEndpoint, policy: VNCSecurityPolicy, username: String, password: String,
        generation: UUID
    ) async throws {
        await retiring?.value
        try Task.checkCancellation()
        guard connectionID == generation else { throw CancellationError() }
        retiring = nil
        var configuration = VNCConfiguration(
            displaySizingMode: displaySizingMode == .matchClient ? .matchClient : .remoteDisplay, displayCount: 1,
            displayMode: .oneDisplay, enableRemoteAudio: false, promptForLoginPasswordAtLoginWindow: true,
            remoteSystem: .mac, targetFrameRate: 60, enableProtocolTrace: false,
            reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0), securityPolicy: policy
        )
        performanceMode.configureVideo(&configuration)
        let session = VNCSession(configuration: configuration)
        self.session = session
        self.endpoint = endpoint
        session.willReconnect = { [weak self, weak session] in
            if let self, let session, self.session === session { self.releaseInput(session) }
        }
        session.onMediaBootstrapFailure = { [weak self, weak session] _ in
            if let session { self?.mediaFailed(session) }
        }
        session.allowsDisplayResize = { [weak self, weak session] in
            guard let self, let session, self.session === session, self.state == .connected, self.canvasActive,
                  self.displaySizingMode == .matchClient, session.reportsLoginWindow != true,
                  let approved = self.approvedTarget else { return false }
            return approved == self.viewportTarget
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        let handshake = Task {
            try Task.checkCancellation()
            try await session.connect(credentials: VNCCredentials(
                host: endpoint.host, port: endpoint.port, password: password, username: username
            ))
            while session.connectionState == .connecting {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let timeout = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            handshake.cancel()
            session.disconnect()
        }
        defer { timeout.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await handshake.value
            } onCancel: {
                handshake.cancel()
                Task { @MainActor in session.disconnect() }
            }
            try Task.checkCancellation()
        } catch {
            try Task.checkCancellation()
            if connectionID != generation { throw CancellationError() }
            if ContinuousClock.now >= deadline { throw SessionError.timeout }
            throw Self.handshakeError(session.lastError, fallback: error)
        }
        guard connectionID == generation else { throw CancellationError() }
        if case .reconnecting = session.connectionState { return }
        guard session.connectionState.isConnected else {
            if ContinuousClock.now >= deadline { throw SessionError.timeout }
            throw Self.handshakeError(session.lastError, fallback: nil)
        }
    }

    static func handshakeError(_ cause: VNCProtocolError?, fallback: Error?) -> SessionError {
        switch cause {
        case .authenticationFailed: return .authentication
        case .timeout: return .timeout
        case .ioError, .connectionClosed: return .unreachable
        case .some: return .handshakeFailed
        case nil:
            switch fallback as? VNCError {
            case .authenticationFailed: return .authentication
            case .connectionFailed: return .unreachable
            default: return .handshakeFailed
            }
        }
    }

    func flushInput() async { await session?.flushPendingInput() }

    private var canTransferClipboard: Bool {
        !Task.isCancelled && isInputReady && !showsLoginPrompt
    }

    func sendClipboardText(_ text: String) async -> Bool {
        guard canTransferClipboard, let session, !text.isEmpty, text.utf8.count <= 1_048_576 else { return false }
        let generation = attemptGeneration
        let sent = await session.writeClipboardText(text)
        return sent && canTransferClipboard && self.session === session && attemptGeneration == generation
    }

    func receiveClipboardText() async -> String? {
        guard canTransferClipboard, let session else { return nil }
        let generation = attemptGeneration
        guard let text = await session.readAppleClipboardText(),
              canTransferClipboard, self.session === session, attemptGeneration == generation,
              !text.isEmpty, text.utf8.count <= 1_048_576 else { return nil }
        return text
    }

    func disconnect() {
        retireSession(terminal: .disconnected)
    }

    private func retireSession(terminal: RemoteConnectionState) {
        connectionID = UUID()
        invalidateTransport()
        connecting?.cancel()
        connecting = nil
        let old = session
        session = nil
        if let old {
            releaseInput(old)
            if old.connectionState.isConnected {
                let deadline = Task {
                    try await Task.sleep(for: .milliseconds(200))
                    old.disconnect()
                }
                retiring = Task {
                    await old.flushPendingInput()
                    deadline.cancel()
                    old.disconnect()
                }
            } else {
                old.disconnect()
            }
        }
        endpoint = nil
        pointerPosition = .zero
        presentation = .init()
        viewportTarget = nil
        canvasActive = true
        recovery = .init()
        networkRetry = .init()
        pendingNetworkRetry = false
        status = terminal
    }

    private func releaseInput(_ active: VNCSession) {
        let (x, y) = presentation.coordinates(pointerPosition)
        send(scrollStream.cancel(x: x, y: y), to: active)
        if pointerMask != 0 { active.sendPointerEvent(buttonMask: 0, x: x, y: y) }
        for key in heldKeys.reversed() { active.sendKeyEvent(downFlag: false, key: key) }
        pointerMask = 0
        heldKeys = []
        scrollStream = .init()
    }

    func pointer(_ point: CGPoint, mask: UInt8) {
        guard let session, state == .connected, isInputReady || (mask == 0 && pointerMask != 0) else { return }
        pointerPosition = point
        pointerMask = mask
        let (x, y) = presentation.coordinates(point)
        session.sendPointerEvent(buttonMask: mask, x: x, y: y)
    }

    func scroll(at point: CGPoint, delta: CGPoint, phase: AppleScrollEvent.Phase,
                momentum: AppleScrollEvent.MomentumPhase, movePointer: Bool) {
        guard isInputReady, let session else { return }
        let (x, y) = presentation.coordinates(point)
        if phase == .began && movePointer { pointerPosition = point }
        let packets = scrollStream.packets(x: x, y: y, delta: delta, phase: phase,
                                           momentumPhase: momentum, movePointer: movePointer)
        send(packets, to: session)
    }

    private func send(_ packets: [PreciseScroll.Packet], to session: VNCSession) {
        for packet in packets {
            switch packet {
            case .move(let x, let y): session.sendPointerEvent(buttonMask: pointerMask, x: x, y: y)
            case .gesture(let event): session.sendGestureEvent(event)
            case .scroll(let event): session.sendScrollEvent(event)
            }
        }
    }

    func key(_ keysym: UInt32, down: Bool) {
        guard state == .connected, keysym != 0, isInputReady || (!down && heldKeys.contains(keysym)) else { return }
        if down {
            if !heldKeys.contains(keysym) { heldKeys.append(keysym) }
        } else {
            heldKeys.removeAll { $0 == keysym }
        }
        KeyboardInputHandler(sendKeyEvent: { [weak self] down, key in
            self?.session?.sendKeyEvent(downFlag: down, key: key)
        }, usesAppleModifierConvention: { [weak self] in
            self?.session?.serverUsesAppleModifierConvention == true
        }).handleKeysym(downFlag: down, keysym: keysym)
        if !down, keysym == 0xff0d, let session { scheduleDisplayCheck(session, force: true) }
    }

    func wake() {
        guard state == .connected, let session else { return }
        session.sendKeyEvent(downFlag: true, key: 0xffe1)
        session.sendKeyEvent(downFlag: false, key: 0xffe1)
        session.reconcileDisplayPresentation()
    }
}
