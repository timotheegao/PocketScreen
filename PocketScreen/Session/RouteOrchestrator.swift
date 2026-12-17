import RFBProtocol
import rootshellVNC

@MainActor
struct RouteOrchestrator {
    typealias Resolve = @Sendable (RouteCandidate, ContinuousClock.Instant) async throws -> RouteEndpoint
    typealias Probe = @Sendable (RouteEndpoint, ContinuousClock.Instant) async throws -> RFBSecurityOffer
    typealias Select = @Sendable (RFBSecurityOffer, SecurityMethodPreference) throws -> VNCSecurityPolicy

    private enum Lane: Hashable, Sendable { case lan, tail }

    private struct Attempt: Sendable {
        let lane: Lane
        let index: Int
        let deadline: ContinuousClock.Instant
    }

    private enum Event: Sendable {
        case timer
        case resolved(Attempt, RouteEndpoint)
        case offered(RouteEndpoint, RFBSecurityOffer)
        case failed(Attempt, SessionError, RouteEndpoint?)
    }

    var resolve: Resolve = EndpointResolver().resolve
    var probe: Probe = RFBPreflightClient().probe
    var select: Select = { try $0.policy(for: $1) }
    var path: @MainActor () -> PathSnapshot = { .unknown }
    var now: @Sendable () -> ContinuousClock.Instant = { .now }
    var sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void = {
        try await Task.sleep(until: $0, clock: .continuous)
    }

    func connect(
        _ profile: MacProfile, isCurrent: () -> Bool, password: () throws -> String,
        didFail: (RouteKind?) -> Void = { _ in },
        didRetryGreeting: (Bool) -> Void = { _ in },
        handoff: (RouteEndpoint, VNCSecurityPolicy, String) async throws -> Void
    ) async throws {
        try checkCurrent(isCurrent)
        let snapshot = path()
        let schedule = RoutePlanner().schedule(for: profile, path: snapshot)
        let resolve = self.resolve
        let probe = self.probe
        let now = self.now
        let sleepUntil = self.sleepUntil
        let (endpoint, policy) = try await withThrowingTaskGroup(of: Event.self) { group in
            defer { group.cancelAll() }
            var nextLAN = 0
            var tailStarted = false
            var running = Set<Lane>()
            var probing: [String: Attempt] = [:]
            var aliases: [String: (Attempt, RouteEndpoint)] = [:]
            var failures: [String: SessionError] = [:]
            var rankedErrors: [Int: SessionError] = [:]
            var lanDenied = false

            func start(_ candidate: RouteCandidate, lane: Lane, index: Int) {
                let attempt = Attempt(lane: lane, index: index, deadline: now().advanced(by: candidate.timeout))
                running.insert(lane)
                group.addTask {
                    do { return .resolved(attempt, try await resolve(candidate, attempt.deadline)) }
                    catch let error as SessionError { return .failed(attempt, error, nil) }
                }
            }

            func advance(_ lane: Lane) {
                running.remove(lane)
                if lane == .lan, !lanDenied, nextLAN < schedule.lan.count {
                    let index = nextLAN
                    nextLAN += 1
                    start(schedule.lan[index], lane: .lan, index: index)
                } else if !tailStarted, let tail = schedule.tail {
                    tailStarted = true
                    start(tail, lane: .tail, index: schedule.lan.count)
                }
            }

            func startProbe(_ attempt: Attempt, _ endpoint: RouteEndpoint) {
                probing[endpoint.addressKey] = attempt
                group.addTask {
                    do { return .offered(endpoint, try await probe(endpoint, attempt.deadline)) }
                    catch let error as SessionError { return .failed(attempt, error, endpoint) }
                }
            }

            func recordFailure(_ attempt: Attempt, _ error: SessionError) {
                rankedErrors[attempt.index] = error
                if attempt.lane == .lan, error == .permissionDenied { lanDenied = true }
                advance(attempt.lane)
            }

            let tailStart = now().advanced(by: schedule.headStart)
            advance(.lan)
            if !tailStarted, schedule.tail != nil {
                group.addTask {
                    try await sleepUntil(tailStart)
                    return .timer
                }
            }

            while !running.isEmpty, let event = try await group.next() {
                try checkCurrent(isCurrent)
                switch event {
                case .timer:
                    if !tailStarted { advance(.tail) }
                case .resolved(let attempt, let endpoint):
                    let key = endpoint.addressKey
                    if probing[key] != nil {
                        aliases[key] = (attempt, endpoint)
                    } else if let error = failures[key] {
                        recordFailure(attempt, error)
                    } else {
                        startProbe(attempt, endpoint)
                    }
                case .offered(let endpoint, let offer):
                    didFail(endpoint.kind)
                    didRetryGreeting(offer.retriedGreeting)
                    return (endpoint, try select(offer, profile.securityPreference))
                case .failed(let attempt, let error, let endpoint):
                    guard error.isTransportFailure else {
                        didFail(attempt.lane == .lan ? .lan : .tailscale)
                        throw error
                    }
                    let deniedLAN = attempt.lane == .lan && error == .permissionDenied
                    if let key = endpoint?.addressKey {
                        probing[key] = nil
                        if !deniedLAN { failures[key] = error }
                        if let (alias, address) = aliases.removeValue(forKey: key) {
                            if deniedLAN { startProbe(alias, address) }
                            else { recordFailure(alias, error) }
                        }
                    }
                    recordFailure(attempt, error)
                }
            }
            try checkCurrent(isCurrent)
            if lanDenied {
                didFail(.lan)
                throw SessionError.permissionDenied
            }
            if let index = rankedErrors.keys.max(), let error = rankedErrors[index] {
                didFail(index < schedule.lan.count ? .lan : .tailscale)
                throw error
            }
            if snapshot.isCellularOnly, profile.routePreference != .tailscaleOnly, profile.bonjourService != nil {
                didFail(.lan)
                throw SessionError.wifiOrAddressRequired
            }
            throw SessionError.noRoute
        }
        try checkCurrent(isCurrent)
        let secret = try password()
        try RFBSecurityOffer.validate(username: profile.username, password: secret, policy: policy)
        try await handoff(endpoint, policy, secret)
        try checkCurrent(isCurrent)
    }

    private func checkCurrent(_ isCurrent: () -> Bool) throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
    }
}
