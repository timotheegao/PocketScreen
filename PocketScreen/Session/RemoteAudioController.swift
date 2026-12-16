import AVFAudio
import rootshellVNC

enum RemoteAudioState: Equatable {
    case off, waitingForVideo, waitingForAudio, playing
    case standard, needsMatchClient, locked, interrupted, needsResume, unavailable

    var title: String {
        switch self {
        case .off: String(localized: "Muted")
        case .waitingForVideo: String(localized: "Waiting for Video")
        case .waitingForAudio: String(localized: "Waiting for Mac Audio")
        case .playing: String(localized: "Playing")
        case .standard: String(localized: "Audio is unavailable in Standard mode.")
        case .needsMatchClient: String(localized: "Choose Match Window to play Mac audio.")
        case .locked: String(localized: "Audio can resume when your Mac is unlocked.")
        case .interrupted: String(localized: "Audio Interrupted")
        case .needsResume: String(localized: "Tap to resume audio.")
        case .unavailable: String(localized: "Couldn’t start Mac audio.")
        }
    }

    var icon: String {
        switch self {
        case .off: "speaker.slash"
        case .waitingForVideo, .waitingForAudio: "speaker.wave.1"
        case .playing: "speaker.wave.2"
        default: "speaker.badge.exclamationmark"
        }
    }
}

@MainActor
final class RemoteAudioController {
    enum Event: Sendable { case interruption, recommendation(Bool), routeLost, mediaReset }

    private var observers: [NSObjectProtocol] = []
    private var observationID = UUID()
    private var interrupted = false
    private var mayResume = false
    private var needsResume = false
    private(set) var needsRebuild = false
    private(set) var allowed = false

    func attach(onChange: @escaping @MainActor () -> Void) {
        guard observers.isEmpty else { return }
        let id = observationID
        let output = AVAudioSession.sharedInstance()
        func observe(_ name: Notification.Name, decode: @escaping @Sendable (Notification) -> Event?) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: output, queue: nil) {
                [weak self] notification in
                guard let event = decode(notification) else { return }
                Task { @MainActor in
                    guard let self, self.observationID == id else { return }
                    self.receive(event)
                    onChange()
                }
            })
        }
        if #available(iOS 27, *) {
            observe(AVAudioSession.didBecomeInactiveNotification) { notification in
                guard let context = notification.userInfo?[AVAudioSession.deactivationContextKey]
                        as? AVAudioSession.DeactivationContext, context.source != .app else { return nil }
                return .interruption
            }
            observe(AVAudioSession.resumptionRecommendationNotification) { notification in
                guard let context = notification.userInfo?[AVAudioSession.resumptionContextKey]
                        as? AVAudioSession.ResumptionContext else { return nil }
                return .recommendation(context.recommendation == .shouldResume)
            }
        } else {
            observe(AVAudioSession.interruptionNotification) { notification in
                guard let value = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: value) else { return nil }
                switch type {
                case .began: return .interruption
                case .ended:
                    let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    return .recommendation(AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume))
                @unknown default: return nil
                }
            }
        }
        observe(AVAudioSession.routeChangeNotification) { notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            return reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue ? .routeLost : nil
        }
        observe(AVAudioSession.mediaServicesWereLostNotification) { _ in .mediaReset }
        observe(AVAudioSession.mediaServicesWereResetNotification) { _ in .mediaReset }
    }

    func detach() {
        observationID = UUID()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        resume()
    }

    isolated deinit { detach() }

    func receive(_ event: Event) {
        switch event {
        case .interruption:
            if !interrupted { mayResume = allowed }
            interrupted = true
        case .recommendation(let recommended):
            guard interrupted else { return }
            interrupted = false
            if mayResume && !recommended { needsResume = true }
            mayResume = false
        case .routeLost:
            if allowed || (interrupted && mayResume) { needsResume = true }
        case .mediaReset:
            needsResume = true
            needsRebuild = true
        }
    }

    func resume() {
        interrupted = false
        mayResume = false
        needsResume = false
        needsRebuild = false
        allowed = false
    }

    func reconcile(
        _ preferences: SessionPreferences, attached: Bool, active: Bool, video: Bool,
        standard: Bool, locked: Bool, phase: VNCSession.RemoteAudioPhase,
        setAllowed: (Bool) -> Void
    ) -> RemoteAudioState {
        if !preferences.playRemoteAudio {
            mayResume = false
            if !needsRebuild { needsResume = false }
        }
        allowed = preferences.playRemoteAudio && attached && active && video && !standard && !locked
            && preferences.displaySizingMode == .matchClient && !interrupted && !needsResume
        setAllowed(allowed)
        if !preferences.playRemoteAudio { return .off }
        if locked { return .locked }
        if standard { return .standard }
        if preferences.displaySizingMode == .physical { return .needsMatchClient }
        if needsResume { return .needsResume }
        if interrupted { return .interrupted }
        if !allowed { return .waitingForVideo }
        switch phase {
        case .running: return .playing
        case .unavailable: return .unavailable
        default: return .waitingForAudio
        }
    }
}
