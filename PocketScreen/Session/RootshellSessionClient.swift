import Observation
import OSLog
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
    @ObservationIgnored private var connectionID = UUID()
    private var canvasActive = true
    @ObservationIgnored private var viewport: CGSize = .zero
    @ObservationIgnored private var padViewport = false
    @ObservationIgnored private var udp = UDPReachability()
    // A silent probe is only a candidate. The replacement Standard picture
    // must independently prove an unlocked desktop before the TTL begins.
    @ObservationIgnored private var pendingSilence: (endpoint: RouteEndpoint, path: PathSnapshot)?
    @ObservationIgnored private var uninterruptedProbe = false
    @ObservationIgnored private var dialPath = PathSnapshot.unknown

    private var viewportTarget: RemoteDisplaySize? {
        let constrained = session?.configuration.videoQualityMode == .standard
            && session?.configuration.highPerformanceBandwidth == .constrained
        let limitedVideo = session?.configuration.videoQualityMode == .adaptive
            && session?.configuration.highPerformanceBandwidth == .constrained && displaySizingMode == .matchClient
        return MatchClientViewport.target(for: viewport, isPad: padViewport, constrainedFramebuffer: constrained,
                                          constrainedVideo: limitedVideo)
    }
    @ObservationIgnored private var displayCheck: Task<Void, Never>?
    @ObservationIgnored private var retirementAllowance: Duration = .zero
    @ObservationIgnored private var reconnectDeadline: Task<Void, Never>?
    @ObservationIgnored private var mediaDeadline: Task<Void, Never>?
    @ObservationIgnored private var approvedTarget: RemoteDisplaySize?
    @ObservationIgnored private var lockIndicated = false
    @ObservationIgnored private var lastCheck: DisplayCheck?
    private(set) var attemptGeneration: UInt64 = 0
    private(set) var preferences = SessionPreferences()
    private(set) var mediaStatus = MediaStatus()
    private(set) var audioState = RemoteAudioState.off
    let clipboard = RemoteClipboard()
    private var evidence = LockEvidence()
    var lockSignal: LockSignal { evidence.signal }
    private(set) var termination: SessionTermination?
    private(set) var failedRoute: RouteKind?
    private(set) var disconnectedBackdrop: CGImage?
    @ObservationIgnored private let audio = RemoteAudioController()
    @ObservationIgnored private var pageAttached = false
    @ObservationIgnored private var inputContext = InputContext()
    @ObservationIgnored private var sawConnected = false
    @ObservationIgnored private var previouslyReady = false
    @ObservationIgnored private var backdropToken = UUID()
    @ObservationIgnored private var backdropTask: Task<Void, Never>?
    @ObservationIgnored private var account = ""
    @ObservationIgnored private var nextConfigurationIsControlled = false
    @ObservationIgnored private var unlockInspection = UUID()
    @ObservationIgnored private var inspectingUnlock = false

    var allowsSavedPasswordEntry: Bool {
        switch session?.negotiatedContentEncryption {
        case .some(.appleComCryption), .some(.tlsX509): true
        default: false
        }
    }
    private(set) var presentation = CanvasPresentation()

    init(routes: RouteOrchestrator = RouteOrchestrator(), firstPictureTimeout: Duration = .seconds(30),
         reconnectTimeout: Duration = .seconds(9)) {
        self.routes = routes
        self.firstPictureTimeout = firstPictureTimeout
        self.reconnectTimeout = reconnectTimeout
    }

    var state: RemoteConnectionState { status }
    var reportsLoginWindow: Bool? { session?.reportsLoginWindow }
    var isInputReady: Bool {
        guard canvasActive, status == .connected, let session, session.connectionState.isConnected,
              !session.changingStandardScale, !presentation.region.isEmpty else { return false }
        if let geometry = session.standardGeometry, session.transportPicture == .standard,
           geometry.scale != presentation.scale { return false }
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
    #if DEBUG
    var displayedBuffer: CVPixelBuffer? {
        session?.standardFramebufferRenderer.latestPresentedSurface?.makeRetainedPixelBufferForReading()
    }
    var desktopRegions: [CGRect] { session?.remoteDisplayRegions ?? [] }
    var snapshot: CGImage? { session?.currentImage }
    #endif

    var remotePointer: CGPoint? {
        guard let point = session?.remoteCursorPosition, presentation.region.contains(point) else { return nil }
        return CGPoint(x: point.x - presentation.region.minX, y: point.y - presentation.region.minY)
    }

    var cursor: CanvasCursor {
        let cursor = session?.remoteCursor
        return CanvasCursor(image: cursor?.image, shape: cursor?.shapePath,
                            hotspot: CGPoint(x: cursor?.hotspotX ?? 0, y: cursor?.hotspotY ?? 0),
                            hidden: session?.remoteCursorPresence == .hidden || session?.activeCursorRendering == .server)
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
        retireSession(terminal: .connecting)
        termination = nil
        failedRoute = nil
        preferences = profile.sessionPreferences
        account = profile.username
        reconcileAudio()
        let generation = connectionID
        dialPath = routes.path()
        uninterruptedProbe = canvasActive
        let task = Task {
            var retriedGreeting = false
            try await routes.connect(profile, isCurrent: { self.connectionID == generation }, password: password,
                                     didFail: { self.failedRoute = $0 },
                                     didRetryGreeting: { retriedGreeting = $0 }) { endpoint, policy, secret in
                do {
                    try await self.establish(endpoint, policy: policy, username: profile.username,
                                             password: secret, generation: generation)
                } catch let failure as PreGreetingFailure {
                    guard endpoint.kind == .tailscale, !retriedGreeting else { throw failure.error }
                    self.session?.disconnect()
                    try await Task.sleep(for: RFBPreflightClient.retryBackoff)
                    do {
                        try await self.establish(endpoint, policy: policy, username: profile.username,
                                                 password: secret, generation: generation)
                    } catch let retry as PreGreetingFailure { throw retry.error }
                }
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
            guard !(error is CancellationError), !Task.isCancelled else {
                retireSession(terminal: .disconnected, reason: .user)
                throw CancellationError()
            }
            let failure = error as? SessionError ?? .handshakeFailed
            retireSession(terminal: .failed(failure), reason: .blocked(failure))
            throw error
        }
    }

    private func transition(_ wire: VNCConnectionState, session active: VNCSession) {
        guard session === active else { return }
        let authFailed = if case .authenticationFailed = active.lastError { true } else { false }
        let next = SessionRecovery.state(for: wire, standardTarget: active.configuration.videoQualityMode == .standard,
                                         authenticationFailed: authFailed)
        switch next {
        case .failed, .disconnected:
            // A failed initial/replacement handshake may still have queued library
            // events. Drop ownership before retiring it so they cannot re-enter.
            let cause = active.lastError
            let error = cause == nil ? SessionError.disconnected : Self.handshakeError(cause, fallback: nil)
            let canRecover = sawConnected && !nextConfigurationIsControlled
                && (error == .disconnected || error == .unreachable || error == .timeout)
            failedRoute = endpoint?.kind
            retireSession(terminal: next, reason: canRecover ? .lost(error) : .blocked(error))
        case .reconnecting:
            if case .reconnecting = status { return }
            invalidateTransport()
            status = next
            if active.configuration.videoQualityMode == .standard && !lockIndicated {
                recovery.fellBackForMedia()
            }
            reconcileAudio()
            armReconnectDeadline(active)
        case .connected:
            reconnectDeadline?.cancel()
            status = next
            reconcileAudio()
            armMediaDeadline(active)
        case .connecting, .idle: status = next
        }
    }

    private func armReconnectDeadline(_ active: VNCSession) {
        reconnectDeadline?.cancel()
        guard canvasActive else { return }
        let greetingBudget = reconnectTimeout + retirementAllowance
        reconnectDeadline = Task { [weak self, weak active, firstPictureTimeout] in
            let failure = await Self.waitForStartupDeadline(
                greetingBudget: greetingBudget, pictureBudget: firstPictureTimeout
            ) { [weak active] in active }
            guard let failure, !Task.isCancelled, let self, let active, self.session === active,
                  case .reconnecting = self.state else { return }
            self.retireSession(terminal: .failed(failure), reason: .blocked(failure))
        }
    }

    private static func waitForStartupDeadline(
        greetingBudget: Duration, pictureBudget: Duration, session: () -> VNCSession?
    ) async -> SessionError? {
        let start = ContinuousClock.now
        var deadline = start + greetingBudget
        while !Task.isCancelled {
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return nil }
            guard let progress = await session()?.startupProgress(), !Task.isCancelled else { return nil }
            let failure: SessionError
            if let authenticated = progress.authenticatedAt {
                deadline = pictureDeadline(start: authenticated, lastByte: progress.lastByte, budget: pictureBudget)
                failure = .screenUpdateTimeout
            } else if progress.greeted {
                deadline = min(start + .seconds(45), (progress.lastByte ?? start) + .seconds(20))
                failure = .handshakeFailed
            } else {
                failure = .timeout
            }
            if deadline <= .now { return failure }
        }
        return nil
    }

    private static func pictureDeadline(
        start: ContinuousClock.Instant, lastByte: ContinuousClock.Instant?, budget: Duration
    ) -> ContinuousClock.Instant {
        min(start + .seconds(60), max(start, lastByte ?? start) + budget)
    }

    private func invalidateTransport() {
        reconnectDeadline?.cancel()
        attemptGeneration &+= 1
        displayCheck?.cancel()
        mediaDeadline?.cancel()
        lastCheck = nil
        approvedTarget = nil
        previouslyReady = false
        unlockInspection = UUID()
        inspectingUnlock = false
        clipboard.invalidate()
    }

    private func observePresentation(_ active: VNCSession) {
        guard session === active else { return }
        let facts = withObservationTracking {
            _ = active.connectionState
            _ = active.remoteAudioPhase
            _ = active.changingStandardScale
            _ = active.standardGeometry
            _ = active.completedUnlockedStandardScan
            _ = active.confirmedStandardVirtualDisplay
            _ = active.clipboardContentSupport
            _ = active.supportsRemoteClipboardRequest
            _ = active.supportsRemoteSharedClipboardControl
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
        if !active.changingStandardScale {
            next.receive(highPerformance: facts.1, picture: facts.0, region: facts.2)
            if next.path == .standard, facts.0 == .standard {
                next.scale = active.standardGeometry?.scale ?? 1
            }
        }
        if next != presentation { presentation = next }
        evidence.observe(report: facts.3, prompt: facts.4)
        let lock = lockSignal.isLocked
        if lock {
            pendingSilence = nil
            uninterruptedProbe = false
        }
        if lock && (!lockIndicated || (lockSignal.state == .locked && approvedTarget != nil)) {
            if performanceMode == .autoHighPerformance && active.configuration.videoQualityMode == .standard
                && (evidence.sawReportedLock || active.getDiagnostics().clientVersion?.isApple != true) {
                recovery.fellBackForLock()
            }
            approvedTarget = nil
            active.cancelPendingDisplayResize()
            displayCheck?.cancel()
            lastCheck = nil
        }
        lockIndicated = lock
        if lock && active.configuration.videoQualityMode == .standard
            && active.configuration.highPerformanceBandwidth == .constrained {
            active.updateStandardScale(constrained: true, locked: true)
        }
        if lock && facts.4 { _ = active.consumeLoginPasswordPromptRequest() }
        if previouslyReady && !isInputReady { releaseInput(active); clipboard.invalidate() }
        previouslyReady = isInputReady
        reconcileAudio()
        reconcileClipboard()
        if lock, active.configuration.videoQualityMode == .adaptive,
           SessionRecovery.shouldFallBackForLock(reportedLoginWindow: active.reportsLoginWindow) {
            fallBackToStandard(active, forLock: true, reason: "screen locked")
            return
        }
        if isInputReady {
            sawConnected = true
            nextConfigurationIsControlled = false
            clearBackdrop()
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
        let start = ContinuousClock.now
        let adaptive = active.configuration.videoQualityMode == .adaptive
        let mediaBudget: Duration = endpoint?.kind == .tailscale ? .seconds(6) : .seconds(10)
        mediaDeadline = Task { [weak self, weak active, firstPictureTimeout] in
            // ServerInit and stream key negotiation consume the same Standard
            // budget as the first picture. A later resize has its own start.
            let authenticated = await active?.startupProgress().authenticatedAt
            let anchor = active?.transportPicture == nil ? authenticated ?? start : start
            var deadline = adaptive ? start + min(mediaBudget, firstPictureTimeout) : anchor + firstPictureTimeout
            var probeDeadline: ContinuousClock.Instant?
            while !Task.isCancelled {
                let wake = adaptive ? min(deadline, probeDeadline ?? .now + .milliseconds(125)) : deadline
                do { try await Task.sleep(until: wake, clock: .continuous) }
                catch { return }
                guard let self, let active, self.session === active, self.canvasActive,
                      active.connectionState.isConnected, !self.isInputReady else { return }
                if adaptive {
                    let probe = await active.silentUDPProbe()
                    probeDeadline = probe.map {
                        $0.start + .milliseconds($0.isTailscale ? 3500 : 2600)
                    }
                    guard !Task.isCancelled, self.session === active, self.canvasActive,
                          active.connectionState.isConnected, !self.isInputReady else { return }
                    if let probeDeadline, probeDeadline <= .now, let endpoint = self.endpoint {
                        let locked = self.lockIndicated || active.reportsLoginWindow == true
                            || active.loginPasswordPromptPending || self.lockSignal.isLocked
                        let eligible = !locked && self.uninterruptedProbe && probe?.cleanDualProbe == true
                            && self.dialPath == self.routes.path()
                        let originalPath = self.dialPath
                        self.fallBackToStandard(active, forLock: locked,
                                                reason: "UDP probe expired without authenticated media", silent: true)
                        if eligible, active.configuration.videoQualityMode == .standard {
                            self.pendingSilence = (endpoint, originalPath)
                        }
                        return
                    }
                    guard ContinuousClock.now >= deadline else { continue }
                }
                let progress = await active.startupProgress()
                guard !Task.isCancelled, self.session === active, self.canvasActive,
                      active.connectionState.isConnected, !self.isInputReady else { return }
                deadline = Self.pictureDeadline(start: anchor, lastByte: progress.lastByte, budget: firstPictureTimeout)
                let nativeMedia = active.getDiagnostics().clientVersion?.isApple == true
                let receivedBytes = progress.lastByte.map { $0 > start } ?? false
                if adaptive && (nativeMedia || !receivedBytes || deadline <= .now) {
                    self.fallBackToStandard(active, forLock: self.lockIndicated, reason: "first picture deadline")
                    return
                }
                if deadline <= .now {
                    self.retireSession(terminal: .failed(.screenUpdateTimeout), reason: .blocked(.screenUpdateTimeout))
                    return
                }
            }
        }
    }

    private func fallBackToStandard(_ active: VNCSession, forLock: Bool, reason: String, silent: Bool = false) {
        guard session === active, active.connectionState.isConnected,
              active.configuration.videoQualityMode == .adaptive else { return }
        active.mediaWillEnd(forLock ? .locked : silent ? .silent :
            (reason == "first picture deadline" ? .pictureTimeout : .mediaFailure))
        // A fresh ClientInit negotiates the Standard keys and framebuffer
        // subscription together. willReconnect drains the old input stream.
        if reconnect(active, preferences: preferences, forceStandard: true) {
            VNCLogger.session.logger.notice("Media fallback ClientInit=0x81 reason=\(reason, privacy: .public)")
            if forLock { recovery.fellBackForLock() }
            else { recovery.fellBackForMedia() }
        } else if active.connectionState.isConnected {
            retireSession(terminal: .failed(.screenUpdateTimeout), reason: .blocked(.screenUpdateTimeout))
        }
    }

    private func plan(_ preferences: SessionPreferences, forceStandard: Bool, endpoint: RouteEndpoint) -> MediaPolicy.Plan {
        let path = routes.path()
        return MediaPolicy.plan(preferences, route: endpoint.kind, path: path,
                                forceStandard: forceStandard || udp.blocked(endpoint, path: path))
    }

    private func reconnect(_ active: VNCSession, preferences: SessionPreferences, forceStandard: Bool) -> Bool {
        guard let endpoint else { return false }
        let plan = plan(preferences, forceStandard: forceStandard, endpoint: endpoint)
        var config = active.configuration
        config.enableHighPerformanceMode = plan.adaptive
        config.videoQualityMode = plan.adaptive ? .adaptive : .standard
        config.displaySizingMode = plan.sizing == .matchClient ? .matchClient : .remoteDisplay
        config.highPerformanceBandwidth = plan.bandwidth == .full ? .full : .constrained
        config.fullBandwidthPixelLimit = plan.fullBandwidthPixelLimit
        config.enableRemoteAudio = plan.receivesAudio
        config.syncVideoToRemoteAudio = false
        active.setRemoteAudioPlaybackAllowed(false)
        guard active.reconnect(with: config) else { reconcileAudio(); return false }
        nextConfigurationIsControlled = true
        pendingSilence = nil
        uninterruptedProbe = canvasActive && plan.adaptive
        dialPath = routes.path()
        mediaStatus.resolved = plan.bandwidth
        return true
    }

    func apply(_ value: SessionPreferences) -> Bool {
        let modesChanged = value.performanceMode != preferences.performanceMode
        let sizingChanged = value.displaySizingMode != preferences.displaySizingMode
        let bandwidthChanged = value.bandwidthPreference != preferences.bandwidthPreference
        if modesChanged || sizingChanged || bandwidthChanged {
            guard let active = session, let endpoint, state == .connected, active.connectionState.isConnected else {
                return false
            }
            let adaptive = active.configuration.videoQualityMode == .adaptive
            let draft = plan(value, forceStandard: lockIndicated || (!modesChanged && !adaptive), endpoint: endpoint)
            let sameBandwidth = (active.configuration.highPerformanceBandwidth == .full) == (draft.bandwidth == .full)
                && active.configuration.fullBandwidthPixelLimit == draft.fullBandwidthPixelLimit
            let needsRestart = sizingChanged || draft.adaptive != adaptive
                || (bandwidthChanged && !sameBandwidth)
            if needsRestart, !adaptive, !draft.adaptive, !sizingChanged, bandwidthChanged,
               active.standardGeometry?.scale == 0.5, draft.bandwidth == .full,
               active.updateStandardScale(constrained: false, locked: lockIndicated) {
                active.configuration.highPerformanceBandwidth = .full
                mediaStatus.resolved = .full
            } else if needsRestart, !reconnect(active, preferences: value, forceStandard: !draft.adaptive) {
                return false
            }
            if modesChanged && lockIndicated && value.performanceMode == .autoHighPerformance {
                recovery.fellBackForLock()
            }
        }
        preferences = value
        reconcileAudio()
        reconcileClipboard()
        return true
    }

    func retryHighPerformance() -> Bool {
        guard let active = session, isInputReady, !lockIndicated,
              performanceMode == .autoHighPerformance, active.configuration.videoQualityMode == .standard else {
            return false
        }
        guard let endpoint else { return false }
        pendingSilence = nil
        udp.retry(endpoint)
        return reconnect(active, preferences: preferences, forceStandard: false)
    }

    func resumeRemoteAudio() {
        if audio.needsRebuild {
            guard let active = session, isInputReady, !lockIndicated,
                  reconnect(active, preferences: preferences, forceStandard: !active.isHighPerformanceMode) else { return }
        }
        audio.resume()
        reconcileAudio()
    }

    private func reconcileAudio() {
        let active = session
        let standard = performanceMode == .standard || (isInputReady && active?.isHighPerformanceMode == false)
        let video = isInputReady && active?.transportPicture == .video && active?.isHighPerformanceMode == true
            && active?.configuration.videoQualityMode == .adaptive
        let phase = active?.remoteAudioPhase ?? .idle
        let next = audio.reconcile(preferences, attached: pageAttached, active: canvasActive, video: video,
                                   standard: standard, locked: lockIndicated, phase: phase) {
            active?.setRemoteAudioPlaybackAllowed($0)
        }
        if next != audioState { audioState = next }
        let activeBandwidth: ResolvedBandwidth? = if video {
            active?.activeVideoBandwidth == .constrained ? .constrained : .full
        } else if isInputReady, active?.configuration.videoQualityMode == .standard {
            active?.configuration.highPerformanceBandwidth == .constrained ? .constrained : .full
        } else { nil }
        let resolved = preferences.bandwidthPreference == .auto && active?.configuration.fullBandwidthPixelLimit != nil
            ? activeBandwidth ?? mediaStatus.resolved : mediaStatus.resolved
        let status = MediaStatus(requested: preferences.bandwidthPreference, resolved: resolved,
                                 active: activeBandwidth, udpUnreachable: preferences.performanceMode == .autoHighPerformance
                                    && endpoint.map { udp.blocked($0, path: routes.path()) } == true)
        if status != mediaStatus { mediaStatus = status }
    }

    func setPageAttached(_ attached: Bool) {
        pageAttached = attached
        if attached { audio.attach { [weak self] in self?.reconcileAudio() } }
        else { audio.detach(); clipboard.invalidate() }
        reconcileAudio()
        reconcileClipboard()
    }

    func setInputContext(_ context: InputContext) {
        guard context != inputContext else { return }
        if inputContext.epoch != context.epoch || !context.isKeyWindow || context.hasBlockingPresentation
            || context.isSensitive { clipboard.invalidate() }
        inputContext = context
        reconcileClipboard()
    }

    private func reconcileClipboard() {
        guard let active = session else { return }
        let native = active.getDiagnostics().clientVersion?.isApple == true
        let eligible = isInputReady && pageAttached && !lockIndicated && inputContext.isKeyWindow
            && !inputContext.hasBlockingPresentation && !inputContext.isSensitive
        guard eligible else {
            if clipboard.canSend { clipboard.invalidate() }
            clipboard.setAvailability(nativeApple: native, canSubscribe: active.supportsRemoteSharedClipboardControl)
            return
        }
        clipboard.update(.init(ready: true, nativeApple: native, canRequest: active.supportsRemoteClipboardRequest,
                               canSubscribe: active.supportsRemoteSharedClipboardControl,
                               wantsAutomatic: preferences.autoReceiveClipboard,
                               accepts: active.clipboardContentSupport.accepts,
                               send: { [weak active] in active?.sendClipboard($0) },
                               tagged: { [weak active] in active?.requestTaggedAppleClipboard() },
                               request: { [weak active] in active?.requestRemoteClipboard() },
                               subscribe: { [weak active] in active?.setRemoteSharedClipboardEnabled($0) }))
    }

    func releaseAllInput() {
        if let session { releaseInput(session) }
    }

    func detectTextInput(at point: CGPoint) async -> Bool {
        guard let active = session, CGRect(origin: .zero, size: framebufferSize).contains(point) else { return false }
        let generation = attemptGeneration
        let geometry = presentation
        let context = inputContext
        func valid() -> Bool {
            !Task.isCancelled && session === active && generation == attemptGeneration && geometry == presentation
                && pageAttached && isInputReady && context == inputContext && context.isKeyWindow
                && !context.hasBlockingPresentation && !context.isSensitive && !lockSignal.isLocked
                && !lockIndicated && reportsLoginWindow != true && !active.loginPasswordPromptPending
        }

        // The wire protocol doesn't report text focus. Limit inspection to one tap,
        // ending after the first visible change or one caret blink interval.
        let start = ContinuousClock.now
        var previous: TextFocusSample?
        for delay in [0, 105, 260, 605, 940] {
            if delay > 0 {
                do { try await Task.sleep(until: start + .milliseconds(delay), clock: .continuous) }
                catch { return false }
            }
            guard valid() else { return false }
            let nearby = remotePointer.map { hypot($0.x - point.x, $0.y - point.y) < 8 } ?? true
            let beam = nearby && TextFocusSample.isTextCursor(cursor)
            guard let sample = await TextFocusSample.read(DisconnectBackdrop(session: active, presentation: geometry),
                                                          at: point, previous: previous, textCursor: beam),
                  valid() else { return false }
            if delay > 0 && sample.focused { return true }
            previous = sample
        }
        return false
    }

    func inspectUnlockTarget() async -> UnlockTarget? {
        guard !inspectingUnlock, let active = session, isInputReady, lockSignal.state == .locked,
              let pixels = DisconnectBackdrop(session: active, presentation: presentation) else { return nil }
        displayCheck?.cancel()
        lastCheck = nil
        inspectingUnlock = true
        let inspection = unlockInspection
        defer {
            if inspection == unlockInspection {
                inspectingUnlock = false
                // Cancellation or a rejected target must not suspend desktop detection.
                if session === active, lockIndicated { scheduleDisplayCheck(active) }
            }
        }
        let generation = attemptGeneration
        let signal = lockSignal
        let region = presentation.region
        let username = account
        // Unlock inspection runs while the user is actively waiting on the
        // unlock card; userInitiated avoids QoS throttling past the 3 s budget.
        let target = await Task.detached(priority: .userInitiated) { () -> UnlockTarget? in
            guard let frame = pixels.desktopEvidence() else { return nil }
            return LockEvidence.inspect(frame, username: username, reported: signal.reported,
                                        visualPrompt: signal.visualPrompt, region: region,
                                        generation: generation, episode: signal.episode)
        }.value
        guard !Task.isCancelled, session === active, attemptGeneration == generation,
              isInputReady, lockSignal == signal, presentation.region == region else { return nil }
        return target
    }

    func checkDesktopAfterReturn() {
        if let session { scheduleDisplayCheck(session, force: true) }
    }

    private struct DisplayCheck: Equatable {
        let target: RemoteDisplaySize?
        let reportedLock: Bool?
        let picture: VNCSession.PicturePath
        let prompted: Bool
        let hasDesktopEvidence: Bool
    }

    func setCanvasActive(_ active: Bool) {
        guard canvasActive != active else { return }
        uninterruptedProbe = false
        pendingSilence = nil
        canvasActive = active
        reconcileAudio()
        reconcileClipboard()
        guard let session else { return }
        session.cancelPendingDisplayResize()
        approvedTarget = nil
        lastCheck = nil
        displayCheck?.cancel()
        if active {
            session.reconcileDisplayPresentation()
            session.suspendsRemoteDisplaySizeUpdates = false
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
        let previous = viewportTarget
        viewport = size
        padViewport = scene?.traitCollection.userInterfaceIdiom == .pad
        let target = viewportTarget
        guard target != previous else { return }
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

    // A transition out of LoginWindow stops password entry immediately.
    // Keep the lock episode open for desktop confirmation, but let the Mac
    // size its virtual display even if a full-screen app hides the menu bar.
    private func allowsDisplaySizing(_ active: VNCSession) -> Bool {
        guard active.reportsLoginWindow != true, !active.loginPasswordPromptPending else { return false }
        if !lockIndicated { return true }
        return lockSignal.state == .checkingDesktop && active.reportsLoginWindow == false
            && !active.appleLoginVisionDetected
            && active.serverCapabilities?.supportsServerCommand(AppleServerCapabilities.displayConfigurationCommand) == true
    }

    private func scheduleDisplayCheck(_ active: VNCSession, force: Bool = false) {
        guard canvasActive, state == .connected, active.connectionState.isConnected,
              active.reportsLoginWindow != true else { return }
        guard !active.changingStandardScale else { return }
        let target = displaySizingMode == .matchClient && supportsResize(active)
            && active.standardGeometry?.scale != 0.5 ? viewportTarget : nil
        // A negative LoginWindow report permits negotiated display sizing
        // only. It never authorizes password entry or clears a visual lock.
        // Command 29 can therefore precede the first large physical frame.
        if let target, target != approvedTarget, allowsDisplaySizing(active),
           active.reportsLoginWindow == false,
           active.serverCapabilities?.supportsServerCommand(AppleServerCapabilities.displayConfigurationCommand) == true {
            approvedTarget = target
            active.updateRemoteDisplaySize(target)
        }
        guard let picture = active.transportPicture else { return }
        guard force || pendingSilence != nil || lockIndicated || recovery.mayUpgradeAfterUnlock || (target != nil && approvedTarget != target) else { return }
        let check = DisplayCheck(target: target, reportedLock: active.reportsLoginWindow, picture: picture,
                                 prompted: active.loginPasswordPromptPending,
                                 hasDesktopEvidence: active.completedUnlockedStandardScan || active.confirmedStandardVirtualDisplay)
        guard force || check != lastCheck else { return }
        lastCheck = check
        displayCheck?.cancel()
        let generation = attemptGeneration
        displayCheck = Task { [weak self, weak active] in
            var previous: [UInt8]?
            var attempt = 0
            repeat {
                do { try await Task.sleep(for: attempt == 0 ? .milliseconds(650) : .seconds(2)) }
                catch { return }
                guard let self, let active, self.session === active, self.attemptGeneration == generation,
                      self.isInputReady, active.reportsLoginWindow != true else { return }
                // Command 29 confirmation and a successful nonblank scan
                // qualify UDP silence only. Neither ends a lock episode.
                if self.pendingSilence != nil,
                   active.confirmedStandardVirtualDisplay || active.completedUnlockedStandardScan,
                   self.promoteSilence(active) {
                    self.reconcileAudio()
                    return
                }
                let repeatWhileLocked = self.lockIndicated
                if !self.inspectingUnlock, let pixels = DisconnectBackdrop(session: active, presentation: self.presentation) {
                    let prior = previous
                    let shouldForce = force && attempt < 2
                    let result = await Task.detached(priority: .utility) { () -> ([UInt8], Bool) in
                        guard let evidence = pixels.desktopEvidence() else { return ([], false) }
                        let signature = repeatWhileLocked ? evidence.luminanceSignature() : []
                        let changed = shouldForce || !repeatWhileLocked || signature != prior
                        return (signature, changed && evidence.hasMenuBar())
                    }.value
                    guard !Task.isCancelled, self.session === active, self.attemptGeneration == generation,
                          self.isInputReady else { return }
                    previous = result.0
                    if result.1 {
                        self.applyDesktopConfirmation(active)
                        return
                    }
                }
                attempt += 1
                if attempt >= 2 && !repeatWhileLocked { return }
            } while !Task.isCancelled
        }
    }

    func confirmVisibleDesktop() {
        guard let session else { return }
        applyDesktopConfirmation(session)
    }

    private func promoteSilence(_ active: VNCSession) -> Bool {
        guard let candidate = pendingSilence, session === active, isInputReady,
              allowsSavedPasswordEntry, active.reportsLoginWindow == false,
              !lockIndicated, !lockSignal.isLocked, !active.loginPasswordPromptPending,
              !active.appleLoginVisionDetected, active.configuration.videoQualityMode == .standard,
              active.transportPicture == .standard else { return false }
        pendingSilence = nil
        guard candidate.endpoint == endpoint, candidate.path == routes.path() else { return false }
        udp.mark(candidate.endpoint, path: candidate.path)
        return true
    }

    private func applyDesktopConfirmation(_ active: VNCSession) {
        guard canvasActive, session === active, state == .connected, active.connectionState.isConnected,
              active.reportsLoginWindow != true, active.transportPicture != nil else { return }
        let isApple = active.getDiagnostics().clientVersion?.isApple == true
        let mayAutoUpgrade = SessionRecovery.shouldAutoUpgradeAfterUnlock(
            isAppleServer: isApple, wasLocked: lockIndicated, sawReportedLock: evidence.sawReportedLock)
        _ = promoteSilence(active)
        evidence.confirmedDesktop()
        lockIndicated = false
        if !mayAutoUpgrade { recovery.clearUnlockUpgrade() }
        if mayAutoUpgrade, let endpoint, !udp.blocked(endpoint, path: routes.path()),
           performanceMode == .autoHighPerformance && recovery.takeUnlockUpgrade(),
           reconnect(active, preferences: preferences, forceStandard: false) { return }
        reconcileAudio()
        reconcileClipboard()
        if displaySizingMode == .matchClient, supportsResize(active), active.standardGeometry?.scale == 0.5 {
            _ = reconnect(active, preferences: preferences, forceStandard: true)
            return
        }
        if displaySizingMode == .matchClient, supportsResize(active),
           let target = viewportTarget {
            approvedTarget = target
            active.updateRemoteDisplaySize(target)
        }
    }

    private struct PreGreetingFailure: Error { let error: SessionError }

    private func establish(
        _ endpoint: RouteEndpoint, policy: VNCSecurityPolicy, username: String, password: String,
        generation: UUID
    ) async throws {
        await retiring?.value
        try Task.checkCancellation()
        guard connectionID == generation else { throw CancellationError() }
        retiring = nil
        uninterruptedProbe = uninterruptedProbe && canvasActive && dialPath == routes.path()
        dialPath = routes.path()
        pendingSilence = nil
        udp.begin(endpoint, path: dialPath)
        let plan = plan(preferences, forceStandard: evidence.sawReportedLock, endpoint: endpoint)
        mediaStatus.resolved = plan.bandwidth
        var configuration = VNCConfiguration(
            enableHighPerformanceMode: plan.adaptive,
            videoQualityMode: plan.adaptive ? .adaptive : .standard,
            highPerformanceBandwidth: plan.bandwidth == .full ? .full : .constrained,
            displaySizingMode: displaySizingMode == .matchClient ? .matchClient : .remoteDisplay, displayCount: 1,
            displayMode: .oneDisplay, enableRemoteAudio: plan.receivesAudio, syncVideoToRemoteAudio: false,
            promptForLoginPasswordAtLoginWindow: true,
            remoteSystem: .mac, targetFrameRate: 60, enableProtocolTrace: false,
            reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0), securityPolicy: policy
        )
        configuration.fullBandwidthPixelLimit = plan.fullBandwidthPixelLimit
        configuration.usesTailscaleRoute = endpoint.kind == .tailscale
        let session = VNCSession(configuration: configuration)
        session.tcpDialAttempts = 1
        session.setRemoteAudioPlaybackAllowed(false)
        self.session = session
        self.endpoint = endpoint
        session.onAppleClipboardEvent = { [weak self, weak session] event in
            guard let self, let session, self.session === session else { return }
            self.clipboard.receiveApple(event)
        }
        session.onServerClipboardContent = { [weak self, weak session] content in
            guard let self, let session, self.session === session else { return }
            self.clipboard.receiveUntagged(content)
        }
        session.willChangeStandardScale = { [weak self, weak session] in
            guard let self, let session, self.session === session else { return }
            self.releaseInput(session)
            self.invalidateTransport()
            self.mediaDeadline = nil
        }
        session.willReconnect = { [weak self, weak session] in
            if let self, let session, self.session === session {
                session.setRemoteAudioPlaybackAllowed(false)
                // Capture the outgoing configuration before VNCSession replaces it.
                // Its 200 ms input drain and up to 4 s of virtual display release
                // happen before the replacement can even dial.
                let mayReleaseDisplay = session.configuration.videoQualityMode == .standard
                    && session.configuration.displaySizingMode == .matchClient
                    && session.serverCapabilities?.supportsServerCommand(
                        AppleServerCapabilities.displayConfigurationCommand) == true
                self.retirementAllowance = mayReleaseDisplay ? .seconds(5) : .zero
                self.releaseInput(session)
                self.clipboard.invalidate()
                self.nextConfigurationIsControlled = true
            }
        }
        session.onMediaBootstrapFailure = { [weak self, weak session] reason in
            if let self, let session {
                self.fallBackToStandard(session, forLock: self.lockIndicated, reason: reason)
            }
        }
        session.allowsDisplayResize = { [weak self, weak session] in
            guard let self, let session, self.session === session, self.state == .connected, self.canvasActive,
                  self.displaySizingMode == .matchClient, self.allowsDisplaySizing(session),
                  let approved = self.approvedTarget else { return false }
            return approved == self.viewportTarget
        }
        var startupFailure: SessionError?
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
            let failure = await Self.waitForStartupDeadline(
                greetingBudget: .seconds(9), pictureBudget: firstPictureTimeout
            ) { session }
            guard let failure, !Task.isCancelled, !session.connectionState.isConnected else { return }
            startupFailure = failure
            handshake.cancel()
            session.disconnect()
        }
        defer { timeout.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await handshake.value
            } onCancel: {
                timeout.cancel()
                handshake.cancel()
                Task { @MainActor in session.disconnect() }
            }
            try Task.checkCancellation()
        } catch {
            try Task.checkCancellation()
            if connectionID != generation { throw CancellationError() }
            let failure = startupFailure ?? Self.handshakeError(session.lastError, fallback: error)
            if !session.receivedGreetingOnFailedDial && (failure == .timeout || failure == .unreachable) {
                throw PreGreetingFailure(error: failure)
            }
            throw failure
        }
        guard connectionID == generation else { throw CancellationError() }
        if case .reconnecting = session.connectionState { return }
        guard session.connectionState.isConnected else {
            if let startupFailure { throw startupFailure }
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

    func cancelReconnect() {
        retireSession(terminal: .disconnected, reason: .superseded)
    }

    func disconnect() {
        retireSession(terminal: .disconnected, reason: .user)
        pendingSilence = nil
        evidence = LockEvidence()
        lockIndicated = false
        recovery = SessionRecovery()
        viewport = .zero
        clearBackdrop()
    }

    func clearBackdrop() {
        backdropToken = UUID()
        backdropTask?.cancel()
        backdropTask = nil
        if disconnectedBackdrop != nil { disconnectedBackdrop = nil }
    }

    private func captureBackdrop(_ old: VNCSession) {
        guard let frame = DisconnectBackdrop(session: old, presentation: presentation) else { return }
        clearBackdrop()
        let token = backdropToken
        // A suspended connection may report EOF before the next foreground
        // notification. Never issue GPU work while the canvas is inactive.
        let background = !canvasActive
        backdropTask = Task { [weak self] in
            let image = await Task.detached(priority: .utility) { frame.render(software: background) }.value
            guard !Task.isCancelled, let self, self.backdropToken == token, !self.isInputReady else { return }
            self.disconnectedBackdrop = image
        }
    }

    private func retireSession(terminal: RemoteConnectionState, reason: SessionTermination? = nil) {
        connectionID = UUID()
        invalidateTransport()
        connecting?.cancel()
        connecting = nil
        let old = session
        session = nil
        if let old {
            old.setRemoteAudioPlaybackAllowed(false)
            old.onAppleClipboardEvent = nil
            old.onServerClipboardContent = nil
            if reason != nil, reason != .user, reason != .superseded { captureBackdrop(old) }
            releaseInput(old)
            if old.connectionState.isConnected {
                retiring = Task {
                    await old.drainRetiringInput()
                    old.disconnect()
                }
            } else {
                old.disconnect()
            }
        }
        endpoint = nil
        pointerPosition = .zero
        presentation = .init()
        sawConnected = false
        nextConfigurationIsControlled = false
        termination = reason
        status = terminal
        reconcileAudio()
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
        if mask != 0 { clipboard.markRemoteInteraction() }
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
            clipboard.markRemoteInteraction()
            if !heldKeys.contains(keysym) { heldKeys.append(keysym) }
        } else {
            heldKeys.removeAll { $0 == keysym }
        }
        KeyboardInputHandler(sendKeyEvent: { [weak self] down, key in
            self?.session?.sendKeyEvent(downFlag: down, key: key)
        }, usesAppleModifierConvention: { [weak self] in
            self?.session?.serverUsesAppleModifierConvention == true
        }).handleKeysym(downFlag: down, keysym: keysym)
        if !down, keysym == 0xff0d { checkDesktopAfterReturn() }
    }

    func wake() {
        guard state == .connected, let session else { return }
        session.sendKeyEvent(downFlag: true, key: 0xffe1)
        session.sendKeyEvent(downFlag: false, key: 0xffe1)
        session.reconcileDisplayPresentation()
    }
}


enum MacKeyMapping {
    static func symbol(usage: UInt32, characters: String, ignoringModifiers: String,
                       flags: UIKeyModifierFlags) -> UInt32 {
        let clean = KeyboardInputHandler.hardwareCharacters(
            characters: characters, charactersIgnoringModifiers: ignoringModifiers,
            controlOrCommandDown: !flags.intersection([.control, .command, .alternate]).isEmpty
        )
        return KeyboardInputHandler.keysymForHIDUsage(usage, characters: clean, appleModifierConvention: true)
    }

    static func function(_ number: Int) -> UInt32 {
        KeyboardInputHandler.keysymForFunctionKey(number)
    }
}
