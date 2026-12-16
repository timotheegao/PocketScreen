import Foundation
import Network
import RFBProtocol
import Testing
@testable import PocketScreen

@MainActor
struct RoutePlannerTests {
    private let service = BonjourServiceIdentity(name: "Mac", type: "_rfb._tcp", domain: "local.")
    private let lan = RouteEndpoint(kind: .lan, host: "studio.local", port: 5902)
    private let tailnet = RouteEndpoint(kind: .tailscale, host: "studio.tailnet.invalid", port: 5903)
    private let offer = RFBSecurityOffer(version: .apple, types: [.macAuthentication])

    private var profile: MacProfile {
        var profile = MacProfile(name: "Studio", username: "studio")
        profile.bonjourService = service
        profile.lanHost = lan.host
        profile.lanPort = lan.port
        profile.tailscaleHost = tailnet.host
        profile.tailscalePort = tailnet.port
        return profile
    }

    @Test func routeOrderingAndPreference() {
        let planner = RoutePlanner()
        var profile = profile
        #expect(planner.candidates(for: profile) == [.bonjour(service), .address(lan), .address(tailnet)])
        profile.routePreference = .lanOnly
        #expect(planner.candidates(for: profile) == [.bonjour(service), .address(lan)])
        profile.routePreference = .tailscaleOnly
        #expect(planner.candidates(for: profile) == [.address(tailnet)])
    }

    @Test func cellularScheduleSkipsBonjourButKeepsEnteredLAN() {
        let planner = RoutePlanner()
        let cellular = PathSnapshot(status: .satisfied, cellular: true, isExpensive: true)
        #expect(planner.schedule(for: profile, path: .unknown) ==
                RouteSchedule(lan: [.bonjour(service), .address(lan)], tail: .address(tailnet), headStart: .milliseconds(450)))
        #expect(planner.schedule(for: profile, path: cellular) ==
                RouteSchedule(lan: [.address(lan)], tail: .address(tailnet), headStart: .milliseconds(350)))
        var tailOnly = profile
        tailOnly.routePreference = .tailscaleOnly
        #expect(planner.schedule(for: tailOnly, path: cellular) ==
                RouteSchedule(lan: [], tail: .address(tailnet), headStart: .zero))
    }

    @Test func winnerAwaitsCancelledProbeBeforeReadingCredential() async throws {
        let recorder = RouteRecorder()
        let gate = RaceGate()
        let offer = offer
        var profile = profile
        profile.bonjourService = nil
        let routes = RouteOrchestrator(probe: { endpoint, _ in
            if endpoint.kind == .lan {
                await gate.open()
                do { try await Task.sleep(for: .seconds(30)) }
                catch {
                    await recorder.probed(.lan)
                    throw error
                }
            }
            return offer
        }, sleepUntil: { _ in await gate.wait() })
        var reads = 0
        var handoffs = 0
        try await routes.connect(profile, isCurrent: { true }, password: { reads += 1; return "fixture" }) {
            endpoint, _, _ in
            #expect(endpoint.kind == .tailscale)
            #expect(await recorder.routes == [.lan])
            handoffs += 1
        }
        #expect(reads == 1 && handoffs == 1)
    }

    @Test func bonjourReResolvesAndPreservesIPv6ScopeAndPort() async throws {
        let recorder = RouteRecorder()
        let endpoints = [
            RouteEndpoint(kind: .lan, host: "fe80::1%en0", port: 5999),
            RouteEndpoint(kind: .lan, host: "fe80::2%en0", port: 5901)
        ]
        let routes = RouteOrchestrator(
            resolve: { candidate, _ in
                guard case .bonjour = candidate else { throw SessionError.noRoute }
                return await endpoints[recorder.nextResolution()]
            },
            probe: { _, _ in RFBSecurityOffer(version: .apple, types: [.macAuthentication]) }
        )
        var actual: [RouteEndpoint] = []
        for _ in endpoints {
            try await routes.connect(profile, isCurrent: { true }, password: { "test" }) { endpoint, _, _ in
                actual.append(endpoint)
            }
        }
        #expect(actual == endpoints)
        #expect(actual[0].address == "[fe80::1%en0]:5999")
        guard case let .hostPort(host, port) = actual[0].networkEndpoint else {
            Issue.record("Expected a scoped IPv6 endpoint")
            return
        }
        #expect(String(describing: host).contains("%en0"))
        #expect(port.rawValue == 5999)
    }

    @Test func duplicateBonjourAndManualAddressAreOnlyProbedOnce() async throws {
        let recorder = RouteRecorder()
        let lan = lan
        let offer = offer
        let routes = RouteOrchestrator(
            resolve: { candidate, _ in
                if case .address(let endpoint) = candidate { return endpoint }
                return RouteEndpoint(kind: .lan, host: "STUDIO.local.", port: lan.port)
            },
            probe: { endpoint, _ in
                await recorder.probed(endpoint.kind)
                if endpoint.kind == .lan { throw SessionError.timeout }
                return offer
            }
        )
        try await routes.connect(profile, isCurrent: { true }, password: { "test" }) { endpoint, _, _ in
            #expect(endpoint == tailnet)
        }
        #expect(await recorder.routes == [.lan, .tailscale])
    }

    @Test(arguments: [SessionError.timeout, .connectionRefused])
    func lanTransportFailureFallsBackBeforeFetchingCredential(failure: SessionError) async throws {
        let recorder = RouteRecorder()
        let offer = offer
        let routes = RouteOrchestrator(probe: { endpoint, deadline in
            await recorder.probed(endpoint.kind)
            let remaining = ContinuousClock.now.duration(to: deadline)
            if endpoint.kind == .lan {
                #expect(remaining <= .seconds(2) && remaining > .zero)
                throw failure
            }
            #expect(remaining > .seconds(2) && remaining <= .seconds(5))
            return offer
        })
        var profile = profile
        profile.bonjourService = nil
        var reads = 0
        try await routes.connect(profile, isCurrent: { true }, password: { reads += 1; return "test" }) {
            endpoint, policy, _ in
            #expect(endpoint == tailnet)
            #expect(policy == .macAuthentication)
        }
        #expect(reads == 1)
        #expect(await recorder.routes == [.lan, .tailscale])
    }

    @Test func authenticationAndAmbiguousPostHandoffErrorsStop() async {
        for failure in [SessionError.authentication, .timeout, .unreachable] {
            let recorder = RouteRecorder()
            let offer = offer
            let routes = RouteOrchestrator(probe: { endpoint, _ in
                await recorder.probed(endpoint.kind)
                return offer
            })
            var profile = profile
            profile.bonjourService = nil
            var handoffs = 0
            var reads = 0
            await #expect(throws: failure) {
                try await routes.connect(profile, isCurrent: { true }, password: { reads += 1; return "test" }) {
                    _, _, _ in
                    handoffs += 1
                    throw failure
                }
            }
            #expect(reads == 1)
            #expect(handoffs == 1)
            #expect(await recorder.routes == [.lan])
        }
    }

    @Test func terminalPreflightErrorsStopWithoutHandoff() async {
        for failure in [SessionError.invalidBanner, .unsupportedSecurity] {
            let recorder = RouteRecorder()
            let routes = RouteOrchestrator(probe: { endpoint, _ in
                await recorder.probed(endpoint.kind)
                throw failure
            })
            var profile = profile
            profile.bonjourService = nil
            await #expect(throws: failure) {
                try await routes.connect(profile, isCurrent: { true }, password: {
                    Issue.record("Unexpected password read")
                    return "test"
                }) { _, _, _ in Issue.record("Unexpected handoff") }
            }
            #expect(await recorder.routes == [.lan])
        }
    }

    @Test func deniedBonjourImmediatelySkipsManualLANAndConnectsToTailnet() async throws {
        let recorder = RouteRecorder()
        let routes = RouteOrchestrator(resolve: { candidate, _ in
            if case .bonjour = candidate { throw SessionError.permissionDenied }
            guard case .address(let endpoint) = candidate else { throw SessionError.noRoute }
            await recorder.probed(endpoint.kind)
            return endpoint
        }, probe: { _, _ in RFBSecurityOffer(version: .apple, types: [.macAuthentication]) })
        var reads = 0
        try await routes.connect(profile, isCurrent: { true }, password: { reads += 1; return "fixture" }) { endpoint, _, _ in
            #expect(endpoint == tailnet)
        }
        #expect(reads == 1)
        #expect(await recorder.routes == [.tailscale])
        #expect(isLocalNetworkDenied(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))))
        #expect(isLocalNetworkDenied(.posix(.EPERM)))
        let connection = NWConnection(host: "127.0.0.1", port: 5900, using: .tcp)
        #expect(ProbeSocket.translate(.posix(.EHOSTUNREACH), on: connection) == .unreachable)
        #expect(ProbeSocket.translate(.posix(.EPERM), on: connection) == .permissionDenied)
        #expect(ProbeSocket.translate(.posix(.ECONNREFUSED), on: connection) == .connectionRefused)
        #expect(ProbeSocket.translate(.posix(.ETIMEDOUT), on: connection) == .timeout)
    }

    @Test func normalizesAddressForBothPreflightAndSession() async throws {
        for host in ["[fe80::1%lo0]", "fe80::1%lo0", "[2001:db8::7]", "::1", "192.0.2.42", "mac", "mac.tailnet.invalid."] {
            let route = RouteEndpoint(kind: .tailscale, host: host, port: 5901)
            let endpoint = try await EndpointResolver().resolve(.address(route), deadline: .now + .seconds(1))
            #expect(endpoint.host == host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
            guard case .hostPort(let actual, let port) = endpoint.networkEndpoint else {
                Issue.record("Expected a host and port"); continue
            }
            #expect(String(describing: actual) == endpoint.host)
            #expect(port.rawValue == 5901)
        }
        for invalid in ["node:5900", "[]", "[node]", "a..b", "a.-b", "fe80::1%missingInterface", "999.1.2.3"] {
            #expect(!RouteEndpoint.validHost(invalid))
        }
    }

    @Test func packageLaunchDiagnosticsCannotReplaceUserSecurityPolicyOrCaptureInput() {
        for name in ["ROOTSHELL_VNC_SECURITY_TYPE", "ROOTSHELL_VNC_TYPE33_DH", "ROOTSHELL_VNC_TRACE_INPUT",
                     "ROOTSHELL_VNC_DUMP_CLIENT_RECORDS", "ROOTSHELL_VNC_FRAME_OUT_DIR"] {
            #expect(PocketScreenApp.isLibraryOverride(name))
        }
        #expect(!PocketScreenApp.isLibraryOverride("POCKETSCREEN_UI_PROFILE_STORE"))
    }

    @Test func proofAndProtocolFailuresRemainTerminalAfterHandoff() {
        #expect(RootshellSessionClient.handshakeError(.authenticationFailed("Apple SRP: server proof did not match"),
                                                     fallback: nil) == .authentication)
        #expect(RootshellSessionClient.handshakeError(.unexpectedMessage, fallback: nil) == .handshakeFailed)
    }

    @Test func staleGenerationStopsAfterSuspendedProbe() async {
        let offer = offer
        let routes = RouteOrchestrator(probe: { _, _ in offer })
        var profile = profile
        profile.bonjourService = nil
        var checkpoint = 0
        await #expect(throws: CancellationError.self) {
            try await routes.connect(profile, isCurrent: {
                checkpoint += 1
                return checkpoint < 3
            }, password: {
                Issue.record("Stale attempt read credential")
                return "test"
            }) { _, _, _ in Issue.record("Stale attempt reached handoff") }
        }
    }

    @Test func cancellationInterruptsAnActiveProbe() async throws {
        let profile = profile
        let routes = RouteOrchestrator(probe: { _, _ in
            try await Task.sleep(for: .seconds(30))
            return RFBSecurityOffer(version: .apple, types: [.macAuthentication])
        })
        let task = Task {
            var profile = profile
            profile.bonjourService = nil
            try await routes.connect(profile, isCurrent: { true }, password: {
                Issue.record("Cancelled attempt read credential")
                return "test"
            }) { _, _, _ in Issue.record("Cancelled attempt reached handoff") }
        }
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

private actor RouteRecorder {
    var routes: [RouteKind] = []
    var resolutions = 0
    func probed(_ route: RouteKind) { routes.append(route) }
    func nextResolution() -> Int {
        defer { resolutions += 1 }
        return resolutions
    }
}


private actor RaceGate {
    private var isOpen = false
    private var pending: CheckedContinuation<Void, Never>?

    func open() {
        isOpen = true
        pending?.resume()
        pending = nil
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { pending = $0 }
    }
}
