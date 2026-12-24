import CoreGraphics
import QuartzCore
import RFBProtocol
import rootshellVNC
import Vision

enum RenderPath { case standard, video }

extension ConnectionPerformanceMode {
    /// Every way of entering video, including a manual retry or an unlock,
    /// must honor the selected bandwidth profile.
    func configureVideo(_ config: inout VNCConfiguration, locked: Bool = false) {
        config.enableHighPerformanceMode = prefersVideo && !locked
        config.videoQualityMode = config.enableHighPerformanceMode ? .adaptive : .standard
        config.highPerformanceBandwidth = self == .lowBandwidth ? .constrained : .full
    }
}

/// Keep displaying the last complete picture through a config restart. A media
/// offer precedes its first decoded picture and cannot make the new layer ready.
struct CanvasPresentation: Equatable {
    var path: RenderPath?
    var region = CGRect.zero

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
            let pixel = origin + min(max(0, value), max(0, limit - 1))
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

/// A brief I/O interruption can use the established transport's credentials
/// once. EOF is ambiguous (the Mac may have explicitly dismissed the viewer).
/// Keep this budget separate from changes to the user's display settings.
struct NetworkRetryBudget {
    private var spent = false
    private var hasPicture = false

    mutating func receivedPicture() { hasPicture = true }
    mutating func replacingTransport() { hasPicture = false }

    mutating func claim(after error: VNCProtocolError?) -> Bool {
        guard hasPicture, !spent else { return false }
        switch error {
        case .timeout, .ioError:
            spent = true
            return true
        default: return false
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

    static func target(for viewport: CGSize, isPad: Bool = false) -> RemoteDisplaySize? {
        // A 1024-point desktop makes portrait controls tiny and nearly doubles
        // the pixels to decode. Keep the vendor's alignment and codec limits.
        if !isPad, viewport.height > viewport.width, viewport.width >= 1 {
            let width = max(720, viewport.width)
            let portrait = CGSize(width: width, height: viewport.height * (width / viewport.width))
            return RemoteDisplaySize.matching(viewSize: portrait, expandsSmallWorkspaces: false)
        }
        return RemoteDisplaySize.matching(viewSize: viewport, expandsSmallWorkspaces: !isPad)
    }
}

/// DisplayInfo2 cannot distinguish a normal user's lock screen from an
/// unlocked desktop. Confirm the Mac menu bar on a complete picture when a
/// resize is needed. Full-screen apps can hide it; the viewer can confirm then.
enum DesktopEvidence: @unchecked Sendable {
    case image(CGImage)
    case video(CVPixelBuffer)

    @MainActor init?(_ frame: VNCPresentedFrame?) {
        switch frame {
        case .image(let image): self = .image(image)
        case .surfaces(let surfaces):
            guard let first = surfaces.first else { return nil }
            self = .video(first.pixelBuffer)
        case nil: return nil
        }
    }

    func hasMenuBar() -> Bool {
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
        guard (try? handler.perform([request])) != nil else { return false }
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
