enum ResolvedBandwidth: String, Equatable, Sendable {
    case full, constrained

    var title: String { (self == .full ? BandwidthPreference.full : .constrained).title }
}

struct MediaStatus: Equatable {
    var requested: BandwidthPreference = .auto
    var resolved: ResolvedBandwidth = .full
    var active: ResolvedBandwidth?
}

enum MediaPolicy {
    static func resolve(_ preference: BandwidthPreference, route: RouteKind, path: PathSnapshot) -> ResolvedBandwidth {
        switch preference {
        case .auto: route == .tailscale || path.isExpensive ? .constrained : .full
        case .full: .full
        case .constrained: .constrained
        }
    }

    struct Plan: Equatable {
        let adaptive: Bool
        let sizing: DisplaySizingMode
        let bandwidth: ResolvedBandwidth
        var receivesAudio: Bool { adaptive && sizing == .matchClient }
    }

    static func plan(
        _ preferences: SessionPreferences, route: RouteKind, path: PathSnapshot, forceStandard: Bool
    ) -> Plan {
        Plan(adaptive: preferences.performanceMode == .autoHighPerformance && !forceStandard,
             sizing: preferences.displaySizingMode,
             bandwidth: resolve(preferences.bandwidthPreference, route: route, path: path))
    }
}
