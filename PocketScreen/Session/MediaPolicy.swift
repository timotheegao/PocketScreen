enum ResolvedBandwidth: String, Equatable, Sendable {
    case full, constrained

    var title: String { (self == .full ? BandwidthPreference.full : .constrained).title }
}

struct MediaStatus: Equatable {
    var requested: BandwidthPreference = .auto
    var resolved: ResolvedBandwidth = .full
    var active: ResolvedBandwidth?
    var udpUnreachable = false
}

enum MediaPolicy {
    static let fullProfilePixelBudget = 3840 * 2160

    static func resolve(_ preference: BandwidthPreference, route: RouteKind, path: PathSnapshot) -> ResolvedBandwidth {
        switch preference {
        case .auto: route == .tailscale || path.isExpensive || path.cellular || path.isConstrained ? .constrained : .full
        case .full: .full
        case .constrained: .constrained
        }
    }

    struct Plan: Equatable {
        let adaptive: Bool
        let sizing: DisplaySizingMode
        let bandwidth: ResolvedBandwidth
        let fullBandwidthPixelLimit: Int?
        var receivesAudio: Bool { adaptive }
    }

    static func plan(
        _ preferences: SessionPreferences, route: RouteKind, path: PathSnapshot, forceStandard: Bool
    ) -> Plan {
        Plan(adaptive: preferences.performanceMode == .autoHighPerformance && !forceStandard,
             sizing: preferences.displaySizingMode,
             bandwidth: resolve(preferences.bandwidthPreference, route: route, path: path),
             fullBandwidthPixelLimit: preferences.displaySizingMode == .physical
                 && preferences.bandwidthPreference == .auto ? fullProfilePixelBudget : nil)
    }
}

/// In-memory only. A failed probe belongs to one host, selected route and
/// network. Its TTL applies to new connections, never to an active session.
struct UDPReachability {
    private struct Failure {
        let endpoint: RouteEndpoint
        let path: PathSnapshot
        let expires: ContinuousClock.Instant
    }
    private var failures: [Failure] = []
    private var current: Failure?

    mutating func begin(_ endpoint: RouteEndpoint, path: PathSnapshot, now: ContinuousClock.Instant = .now) {
        failures.removeAll { $0.path != path || $0.expires <= now }
        current = failures.first { $0.endpoint == endpoint }
    }

    mutating func mark(_ endpoint: RouteEndpoint, path: PathSnapshot, now: ContinuousClock.Instant = .now) {
        retry(endpoint)
        let failure = Failure(endpoint: endpoint, path: path, expires: now + .seconds(300))
        current = failure
        failures.append(failure)
    }

    mutating func retry(_ endpoint: RouteEndpoint) {
        failures.removeAll { $0.endpoint == endpoint }
        if current?.endpoint == endpoint { current = nil }
    }

    func blocked(_ endpoint: RouteEndpoint, path: PathSnapshot) -> Bool {
        current?.endpoint == endpoint && current?.path == path
    }
}
