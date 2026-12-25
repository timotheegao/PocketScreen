import CoreGraphics
import Foundation
import Network
import RFBProtocol
@testable import RFBTransport
import Synchronization
import Testing
import UIKit
@testable import PocketScreen

@MainActor
struct LoopbackRFBIntegrationTests {
    @Test func first5KPictureSurvivesDisplayWakeAndSlowTCP() async throws {
        let server = try LoopbackRFBServer(scripts: [.apple(delay: 0.4), .apple(.slow5K, delay: 0.4)])
        let (client, profile) = startupSession(server, standard: true, pictureBudget: .seconds(10))
        defer { client.disconnect() }
        let start = ContinuousClock.now
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil(budget: .seconds(26)) { client.isInputReady }
        #expect(start.duration(to: .now) > .seconds(16))
        #expect(client.framebufferSize == CGSize(width: 5120, height: 2880))
        #expect(client.diagnostics?.securityType == 33 && client.allowsSavedPasswordEntry)
        #expect(server.clientInits == [0x81])
        #expect(client.presentation.path == .standard)
        #expect(client.state == .connected && server.authenticationCount == 1 && server.connectionCount == 2)
    }

    @Test func retriesTheSilentInitialSocketBeforeReadingCredentials() async throws {
        let server = try LoopbackRFBServer(scripts: [
            .init(fragments: [], silentGreeting: true), .apple(), .apple(.tiled)
        ])
        let (client, profile) = startupSession(server, standard: true)
        defer { client.disconnect() }
        var reads = 0
        let start = ContinuousClock.now
        try await client.connect(to: profile) { reads += 1; return "fixture" }
        try await waitUntil { client.isInputReady }
        #expect(start.duration(to: .now) >= .seconds(10))
        #expect(reads == 1 && server.connectionCount == 3 && server.authenticationCount == 1)
    }

    @Test func deadHostStopsAfterOneRetryAndShowsNetworkIssue() async throws {
        let silent = LoopbackRFBServer.Script(fragments: [], silentGreeting: true)
        let server = try LoopbackRFBServer(scripts: [silent, silent])
        let (client, profile) = startupSession(server, standard: true, probeBudget: .milliseconds(150))
        await #expect(throws: SessionError.timeout) {
            try await client.connect(to: profile) {
                Issue.record("Credentials requested before a greeting")
                return "fixture"
            }
        }
        #expect(client.state == .failed(.timeout) && client.failedRoute == .tailscale)
        #expect(server.connectionCount == 2 && server.authenticationCount == 0)
        let issue = ConnectionIssue(.timeout, profile: profile, currentRoute: client.failedRoute)
        let streamIssue = ConnectionIssue(.screenUpdateTimeout, profile: profile, currentRoute: client.failedRoute)
        #expect(issue.title != streamIssue.title && issue.suggestion.contains("Tailscale"))
        for (language, title) in [("en", "Connection Timed Out"), ("zh-Hans", "连接 Mac 超时")] {
            let path = try #require(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            #expect(bundle.localizedString(forKey: "Connection Timed Out", value: nil, table: nil) == title)
            let stream = bundle.localizedString(forKey: "Screen Update Timed Out", value: nil, table: nil)
            #expect(stream != title)
        }
    }

    @Test func udpBlackholeReconnectsWithFreshKeysAndStreamsIncrementalFrames() async throws {
        let server = try LoopbackRFBServer(scripts: [.apple(), .apple(.blackholeMedia), .apple(.tiled)])
        let (client, profile) = startupSession(server, standard: false)
        defer { client.disconnect() }
        var reads = 0
        try await client.connect(to: profile) { reads += 1; return "fixture" }
        let start = ContinuousClock.now
        let generation = client.attemptGeneration
        try await waitUntil { server.didReceiveMediaAnswer }
        #expect(server.offeredUDPPort != nil)
        #expect(server.advertisedEncodings.first?.contains(1010) == true)
        try await waitUntil(budget: .seconds(9)) {
            #expect(client.state == .connected || client.state == .reconnecting(toStandard: true))
            return client.isInputReady && server.requestedUpdates.count >= 4
        }
        #expect(start.duration(to: .now) < .seconds(9))
        #expect(client.attemptGeneration == generation + 1 && reads == 1)
        #expect(client.state == .connected && client.presentation.path == .standard)
        #expect(client.diagnostics?.securityType == 33 && client.allowsSavedPasswordEntry)
        #expect(server.clientInits == [0xc1, 0x81])
        #expect(server.advertisedEncodings.last?.first == 1011)
        #expect(server.advertisedEncodings.last?.contains(1010) == false)
        #expect(server.connectionCount == 3 && server.authenticationCount == 2)
        #expect(server.requestedUpdates.prefix(4) == [false, true, true, true])
        let stats = try #require(await client.diagnosticSnapshot()?.statistics?.transport)
        #expect(stats.framebufferRectCount >= 962 && stats.framebufferUpdateCount >= 3)
        try await waitUntil {
            guard let image = client.snapshot, let red = rgb(image, x: 0, y: 0),
                  let green = rgb(image, x: 1, y: 0) else { return false }
            return red[0] > 240 && green[1] > 240
        }
        client.tapKey(0xff0d)
        try await waitUntil { server.observedInputs.contains(.key(false, 0xff0d)) }

        let viewport = CGSize(width: 700, height: 390)
        let target = try #require(MatchClientViewport.target(for: viewport, constrainedFramebuffer: true))
        client.updateViewport(viewport, scene: nil)
        client.confirmVisibleDesktop()
        try await waitUntil { server.observedInputs.contains(.resize(target.pixelWidth, target.pixelHeight)) }
        client.disconnect()
        try await waitUntil(budget: .seconds(1)) { server.didReleaseDisplay && server.closedCount == 3 }
    }

    @Test func lockBeforeMediaKeyImmediatelyReconnectsAndBootstrapsDCT() async throws {
        let server = try LoopbackRFBServer(scripts: [.apple(), .apple(.lockedBeforeKey), .apple(.dct)])
        let (client, profile) = startupSession(server, standard: false)
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil(budget: .seconds(4)) { client.isInputReady }
        #expect(!client.mediaStatus.udpUnreachable)
        #expect(server.clientInits == [0xc1, 0x81] && !server.didReceiveMediaAnswer)
        #expect(server.autoUpdateCount == 1 && server.requestedUpdates.prefix(2) == [false, false])
        #expect(client.presentation.path == .standard && client.allowsSavedPasswordEntry)
        let stats = try #require(await client.diagnosticSnapshot()?.statistics?.transport)
        #expect(stats.framebufferRectCount >= 321)
        let image = try #require(client.snapshot)
        #expect(rgb(image, x: 159, y: 127) == [255, 255, 255])
    }

    @Test func stalledMediaOfferFallsBackBeforeKey() async throws {
        let server = try LoopbackRFBServer(scripts: [.apple(), .apple(.silentMedia), .apple(.tiled)])
        let (client, profile) = startupSession(server, standard: false)
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil(budget: .seconds(9)) { client.isInputReady }
        #expect(!client.mediaStatus.udpUnreachable)
        #expect(server.clientInits == [0xc1, 0x81] && !server.didReceiveMediaAnswer)
        #expect(client.presentation.path == .standard && client.allowsSavedPasswordEntry)
    }

    @Test func establishRetriesSilentOrResetBeforeGreetingOnlyOnce() async throws {
        for silent in [false, true] {
            let server = try LoopbackRFBServer(scripts: [
                .apple(), .init(fragments: [], silentGreeting: silent, closeBeforeGreeting: !silent), .apple(.tiled)
            ])
            let (client, profile) = startupSession(server, standard: true)
            defer { client.disconnect() }
            var reads = 0
            let start = ContinuousClock.now
            try await client.connect(to: profile) { reads += 1; return "fixture" }
            try await waitUntil { client.isInputReady }
            #expect(start.duration(to: .now) >= (silent ? .seconds(10) : .seconds(1)))
            #expect(reads == 1 && server.connectionCount == 3 && server.authenticationCount == 1)
            #expect(client.allowsSavedPasswordEntry)
        }
    }

    @Test func establishNeverRetriesAfterGreeting() async throws {
        let server = try LoopbackRFBServer(scripts: [
            .apple(), .init(fragments: [ProtocolVersion.apple.wireBytes()], version: .apple, closeAfterGreeting: true)
        ])
        let (client, profile) = startupSession(server, standard: true)
        let start = ContinuousClock.now
        await #expect(throws: SessionError.unreachable) { try await client.connect(to: profile) { "fixture" } }
        #expect(start.duration(to: .now) < RFBPreflightClient.retryBackoff)
        #expect(server.connectionCount == 2 && server.authenticationCount == 0)
    }

    @Test func lanOnlyFailureDoesNotWaitForRelayBackoff() async throws {
        let server = try LoopbackRFBServer(scripts: [.init(fragments: [], closeBeforeGreeting: true)])
        var profile = MacProfile(name: "Loopback", username: "fixture")
        profile.lanHost = "127.0.0.1"
        profile.lanPort = server.port
        profile.routePreference = .lanOnly
        let client = RootshellSessionClient()
        let start = ContinuousClock.now
        await #expect(throws: SessionError.unreachable) {
            try await client.connect(to: profile) { Issue.record("Unexpected credentials"); return "fixture" }
        }
        #expect(start.duration(to: .now) < .milliseconds(500))
        #expect(server.connectionCount == 1)
    }

    @Test func cancellationDuringGreetingBackoffStopsWithoutAlert() async throws {
        let server = try LoopbackRFBServer(scripts: [.apple(), .init(fragments: [], closeBeforeGreeting: true)])
        let (client, profile) = startupSession(server, standard: true)
        let task = Task { try await client.connect(to: profile) { "fixture" } }
        defer { task.cancel() }
        try await waitUntil { server.closedCount == 2 }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(start.duration(to: .now) < .milliseconds(500))
        try await Task.sleep(for: RFBPreflightClient.retryBackoff)
        #expect(client.state == .disconnected && client.termination == .user)
        #expect(server.connectionCount == 2 && server.closedCount == 2)
    }

    @Test func cancellationInterruptsPendingTCPDial() async throws {
        // A silent TLS peer holds the real NIOTS bootstrap in .preparing,
        // the same pending connect future as a dropped SYN. This stays on
        // loopback even when a system tunnel accepts all outbound SYNs.
        for cancelTask in [false, true] {
            let server = try LoopbackRFBServer(scripts: [.init(fragments: [], silentTLS: true)])
            let tcp = TCPConnection(
                host: "127.0.0.1", port: server.port, maxDialAttempts: 1,
                dialRetryBackoffNanos: 0, connectTimeoutSeconds: 9,
                configureParameters: { $0.defaultProtocolStack.applicationProtocols.insert(NWProtocolTLS.Options(), at: 0) },
                socksProxyResolver: { _, _ in nil })
            let notified = Mutex(false)
            await tcp.setDisconnectHandler { _ in notified.withLock { $0 = true } }
            let task = Task { try await tcp.connect() }
            defer { task.cancel() }
            try await waitUntil { server.connectionCount == 1 }
            let connection = try #require(await tcp.pendingNetworkConnection())
            try #require(connection.state == .preparing)
            #expect(await !tcp.isConnected)
            let start = ContinuousClock.now
            if cancelTask { task.cancel() } else { await tcp.close() }
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(start.duration(to: .now) < .milliseconds(500))
            try await waitUntil(budget: .milliseconds(500)) {
                connection.state == .cancelled && server.closedCount == 1
            }
            #expect(start.duration(to: .now) < .milliseconds(500))
            #expect(await !tcp.isConnected)
            #expect(!notified.withLock { $0 })
        }
    }

    @Test func disconnectClosesUDPDescriptorReturnedAfterMediaTeardown() async throws {
        let server = try LoopbackRFBServer(scripts: [.apple(.blackholeMedia)])
        let pending = Mutex<(Int32, CheckedContinuation<Void, Never>)?>(nil)
        let transport = TransportSession(
            host: "127.0.0.1", port: server.port, password: "fixture", username: "fixture",
            preferredEncodings: [.appleH264, .mediaStreamOffer, .raw],
            datagramProvider: { _, port, _ in
                let fd = socket(AF_INET, SOCK_DGRAM, 0)
                guard fd >= 0 else { throw LoopbackRFBServer.Fault.system(errno) }
                var peer = sockaddr_in()
                peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                peer.sin_family = sa_family_t(AF_INET)
                peer.sin_port = port.bigEndian
                peer.sin_addr.s_addr = inet_addr("127.0.0.1")
                let connected = withUnsafePointer(to: &peer) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                    }
                }
                guard connected else {
                    let code = errno
                    Darwin.close(fd)
                    throw LoopbackRFBServer.Fault.system(code)
                }
                // Suspend the second binding, announced by encrypted AVC message one.
                if port == server.offeredUDPPort {
                    await withCheckedContinuation { continuation in
                        pending.withLock { $0 = (fd, continuation) }
                    }
                }
                return fd
            }, securityPolicy: .macAuthentication)
        try await transport.connect()
        try await waitUntil { pending.withLock { $0 != nil } }
        let (fd, resume) = try #require(pending.withLock { $0 })
        await transport.disconnect()
        resume.resume()
        try await waitUntil(budget: .milliseconds(500)) {
            fcntl(fd, F_GETFD) == -1 && errno == EBADF && server.closedCount == 1
        }
        #expect(!server.didReceiveMediaAnswer)
    }

    @Test func cancellationDuringEncryptedFirstPictureWaitClosesImmediately() async throws {
        let server = try LoopbackRFBServer(scripts: [.apple(), .apple(.silentStandard)])
        let (client, profile) = startupSession(server, standard: true)
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { !server.requestedUpdates.isEmpty && client.allowsSavedPasswordEntry }
        #expect(client.state == .connected && !client.isInputReady)
        let start = ContinuousClock.now
        client.disconnect()
        try await waitUntil(budget: .milliseconds(500)) { server.closedCount == 2 }
        #expect(start.duration(to: .now) < .milliseconds(500))
        try await Task.sleep(for: .milliseconds(200))
        #expect(client.state == .disconnected && client.termination == .user && client.diagnostics == nil)
    }

    private func startupSession(
        _ server: LoopbackRFBServer, standard: Bool, pictureBudget: Duration = .seconds(30),
        probeBudget: Duration? = nil, reconnectBudget: Duration = .seconds(9)
    ) -> (RootshellSessionClient, MacProfile) {
        var profile = MacProfile(name: "Loopback", username: "fixture")
        profile.tailscaleHost = "127.0.0.1"
        profile.tailscalePort = server.port
        profile.routePreference = .tailscaleOnly
        profile.performanceMode = standard ? .standard : .autoHighPerformance
        let routes = RouteOrchestrator(probe: { endpoint, deadline in
            try await RFBPreflightClient().probe(endpoint, deadline: probeBudget.map { .now + $0 } ?? deadline)
        })
        return (RootshellSessionClient(routes: routes, firstPictureTimeout: pictureBudget,
                                       reconnectTimeout: reconnectBudget), profile)
    }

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
        await keyboard.waitForIdle()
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

    @Test(arguments: [false, true])
    func directTapsRetargetBeforeTypingOnTheWire(encrypted: Bool) async throws {
        let server: LoopbackRFBServer
        let client: RootshellSessionClient
        var profile: MacProfile
        if encrypted {
            server = try LoopbackRFBServer(scripts: [.apple(), .apple(.scaledEncrypted)])
            (client, profile) = startupSession(server, standard: true)
            profile.displaySizingMode = .physical
        } else {
            (server, client, profile) = try configuredSession()
        }
        let canvas = RemoteCanvas(client: client)
        defer {
            canvas.detach()
            canvas.removeFromSuperview()
            client.disconnect()
        }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady && client.framebufferSize.width == (encrypted ? 2560 : 192) }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        canvas.frame.size = client.framebufferSize
        window.addSubview(canvas)
        canvas.configure(size: client.framebufferSize, mode: .directTouch, resetCounter: 0, allowsInput: true,
                         generation: client.attemptGeneration, fillsScreen: true, onInteraction: {})
        canvas.layoutIfNeeded()
        let keyboard = RemoteKeyboard(client: client)
        let a = CGPoint(x: 20, y: 16), b = CGPoint(x: 140, y: 64)
        // No wait between tapping a new field and typing the first character.
        for (point, text) in [(a, "a"), (b, "中"), (a, "b")] {
            canvas.finishTouch([.click(point, 1)])
            keyboard.commit(text)
        }
        await keyboard.waitForIdle()
        await client.flushInput()
        try await waitUntil { server.observedInputs.last == .key(false, 0x62) }
        let scale: UInt16 = encrypted ? 2 : 1
        let ax = 20 * scale, ay = 16 * scale, bx = 140 * scale, by = 64 * scale
        #expect(server.observedInputs == [
            .pointer(0, ax, ay), .pointer(1, ax, ay), .pointer(0, ax, ay), .key(true, 0x61), .key(false, 0x61),
            .pointer(0, bx, by), .pointer(1, bx, by), .pointer(0, bx, by), .key(true, 0x1004e2d), .key(false, 0x1004e2d),
            .pointer(0, ax, ay), .pointer(1, ax, ay), .pointer(0, ax, ay), .key(true, 0x62), .key(false, 0x62)
        ])
        #expect(server.frameTraffic.encryptedPointers == (encrypted ? 9 : 0))
    }

    @Test func touchDesktopShortcutsAndSelectedPinyinAreOrderedOnTheWire() async throws {
        let (server, client, profile) = try configuredSession()
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady }
        let keyboard = RemoteKeyboard(client: client)
        let index = await PinyinIndex.shared.value
        var composer = PinyinComposer()
        for letter in "nihao" { composer.append(letter) }
        keyboard.desktopShortcut(.controls)
        let candidate = try #require(index.candidates(for: composer.draft).first)
        let selected = composer.select(candidate)
        let text = try #require(selected)
        keyboard.desktopShortcut(.nextSpace)
        keyboard.desktopShortcut(.missionControl)
        keyboard.commit(text)
        await keyboard.waitForIdle()
        await client.flushInput()
        try await waitUntil { server.observedInputs.last == .key(false, 0x100597d) }
        #expect(server.observedInputs.filter { if case .key = $0 { true } else { false } } == [
            .key(true, 0xffe3), .key(true, 0xff53), .key(false, 0xff53), .key(false, 0xffe3),
            .key(true, 0xffe3), .key(true, 0xff52), .key(false, 0xff52), .key(false, 0xffe3),
            .key(true, 0x1004f60), .key(false, 0x1004f60), .key(true, 0x100597d), .key(false, 0x100597d)
        ])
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
        // The server first sends a 160 px frame, then resizes to 192 px.
        // Close only after the frame whose backdrop we assert is presented.
        try await waitUntil { client.snapshot?.width == 192 && client.framebufferSize.width == 192 }
        let connectedGeneration = client.attemptGeneration
        client.tapKey(0xff0d)
        try await waitUntil { client.attemptGeneration > connectedGeneration }
        #expect(client.state == .disconnected)
        #expect(client.framebufferLayer == nil)
        #expect(client.snapshot == nil)
        #expect(client.diagnostics == nil)
        try await waitUntil { client.disconnectedBackdrop != nil }
        #expect(client.disconnectedBackdrop?.width == 192)
        #expect(client.termination == .lost(.unreachable))
        #expect(server.observedInputs.last == .key(false, 0xff0d))
    }

    @Test func racingLoopbackRoutesCloseLoserBeforeAuthenticatingWinner() async throws {
        let banner = ProtocolVersion.v3_8.wireBytes()
        let slow = try LoopbackRFBServer(scripts: [.init(fragments: [banner], holdOffer: true)])
        let fast = try LoopbackRFBServer(scripts: [
            .init(fragments: [banner]), .init(fragments: [banner], servesDesktop: true)
        ])
        var profile = MacProfile(name: "Fixture", username: "fixture")
        profile.lanHost = "127.0.0.1"
        profile.lanPort = slow.port
        profile.tailscaleHost = "127.0.0.1"
        profile.tailscalePort = fast.port
        profile.performanceMode = .standard
        let client = RootshellSessionClient(routes: RouteOrchestrator(select: { _, _ in .none }))
        defer { client.disconnect() }
        var reads = 0
        try await client.connect(to: profile) { reads += 1; return "fixture" }
        try await waitUntil { slow.didClose && client.isInputReady }
        #expect(reads == 1)
        #expect(client.diagnostics?.endpoint.kind == .tailscale)
        #expect(slow.receivedVersions == [banner])
        #expect(fast.receivedVersions == [banner, banner])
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
        var preferences = client.preferences
        preferences.playRemoteAudio = true
        #expect(client.apply(preferences))
        client.pointer(CGPoint(x: 21, y: 30), mask: 1)
        client.key(0xffe1, down: true)
        #expect(client.setModes(performance: .standard, sizing: .physical))
        #expect(client.state == .reconnecting(toStandard: true))
        #expect(client.attemptGeneration > generation)
        #expect(client.framebufferLayer === layer)
        #expect(!client.setModes(performance: .autoHighPerformance, sizing: .matchClient))
        try await waitUntil {
            #expect(client.state == .reconnecting(toStandard: true) || client.state == .connected)
            return client.isInputReady && server.receivedVersions.count == 3
        }
        #expect(client.preferences.playRemoteAudio && client.audioState == .standard)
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
        try await waitUntil { client.state == .failed(.screenUpdateTimeout) }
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

    @Test func backgroundCancelsRetryAndPreservesBackdropAndViewportForNextConnection() async throws {
        let banner = [ProtocolVersion.v3_8.wireBytes()]
        let (server, client, profile) = try configuredSession(closeOnReturn: true, replacements: [
            .init(fragments: banner, holdOffer: true),
            .init(fragments: banner),
            .init(fragments: banner, servesDesktop: true, extendedDesktop: true)
        ])
        let run = RemoteSessionRun(request: profile, client: client, temporary: "fixture", usesSavedPassword: false,
                                   isSaved: { _ in false }, savedPassword: { _ in nil }, commit: { _, _ in false })
        defer { run.close() }
        run.pageAttached = true
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady }
        let viewport = CGSize(width: 700, height: 390)
        let target = try #require(MatchClientViewport.target(for: viewport))
        client.updateViewport(viewport, scene: nil)
        client.tapKey(0xff0d)
        try await waitUntil { client.disconnectedBackdrop != nil }
        let backdrop = try #require(client.disconnectedBackdrop)
        run.sessionDidChange()
        run.retry(.user)
        try await waitUntil { server.receivedVersions.count == 3 }
        client.setCanvasActive(false)
        run.setScene(.background)
        #expect(run.phase == .disconnected)
        #expect(client.termination == .superseded)
        #expect(client.disconnectedBackdrop === backdrop)
        client.setCanvasActive(true)
        run.setScene(.active)
        run.retry(.user)
        try await waitUntil { run.phase == .live && client.framebufferSize.width == 192 }
        client.confirmVisibleDesktop()
        let resize = LoopbackRFBServer.Input.resize(target.pixelWidth, target.pixelHeight)
        try await waitUntil { server.observedInputs.contains(resize) }
        #expect(client.disconnectedBackdrop == nil)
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

    private func waitUntil(budget: Duration = .seconds(6), sourceLocation: SourceLocation = #_sourceLocation,
                           _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + budget
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        try #require(condition(), sourceLocation: sourceLocation)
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

extension LoopbackRFBIntegrationTests {
    @Test func resizingLiveFramebufferDiscardsOldCursorPixels() async throws {
        let gate = DispatchSemaphore(value: 0)
        let replacement = LoopbackRFBServer.Script(fragments: [ProtocolVersion.v3_8.wireBytes()], servesDesktop: true,
                                                   cursorBeforeResize: (41, 25, gate))
        let (server, client, profile) = try configuredSession(replacements: [replacement])
        defer { gate.signal(); client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady && client.framebufferSize.width == 192 }
        try #require(client.setModes(performance: .standard, sizing: .physical))
        try await waitUntil { client.framebufferSize.width == 160 && client.remotePointer == CGPoint(x: 41, y: 25) }
        let generation = client.attemptGeneration
        gate.signal()
        try await waitUntil { client.framebufferSize.width == 192 && client.isInputReady }
        #expect(client.remotePointer == nil)
        #expect(client.attemptGeneration == generation && server.receivedVersions.count == 3)
    }

    @Test func repeatedSwitchKeepsPixelsUntilFirstReplacementAndReleasesResources() async throws {
        final class Retired {
            weak var client: RootshellSessionClient?
            weak var layer: CALayer?
            weak var canvas: RemoteCanvas?
            weak var peer: LoopbackRFBServer?
        }
        func exercise() async throws -> Retired {
            let gate = DispatchSemaphore(value: 0)
            let script = LoopbackRFBServer.Script(fragments: [ProtocolVersion.v3_8.wireBytes()], servesDesktop: true,
                                                  firstFrameGate: gate, cursorPosition: (41, 25))
            let (server, client, profile) = try configuredSession(replacements: [script])
            let canvas = RemoteCanvas(client: client)
            let retired = Retired()
            retired.peer = server
            retired.client = client
            retired.canvas = canvas
            defer {
                gate.signal()
                canvas.detach()
                client.disconnect()
            }
            try await client.connect(to: profile) { "fixture" }
            try await waitUntil { client.framebufferSize.width == 192 && client.snapshot?.width == 192 }
            canvas.frame.size = CGSize(width: 384, height: 192)
            canvas.configure(size: client.framebufferSize, mode: .trackpad, resetCounter: 0, allowsInput: true,
                             generation: client.attemptGeneration, onInteraction: {})
            canvas.layoutIfNeeded()
            let original = try #require(client.framebufferLayer)
            retired.layer = original
            let pixel = try #require(client.snapshot.flatMap { rgb($0, x: 20, y: 20) })
            try #require(client.setModes(performance: .standard, sizing: .physical))
            try await waitUntil { client.state == .connected && server.receivedVersions.count == 3 }
            canvas.configure(size: client.framebufferSize, mode: .trackpad, resetCounter: 0, allowsInput: false,
                             generation: client.attemptGeneration, onInteraction: {})
            #expect(!client.isInputReady)
            #expect(client.framebufferLayer === original)
            #expect(original.superlayer?.superlayer === canvas.layer)
            #expect(client.snapshot.flatMap { rgb($0, x: 20, y: 20) } == pixel)
            #expect(client.disconnectedBackdrop == nil)
            gate.signal()
            try await waitUntil { client.isInputReady && client.remotePointer == CGPoint(x: 41, y: 25) }
            #expect(client.framebufferLayer === original)
            return retired
        }
        let start = ContinuousClock.now
        var retired: [Retired] = []
        for _ in 0..<20 { retired.append(try await exercise()) }
        try await waitUntil {
            retired.allSatisfy { $0.client == nil && $0.layer == nil && $0.canvas == nil && $0.peer == nil }
        }
        print("Session switches=\(retired.count) released=\(retired.count * 4) elapsed=\(start.duration(to: .now))")
    }

    @Test func localHoverCoalescesAndReachesTCPAt120Hz() async throws {
        let (server, client, profile) = try configuredSession()
        let canvas = RemoteCanvas(client: client)
        defer {
            canvas.detach()
            canvas.removeFromSuperview()
            client.disconnect()
        }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.framebufferSize.width == 192 && client.isInputReady }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        canvas.frame.size = CGSize(width: 384, height: 192)
        window.addSubview(canvas)
        canvas.configure(size: client.framebufferSize, mode: .trackpad, resetCounter: 0, allowsInput: true,
                         generation: client.attemptGeneration, onInteraction: {})
        canvas.layoutIfNeeded()
        let cursor = try #require(canvas.layer.sublayers?.dropFirst().first)
        var starts: [UInt64] = []
        var local: [Double] = []
        let clock = ContinuousClock.now
        for i in 1...120 {
            let due = clock + .nanoseconds((i - 1) * 1_000_000_000 / 120)
            try await Task.sleep(until: due, tolerance: .microseconds(100), clock: .continuous)
            let start = DispatchTime.now().uptimeNanoseconds
            starts.append(start)
            canvas.updateHover(at: CGPoint(x: i * 2 - 1, y: 20), active: true)
            let target = CGPoint(x: i * 2, y: 20)
            canvas.updateHover(at: target, active: true)
            let position = cursor.position
            local.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            #expect(position == target)
            canvas.flushMotion()
        }
        await client.flushInput()
        try await waitUntil { server.receivedPointerTimes.count >= starts.count }
        let arrivals = server.receivedPointerTimes
        #expect(server.observedInputs == (1...120).map { .pointer(0, UInt16($0), 10) })
        let tcp = zip(starts, arrivals).map { (Double($1) - Double($0)) / 1e6 }.sorted()
        local.sort()
        let hz = 119e9 / Double(starts[119] - starts[0])
        print("Hover samples=240 hz=\(hz) writes=\(arrivals.count) local_ms=\(local[59]),\(local[113]) tcp_ms=\(tcp[59]),\(tcp[113])")
        #expect(local[113] < 1000.0 / 120)
        #expect(tcp[113] < 1000.0 / 60)
    }

    @Test func backgroundLossPreservesBackdropAndRetriesOnceOnActivation() async throws {
        let banner = [ProtocolVersion.v3_8.wireBytes()]
        let (server, client, profile) = try configuredSession(closeOnReturn: true, replacements: [
            .init(fragments: banner), .init(fragments: banner, servesDesktop: true)
        ])
        let run = RemoteSessionRun(request: profile, client: client, temporary: "fixture", usesSavedPassword: false,
                                   isSaved: { _ in false }, savedPassword: { _ in nil }, commit: { _, _ in false })
        defer { run.close() }
        run.pageAttached = true
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.framebufferSize.width == 192 && client.isInputReady }
        let generation = client.attemptGeneration
        client.setCanvasActive(false)
        run.setScene(.background)
        client.setCanvasActive(true)
        run.setScene(.active)
        #expect(client.isInputReady && client.attemptGeneration == generation && server.receivedVersions.count == 2)
        client.tapKey(0xff0d)
        client.setCanvasActive(false)
        run.setScene(.background)
        try await waitUntil { client.state == .disconnected && client.disconnectedBackdrop != nil }
        client.setCanvasActive(true)
        run.setScene(.active)
        #expect(run.phase == .dialing)
        #expect(client.disconnectedBackdrop != nil)
        try await waitUntil { run.phase == .live && client.isInputReady }
        #expect(server.receivedVersions.count == 4)
        #expect(client.disconnectedBackdrop == nil && run.issue == nil)
    }
}

extension LoopbackRFBIntegrationTests {
    @Test func drainsOrderedUDPKeyframeBurst() async throws {
        let receiver = socket(AF_INET, SOCK_DGRAM, 0)
        try #require(receiver >= 0)
        let channel = PosixUDPChannel(adoptingConnectedDescriptor: receiver, label: "loopback")
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            await channel.close()
        }
        defer { timeout.cancel(); Task { await channel.close() } }
        var destination = sockaddr_in()
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &destination) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(receiver, $0, length) == 0 && getsockname(receiver, $0, &length) == 0
            }
        }
        try #require(bound)
        func size() -> Int32 {
            var bytes: Int32 = 0
            var count = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(receiver, SOL_SOCKET, SO_RCVBUF, &bytes, &count)
            return bytes
        }
        let original = size()
        try await channel.start()
        let actual = size()
        #expect(actual >= original)
        let sender = socket(AF_INET, SOCK_DGRAM, 0)
        try #require(sender >= 0)
        defer { Darwin.close(sender) }
        let connected = withUnsafePointer(to: &destination) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(sender, $0, length) }
        }
        try #require(connected == 0)
        let count = 1024
        let start = ContinuousClock.now
        var bytes = [UInt8](repeating: 0, count: 1200)
        for id in 0..<count {
            bytes[0] = UInt8(id >> 8)
            bytes[1] = UInt8(truncatingIfNeeded: id)
            let sent = bytes.withUnsafeBytes { Darwin.send(sender, $0.baseAddress, $0.count, 0) }
            guard sent == bytes.count else { throw LoopbackRFBServer.Fault.system(errno) }
        }
        var ids: [Int] = []
        while ids.count < count {
            let batch = try await channel.receiveDatagramBatch()
            ids += batch.map { Int($0.data[0]) * 256 + Int($0.data[1]) }
        }
        #expect(ids == Array(0..<count))
        print("UDP SO_RCVBUF=\(original)->\(actual) packets=\(ids.count) size=1200 elapsed=\(start.duration(to: .now))")
        await channel.close()
    }
}

extension LoopbackRFBIntegrationTests {
    @Test func standardAppliesAutomaticAndManualBandwidthToEncryptedSubscriptions() async throws {
        let server = try LoopbackRFBServer(scripts: [.apple()] + Array(repeating: .apple(.dct), count: 5))
        let (client, profile) = startupSession(server, standard: true)
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady && server.autoUpdateCount == 1 }
        for preference in [BandwidthPreference.full, .constrained, .full, .auto] {
            let previous = server.authenticationCount
            var next = client.preferences
            next.bandwidthPreference = preference
            try #require(client.apply(next))
            // The wire can be ready one main-actor turn before the presentation
            // observer publishes the active media status for the new connection.
            try await waitUntil {
                client.isInputReady && server.autoUpdateCount == previous + 1 && client.mediaStatus.active != nil
            }
            #expect(client.mediaStatus.active == (preference == .full ? .full : .constrained))
            #expect(server.advertisedEncodings.last?.contains(preference == .full ? -23 : -27) == true)
        }
        #expect(server.clientInits == Array(repeating: 0x81, count: 5))
        #expect(server.frameTraffic.intervals == [60, 20, 60, 20, 60])
        #expect(server.frameTraffic.competingRequests == 0)
        #expect(server.requestedUpdates == Array(repeating: false, count: 10))
    }

    @Test func encryptedRelaySeedsRotatedVirtualDisplayOnceDuringStreaming() async throws {
        let server = try LoopbackRFBServer(scripts: [.relay(), .relay(.streaming)])
        let (client, profile) = startupSession(server, standard: true)
        defer { client.disconnect() }
        client.updateViewport(CGSize(width: 1210, height: 762), scene: nil)
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady && server.frameTraffic.pushed > 0 }
        #expect(client.diagnostics?.securityType == 33 && server.clientInits == [0x81])
        #expect(server.frameTraffic.intervals == [60] && server.frameTraffic.pushed < 32)
        #expect(client.framebufferSize == CGSize(width: 1208, height: 760))
        #expect(server.requestedUpdates == [false, false, false])

        // Keep the portrait viewport at the phone's minimum workspace width.
        client.updateViewport(CGSize(width: 1024, height: 1280), scene: nil)
        try await verifyResizeSeed(client, server, width: 1024, height: 1280, oldHeight: 760)
        try await waitUntil { server.frameTraffic.pushed == 32 }
        #expect(server.frameTraffic.modes == [[1208, 760, 1208, 760], [1024, 1280, 1024, 1280]])
        #expect(server.requestedUpdates == [false, false, false, false])
        #expect(server.frameTraffic.competingRequests == 0)
    }

    @Test func encryptedRelaySeedsPhysicalDisplayInfoOnceDespiteRepeatedGeometry() async throws {
        let server = try LoopbackRFBServer(scripts: [.relay(), .relay(.physicalResize)])
        let (client, profile) = startupSession(server, standard: true)
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await verifyResizeSeed(client, server, width: 192, height: 128, oldHeight: 96)
        #expect(server.frameTraffic.modes.isEmpty)
        #expect(server.requestedUpdates == [false, false, false])
    }

    private func verifyResizeSeed(_ client: RootshellSessionClient, _ server: LoopbackRFBServer,
                                  width: Int, height: Int, oldHeight: Int) async throws {
        try await waitUntil { !server.frameTraffic.resizeSeeds.isEmpty }
        try await waitUntil {
            client.isInputReady && client.framebufferSize == CGSize(width: width, height: height)
                && client.snapshot?.height == height
        }
        // Wait for an encrypted cursor round trip past the base and refinement.
        let point = CGPoint(x: 88, y: 72)
        client.pointer(point, mask: 0)
        try await waitUntil { client.remotePointer == point }
        let image = try #require(client.snapshot)
        try #require(image.width == width && image.height == height)
        let rows = height - oldHeight
        let strip = try #require(image.cropping(to: CGRect(x: 0, y: oldHeight, width: width, height: rows)))
        let gray = try #require(CGContext(data: nil, width: width, height: rows, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue))
        let bounds = CGRect(x: 0, y: 0, width: width, height: rows)
        gray.setFillColor(gray: 0, alpha: 1)
        gray.fill(bounds)
        gray.draw(strip, in: bounds)
        let pixels = try #require(gray.data).assumingMemoryBound(to: UInt8.self)
        let hasBlackPixels = withExtendedLifetime(gray) {
            UnsafeBufferPointer(start: pixels, count: gray.bytesPerRow * rows).contains(0)
        }
        #expect(!hasBlackPixels)
        let left = try #require(rgb(image, x: width - 8, y: height - 1)?.first)
        let right = try #require(rgb(image, x: width - 1, y: height - 1)?.first)
        #expect(Int(left) - Int(right) > 12)
        let traffic = server.frameTraffic
        #expect(traffic.intervals == [60, 60])
        #expect(traffic.resizeSeeds == [.resize(UInt16(width), UInt16(height))])
        #expect(traffic.competingRequests == 0)
        print("DCT resize \(width)x\(height) seeds=\(traffic.resizeSeeds.count) competing=\(traffic.competingRequests) refined=\(left)/\(right)")
    }

    @Test func encryptedRelayFallsBackAndResizesBeforePixels() async throws {
        let server = try LoopbackRFBServer(scripts: [
            .relay(), .relay(.blackholeMedia), .relay(.streaming, ignoreRelease: true), .relay(.streaming),
            .relay(), .relay(.streaming), .relay(.blackholeMedia)
        ])
        // The fixture withholds the first release confirmation for 4 s.
        // A 3 s greeting budget would expire if retirement consumed it.
        let (client, profile) = startupSession(server, standard: false, reconnectBudget: .seconds(3))
        defer { client.disconnect() }
        let viewport = CGSize(width: 1210, height: 762)
        client.updateViewport(viewport, scene: nil)
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { server.didReceiveMediaAnswer }
        let answer = try #require(server.frameTraffic.answers.first)
        let startup = try #require(await client.diagnosticSnapshot()?.statistics?.transport)
        let started = try #require(startup.udpProbeStarted)
        #expect(!startup.receivedMediaDatagram)
        try await waitUntil { client.state == .reconnecting(toStandard: true) }
        let now = ContinuousClock.now
        let trigger = answer.duration(to: now)
        let probe = started.duration(to: now)
        try await waitUntil(budget: .seconds(9)) { client.isInputReady && client.presentation.path == .standard }
        let first = answer.duration(to: .now)
        let standard = answer.duration(to: try #require(server.frameTraffic.standardInit))
        #expect(probe >= .milliseconds(3500) && probe <= .milliseconds(4000))
        #expect(standard > trigger && first > standard && first < .seconds(10))
        #expect(client.diagnostics?.securityType == 33 && client.allowsSavedPasswordEntry)
        #expect(server.clientInits == [0xc1, 0x81] && server.authenticationCount == 2)
        #expect(server.advertisedEncodings.first?.contains(1010) == true)
        #expect(server.advertisedEncodings.last?.contains(-27) == true)
        #expect(server.advertisedEncodings.last?.contains(1010) == false)
        #expect(server.frameTraffic.selected == [42])
        #expect(server.frameTraffic.modes == [[1208, 760, 1208, 760]])
        #expect(client.framebufferSize == CGSize(width: 1208, height: 760))
        #expect(server.requestedUpdates == [false, false, false])
        try await waitUntil { client.mediaStatus.udpUnreachable }
        let generation = client.attemptGeneration
        var latency = [Duration]()
        for x in 100...103 {
            let point = CGPoint(x: x, y: 100)
            let start = ContinuousClock.now
            client.pointer(point, mask: 0)
            try await waitUntil { client.remotePointer == point }
            latency.append(start.duration(to: .now))
        }
        try await waitUntil { server.frameTraffic.pushed == 32 }
        try await Task.sleep(for: .milliseconds(450))
        let traffic = server.frameTraffic
        let stats = try #require(await client.diagnosticSnapshot()?.statistics?.transport)
        print("DCT relay trigger=\(trigger) probe=\(probe) standard=\(standard) picture=\(first) rtt=\(latency) windows=\(stats.peakOutstandingUpdates)/\(stats.peakOutstandingBytes) stream=\(stats.peakStreamUpdates) direct=\(stats.directUpdates) intervals=\(traffic.intervals) modes=\(traffic.modes) competing=\(traffic.competingRequests)")
        #expect(latency.allSatisfy { $0 >= .milliseconds(390) && $0 < .milliseconds(850) })
        #expect(traffic.intervals == [60])
        #expect(traffic.competingRequests == 0)
        #expect((1...2).contains(stats.peakOutstandingUpdates))
        #expect((20_000...524_288).contains(stats.peakOutstandingBytes))
        #expect(stats.outstandingUpdates == 0 && stats.outstandingBytes == 0)
        #expect(stats.peakStreamUpdates <= 1 && stats.directUpdates >= 32)
        #expect(stats.encodingUsage.first { $0.encoding == .appleMultiVariantScreenshare }?.rectangles == 34)
        #expect(client.mediaStatus.active == .constrained)
        client.tapKey(0x20)
        try await waitUntil { client.reportsLoginWindow == true }
        client.updateViewport(CGSize(width: 1104, height: 704), scene: nil)
        client.confirmVisibleDesktop()
        try await Task.sleep(for: .milliseconds(500))
        #expect(server.frameTraffic.modes.count == 1)
        client.tapKey(0xff0d)
        try await waitUntil { client.reportsLoginWindow == false }
        try await waitUntil { client.framebufferSize == CGSize(width: 1104, height: 704) }
        try await waitUntil { server.frameTraffic.resizeSeeds == [.resize(1104, 704)] }
        #expect(client.lockSignal.state == .checkingDesktop)
        #expect(server.frameTraffic.modes.last == [1104, 704, 1104, 704])
        client.confirmVisibleDesktop()
        #expect(client.attemptGeneration == generation && server.authenticationCount == 2)
        #expect(client.presentation.path == .standard)
        var full = client.preferences
        full.bandwidthPreference = .full
        let switchStart = ContinuousClock.now
        try #require(client.apply(full))
        try await waitUntil(budget: .seconds(14)) {
            client.isInputReady && client.framebufferSize == CGSize(width: 2208, height: 1408)
                && server.frameTraffic.intervals.last == 20
        }
        let change = switchStart.duration(to: .now)
        #expect(change >= .seconds(4) && server.frameTraffic.releases == 1)
        #expect(server.frameTraffic.modes.last == [2208, 1408, 1104, 704])
        #expect(server.advertisedEncodings.last?.contains(-23) == true)
        #expect(client.mediaStatus.active == .full)
        client.disconnect()
        client.updateViewport(viewport, scene: nil)
        let redial = ContinuousClock.now
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady }
        let ready = redial.duration(to: .now)
        #expect(client.framebufferSize == CGSize(width: 1208, height: 760))
        #expect(server.clientInits == [0xc1, 0x81, 0x81, 0x81])
        #expect(server.advertisedEncodings.dropFirst().allSatisfy { !$0.contains(1010) })
        #expect(server.frameTraffic.answers.count == 1 && server.frameTraffic.competingRequests == 0)
        try #require(client.retryHighPerformance())
        try await waitUntil { server.frameTraffic.answers.count == 2 }
        #expect(server.clientInits == [0xc1, 0x81, 0x81, 0x81, 0xc1])
        #expect(server.frameTraffic.releases == 3)
        print("DCT recovery switch=\(change) redial=\(ready) inits=\(server.clientInits) answers=\(server.frameTraffic.answers.count) releases=\(server.frameTraffic.releases) intervals=\(server.frameTraffic.intervals)")
    }
}

extension LoopbackRFBIntegrationTests {
    @Test func authenticatedSenderReportSuppressesFastFallbackOnEncryptedRelay() async throws {
        let server = try LoopbackRFBServer(scripts: [.relay(), .relay(.senderReport)])
        let (client, profile) = startupSession(server, standard: false)
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { server.didReceiveMediaAnswer }
        try await Task.sleep(for: .milliseconds(3600))
        let stats = try #require(await client.diagnosticSnapshot()?.statistics?.transport)
        let elapsed = try #require(stats.udpProbeStarted).duration(to: .now)
        #expect(stats.receivedMediaDatagram && stats.isHighPerformanceMode && elapsed > .milliseconds(3500))
        #expect(client.state == .connected && server.clientInits == [0xc1])
        print("DCT UDP datagram=\(stats.receivedMediaDatagram) elapsed=\(elapsed) inits=\(server.clientInits)")
    }

    @Test func encryptedRelayBoundsCreditWhileConsumptionIsPaused() async throws {
        let server = try LoopbackRFBServer(scripts: [.relay(.pressure)])
        let transport = TransportSession(
            host: "127.0.0.1", port: server.port, password: "fixture", username: "fixture",
            preferredEncodings: [.appleMultiVariantScreenshare, .mediaStreamOffer, .raw],
            appleMediaBandwidthProfile: .constrained, securityPolicy: .macAuthentication)
        defer { Task { await transport.disconnect() } }
        // Metadata, tables and the full reference go through the ordered
        // event stream. Withhold all subsequent direct decoder completions.
        await transport.setFramebufferUpdateSink { batch in
            guard let rect = batch.first?.0 else { return false }
            return rect.encoding == .appleMultiVariantScreenshare && (1..<5120).contains(rect.width)
        }
        let consumer = Task {
            for await event in transport.events {
                if case .framebufferUpdate = event { try await transport.finishFramebufferUpdate() }
            }
        }
        defer { consumer.cancel() }
        try await transport.connect()
        try await waitUntil { server.frameTraffic.pushed == 32 }
        let held = await transport.statisticsSnapshot()
        let band = LoopbackRFBServer.dctFrame(width: 512, height: 288, patterned: true).count - 16
        #expect(held.outstandingUpdates == 2 && held.directUpdates == 2 && held.outstandingBytes == 2 * band)
        #expect(held.peakOutstandingUpdates == 2 && held.peakOutstandingBytes == 2 * band)
        #expect(server.clientInits == [0x81] && server.frameTraffic.intervals == [60])
        for _ in 0..<32 {
            try await waitForOutstanding(transport)
            try await transport.finishDirectFramebufferUpdate()
        }
        let large = LoopbackRFBServer.dctFrame(width: 1600, height: 1200, patterned: true).count - 16
        let reference = LoopbackRFBServer.dctFrame(width: 2560, height: 1600, patterned: true).count - 16
        for bytes in [large, large, reference] {
            try await waitForOutstanding(transport)
            // At 4 Mbps even the next 576 kB payload fits in this pause.
            try await Task.sleep(for: .milliseconds(1350))
            let stats = await transport.statisticsSnapshot()
            #expect(stats.outstandingUpdates == 1 && stats.outstandingBytes == bytes)
            #expect(stats.peakOutstandingBytes == bytes)
            try await transport.finishDirectFramebufferUpdate()
        }
        try await waitForOutstanding(transport)
        try await transport.finishDirectFramebufferUpdate()
        let drained = await transport.statisticsSnapshot()
        #expect(drained.directUpdates == 36 && drained.outstandingUpdates == 0 && drained.outstandingBytes == 0)
        #expect(server.frameTraffic.competingRequests == 0)
        print("DCT paused count=\(held.peakOutstandingUpdates) bytes=\(held.peakOutstandingBytes) pair=\(large) exclusive=\(reference) direct=\(drained.directUpdates) remaining=\(drained.outstandingBytes)")
    }

    private func waitForOutstanding(_ transport: TransportSession) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while await transport.statisticsSnapshot().outstandingUpdates == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await transport.statisticsSnapshot().outstandingUpdates > 0)
    }
}

extension LoopbackRFBIntegrationTests {
    @Test(arguments: [false, true])
    func scaledPhysicalDesktop(encrypted: Bool) async throws {
        let server = try LoopbackRFBServer(scripts: [.apple(), .apple(encrypted ? .scaledEncrypted : .scaled)])
        var (client, profile) = startupSession(server, standard: true)
        profile.displaySizingMode = .physical
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady && client.presentation.scale == 0.5 }
        #expect(client.framebufferSize == CGSize(width: 2560, height: 1440))
        #expect(client.diagnostics?.securityType == 33 && client.allowsSavedPasswordEntry)
        #expect(server.frameTraffic.scales == [0.5])
        #expect(server.frameTraffic.intervals == [60])
        let points: [(CGFloat, CGFloat, UInt16, UInt16)] = [
            (1280, 720, 2560, 1440), (0, 0, 0, 0), (2559.5, 0, 5119, 0),
            (0, 1439.5, 0, 2879), (2560, 1440, 5119, 2879), (12.35, 20.74, 25, 41)
        ]
        for (u, v, x, y) in points {
            let point = CGPoint(x: u, y: v)
            client.pointer(point, mask: 1)
            client.pointer(point, mask: 0)
            try await waitUntil { client.remotePointer == CGPoint(x: Int(x / 2), y: Int(y / 2)) }
            #expect(server.observedInputs.contains(.pointer(1, x, y)))
            #expect(client.presentation.echo(point) == client.remotePointer)
        }
        #expect(server.frameTraffic.encryptedPointers == (encrypted ? points.count * 2 : 0))
        client.scroll(at: .zero, delta: CGPoint(x: 0, y: 17), phase: .began, momentum: .none, movePointer: false)
        try await waitUntil { server.frameTraffic.scroll.first == 17 }
        let generation = client.attemptGeneration
        client.pointer(CGPoint(x: 20, y: 30), mask: 1)
        var full = client.preferences
        full.bandwidthPreference = .full
        try #require(client.apply(full))
        #expect(!client.isInputReady)
        client.pointer(CGPoint(x: 300, y: 400), mask: 1)
        try await waitUntil { client.isInputReady && client.framebufferSize.width == 5120 }
        #expect(client.attemptGeneration > generation && client.presentation.scale == 1)
        #expect(server.observedInputs.suffix(2) == [.pointer(1, 40, 60), .pointer(0, 40, 60)])
        #expect(client.remotePointer == nil)
        #expect(server.frameTraffic.scales == [0.5, 1])
        #expect(server.frameTraffic.regions == [.resize(2560, 1440), .resize(5120, 2880)])
        #expect(server.frameTraffic.intervals == [60, 20] && server.frameTraffic.competingRequests == 0)
        #expect(server.clientInits == [0x81])
        #expect(client.snapshot?.width == 5120)
        client.pointer(CGPoint(x: 5119, y: 2879), mask: 0)
        try await waitUntil { client.remotePointer == CGPoint(x: 5119, y: 2879) }
    }

    @Test func rejectedScaleRestoresNative() async throws {
        var script = LoopbackRFBServer.Script.apple(.scaled)
        script.rejectHalf = true
        let server = try LoopbackRFBServer(scripts: [.apple(), script])
        var (client, profile) = startupSession(server, standard: true)
        profile.displaySizingMode = .physical
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady }
        #expect(client.framebufferSize == CGSize(width: 5120, height: 2880))
        #expect(server.frameTraffic.scales == [0.5, 1])
    }

    private func enterPasswordOverlay() throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 512, height: 160), format: format).image { context in
            UIColor.darkGray.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 512, height: 160))
            let text: NSString = "Enter Password"
            let attributes: [NSAttributedString.Key: Any] = [.foregroundColor: UIColor.white, .font: UIFont.systemFont(ofSize: 26)]
            let bounds = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: 256 - bounds.width / 2, y: 80 - bounds.height / 2), withAttributes: attributes)
        }
        let cg = try #require(image.cgImage)
        let context = try #require(CGContext(data: nil, width: 512, height: 160, bitsPerComponent: 8, bytesPerRow: 2048,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: 512, height: 160))
        return Data([4, 0, 4, 176, 2, 0, 0, 160, 0, 0, 0, 0])
            + Data(bytes: try #require(context.data), count: 2048 * 160)
    }

    @Test func scaledLockUsesVisionAndEncryptedPointer() async throws {
        // Real BGRA overlay in the same framebuffer update as the DCT reference.
        var script = LoopbackRFBServer.Script.apple(.scaledEncrypted)
        script.lockOverlay = try enterPasswordOverlay()
        let server = try LoopbackRFBServer(scripts: [.apple(), script])
        let (client, profile) = startupSession(server, standard: true)
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady && client.lockSignal.state == .locked }
        #expect(client.presentation.scale == 0.5 && server.frameTraffic.modes.isEmpty)
        let observed = try #require(await client.inspectUnlockTarget())
        let x = UInt16((observed.point.x * 2).rounded()), y = UInt16((observed.point.y * 2).rounded())
        #expect(abs(Int(x) - 2560) <= 12 && abs(Int(y) - 2560) <= 12)
        try await UnlockSequencer().unlock("x", on: client, isActive: { true }, phase: { _ in })
        try await waitUntil { server.observedInputs.contains(.key(false, 0xff0d)) }
        #expect(server.observedInputs.filter { $0 == .pointer(1, x, y) }.count == 1)
        #expect(server.frameTraffic.encryptedPointers >= 2 && client.lockSignal.isLocked)
    }

    @Test func appleVisualLockDoesNotAutoUpgradeOnConfirm() async throws {
        var script = LoopbackRFBServer.Script.apple(.scaledEncrypted)
        script.lockOverlay = try enterPasswordOverlay()
        script.reportsLockOverlay = false
        let server = try LoopbackRFBServer(scripts: [.apple(), script])
        var (client, profile) = startupSession(server, standard: true)
        profile.displaySizingMode = .physical
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil(budget: .seconds(10)) { client.isInputReady && client.lockSignal.state == .locked }
        #expect(client.reportsLoginWindow != true && client.lockSignal.visualPrompt)
        let generation = client.attemptGeneration
        var auto = client.preferences
        auto.performanceMode = .autoHighPerformance
        #expect(client.apply(auto))
        // Both confirmations must stay on Standard without dropping the session,
        // so clearUnlockUpgrade() prevents an upgrade on a subsequent check.
        client.confirmVisibleDesktop()
        client.confirmVisibleDesktop()
        try await Task.sleep(for: .milliseconds(250))
        #expect(client.state == .connected && client.presentation.path == .standard)
        #expect(client.attemptGeneration == generation && server.authenticationCount == 1)
    }
}

extension LoopbackRFBIntegrationTests {
    @Test func realDCTMotionRenewsOnlyTypeNine() async throws {
        var script = LoopbackRFBServer.Script.apple(.scaled)
        script.echoesDCT = true
        let server = try LoopbackRFBServer(scripts: [.apple(), script])
        var (client, profile) = startupSession(server, standard: true)
        profile.displaySizingMode = .physical
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady }
        for x in 0..<65 {
            client.pointer(CGPoint(x: x, y: 100), mask: 0)
            try await Task.sleep(for: .milliseconds(45))
        }
        try await waitUntil { server.frameTraffic.intervals.last == 60 }
        let traffic = server.frameTraffic
        #expect(traffic.intervals.prefix(2) == [60, 33])
        #expect(traffic.regions.count == 1 && traffic.competingRequests == 0)
        print("DCT motion subscriptions=\(traffic.intervals) references=\(traffic.regions.count)")
    }

    @Test(arguments: [true, false])
    func interruptedDualProbeDoesNotPoisonRoute(pathChanged: Bool) async throws {
        let server = try LoopbackRFBServer(scripts: [.apple(), .apple(.blackholeMedia), .apple(.tiled)])
        let (_, profile) = startupSession(server, standard: false)
        let path = TestProbePath()
        let client = RootshellSessionClient(routes: RouteOrchestrator(path: { path.current }))
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { server.didReceiveMediaAnswer }
        if pathChanged {
            path.current.revision += 1
        } else {
            client.setCanvasActive(false)
            client.setCanvasActive(true)
        }
        try await waitUntil { client.isInputReady }
        client.confirmVisibleDesktop()
        #expect(client.presentation.path == .standard && !client.mediaStatus.udpUnreachable)
    }
}

@MainActor private final class TestProbePath {
    var current = PathSnapshot(status: .satisfied, wifi: true, revision: 1)
}

extension LoopbackRFBIntegrationTests {
    @Test func displayInfo2KeepsTransportAndPhysicalBoundsSeparate() throws {
        let layout = LoopbackRFBServer.displays([(17, 3024, 1964), (22, 5120, 2880)], scale: 0.5)
        let screens = appleDisplayInfo2Records(layout.dropFirst(16))
        try #require(screens.count == 2)
        #expect(screens[1].scaleFactor == 0.5 && screens[1].originX == 1512 && screens[1].desktopOriginX == 3024)
        #expect(screens[1].width == 2560 && screens[1].height == 1440)
        #expect(screens[1].desktopWidth == 5120 && screens[1].desktopHeight == 2880)
        for invalid in [0.0, -1, 2, .infinity, .nan, .leastNonzeroMagnitude] {
            var payload = Data(layout.dropFirst(16))
            withUnsafeBytes(of: invalid.bitPattern.bigEndian) { payload.replaceSubrange(30..<38, with: $0) }
            #expect(appleDisplayInfo2Records(payload).first?.scaleFactor == 1)
        }
    }

    /// Read every BGRA pixel from the actual presentation IOSurface. Each
    /// group of eight pixels encodes a byte of the scanline/column pattern.
    @discardableResult
    private func verifyDCTSurface(_ client: RootshellSessionClient, width: Int, height: Int) throws -> IOSurfaceID {
        let buffer = try #require(client.displayedBuffer)
        let surface = try #require(CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue())
        try #require(IOSurfaceGetWidth(surface) == width && IOSurfaceGetHeight(surface) == height)
        try #require(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA)
        try #require(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let address = try #require(CVPixelBufferGetBaseAddress(buffer))
        let pitch = CVPixelBufferGetBytesPerRow(buffer)
        // Build one full period independently of the tile traversal order.
        let period: [UInt32] = (0..<(256 * 8)).map { offset in
            (offset / 8) & (128 >> (offset % 8)) == 0 ? 0xff00_0000 : UInt32.max
        }
        var badGroups = 0
        period.withUnsafeBufferPointer { lookup in
            for y in 0..<height {
                let row = address.advanced(by: pitch * y)
                for column in 0..<(width / 8) {
                    let index = (85 + y * 13 + column * 37) & 255
                    if memcmp(row.advanced(by: column * 32), lookup.baseAddress! + index * 8, 32) != 0 {
                        badGroups += 1
                    }
                }
            }
        }
        print("DCT IOSurface \(width)x\(height) pitch=\(pitch) pixels=\(width * height) mismatchedGroups=\(badGroups)")
        #expect(badGroups == 0)
        return IOSurfaceGetID(surface)
    }

    @Test(arguments: [false, true])
    func encryptedClamshellRetainsCompleteSurface(locked: Bool) async throws {
        let lid = DispatchSemaphore(value: 0), bottom = DispatchSemaphore(value: 0)
        var script = LoopbackRFBServer.Script.apple(locked ? .lockedPhysical : .clamshell)
        script.secondBandGate = bottom
        if !locked { script.lidGate = lid }
        let server = try LoopbackRFBServer(scripts: [.apple(), script])
        var (client, profile) = startupSession(server, standard: true)
        profile.bandwidthPreference = .full
        profile.displaySizingMode = locked ? .matchClient : .physical
        defer { lid.signal(); bottom.signal(); client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady && client.framebufferSize == CGSize(width: 3024, height: 1964) }
        #expect(server.frameTraffic.selected == [42])
        #expect(server.frameTraffic.regions == [.resize(3024, 1964)])
        let prior = try verifyDCTSurface(client, width: 3024, height: 1964)
        if locked {
            client.updateViewport(CGSize(width: 1024, height: 720), scene: nil)
        } else {
            lid.signal()
        }
        // The cursor follows the first encrypted band. Keep the second
        // withheld across multiple presentation intervals.
        try await waitUntil { client.remotePointer == CGPoint(x: 137, y: 42) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try verifyDCTSurface(client, width: 3024, height: 1964) == prior)
        #expect(client.reportsLoginWindow == locked)
        #expect(server.frameTraffic.modes.count == (locked ? 1 : 0))
        #expect(server.frameTraffic.selected == (locked ? [42, 77] : [42]))
        bottom.signal()
        try await waitUntil { client.displayedBuffer.map(CVPixelBufferGetWidth) == 5120 }
        try verifyDCTSurface(client, width: 5120, height: 2880)
        #expect(client.framebufferSize == CGSize(width: 5120, height: 2880))
        #expect(client.desktopRegions.first?.size == CGSize(width: 5120, height: 2880))
        #expect(server.frameTraffic.resizeSeeds == [.resize(5120, 2880)])
        #expect(server.frameTraffic.intervals == [20, 20] && server.frameTraffic.competingRequests == 0)
        #expect(server.clientInits == [0x81] && client.allowsSavedPasswordEntry)
    }

    @Test func encryptedHalfScaleHotplugThenFull() async throws {
        let lid = DispatchSemaphore(value: 0)
        var script = LoopbackRFBServer.Script.apple(.scaledEncrypted)
        script.lidGate = lid
        let server = try LoopbackRFBServer(scripts: [.apple(), script])
        var (client, profile) = startupSession(server, standard: true)
        profile.displaySizingMode = .physical
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        for (width, height, scale) in [(5120, 2880, 0.5), (3024, 1964, 0.5), (3024, 1964, 1.0)] {
            let w = Int(Double(width) * scale), h = Int(Double(height) * scale)
            try await waitUntil {
                client.isInputReady && client.presentation.scale == scale &&
                    client.framebufferSize == CGSize(width: w, height: h)
            }
            #expect(client.desktopRegions == [CGRect(x: 0, y: 0, width: width, height: height)])
            try verifyDCTSurface(client, width: w, height: h)
            for (x, y) in [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1), (width / 2, height / 2)] {
                let point = CGPoint(x: Double(x) * scale, y: Double(y) * scale)
                client.pointer(point, mask: 1)
                client.pointer(point, mask: 0)
                try await waitUntil { client.remotePointer == CGPoint(x: floor(point.x), y: floor(point.y)) }
                #expect(server.observedInputs.suffix(2) == [.pointer(1, UInt16(x), UInt16(y)), .pointer(0, UInt16(x), UInt16(y))])
            }
            if width == 5120 {
                lid.signal()
            } else if scale == 0.5 {
                var full = client.preferences
                full.bandwidthPreference = .full
                try #require(client.apply(full))
                #expect(!client.isInputReady)
            }
        }
        let traffic = server.frameTraffic
        #expect(traffic.scales == [0.5, 1] && traffic.encryptedPointers == 30)
        #expect(traffic.regions == [.resize(2560, 1440), .resize(1512, 982), .resize(3024, 1964)])
        #expect(traffic.intervals == [60, 60, 20] && traffic.competingRequests == 0)
        #expect(server.clientInits == [0x81])
    }

    @Test func fullscreenWithoutMenuBarAutomaticallyCachesSilence() async throws {
        let server = try LoopbackRFBServer(scripts: [.apple(), .apple(.blackholeMedia), .apple(.fullscreen),
                                                    .apple(), .apple(.fullscreen)])
        var (client, profile) = startupSession(server, standard: false)
        profile.displaySizingMode = .physical
        defer { client.disconnect() }
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil(budget: .seconds(10)) { client.isInputReady && client.mediaStatus.udpUnreachable }
        let probe = try #require(server.frameTraffic.answers.first).duration(to: try #require(server.frameTraffic.standardInit))
        #expect(probe >= .milliseconds(3500))
        #expect(server.frameTraffic.modes.isEmpty && client.reportsLoginWindow == false)
        #expect(server.clientInits == [0xc1, 0x81])
        client.disconnect()
        try await client.connect(to: profile) { "fixture" }
        try await waitUntil { client.isInputReady }
        #expect(client.mediaStatus.udpUnreachable && server.clientInits == [0xc1, 0x81, 0x81])
        print("Fullscreen UDP silence to Standard=\(probe) inits=\(server.clientInits)")
    }
}
