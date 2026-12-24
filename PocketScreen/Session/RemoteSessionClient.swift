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

struct InputContext: Equatable, Sendable {
    var isKeyWindow = false
    var hasBlockingPresentation = false
    var isSensitive = false
    var epoch: UInt64 = 0
}

@MainActor
protocol RemoteSessionClient: AnyObject {
    var state: RemoteConnectionState { get }
    var isInputReady: Bool { get }
    var reportsLoginWindow: Bool? { get }
    var attemptGeneration: UInt64 { get }
    var diagnostics: SessionDiagnostics? { get }
    var presentation: CanvasPresentation { get }
    var cursor: CanvasCursor { get }
    var remotePointer: CGPoint? { get }
    var framebufferSize: CGSize { get }
    var preferences: SessionPreferences { get }
    var mediaStatus: MediaStatus { get }
    var audioState: RemoteAudioState { get }
    var clipboard: RemoteClipboard { get }
    var lockSignal: LockSignal { get }
    var termination: SessionTermination? { get }
    var disconnectedBackdrop: CGImage? { get }
    var allowsSavedPasswordEntry: Bool { get }
    var failedRoute: RouteKind? { get }
    @discardableResult func apply(_ preferences: SessionPreferences) -> Bool
    func resumeRemoteAudio()
    func releaseAllInput()
    func detectTextInput(at point: CGPoint) async -> Bool
    func inspectUnlockTarget() async -> UnlockTarget?
    func checkDesktopAfterReturn()
    func clearBackdrop()
    func setPageAttached(_ attached: Bool)
    func setInputContext(_ context: InputContext)
    @discardableResult func retryHighPerformance() -> Bool
    func updateViewport(_ size: CGSize, scene: UIWindowScene?)
    func setCanvasActive(_ active: Bool)
    func confirmVisibleDesktop()
    func diagnosticSnapshot() async -> SessionSnapshot?
    var framebufferLayer: CALayer? { get }
    func layoutFramebuffer(in bounds: CGRect, scale: CGFloat)
    func connect(to profile: MacProfile, password: @escaping @MainActor () throws -> String) async throws
    func cancelReconnect()
    func disconnect()
    func pointer(_ point: CGPoint, mask: UInt8)
    func scroll(at point: CGPoint, delta: CGPoint, phase: AppleScrollEvent.Phase,
                momentum: AppleScrollEvent.MomentumPhase, movePointer: Bool)
    func key(_ keysym: UInt32, down: Bool)
    func flushInput() async
    func wake()
}

extension RemoteSessionClient {
    func detectTextInput(at point: CGPoint) async -> Bool { false }

    var performanceMode: ConnectionPerformanceMode { preferences.performanceMode }
    var displaySizingMode: DisplaySizingMode { preferences.displaySizingMode }

    @discardableResult
    func setModes(performance: ConnectionPerformanceMode, sizing: DisplaySizingMode) -> Bool {
        var value = preferences
        value.performanceMode = performance
        value.displaySizingMode = sizing
        return apply(value)
    }

    func scroll(at point: CGPoint, delta: CGPoint, phase: AppleScrollEvent.Phase) {
        scroll(at: point, delta: delta, phase: phase, momentum: .none, movePointer: true)
    }

    func tapKey(_ keysym: UInt32) {
        key(keysym, down: true)
        key(keysym, down: false)
    }
}
