import CoreGraphics
@testable import RFBTransport
import Testing
@testable import rootshellVNC
@testable import PocketScreen

struct MediaPolicyTests {
    @Test func automaticResolvesUsingWinningRouteAndCost() {
        let snapshots: [PathSnapshot] = [
            .unknown, .init(status: .satisfied, wifi: true), .init(status: .satisfied, wifi: true, isExpensive: true),
            .init(status: .satisfied, cellular: true, isExpensive: true)
        ]
        for route in [RouteKind.lan, .tailscale] {
            for path in snapshots {
                #expect(MediaPolicy.resolve(.auto, route: route, path: path) ==
                        (route == .tailscale || path.isExpensive ? .constrained : .full))
                #expect(MediaPolicy.resolve(.full, route: route, path: path) == .full)
                #expect(MediaPolicy.resolve(.constrained, route: route, path: path) == .constrained)
            }
        }
    }

    @Test func audioAvailableOnBothSingleDisplayModes() {
        var settings = SessionPreferences()
        #expect(MediaPolicy.plan(settings, route: .lan, path: .unknown, forceStandard: false).receivesAudio)
        #expect(!MediaPolicy.plan(settings, route: .lan, path: .unknown, forceStandard: true).receivesAudio)
        settings.displaySizingMode = .physical
        #expect(MediaPolicy.plan(settings, route: .lan, path: .unknown, forceStandard: false).receivesAudio)
        var config = VNCConfiguration(videoQualityMode: .adaptive, displaySizingMode: .remoteDisplay,
                                      displayMode: .oneDisplay, enableRemoteAudio: true)
        #expect(config.effectiveRemoteAudioPlaybackEnabled)
        config.displayMode = .allDisplaysCombined
        #expect(!config.effectiveRemoteAudioPlaybackEnabled)
        config.displayMode = .oneDisplay
        config.displaySizingMode = .matchClient
        #expect(config.effectiveRemoteAudioPlaybackEnabled)
        config.videoQualityMode = .standard
        #expect(!config.effectiveRemoteAudioPlaybackEnabled)
        settings.displaySizingMode = .matchClient
        settings.performanceMode = .standard
        #expect(!MediaPolicy.plan(settings, route: .lan, path: .unknown, forceStandard: false).receivesAudio)
    }
}

extension MediaPolicyTests {
    @Test func onlyAutomaticPhysicalCaptureConstrainsLargeScreens() {
        var preferences = SessionPreferences()
        func profile(_ width: UInt32, _ height: UInt32) -> AppleMediaBandwidthProfile {
            let plan = MediaPolicy.plan(preferences, route: .lan, path: .unknown, forceStandard: false)
            let requested: AppleMediaBandwidthProfile = plan.bandwidth == .full ? .full : .constrained
            return requested.limited(to: plan.fullBandwidthPixelLimit, width: width, height: height)
        }
        #expect(profile(5120, 2880) == .full)
        preferences.displaySizingMode = .physical
        #expect(profile(3840, 2160) == .full)
        #expect(profile(5120, 2880) == .constrained)
        #expect(profile(2880, 5120) == .constrained)
        #expect(profile(0, 0) == .full)
        preferences.bandwidthPreference = .full
        #expect(profile(5120, 2880) == .full)
        preferences.bandwidthPreference = .constrained
        #expect(profile(1920, 1080) == .constrained)
    }
}

extension MediaPolicyTests {
    @Test func remembersOnlySilentUDPOnCurrentEndpointRouteAndPath() {
        let start = ContinuousClock.now
        let endpoint = RouteEndpoint(kind: .tailscale, host: "desktop.invalid", port: 5900)
        let path = PathSnapshot(status: .satisfied, wifi: true, revision: 1)
        var cache = UDPReachability()
        cache.mark(endpoint, path: path, now: start)
        #expect(cache.blocked(endpoint, path: path))
        #expect(!cache.blocked(.init(kind: .tailscale, host: endpoint.host, port: 5901), path: path))
        #expect(!cache.blocked(.init(kind: .lan, host: endpoint.host, port: 5900), path: path))
        #expect(!cache.blocked(.init(kind: .tailscale, host: "other.invalid", port: 5900), path: path))
        #expect(!cache.blocked(endpoint, path: .init(status: .satisfied, wifi: true, revision: 2)))
        cache.begin(endpoint, path: path, now: start + .seconds(299))
        #expect(cache.blocked(endpoint, path: path))
        cache.begin(endpoint, path: path, now: start + .seconds(301))
        #expect(!cache.blocked(endpoint, path: path))
        // An older active connection remains pinned even after the TTL.
        cache.mark(endpoint, path: path, now: .now - .seconds(310))
        #expect(cache.blocked(endpoint, path: path))
        cache.retry(endpoint)
        #expect(!cache.blocked(endpoint, path: path))
    }

    @Test func standardProfilesConstrainScaleAreaAndQuality() throws {
        #expect(MediaPolicy.resolve(.auto, route: .lan, path: .init(cellular: true)) == .constrained)
        #expect(MediaPolicy.resolve(.auto, route: .lan, path: .init(isConstrained: true)) == .constrained)
        for viewport in [CGSize(width: 402, height: 860), CGSize(width: 1376, height: 960),
                         CGSize(width: 1210, height: 762), CGSize(width: 1920, height: 1080)] {
            let small = try #require(MatchClientViewport.target(for: viewport, constrainedFramebuffer: true))
            let full = try #require(MatchClientViewport.target(for: viewport))
            #expect(small.pixelWidth == small.pointWidth && small.pixelHeight == small.pointHeight)
            #expect(Int(small.pixelWidth) * Int(small.pixelHeight) <= 1_500_000)
            #expect(full.pixelWidth == 2 * full.pointWidth && full.pixelHeight == 2 * full.pointHeight)
        }
        let config = VNCConfiguration(videoQualityMode: .standard, highPerformanceBandwidth: .constrained)
        #expect(config.effectiveEncodings.contains(.unknown(-27)))
        #expect(!config.effectiveEncodings.contains(.unknown(-23)))
    }
}

extension MediaPolicyTests {
    @Test func constrainedVideoTargetsNeverExceedBaselineOrBudget() throws {
        for pad in [true, false] {
            for size in [CGSize(width: 402, height: 860), CGSize(width: 860, height: 402),
                         CGSize(width: 1376, height: 960), CGSize(width: 1920, height: 1080),
                         CGSize(width: 640, height: 480)] {
                let full = try #require(MatchClientViewport.target(for: size, isPad: pad))
                let video = try #require(MatchClientViewport.target(for: size, isPad: pad, constrainedVideo: true))
                #expect(video.pixelWidth <= full.pixelWidth && video.pixelHeight <= full.pixelHeight)
                #expect(Int(video.pixelWidth) * Int(video.pixelHeight) <= (pad ? 3_700_000 : 2_000_000))
                #expect(video.pixelWidth % 16 == 0 && video.pixelHeight % 16 == 0)
                let aspect = CGFloat(video.pixelWidth) / CGFloat(video.pixelHeight)
                #expect(abs(aspect * size.height / size.width - 1) < 0.025)
                #expect(full.pointWidth * 2 == full.pixelWidth)
            }
        }
    }

    @Test func standardCadenceNeedsBothInputAndTimelyPresentation() {
        var policy = StandardCadence()
        var now: UInt64 = 0
        func sample(age: UInt64 = 12_000_000, stalled: Bool = false) {
            policy.input(now)
            policy.picture(bytes: 4096, age: age)
            _ = policy.evaluate(now, stalled: stalled)
            now += 50_000_000
        }
        for _ in 0..<24 { sample() }
        #expect(policy.interval == 60)
        sample()
        #expect(policy.interval == 33)
        for _ in 0..<24 { sample() }
        #expect(policy.interval == 20)
        sample(stalled: true)
        #expect(policy.interval == 60)
        for _ in 0..<24 { sample() }
        #expect(policy.interval == 33)
        sample(age: 120_000_000)
        #expect(policy.interval == 60)
        for _ in 0..<24 { sample() }
        #expect(policy.interval == 33)
        let idle = policy.evaluate(now + 400_000_000, stalled: false)
        #expect(idle)
        #expect(policy.interval == 60)
    }

    @Test func socketErrorsAndSingleStreamActivityExcludeSilence() {
        var slot = MediaUDPSlot()
        #expect(!slot.cleanProbe)
        slot.bound = true
        slot.firstSendErrno = 0
        #expect(slot.cleanProbe)
        slot.companionFamily = 6
        #expect(!slot.cleanProbe)
        slot.companionBound = true
        slot.sendErrors = 1
        #expect(!slot.cleanProbe)
        slot.sendErrors = 0
        slot.firstSendErrno = 50
        #expect(!slot.cleanProbe)
        slot.firstSendErrno = 0
        slot.sources["v6-loop"]?.raw += 1
        #expect(!slot.cleanProbe)
    }
}
