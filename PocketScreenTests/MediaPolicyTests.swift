import Testing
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

    @Test func audioDependsOnProjectedModeAndDisplay() {
        var settings = SessionPreferences()
        #expect(MediaPolicy.plan(settings, route: .lan, path: .unknown, forceStandard: false).receivesAudio)
        #expect(!MediaPolicy.plan(settings, route: .lan, path: .unknown, forceStandard: true).receivesAudio)
        settings.displaySizingMode = .physical
        #expect(!MediaPolicy.plan(settings, route: .lan, path: .unknown, forceStandard: false).receivesAudio)
        settings.displaySizingMode = .matchClient
        settings.performanceMode = .standard
        #expect(!MediaPolicy.plan(settings, route: .lan, path: .unknown, forceStandard: false).receivesAudio)
    }
}
