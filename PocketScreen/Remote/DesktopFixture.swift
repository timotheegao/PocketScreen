import Observation
import RFBProtocol
import SwiftUI
import UIKit

@MainActor
final class FixtureCredentialStore: CredentialStoring {
    private var values: [UUID: [String: String]] = [:]

    func contains(profileID: UUID, username: String) throws -> Bool {
        values[profileID]?[username] != nil
    }

    func password(profileID: UUID, username: String) throws -> String? { values[profileID]?[username] }

    func save(_ password: String, profileID: UUID, username: String) {
        values[profileID, default: [:]][username] = password
    }

    func remove(profileID: UUID, username: String) throws { values[profileID]?[username] = nil }
}

@MainActor @Observable
final class RecordingMockSessionClient: RemoteSessionClient {
    var state: RemoteConnectionState = .connected
    var reportsLoginWindow: Bool?
    var isInputReady: Bool { state == .connected }
    var attemptGeneration: UInt64 = 1
    var diagnostics: SessionDiagnostics? = SessionDiagnostics(
        endpoint: RouteEndpoint(kind: .lan, host: "studio.local", port: 5900), securityType: 33,
        encryption: "Apple ComCryption"
    )
    private let matchesViewport: Bool
    private let connectionFailure: SessionError?
    private(set) var framebufferSize = CGSize(width: 1280, height: 832)
    private(set) var events: [String] = []
    @ObservationIgnored private(set) var framebufferLayouts = 0
    @ObservationIgnored private var modeChange: Task<Void, Never>?
    private var path = RenderPath.standard
    private let display = CALayer()
    private let feedback = CAShapeLayer()

    init(drawDesktop: Bool = true, path: RenderPath = .standard, matchesViewport: Bool = false,
         connectionFailure: SessionError? = nil, locked: Bool = false) {
        reportsLoginWindow = locked ? true : nil
        self.matchesViewport = matchesViewport
        self.connectionFailure = connectionFailure
        self.path = path
        if drawDesktop { display.contents = Self.desktopImage(workspace: framebufferSize) }
        display.contentsGravity = .resize
        feedback.path = UIBezierPath(ovalIn: CGRect(x: -9, y: -9, width: 18, height: 18)).cgPath
        feedback.fillColor = UIColor.systemCyan.withAlphaComponent(0.45).cgColor
        feedback.strokeColor = UIColor.white.cgColor
        feedback.lineWidth = 1.5
        feedback.isHidden = true
        display.addSublayer(feedback)
    }

    var presentation: CanvasPresentation { .init(path: path, region: CGRect(origin: .zero, size: framebufferSize)) }
    var cursor = CanvasCursor()
    var performanceMode = ConnectionPerformanceMode.autoHighPerformance
    var displaySizingMode = DisplaySizingMode.matchClient
    var canRetryHighPerformance: Bool {
        isInputReady && !showsLoginPrompt && path == .standard && performanceMode.prefersVideo
    }
    func retryHighPerformance() -> Bool {
        guard canRetryHighPerformance else { return false }
        record("retry-video")
        attemptGeneration &+= 1
        path = .video
        return true
    }
    func setModes(performance: ConnectionPerformanceMode, sizing: DisplaySizingMode) -> Bool {
        guard state == .connected else { return false }
        guard performance != performanceMode || sizing != displaySizingMode else { return true }
        performanceMode = performance
        displaySizingMode = sizing
        attemptGeneration += 1
        state = .reconnecting(toStandard: performance == .standard)
        modeChange = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.path = performance == .standard ? .standard : .video
            self.state = .connected
        }
        return true
    }
    func updateViewport(_ size: CGSize, scene: UIWindowScene?) {
        guard matchesViewport, displaySizingMode == .matchClient,
              let target = MatchClientViewport.target(for: size, isPad: scene?.traitCollection.userInterfaceIdiom == .pad)
        else { return }
        let pixels = CGSize(width: Int(target.pixelWidth), height: Int(target.pixelHeight))
        guard framebufferSize != pixels else { return }
        framebufferSize = pixels
        display.contents = Self.desktopImage(workspace: CGSize(width: Int(target.pointWidth), height: Int(target.pointHeight)))
    }
    func setCanvasActive(_ active: Bool) {}
    func confirmVisibleDesktop() {}
    func diagnosticSnapshot() async -> SessionSnapshot? {
        record("sample")
        return .init(path: presentation.path, framebuffer: framebufferSize, region: presentation.region, statistics: nil)
    }

    var framebufferLayer: CALayer? { display }
    var eventLog: String { events.joined(separator: " ") }

    func layoutFramebuffer(in bounds: CGRect, scale: CGFloat) {
        framebufferLayouts += 1
        display.frame = bounds
        display.contentsScale = scale
    }

    func connect(to profile: MacProfile, password: @escaping @MainActor () throws -> String) async throws {
        _ = try password()
        if let connectionFailure { throw connectionFailure }
        if let first = RoutePlanner().candidates(for: profile).first {
            let endpoint = switch first {
            case .address(let endpoint): endpoint
            case .bonjour: RouteEndpoint(kind: .lan, host: "fe80::1%en0", port: 5900)
            }
            diagnostics = SessionDiagnostics(endpoint: endpoint, securityType: 33, encryption: "Apple ComCryption")
        }
        performanceMode = profile.performanceMode
        displaySizingMode = profile.displaySizingMode
        attemptGeneration += 1
        state = .connected
    }

    func disconnect() {
        modeChange?.cancel()
        modeChange = nil
        attemptGeneration += 1
        state = .disconnected
        record("disconnect")
    }

    func pointer(_ point: CGPoint, mask: UInt8) {
        record("pointer:\(mask):\(Int(point.x)),\(Int(point.y))")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        feedback.position = CGPoint(x: point.x / framebufferSize.width * display.bounds.width,
                                    y: point.y / framebufferSize.height * display.bounds.height)
        feedback.isHidden = false
        CATransaction.commit()
    }

    func scroll(at point: CGPoint, delta: CGPoint, phase: AppleScrollEvent.Phase,
                momentum: AppleScrollEvent.MomentumPhase, movePointer: Bool) {
        record("scroll:\(Int(delta.x)),\(Int(delta.y)):\(phase.rawValue)")
    }

    func key(_ keysym: UInt32, down: Bool) {
        record("\(down ? "down" : "up"):\(String(keysym, radix: 16))")
    }

    func flushInput() async {}

    func wake() { record("wake") }

    func record(_ event: String) {
        events.append(event)
    }

    private static func desktopImage(workspace size: CGSize) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let ctx = context.cgContext
            let colors = [UIColor(red: 0.08, green: 0.10, blue: 0.27, alpha: 1),
                          UIColor(red: 0.13, green: 0.34, blue: 0.62, alpha: 1),
                          UIColor(red: 0.40, green: 0.26, blue: 0.57, alpha: 1)]
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                      colors: colors.map(\.cgColor) as CFArray, locations: [0, 0.48, 1])!
            ctx.saveGState()
            ctx.scaleBy(x: size.width / 1280, y: size.height / 832)
            ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 1180, y: 810), options: [])
            for index in 0..<7 {
                let base = CGFloat(index) * 62
                let shape = UIBezierPath()
                shape.move(to: CGPoint(x: -80, y: 335 + base))
                shape.addCurve(to: CGPoint(x: 1350, y: 365 + base),
                               controlPoint1: CGPoint(x: 350, y: 40 + base),
                               controlPoint2: CGPoint(x: 740, y: 900 + base))
                shape.addLine(to: CGPoint(x: 1350, y: 1060))
                shape.addLine(to: CGPoint(x: -80, y: 1060))
                shape.close()
                UIColor(red: 0.23 + CGFloat(index) * 0.035, green: 0.46, blue: 0.82, alpha: 0.15).setFill()
                shape.fill()
            }
            ctx.restoreGState()
            func label(_ text: String, at point: CGPoint, size: CGFloat, weight: UIFont.Weight = .regular,
                       color: UIColor = .white) {
                (text as NSString).draw(at: point, withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: weight),
                                                                   .foregroundColor: color])
            }
            func centered(_ text: String, y: CGFloat, fontSize: CGFloat, weight: UIFont.Weight,
                          color: UIColor = .white) {
                let font = UIFont.systemFont(ofSize: fontSize, weight: weight)
                let width = (text as NSString).size(withAttributes: [.font: font]).width
                label(text, at: CGPoint(x: (1280 - width) / 2, y: y), size: fontSize, weight: weight, color: color)
            }
            UIColor.black.withAlphaComponent(0.24).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: 30))
            let narrow = size.width < 660
            label(narrow ? String(localized: "   Finder    File    Edit") : String(localized: "   Finder    File    Edit    View    Go    Window    Help"),
                  at: CGPoint(x: 18, y: 5), size: 16)
            label(narrow ? "09:41" : String(localized: "Wi-Fi     Dec 4  09:41"),
                  at: CGPoint(x: size.width - (narrow ? 56 : 195), y: 5), size: 15)
            ctx.saveGState()
            ctx.translateBy(x: (size.width - 1280) / 2, y: (size.height - 832) / 2)
            centered(String(localized: "Friday, December 4"), y: 128, fontSize: 28, weight: .medium, color: .white.withAlphaComponent(0.86))
            centered("09:41", y: 155, fontSize: 122, weight: .thin)
            UIColor.black.withAlphaComponent(0.31).setFill()
            UIBezierPath(roundedRect: CGRect(x: 485, y: 405, width: 310, height: 230), cornerRadius: 26).fill()
            UIColor.white.withAlphaComponent(0.18).setFill()
            UIBezierPath(ovalIn: CGRect(x: 602, y: 430, width: 76, height: 76)).fill()
            if let avatar = UIImage(systemName: "person.crop.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 53)) {
                avatar.withTintColor(.white).draw(in: CGRect(x: 609, y: 437, width: 62, height: 62))
            }
            centered("Studio", y: 519, fontSize: 23, weight: .semibold)
            UIColor.white.withAlphaComponent(0.18).setFill()
            UIBezierPath(roundedRect: CGRect(x: 538, y: 560, width: 204, height: 37), cornerRadius: 18).fill()
            centered(String(localized: "Enter Password"), y: 569, fontSize: 16, weight: .medium, color: .white.withAlphaComponent(0.78))
            ctx.restoreGState()
            ctx.translateBy(x: (size.width - 1280) / 2, y: size.height - 832)
            UIColor.white.withAlphaComponent(0.15).setFill()
            UIBezierPath(roundedRect: CGRect(x: 470, y: 750, width: 340, height: 64), cornerRadius: 18).fill()
            let icons = ["face.smiling.inverse", "safari.fill", "message.fill", "calendar", "photo.fill", "gearshape.fill"]
            let tints: [UIColor] = [.systemBlue, .systemCyan, .systemGreen, .systemRed, .systemPink, .systemGray]
            for (index, name) in icons.enumerated() {
                let x = CGFloat(485 + index * 54)
                tints[index].setFill()
                UIBezierPath(roundedRect: CGRect(x: x, y: 761, width: 44, height: 44), cornerRadius: 11).fill()
                UIImage(systemName: name)?.withTintColor(.white).draw(in: CGRect(x: x + 10, y: 771, width: 24, height: 24))
            }
        }.cgImage
    }
}

struct DesktopFixtureView: View {
    @State private var client = RecordingMockSessionClient(
        path: ProcessInfo.processInfo.arguments.contains("-video-fixture") ? .video : .standard,
        matchesViewport: ProcessInfo.processInfo.arguments.contains("-match-fixture"),
        locked: ProcessInfo.processInfo.arguments.contains("-locked-fixture")
    )
    @State private var credentials: FixtureCredentialStore
    @State private var closed = false
    private static var profile: MacProfile {
        var profile = MacProfile(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)),
                                 name: String(localized: "Studio Mac"), username: "studio")
        profile.rememberPassword = true
        return profile
    }

    init() {
        let credentials = FixtureCredentialStore()
        let profile = Self.profile
        let password = ProcessInfo.processInfo.arguments.contains("-long-fill-fixture")
            ? String(repeating: "a", count: 256) : "A!"
        credentials.save(password, profileID: profile.id, username: profile.username)
        _credentials = State(initialValue: credentials)
    }

    var body: some View {
        if closed {
            ContentUnavailableView(String(localized: "Connection Ended"), systemImage: "desktopcomputer")
        } else {
            RemoteDesktopScreen(client: client, profile: Self.profile, credentials: credentials, fixture: client, close: {
                client.disconnect()
                closed = true
            })
        }
    }
}
