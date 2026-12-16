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
