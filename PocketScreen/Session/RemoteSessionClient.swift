import QuartzCore
import RFBProtocol
import rootshellVNC
import UIKit

enum RemoteConnectionState: Equatable {
    case idle, connecting, connected, disconnected
    case reconnecting(toStandard: Bool)
    case failed(SessionError)
}

struct SessionDiagnostics: Equatable {
    let endpoint: RouteEndpoint
    let securityType: UInt8?
    let encryption: String

    var title: String {
        if let securityType { return String(localized: "\(endpoint.kind.title) · Type \(String(securityType))") }
        return endpoint.kind.title
    }
}

struct CanvasCursor {
    var image: CGImage?
    var shape: CGPath?
    var hotspot = CGPoint.zero
    var hidden = false
}

struct SessionSnapshot {
    let path: RenderPath?
    let framebuffer: CGSize
    let region: CGRect
    let statistics: VNCSessionStatistics?
}

@MainActor
protocol RemoteSessionClient: AnyObject {
    var state: RemoteConnectionState { get }
    var isInputReady: Bool { get }
    var reportsLoginWindow: Bool? { get }
    var showsLoginPrompt: Bool { get }
    var attemptGeneration: UInt64 { get }
    var diagnostics: SessionDiagnostics? { get }
    var presentation: CanvasPresentation { get }
    var cursor: CanvasCursor { get }
    var framebufferSize: CGSize { get }
    var performanceMode: ConnectionPerformanceMode { get }
    var displaySizingMode: DisplaySizingMode { get }
    var canRetryHighPerformance: Bool { get }
    @discardableResult func retryHighPerformance() -> Bool
    func sendClipboardText(_ text: String) async -> Bool
    func receiveClipboardText() async -> String?
    @discardableResult func setModes(performance: ConnectionPerformanceMode, sizing: DisplaySizingMode) -> Bool
    func updateViewport(_ size: CGSize, scene: UIWindowScene?)
    func setCanvasActive(_ active: Bool)
    func confirmVisibleDesktop()
    func diagnosticSnapshot() async -> SessionSnapshot?
    var framebufferLayer: CALayer? { get }
    func layoutFramebuffer(in bounds: CGRect, scale: CGFloat)
    func connect(to profile: MacProfile, password: @escaping @MainActor () throws -> String) async throws
    func disconnect()
    func pointer(_ point: CGPoint, mask: UInt8)
    func scroll(at point: CGPoint, delta: CGPoint, phase: AppleScrollEvent.Phase,
                momentum: AppleScrollEvent.MomentumPhase, movePointer: Bool)
    func key(_ keysym: UInt32, down: Bool)
    func flushInput() async
    func wake()
}

extension RemoteSessionClient {
    var showsLoginPrompt: Bool { reportsLoginWindow == true }
    var canRetryHighPerformance: Bool { false }
    @discardableResult func retryHighPerformance() -> Bool { false }
    func sendClipboardText(_ text: String) async -> Bool { false }
    func receiveClipboardText() async -> String? { nil }

    func scroll(at point: CGPoint, delta: CGPoint, phase: AppleScrollEvent.Phase) {
        scroll(at: point, delta: delta, phase: phase, momentum: .none, movePointer: true)
    }

    func tapKey(_ keysym: UInt32) {
        key(keysym, down: true)
        key(keysym, down: false)
    }
}

@MainActor
struct RouteOrchestrator {
    typealias Resolve = @Sendable (RouteCandidate, ContinuousClock.Instant) async throws -> RouteEndpoint
    typealias Probe = @Sendable (RouteEndpoint, ContinuousClock.Instant) async throws -> RFBSecurityOffer
    typealias Select = @Sendable (RFBSecurityOffer, SecurityMethodPreference) throws -> VNCSecurityPolicy

    var resolve: Resolve = EndpointResolver().resolve
    var probe: Probe = RFBPreflightClient().probe
    var select: Select = { try $0.policy(for: $1) }

    func connect(
        _ profile: MacProfile,
        isCurrent: () -> Bool,
        password: () throws -> String,
        handoff: (RouteEndpoint, VNCSecurityPolicy, String) async throws -> Void
    ) async throws {
        var attempted = Set<String>()
        var lastError = SessionError.noRoute
        var lanDenied = false
        for candidate in RoutePlanner().candidates(for: profile) {
            try checkCurrent(isCurrent)
            if lanDenied {
                guard case .address(let address) = candidate, address.kind == .tailscale else { continue }
            }
            let deadline = ContinuousClock.now.advanced(by: candidate.timeout)
            let endpoint: RouteEndpoint
            let offer: RFBSecurityOffer
            do {
                endpoint = try await resolve(candidate, deadline)
                try checkCurrent(isCurrent)
                guard attempted.insert(endpoint.addressKey).inserted else { continue }
                offer = try await probe(endpoint, deadline)
            } catch let error as SessionError where error.isTransportFailure {
                lastError = error
                if error == .permissionDenied {
                    lanDenied = true
                    attempted.removeAll()
                }
                continue
            }
            try checkCurrent(isCurrent)
            let policy = try select(offer, profile.securityPreference)
            let secret = try password()
            try RFBSecurityOffer.validate(username: profile.username, password: secret, policy: policy)
            try await handoff(endpoint, policy, secret)
            try checkCurrent(isCurrent)
            return
        }
        try checkCurrent(isCurrent)
        throw lastError
    }

    private func checkCurrent(_ isCurrent: () -> Bool) throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
    }
}
