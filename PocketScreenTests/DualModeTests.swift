import CoreGraphics
import Foundation
import RFBProtocol
@testable import RFBRendering
import RFBTransport
import Testing
import UIKit
import CoreVideo
@testable import rootshellVNC
@testable import PocketScreen

struct DualModeTests {
    @MainActor @Test func legacyHostArchiveKeepsIdentityRoutesAndCredentials() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Macs.json")
        let old = """
        [{"id":"ABCDEF01-2345-6789-ABCD-EF0123456789","name":"Studio","username":"admin",
          "bonjourService":{"name":"Studio","type":"_rfb._tcp","domain":"local."},
          "lanHost":"studio.local","lanPort":5901,"tailscaleHost":"studio.tailnet.invalid","tailscalePort":5902,
          "routePreference":"tailscaleOnly","securityPreference":"macAuth33","preferredInputMode":"directTouch",
          "rememberPassword":true,"lastConnectedAt":1234,"lastRouteKind":"tailscale"}]
        """
        let id = try #require(UUID(uuidString: "ABCDEF01-2345-6789-ABCD-EF0123456789"))
        let keychain = KeychainCredentialStore(service: "PocketScreenTests.legacy.\(UUID().uuidString)")
        try keychain.save("fixture", profileID: id, username: "admin")
        defer { try? keychain.remove(profileID: id, username: "admin") }
        try Data(old.utf8).write(to: file)
        let store = MacProfileStore(file: file)
        var host = try #require(store.profiles.first)
        #expect(store.loadError == nil)
        #expect(host.sessionPreferences == SessionPreferences())
        let partial = old.replacingOccurrences(of: #""rememberPassword":true"#, with:
            #""playRemoteAudio":null,"bandwidthPreference":"future","autoReceiveClipboard":true,"rememberPassword":true"#)
        let decoded = try JSONDecoder().decode([MacProfile].self, from: Data(partial.utf8))
        #expect(decoded.first?.bandwidthPreference == .auto)
        #expect(decoded.first?.playRemoteAudio == false)
        #expect(decoded.first?.autoReceiveClipboard == true)
        #expect(host.id.uuidString == "ABCDEF01-2345-6789-ABCD-EF0123456789")
        #expect(host.rememberPassword && host.username == "admin" && host.preferredInputMode == .directTouch)
        #expect(host.securityPreference == .macAuth33 && host.routePreference == .tailscaleOnly)
        #expect(host.lanHost == "studio.local" && host.lanPort == 5901 && host.tailscalePort == 5902)
        #expect(host.bonjourService?.name == "Studio" && host.lastRouteKind == .tailscale)
        #expect(host.lastConnectedAt == Date(timeIntervalSinceReferenceDate: 1234))
        host.performanceMode = .standard
        host.displaySizingMode = .physical
        try store.save(host)
        let upgraded = MacProfileStore(file: file)
        #expect(upgraded.profiles == [host])
        let restored = try #require(upgraded.profiles.first)
        #expect(try keychain.password(profileID: restored.id, username: restored.username) == "fixture")
    }

    @Test func holdsCompletePictureUntilReplacementAndOffsetsInputOnce() {
        let primary = CGRect(x: 1920, y: 80, width: 1440, height: 900)
        let virtual = CGRect(x: 0, y: 0, width: 2048, height: 3072)
        var canvas = CanvasPresentation()
        canvas.receive(highPerformance: false, picture: .standard, region: primary)
        #expect(canvas.path == .standard)
        #expect(canvas.coordinates(CGPoint(x: -9, y: 2000)) == (1920, 979))
        canvas.receive(highPerformance: true, picture: .standard, region: virtual)
        #expect(canvas.region == primary)
        canvas.receive(highPerformance: true, picture: .video, region: virtual)
        #expect(canvas.path == .video && canvas.region == virtual)
        canvas.receive(highPerformance: false, picture: nil, region: primary)
        #expect(canvas.path == .video && canvas.region == virtual)
        canvas.receive(highPerformance: false, picture: .standard, region: primary)
        #expect(canvas.path == .standard && canvas.region == primary)
    }

    @Test func controlledRecoveryAndOneUnlockUpgrade() {
        let wire = VNCConnectionState.reconnecting(attempt: 1, delay: 0)
        #expect(SessionRecovery.state(for: wire, standardTarget: true, authenticationFailed: false) == .reconnecting(toStandard: true))
        #expect(SessionRecovery.state(for: wire, standardTarget: false, authenticationFailed: true) == .failed(.authentication))
        #expect(SessionRecovery.state(for: .disconnected, standardTarget: false, authenticationFailed: false) == .disconnected)
        var recovery = SessionRecovery()
        recovery.fellBackForLock()
        let first = recovery.takeUnlockUpgrade()
        #expect(first)
        recovery.fellBackForLock()
        let second = recovery.takeUnlockUpgrade()
        #expect(!second)
        recovery = .init()
        recovery.fellBackForLock()
        recovery.fellBackForMedia()
        let media = recovery.takeUnlockUpgrade()
        #expect(!media)

        recovery = .init()
        recovery.fellBackForLock()
        recovery.clearUnlockUpgrade()
        let cleared = recovery.takeUnlockUpgrade()
        #expect(!recovery.mayUpgradeAfterUnlock && !cleared)
        recovery.fellBackForLock()
        let afterClear = recovery.takeUnlockUpgrade()
        #expect(afterClear)
        #expect(SessionRecovery.shouldFallBackForLock(reportedLoginWindow: true))
        #expect(!SessionRecovery.shouldFallBackForLock(reportedLoginWindow: false))
        #expect(!SessionRecovery.shouldFallBackForLock(reportedLoginWindow: nil))
        #expect(!SessionRecovery.shouldAutoUpgradeAfterUnlock(isAppleServer: true, wasLocked: true, sawReportedLock: false))
        #expect(SessionRecovery.shouldAutoUpgradeAfterUnlock(isAppleServer: true, wasLocked: true, sawReportedLock: true))
        #expect(SessionRecovery.shouldAutoUpgradeAfterUnlock(isAppleServer: false, wasLocked: true, sawReportedLock: false))
    }

    @Test func safeViewportIgnoresKeyboardAndQuantizesBothOrientations() throws {
        let safe = CGRect(x: 0, y: 62, width: 402, height: 780)
        let portrait = CGRect(x: 0, y: 114, width: 402, height: 728)
        let keyboard = CGRect(x: 0, y: 114, width: 402, height: 340)
        let canvas = MatchClientViewport.size(canvas: portrait, safeWindow: safe, coveredBelow: false)
        #expect(canvas == MatchClientViewport.size(canvas: keyboard, safeWindow: safe, coveredBelow: true))
        #expect(canvas == portrait.size)
        let landscape = MatchClientViewport.size(canvas: CGRect(x: 0, y: 52, width: 874, height: 340),
                                                safeWindow: CGRect(x: 62, y: 0, width: 750, height: 380), coveredBelow: false)
        #expect(landscape == CGSize(width: 750, height: 328))
        for viewport in [canvas, landscape] {
            let size = try #require(MatchClientViewport.target(for: viewport))
            #expect(size.pixelWidth == size.pointWidth * 2 && size.pixelHeight == size.pointHeight * 2)
            #expect(size.pixelWidth % 16 == 0 && size.pixelHeight % 16 == 0)
            #expect(Int(size.pixelWidth) * Int(size.pixelHeight) <= 3840 * 2160)
            #expect(abs(CGFloat(size.pixelWidth) / CGFloat(size.pixelHeight) - viewport.width / viewport.height) < 0.02)
        }
        #expect(MatchClientViewport.target(for: .zero) == nil)
        #expect(DesktopEvidence.containsMenuTitles("finder file edit view window"))
        #expect(!DesktopEvidence.containsMenuTitles("12:32 enter password"))
    }

    @Test(arguments: [
        [1210, 762, 2416, 1520], // 11-inch landscape, below the toolbar
        [834, 1138, 1664, 2272], // 11-inch portrait
        [1376, 960, 2752, 1920], // 13-inch landscape
        [375, 744, 752, 1488],   // narrow tiled window
        [2000, 1036, 4000, 2064] // near the 60 fps area limit
    ])
    func iPadMatchClientUsesWindowPoints(_ dimensions: [Int]) throws {
        let viewport = CGSize(width: dimensions[0], height: dimensions[1])
        let size = try #require(MatchClientViewport.target(for: viewport, isPad: true))
        #expect(Int(size.pixelWidth) == dimensions[2] && Int(size.pixelHeight) == dimensions[3])
        #expect(size.pixelWidth == size.pointWidth * 2 && size.pixelHeight == size.pointHeight * 2)
        #expect(Int(size.pixelWidth) * Int(size.pixelHeight) <= 3840 * 2160)
        let aspect = CGFloat(size.pixelWidth) / CGFloat(size.pixelHeight)
        #expect(abs(aspect / (viewport.width / viewport.height) - 1) < 0.008)
    }

    @Test func iPadCanvasUsesWindowBoundsThroughWindowAndKeyboardResizes() {
        for width in [1210, 834, 649, 375] {
            let window = CGRect(x: 12, y: 24, width: width, height: 800)
            let normal = CGRect(x: 12, y: 72, width: width, height: 752)
            let clipped = CGRect(x: 12, y: 72, width: width, height: 390)
            #expect(MatchClientViewport.size(canvas: normal, safeWindow: window, coveredBelow: false) == normal.size)
            #expect(MatchClientViewport.size(canvas: clipped, safeWindow: window, coveredBelow: true) == normal.size)
            #expect(MatchClientViewport.size(canvas: clipped, safeWindow: window, coveredBelow: false) == clipped.size)
        }
    }

    @Test func cursorPositionFollowsResizeOrderWithinABatch() {
        let buffer = Framebuffer(width: 160, height: 96, pixelFormat: .bgra8888)
        let renderer = FramebufferRenderer(framebuffer: buffer, pixelFormat: .bgra8888)
        let position = (FramebufferRect(x: 41, y: 25, width: 0, height: 0, encoding: .unknown(1100)), Data())
        let resize = (FramebufferRect(x: 0, y: 0, width: 192, height: 96, encoding: .desktopSize), Data())
        let restore = (FramebufferRect(x: 0, y: 0, width: 160, height: 96, encoding: .desktopSize), Data())
        #expect(renderer.applyBatch([position, resize], snapshot: false).cursorPosition == nil)
        #expect(renderer.applyBatch([position, resize], snapshot: false).cursorPosition == CGPoint(x: 41, y: 25))
        #expect(renderer.applyBatch([restore, position], snapshot: false).cursorPosition == CGPoint(x: 41, y: 25))
    }

    @MainActor @Test func videoBackdropUsesDisplayLocalPixelsOnAnOffsetMonitor() throws {
        let session = VNCSession()
        let renderer = session.videoBandRenderer
        defer { renderer.reset() }
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary
        let status = CVPixelBufferCreate(nil, 128, 64, kCVPixelFormatType_32BGRA, attributes, &buffer)
        try #require(status == kCVReturnSuccess)
        let frame = try #require(buffer)
        renderer.setScreenSize(width: 128, height: 64)
        renderer.setBands([1: frame])
        let region = CGRect(x: 1920, y: 48, width: 128, height: 64)
        let backdrop = try #require(DisconnectBackdrop(session: session, presentation: .init(path: .video, region: region)))
        let image = try #require(backdrop.render(software: true))
        #expect(image.width == 128 && image.height == 64)
    }

    @MainActor @Test func taggedVideoSurfaceSurvivesRenegotiationUntilNextPicture() throws {
        func surface() throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary
            let status = CVPixelBufferCreate(nil, 128, 64, kCVPixelFormatType_32BGRA, attributes, &buffer)
            try #require(status == kCVReturnSuccess)
            let frame = try #require(buffer)
            CVBufferSetAttachment(frame, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate)
            return frame
        }
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 128, height: 64)
        let first = try surface()
        renderer.setBands([1: first])
        #expect(renderer.latestComposedFrame === first)
        renderer.reset(retainingDisplayedImage: true)
        #expect(renderer.latestComposedFrame === first)
        let commits = renderer.frameCommitCount
        renderer.setPresentationSuspended(true)
        let next = try surface()
        renderer.setScreenSize(width: 0, height: 0)
        renderer.setBands([9: next])
        renderer.setPresentationSuspended(false)
        #expect(renderer.latestComposedFrame === first)
        #expect(renderer.frameCommitCount == commits)
        renderer.setScreenSize(width: 128, height: 64)
        renderer.setBands([9: next])
        #expect(renderer.frameCommitCount == commits + 1)
        let displayed = try #require(renderer.latestComposedFrame)
        #expect(displayed === next)
        #expect(CVBufferCopyAttachment(displayed, kCVImageBufferColorPrimariesKey, nil) as? String == kCVImageBufferColorPrimaries_P3_D65 as String)
        renderer.reset()
        #expect(renderer.latestComposedFrame == nil)
    }

    @Test func revokingResizeDropsRequestAlreadyStagedInsideTransport() async throws {
        let transport = TransportSession(host: "127.0.0.1", port: 5900, password: "")
        let permit = RemoteDisplayResizePermit()
        let disposition = try await transport.requestRemoteDisplaySize(pixelWidth: 2048, pixelHeight: 1200,
            pointWidth: 1024, pointHeight: 600, permit: permit)
        #expect(disposition == .waitingForServerSupport)
        #expect(await !transport.isAppleRemoteDisplayResizeSettled)
        permit.revoke()
        #expect(await transport.isAppleRemoteDisplayResizeSettled)
        let stale = try await transport.requestRemoteDisplaySize(pixelWidth: 2048, pixelHeight: 1200,
            pointWidth: 1024, pointHeight: 600, permit: permit)
        #expect(stale == .cancelled)
    }

    @MainActor @Test func vendorDisplayLinkDoesNotRetainItsInputView() {
        var view: UIView? = UIView()
        weak let observed = view
        let link = WeakDisplayLinkTarget.link(for: view!) { _, _ in }
        defer { link.invalidate() }
        link.add(to: .main, forMode: .common)
        view = nil
        #expect(observed == nil)
    }

    @Test func establishedVideoWaitsForEvidenceThenBoundsRefreshRecovery() {
        let start = ContinuousClock.now
        for cause in 0...2 {
            var monitor = VideoPresentationWatchdog()
            func sample(_ second: Int, frame: UInt64 = 1, active: Bool = false) -> VideoPresentationWatchdog.Action {
                monitor.observe(frames: frame, submissions: active && cause == 0 ? 2 : 1,
                                input: active && cause == 1 ? 1 : 0, gated: active && cause == 2,
                                now: start + .seconds(second))
            }
            #expect(sample(0) == .none)
            #expect(sample(300) == .none)
            #expect(sample(301, active: true) == .none)
            #expect(sample(305, active: true) == .refresh)
            #expect(sample(312, active: true) == .none)
            #expect(sample(313, active: true) == .failed)
            #expect(sample(314, frame: 2, active: true) == .none)
            #expect(sample(318, frame: 2, active: true) == .none)
        }
    }

    @Test func interruptedMovingVideoProbesOnceAndIdleRefreshDoesNotRearm() {
        var monitor = VideoPresentationWatchdog()
        let start = ContinuousClock.now
        func sample(_ second: Int, _ frames: UInt64) -> VideoPresentationWatchdog.Action {
            monitor.observe(frames: frames, submissions: frames, input: 0, gated: false,
                            now: start + .seconds(second))
        }
        #expect(sample(0, 10) == .none)
        #expect(sample(1, 15) == .none)
        #expect(sample(2, 22) == .none)
        #expect(sample(6, 22) == .refresh)
        var interrupted = monitor
        #expect(interrupted.observe(frames: 22, submissions: 22, input: 0, gated: false,
                                     now: start + .seconds(14)) == .failed)
        #expect(sample(7, 23) == .none)
        #expect(sample(20, 23) == .none)
        #expect(sample(600, 23) == .none)
    }

    @MainActor @Test func confirmsVisibleMenuOnCompletePicture() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1440, height: 900), format: format)
        let image = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1440, height: 900))
            ("Finder    File    Edit    View    Window    Help" as NSString).draw(at: CGPoint(x: 40, y: 4),
                withAttributes: [.font: UIFont.systemFont(ofSize: 17), .foregroundColor: UIColor.black])
        }
        let evidence = DesktopEvidence.image(try #require(image.cgImage))
        let confirmed = await Task.detached { evidence.hasMenuBar() }.value
        #expect(confirmed)
    }

    @Test func preciseScrollBalancesEnvelopesPreservesFractionsAndMomentum() {
        var stream = PreciseScroll()
        func packets(_ delta: CGFloat, _ phase: AppleScrollEvent.Phase,
                     _ momentum: AppleScrollEvent.MomentumPhase = .none) -> [PreciseScroll.Packet] {
            stream.packets(x: 17, y: 28, delta: CGPoint(x: -delta, y: delta),
                           phase: phase, momentumPhase: momentum, movePointer: true)
        }
        let began = packets(0.25, .began)
        #expect(Array(began.prefix(2)) == [.move(17, 28), .gesture(.init(kind: .began, x: 17, y: 28))])
        var samples = began
        for _ in 1..<40 { samples += packets(0.25, .changed) }
        let events = samples.compactMap { if case .scroll(let e) = $0 { e } else { nil as AppleScrollEvent? } }
        #expect(events.reduce(0) { $0 + $1.pointDeltaY } == 10)
        #expect(events.reduce(0) { $0 + $1.fixedDeltaX } == -65536)
        #expect(events.reduce(0) { $0 + $1.deltaY } == 1)
        #expect(packets(0, .ended).last == .gesture(.init(kind: .ended, x: 17, y: 28)))
        for momentum in [AppleScrollEvent.MomentumPhase.began, .changed, .ended] {
            let batch = packets(0.5, .none, momentum)
            guard case .scroll(let event) = batch.first else { Issue.record("Expected momentum"); return }
            #expect(batch.count == 1 && event.momentumPhase == momentum)
        }
        let stationary = stream.packets(x: 4, y: 5, delta: .zero, phase: .began, momentumPhase: .none, movePointer: false)
        #expect(stationary.first == .gesture(.init(kind: .began, x: 4, y: 5)))
        let end = stream.cancel(x: 4, y: 5)
        guard case .scroll(let cancelled) = end.first else { Issue.record("Expected cancellation"); return }
        #expect(cancelled.scrollPhase == .cancelled)
        #expect(end.last == .gesture(.init(kind: .ended, x: 4, y: 5)))
        #expect(stream.cancel(x: 4, y: 5).isEmpty)
    }
}

extension DualModeTests {
    @Test func distantProgressiveTilesStaySparseOn5K() throws {
        let buffer = Framebuffer(width: 5120, height: 2880, pixelFormat: .bgra8888)
        let renderer = FramebufferRenderer(framebuffer: buffer, pixelFormat: .bgra8888)
        // One white tile and one previous-tile copy establish valid source
        // metadata for type-1 command 2 at each end of the framebuffer.
        let base = Data([0, 0, 0, 9, 0, 0, 0, 0, 0, 8, 1, 0, 0])
        for (x, y): (UInt16, UInt16) in [(0, 0), (5104, 2872)] {
            try renderer.applyRect(rect: .init(x: x, y: y, width: 16, height: 8,
                                               encoding: .appleMultiVariantScreenshare), data: base)
        }
        let rect = FramebufferRect(x: 0, y: 0, width: 5120, height: 2880, encoding: .appleMultiVariantScreenshare)
        let count = 5120 * 2880 / 64 / 4
        var message = Data()
        withUnsafeBytes(of: UInt32(count + 3).bigEndian) { message.append(contentsOf: $0) }
        message.append(contentsOf: [1, 0, 0])
        message.append(Data(count: count))
        #expect(renderer.applyBatch([(rect, message)], snapshot: false).dirtyRects.isEmpty)
        message[7] = 0x20
        message[message.count - 1] = 2
        let pool = FramebufferSurfacePool(maximumSlotCount: 1)
        try #require(pool.syncNextSurface(from: buffer) != nil)
        let result = renderer.applyBatch([(rect, message)], snapshot: false)
        #expect(result.issues.isEmpty)
        #expect(result.dirtyRects == [CGRect(x: 8, y: 0, width: 8, height: 8),
                                     CGRect(x: 5112, y: 2872, width: 8, height: 8)])
        pool.recordDirtyRects(result.dirtyRects, width: 5120, height: 2880)
        try #require(pool.syncNextSurface(from: buffer) != nil)
        let copied = pool.lastSyncedPixelCount * 4
        #expect(copied == 512)
        print("DCT sparse 5K dirtyBytes=\(copied)")
    }
}

extension DualModeTests {
    @Test func backgroundInspectionPinsEvenACPUFallbackSurface() throws {
        var buffer: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, 128, 64, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        let surface = FramebufferPresentationSurface(fallbackPixelBuffer: try #require(buffer), width: 128, height: 64)
        #expect(!surface.isInUse)
        try autoreleasepool {
            let view = try #require(surface.makeRetainedPixelBufferForReading())
            #expect(CVPixelBufferGetWidth(view) == 128)
            withExtendedLifetime(view) { #expect(surface.isInUse) }
        }
        #expect(!surface.isInUse)
    }
}

extension DualModeTests {
    @Test func immersiveDefaultPreservesLegacyControlsAndHonorsNewChoices() throws {
        var profile = MacProfile(name: "Studio")
        profile.preferredInputMode = .trackpad
        var decoded = try JSONDecoder().decode(MacProfile.self, from: JSONEncoder().encode(profile))
        #expect(decoded.preferredInputMode == .trackpad)
        #expect(decoded.desktopInputMode == .directTouch)
        decoded.desktopInputMode = .trackpad
        let saved = try JSONDecoder().decode(MacProfile.self, from: JSONEncoder().encode(decoded))
        #expect(saved.id == profile.id)
        #expect(saved.desktopInputMode == .trackpad)
    }
}
