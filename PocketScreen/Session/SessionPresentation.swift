import CoreGraphics
import CoreImage
import QuartzCore
import RFBProtocol
import rootshellVNC
import Vision

enum RenderPath { case standard, video }

/// Keep displaying the last complete picture through a config restart. A media
/// offer precedes its first decoded picture and cannot make the new layer ready.
struct CanvasPresentation: Equatable {
    var path: RenderPath?
    var region = CGRect.zero
    var scale: CGFloat = 1

    func echo(_ local: CGPoint) -> CGPoint {
        let (x, y) = coordinates(local)
        return CGPoint(x: floor(CGFloat(x) * scale) - region.minX,
                       y: floor(CGFloat(y) * scale) - region.minY)
    }

    mutating func receive(highPerformance: Bool, picture: VNCSession.PicturePath?, region: CGRect) {
        guard !region.isEmpty else { return }
        if highPerformance && picture == .video {
            self = Self(path: .video, region: region)
        } else if !highPerformance && picture == .standard {
            self = Self(path: .standard, region: region)
        }
    }

    func coordinates(_ local: CGPoint) -> (UInt16, UInt16) {
        func axis(_ value: CGFloat, origin: CGFloat, limit: CGFloat) -> UInt16 {
            guard value.isFinite else { return 0 }
            // Keep subpixel precision until the one desktop-space rounding.
            let pixel = scale == 1 ? origin + min(max(0, value), max(0, limit - 1))
                : min(((origin + max(0, value)) / scale).rounded(), (origin + limit) / scale - 1)
            return UInt16(min(max(0, pixel), CGFloat(UInt16.max)))
        }
        return (axis(local.x, origin: region.minX, limit: region.width),
                axis(local.y, origin: region.minY, limit: region.height))
    }
}

struct SessionRecovery {
    private(set) var mayUpgradeAfterUnlock = false
    private var attemptedUpgrade = false

    mutating func fellBackForLock() { mayUpgradeAfterUnlock = !attemptedUpgrade }
    mutating func fellBackForMedia() { mayUpgradeAfterUnlock = false }
    mutating func takeUnlockUpgrade() -> Bool {
        guard mayUpgradeAfterUnlock else { return false }
        mayUpgradeAfterUnlock = false
        attemptedUpgrade = true
        return true
    }

    mutating func clearUnlockUpgrade() { mayUpgradeAfterUnlock = false }

    // Only server-reported Login Window requires leaving High Performance.
    // An ordinary macOS user lock screen keeps the live session (with media
    // deadlines still handling stalled startup) so reconnecting does not drop
    // the last viewer and trigger ScreensharingAgent's ScreenState_Restore lock.
    static func shouldFallBackForLock(reportedLoginWindow: Bool?) -> Bool {
        reportedLoginWindow == true
    }

    static func shouldAutoUpgradeAfterUnlock(isAppleServer: Bool, wasLocked: Bool, sawReportedLock: Bool) -> Bool {
        !(isAppleServer && wasLocked && !sawReportedLock)
    }

    static func state(for wire: VNCConnectionState, standardTarget: Bool,
                      authenticationFailed: Bool) -> RemoteConnectionState {
        if authenticationFailed { return .failed(.authentication) }
        switch wire {
        case .connected: return .connected
        case .reconnecting: return .reconnecting(toStandard: standardTarget)
        case .failed: return .failed(.handshakeFailed)
        case .idle, .disconnecting, .disconnected: return .disconnected
        case .connecting: return .connecting
        }
    }
}

enum MatchClientViewport {
    /// Intersect the actual canvas with its own window. A transient bottom panel
    /// clips the canvas locally, so recover the uncovered height in that case.
    static func size(canvas: CGRect, safeWindow: CGRect, coveredBelow: Bool) -> CGSize {
        var normal = canvas
        if coveredBelow { normal.size.height = max(0, safeWindow.maxY - canvas.minY) }
        let visible = normal.intersection(safeWindow)
        return visible.isNull ? .zero : visible.size
    }

    static func target(for viewport: CGSize, isPad: Bool = false,
                       constrainedFramebuffer: Bool = false, constrainedVideo: Bool = false) -> RemoteDisplaySize? {
        RemoteDisplaySize.matching(viewSize: viewport, expandsSmallWorkspaces: !isPad,
                                   constrainedFramebuffer: constrainedFramebuffer,
                                   videoPixelLimit: constrainedVideo ? (isPad ? 3_700_000 : 2_000_000) : nil)
    }
}

/// OCR is supplementary lock evidence. Only a retained surface crosses to
/// the utility task. Crop the selected display before downsampling.
enum DesktopEvidence: @unchecked Sendable {
    case image(CGImage)
    case video(CVPixelBuffer)

    private static let signatureContext = CIContext(options: [.cacheIntermediates: false])

    func luminanceSignature() -> [UInt8] {
        let image: CIImage = switch self {
        case .image(let image): CIImage(cgImage: image)
        case .video(let buffer): CIImage(cvPixelBuffer: buffer)
        }
        let bounds = image.extent
        guard !bounds.isEmpty else { return [] }
        let width = 20
        let height = 12
        let sample = image.transformed(by: .init(translationX: -bounds.minX, y: -bounds.minY))
            .transformed(by: .init(scaleX: CGFloat(width) / bounds.width, y: CGFloat(height) / bounds.height))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            guard let address = buffer.baseAddress else { return }
            Self.signatureContext.render(sample, toBitmap: address, rowBytes: width * 4,
                                         bounds: CGRect(x: 0, y: 0, width: width, height: height),
                                         format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        }
        return stride(from: 0, to: pixels.count, by: 4).map {
            let average = (Int(pixels[$0]) + Int(pixels[$0 + 1]) * 2 + Int(pixels[$0 + 2])) / 4
            return UInt8(average / 8)
        }
    }

    func hasMenuBar() -> Bool { menuBarDetected() == true }

    // A failed Vision request is not evidence that the menu bar is absent.
    func menuBarDetected() -> Bool? {
        let handler = switch self {
        case .image(let image): VNImageRequestHandler(cgImage: image)
        case .video(let buffer): VNImageRequestHandler(cvPixelBuffer: buffer)
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US", "zh-Hans", "zh-Hant"]
        request.usesLanguageCorrection = false
        let strip = CGRect(x: 0, y: 0.93, width: 0.85, height: 0.07)
        request.regionOfInterest = strip
        guard (try? handler.perform([request])) != nil else { return nil }
        let text = (request.results ?? []).compactMap { observation in
            // Recognition boxes are normalized to the region of interest.
            let imageY = strip.minY + observation.boundingBox.midY * strip.height
            guard imageY > 0.96,
                  let line = observation.topCandidates(1).first, line.confidence >= 0.65 else { return nil as String? }
            return line.string.lowercased()
        }.joined(separator: " ")
        return Self.containsMenuTitles(text)
    }

    static func containsMenuTitles(_ text: String) -> Bool {
        let words = Set(text.components(separatedBy: CharacterSet.letters.inverted))
        return ["file", "edit", "view", "window", "help"].filter(words.contains).count >= 3
            || ["文件", "编辑", "显示", "窗口", "帮助", "檔案", "編輯", "顯示", "視窗", "輔助說明"].filter(text.contains).count >= 3
    }
}
