import UIKit
import CoreGraphics
import Foundation
import RFBProtocol
import rootshellVNC
import Testing
@testable import PocketScreen

@MainActor
struct LoopbackRFBIntegrationTests {
    @Test func receivesPatternedFramesAndSendsBalancedInputOverTCP() async throws {
        let (server, client, profile) = try configuredSession()
        defer { if client.state == .connected { client.disconnect() } }
        var handoffs = 0
        try await client.connect(to: profile) { handoffs += 1; return "fixture" }
        #expect(handoffs == 1)
        #expect(client.diagnostics?.securityType == 1)
        try await waitUntil { client.snapshot?.width == 192 }
        let image = try #require(client.snapshot)
        #expect(client.framebufferSize == CGSize(width: 192, height: 96))
        let left = try #require(rgb(image, x: 20, y: 20))
        let right = try #require(rgb(image, x: 150, y: 20))
        #expect(left[0] > 240 && left[1] < 20 && left[2] < 20)
        #expect(right[0] < 20 && right[1] > 240 && right[2] < 20)

        let transform = ViewportTransform(viewport: CGSize(width: 384, height: 384), framebuffer: client.framebufferSize)
        let origin = transform.framebufferPoint(CGPoint(x: 40, y: 128))
        let drag = transform.framebufferPoint(CGPoint(x: 80, y: 148))
        client.pointer(origin, mask: 0)
        client.pointer(origin, mask: 1)
        client.pointer(drag, mask: 1)
        client.pointer(drag, mask: 0)
        client.pointer(drag, mask: 4)
        client.pointer(drag, mask: 0)
        client.scroll(at: drag, delta: CGPoint(x: 0, y: 12), phase: .began)
        client.scroll(at: drag, delta: .zero, phase: .ended)
        try await UnlockSequencer(pace: .zero).fill("A!", on: client, clearModifiers: {})
        let keyboard = RemoteKeyboard(client: client)
        let field = RemoteKeyField(keyboard: keyboard)
        field.wantsFocus = true
        field.insertText("+-=中文🖥")
        keyboard.toggle(.shift)
        field.insertText("z")
        client.tapKey(0xff0d)
        client.pointer(origin, mask: 1)
        client.disconnect()
        try await waitUntil { server.observedInputs.last == .pointer(0, 20, 16) }
        #expect(client.state == .disconnected)
        #expect(server.receivedVersions == [ProtocolVersion.v3_8.wireBytes(), ProtocolVersion.v3_8.wireBytes()])
        let events = server.observedInputs
        #expect(Array(events.prefix(6)) == [
            .pointer(0, 20, 16), .pointer(1, 20, 16), .pointer(1, 40, 26),
            .pointer(0, 40, 26), .pointer(4, 40, 26), .pointer(0, 40, 26)
        ])
        #expect(events.contains(.pointer(8, 40, 26)))
        #expect(events.filter { if case .key = $0 { true } else { false } } == [
            .key(true, 0x41), .key(false, 0x41), .key(true, 0x21), .key(false, 0x21),
            .key(true, 0x2b), .key(false, 0x2b), .key(true, 0x2d), .key(false, 0x2d),
            .key(true, 0x3d), .key(false, 0x3d), .key(true, 0x1004e2d), .key(false, 0x1004e2d),
            .key(true, 0x1006587), .key(false, 0x1006587), .key(true, 0x101f5a5), .key(false, 0x101f5a5),
            .key(true, 0xffe1), .key(true, 0x5a), .key(false, 0x5a), .key(false, 0xffe1),
            .key(true, 0xff0d), .key(false, 0xff0d)
        ])
        #expect(Array(events.suffix(2)) == [.pointer(1, 20, 16), .pointer(0, 20, 16)])
    }

    @Test func disconnectDuringUnlockDoesNotSendRemainingCharacters() async throws {
        let (server, client, profile) = try configuredSession()
        try await client.connect(to: profile) { "fixture" }
        defer { if client.state == .connected { client.disconnect() } }
        try await waitUntil { client.snapshot != nil }

        let fill = Task {
            try await UnlockSequencer(pace: .milliseconds(500)).fill("A!9", on: client, clearModifiers: {})
        }
        try await waitUntil { server.observedInputs.contains(.key(false, 0x41)) }
        client.disconnect()
        await #expect(throws: CancellationError.self) { try await fill.value }
        #expect(server.observedInputs == [.key(true, 0x41), .key(false, 0x41)])
        #expect(client.state == .disconnected)
    }

    @Test func changedOfferOnSecondSocketStopsWithoutWeakeningAuthentication() async throws {
        let banner = [ProtocolVersion.apple.wireBytes()]
        let server = try LoopbackRFBServer(scripts: [
            .init(fragments: banner, version: .apple, securityTypes: [30, 33, 36, 35]),
            .init(fragments: banner, version: .apple, securityTypes: [1])
        ])
        var profile = MacProfile(name: "Fixture", username: "fixture")
        profile.lanHost = "127.0.0.1"
        profile.lanPort = server.port
        profile.tailscaleHost = "127.0.0.1"
        profile.tailscalePort = 1
        let client = RootshellSessionClient()
        var reads = 0
        await #expect(throws: SessionError.authentication) {
            try await client.connect(to: profile) { reads += 1; return "fixture" }
        }
        #expect(reads == 1)
        #expect(server.receivedVersions == banner + banner)
        #expect(client.framebufferLayer == nil)
    }

    @Test func remoteDisconnectDiscardsFrameAndAdvancesGeneration() async throws {
        let (server, client, profile) = try configuredSession(closeOnReturn: true)
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.snapshot != nil }
        let connectedGeneration = client.attemptGeneration
        client.tapKey(0xff0d)
        try await waitUntil { client.attemptGeneration > connectedGeneration }
        #expect(client.state == .disconnected)
        #expect(client.framebufferLayer == nil)
        #expect(client.snapshot == nil)
        #expect(client.diagnostics == nil)
        #expect(server.observedInputs.last == .key(false, 0xff0d))
        #expect(!client.canRetryHighPerformance && !client.retryHighPerformance())
    }

    @Test func explicitSingleRedialCanReplaceADroppedSocketAndBeCancelled() async throws {
        for cancel in [false, true] {
            let banner = [ProtocolVersion.v3_8.wireBytes()]
            let server = try LoopbackRFBServer(scripts: [
                .init(fragments: banner, servesDesktop: true, closeOnReturn: true),
                .init(fragments: banner, servesDesktop: true)
            ])
            let config = VNCConfiguration(enableHighPerformanceMode: false, videoQualityMode: .standard,
                displaySizingMode: .remoteDisplay, enableRemoteAudio: false,
                reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0),
                securityPolicy: .none)
            let session = VNCSession(configuration: config)
            defer { session.disconnect() }
            try await session.connect(credentials: VNCCredentials(host: "127.0.0.1", port: server.port, password: ""))
            try await waitUntil { session.transportPicture == .standard }
            session.sendKeyEvent(downFlag: true, key: 0xff0d)
            session.sendKeyEvent(downFlag: false, key: 0xff0d)
            try await waitUntil { session.connectionState == .disconnected }
            #expect(server.receivedVersions.count == 1)
            #expect(session.retryConnection())
            #expect(!session.retryConnection())
            #expect(session.connectionState.isConnecting)
            if cancel {
                session.disconnect()
                try await Task.sleep(for: .milliseconds(150))
                #expect(server.receivedVersions.count == 1)
                #expect(!session.retryConnection())
            } else {
                try await waitUntil { session.connectionState.isConnected && session.transportPicture == .standard }
                #expect(server.receivedVersions.count == 2)
            }
            #expect(server.observedInputs == [.key(true, 0xff0d), .key(false, 0xff0d)])
        }
    }

    @Test func manualClipboardTransferPreservesUTF8WithoutInjectingPaste() async throws {
        let (server, client, profile) = try configuredSession()
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady }
        let text = "Mac ↔ 手机\n🖥"
        let written = await client.sendClipboardText(text)
        #expect(written)
        try await waitUntil { server.observedInputs == [.clipboard(text)] }
        // This fixture only speaks standard RFB. Never return an echoed or cached write.
        let unsupportedRead = await client.receiveClipboardText()
        #expect(unsupportedRead == nil)
        client.tapKey(0x61)
        try await waitUntil { server.observedInputs.last == .key(false, 0x61) }
        #expect(server.observedInputs == [.clipboard(text), .key(true, 0x61), .key(false, 0x61)])
    }

    @Test func inactiveOrOversizedClipboardRequestsNeverReachTheTransport() async throws {
        let (server, client, profile) = try configuredSession()
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady }
        let empty = await client.sendClipboardText("")
        let large = await client.sendClipboardText(String(repeating: "字", count: 350_000))
        #expect(!empty && !large)
        client.setCanvasActive(false)
        let suspended = await client.sendClipboardText("Do not send")
        let received = await client.receiveClipboardText()
        #expect(!suspended && received == nil)
        client.setCanvasActive(true)
        client.tapKey(0x41)
        try await waitUntil { server.observedInputs.last == .key(false, 0x41) }
        #expect(server.observedInputs == [.key(true, 0x41), .key(false, 0x41)])
    }

    @Test func controlledRestartDrainsOldInputsAndRetainsCanvasAndCredentials() async throws {
        let banner = [ProtocolVersion.v3_8.wireBytes()]
        let (server, client, profile) = try configuredSession(replacements: [.init(fragments: banner, servesDesktop: true)])
        defer { client.disconnect() }
        var reads = 0
        try await client.connect(to: profile) { reads += 1; return "fixture" }
        try await waitUntil { client.framebufferLayer != nil }
        let layer = try #require(client.framebufferLayer)
        let generation = client.attemptGeneration
        client.pointer(CGPoint(x: 21, y: 30), mask: 1)
        client.key(0xffe1, down: true)
        #expect(client.setModes(performance: .standard, sizing: .physical))
        #expect(client.state == .reconnecting(toStandard: true))
        #expect(client.attemptGeneration > generation)
        #expect(client.framebufferLayer === layer)
        #expect(!client.setModes(performance: .autoHighPerformance, sizing: .matchClient))
        try await waitUntil { client.state == .connected && server.receivedVersions.count == 3 }
        #expect(!client.canRetryHighPerformance)
        #expect(reads == 1)
        #expect(server.observedInputs == [.pointer(1, 21, 30), .key(true, 0xffe1),
                                          .pointer(0, 21, 30), .key(false, 0xffe1)])
        #expect(client.framebufferLayer === layer)
    }

    @Test func replacementAuthenticationFailureStopsOnSameEndpoint() async throws {
        let banner = [ProtocolVersion.v3_8.wireBytes()]
        let (server, client, profile) = try configuredSession(replacements: [.init(fragments: banner, securityTypes: [2])])
        var reads = 0
        try await client.connect(to: profile) { reads += 1; return "fixture" }
        try await waitUntil { client.framebufferLayer != nil }
        #expect(client.setModes(performance: .standard, sizing: .physical))
        try await waitUntil { client.state == .failed(.authentication) }
        #expect(client.framebufferLayer == nil && client.diagnostics == nil)
        #expect(reads == 1 && server.receivedVersions.count == 3)
    }

    @Test func missingFirstPictureFallsBackOnceWithoutReadingCredentialsAgain() async throws {
        let banner = [ProtocolVersion.v3_8.wireBytes()]
        let (server, client, profile) = try configuredSession(replacements: [.init(fragments: banner, servesDesktop: true)],
                                                               sendsFrames: false, firstPictureTimeout: .milliseconds(150))
        defer { client.disconnect() }
        var reads = 0
        try await client.connect(to: profile) { reads += 1; return "fixture" }
        let original = client.attemptGeneration
        try await waitUntil { client.isInputReady }
        #expect(client.state == .connected && client.presentation.path == .standard)
        #expect(client.attemptGeneration == original + 1)
        #expect(client.performanceMode == .autoHighPerformance && reads == 1)
        #expect(server.receivedVersions.count == 3)
        let stats = try #require(await client.diagnosticSnapshot())
        #expect(stats.statistics?.transport.framebufferUpdateCount ?? 0 > 0)
    }

    @Test func explicitRetryAfterFallbackRetainsVideoPreferenceAndCredentials() async throws {
        let replacement = LoopbackRFBServer.Script(fragments: [ProtocolVersion.v3_8.wireBytes()],
                                                    servesDesktop: true)
        let (server, client, saved) = try configuredSession(replacements: [replacement, replacement],
            sendsFrames: false, firstPictureTimeout: .milliseconds(600))
        var profile = saved
        profile.performanceMode = .lowBandwidth
        defer { client.disconnect() }
        var reads = 0
        try await client.connect(to: profile) { reads += 1; return "fixture" }
        try await waitUntil { client.canRetryHighPerformance }
        #expect(client.performanceMode == .lowBandwidth && client.presentation.path == .standard)
        client.setCanvasActive(false)
        #expect(!client.canRetryHighPerformance)
        #expect(!client.retryHighPerformance())
        client.setCanvasActive(true)
        let generation = client.attemptGeneration
        #expect(client.retryHighPerformance())
        #expect(!client.retryHighPerformance())
        #expect(client.state == .reconnecting(toStandard: false) && !client.isInputReady)
        try await waitUntil { client.isInputReady && server.receivedVersions.count == 4 }
        #expect(client.attemptGeneration == generation + 1 && reads == 1)
        #expect(client.performanceMode == .lowBandwidth && !client.canRetryHighPerformance)
    }

    @Test func standardReplacementWithoutPictureTimesOutOnlyInForeground() async throws {
        let replacement = LoopbackRFBServer.Script(fragments: [ProtocolVersion.v3_8.wireBytes()],
                                                    servesDesktop: true, sendsFrames: false)
        let (server, client, profile) = try configuredSession(replacements: [replacement],
                                                              firstPictureTimeout: .milliseconds(400))
        var reads = 0
        try await client.connect(to: profile) { reads += 1; return "fixture" }
        try await waitUntil { client.isInputReady }
        #expect(client.setModes(performance: .standard, sizing: .physical))
        try await waitUntil { client.state == .connected && !client.isInputReady }
        client.setCanvasActive(false)
        try await Task.sleep(for: .milliseconds(500))
        #expect(client.state == .connected)
        client.setCanvasActive(true)
        try await waitUntil { client.state == .failed(.timeout) }
        #expect(server.receivedVersions.count == 3 && reads == 1)
    }

    @Test func disconnectCancelsPendingConfigurationDial() async throws {
        let (server, client, profile) = try configuredSession()
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady }
        #expect(client.setModes(performance: .standard, sizing: .physical))
        client.disconnect()
        try await Task.sleep(for: .milliseconds(250))
        #expect(client.state == .disconnected && client.presentation.path == nil)
        #expect(server.receivedVersions.count == 2)
    }

    @Test func matchClientSendsOneConfirmedResizeOnlyOnCapableTransport() async throws {
        for capable in [false, true] {
            let (server, client, profile) = try configuredSession(extendedDesktop: capable)
            defer { client.disconnect() }
            try await client.connect(to: profile) { "fixture" }
            try await waitUntil { client.isInputReady && client.framebufferSize.width == 192 }
            let viewport = CGSize(width: 700, height: 390)
            let target = try #require(MatchClientViewport.target(for: viewport))
            client.updateViewport(viewport, scene: nil)
            try await Task.sleep(for: .milliseconds(180))
            #expect(server.observedInputs.isEmpty)
            client.confirmVisibleDesktop()
            client.updateViewport(viewport, scene: nil)
            client.confirmVisibleDesktop()
            if capable {
                try await waitUntil { !server.observedInputs.isEmpty }
                #expect(server.observedInputs == [.resize(target.pixelWidth, target.pixelHeight)])
            } else {
                try await Task.sleep(for: .milliseconds(180))
                #expect(server.observedInputs.isEmpty)
            }
        }
    }

    @Test func rapidWindowResizesSendOnlySettledSizeOnCurrentConnection() async throws {
        let (server, client, profile) = try configuredSession(extendedDesktop: true)
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady && client.framebufferSize.width == 192 }
        let generation = client.attemptGeneration
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        for width in stride(from: 1100, through: 600, by: -50) {
            client.updateViewport(CGSize(width: width, height: 744), scene: scene)
            client.confirmVisibleDesktop()
            try await Task.sleep(for: .milliseconds(8))
        }
        let target = try #require(MatchClientViewport.target(for: CGSize(width: 600, height: 744),
                                                            isPad: scene?.traitCollection.userInterfaceIdiom == .pad))
        try await waitUntil { !server.observedInputs.isEmpty }
        #expect(server.observedInputs == [.resize(target.pixelWidth, target.pixelHeight)])
        #expect(client.attemptGeneration == generation && server.receivedVersions.count == 2)
    }

    @Test func loginWindowDowngradeAllowsExplicitUnlockAndOneUpgrade() async throws {
        let banner = [ProtocolVersion.v3_8.wireBytes()]
        let locked = LoopbackRFBServer.Script(fragments: banner, servesDesktop: true, extendedDesktop: true, loginWindow: true)
        let (server, client, profile) = try configuredSession(replacements: [locked, .init(fragments: banner, servesDesktop: true)],
                                                               extendedDesktop: true, loginWindow: true)
        defer { client.disconnect() }
        var reads = 0
        try await client.connect(to: profile) { reads += 1; return "fixture" }
        try await waitUntil { server.receivedVersions.count == 3 && client.reportsLoginWindow == true && client.isInputReady }
        #expect(client.showsLoginPrompt && !client.canRetryHighPerformance)
        #expect(!client.retryHighPerformance())
        let sent = await client.sendClipboardText("Do not send")
        #expect(!sent)
        client.updateViewport(CGSize(width: 700, height: 390), scene: nil)
        client.confirmVisibleDesktop()
        try await UnlockSequencer(pace: .zero).fill("A!", on: client, clearModifiers: {})
        try await waitUntil { server.observedInputs.last == .key(false, 0x21) }
        #expect(server.observedInputs == [.key(true, 0x41), .key(false, 0x41), .key(true, 0x21), .key(false, 0x21)])
        client.tapKey(0xff0d)
        try await waitUntil { client.reportsLoginWindow == false }
        client.confirmVisibleDesktop()
        #expect(client.state == .reconnecting(toStandard: false))
        try await waitUntil { server.receivedVersions.count == 4 && client.isInputReady }
        client.confirmVisibleDesktop()
        #expect(reads == 1 && client.state == .connected)
    }

    @Test func stalledReplacementHandshakeExpiresWithoutRouteRetry() async throws {
        let (server, client, profile) = try configuredSession(replacements: [.init(fragments: [Data("RFB ".utf8)])],
                                                               reconnectTimeout: .milliseconds(350))
        var reads = 0
        try await client.connect(to: profile) { reads += 1; return "fixture" }
        try await waitUntil { client.isInputReady }
        #expect(client.setModes(performance: .standard, sizing: .physical))
        try await waitUntil { client.state == .failed(.timeout) }
        #expect(reads == 1 && client.framebufferLayer == nil && server.receivedVersions.count == 2)
    }

    private func configuredSession(closeOnReturn: Bool = false, replacements: [LoopbackRFBServer.Script] = [],
                                   sendsFrames: Bool = true, extendedDesktop: Bool = false, loginWindow: Bool = false, firstPictureTimeout: Duration = .seconds(14),
                                   reconnectTimeout: Duration = .seconds(18)) throws -> (LoopbackRFBServer, RootshellSessionClient, MacProfile) {
        let banner = ["RFB ", "003.", "008\n"].map { Data($0.utf8) }
        let server = try LoopbackRFBServer(scripts: [
            .init(fragments: banner), .init(fragments: banner, servesDesktop: true, closeOnReturn: closeOnReturn, sendsFrames: sendsFrames, extendedDesktop: extendedDesktop, loginWindow: loginWindow)
        ] + replacements)
        var profile = MacProfile(name: "Loopback", username: "fixture")
        profile.lanHost = "127.0.0.1"
        profile.lanPort = server.port
        let client = RootshellSessionClient(routes: RouteOrchestrator(select: { offer, _ in
            guard offer.version == .v3_8, offer.types == [.none] else { throw SessionError.unsupportedSecurity }
            return .none
        }), firstPictureTimeout: firstPictureTimeout, reconnectTimeout: reconnectTimeout)
        return (server, client, profile)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        try #require(condition())
    }

    private func rgb(_ image: CGImage, x: Int, y: Int) -> [UInt8]? {
        guard let crop = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let bytes = context.data else { return nil }
        return Array(UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: UInt8.self), count: 3))
    }
}
