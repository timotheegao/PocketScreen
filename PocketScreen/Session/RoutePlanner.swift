import Foundation
import Network

struct RouteEndpoint: Equatable, Sendable {
    var kind: RouteKind
    var host: String
    var port: UInt16

    var address: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    var networkEndpoint: NWEndpoint {
        .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port))
    }

    var addressKey: String {
        // Network canonicalizes IP literals. Preserve the scope identifier on IPv6.
        switch NWEndpoint.Host(host) {
        case .ipv4(let ip): return "\(ip):\(port)"
        case .ipv6(let ip): return "[\(ip)]:\(port)"
        default:
            return "\(host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))):\(port)"
        }
    }

    static func normalizedHost(_ value: String) -> String? {
        var host = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("["), host.hasSuffix("]"), host.contains(":") {
            host = String(host.dropFirst().dropLast())
        }
        return host.isEmpty ? nil : host
    }

    static func validHost(_ host: String) -> Bool {
        switch NWEndpoint.Host(host) {
        case .ipv4(let ip): return !host.contains("%") || ip.interface != nil
        case .ipv6(let ip): return !host.contains("%") || ip.interface != nil
        default:
            let name = host.hasSuffix(".") ? String(host.dropLast()) : host
            let labels = name.split(separator: ".", omittingEmptySubsequences: false)
            guard !name.isEmpty, name.utf8.count <= 253,
                  !(labels.count == 4 && labels.allSatisfy { $0.allSatisfy(\.isNumber) }) else { return false }
            return labels.allSatisfy { label in
                !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
                    && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
            }
        }
    }
}

enum RouteCandidate: Equatable, Sendable {
    case bonjour(BonjourServiceIdentity)
    case address(RouteEndpoint)

    var timeout: Duration {
        if case .address(let endpoint) = self, endpoint.kind == .tailscale { return .seconds(9) }
        return .seconds(2)
    }
}

struct RouteSchedule: Equatable, Sendable {
    var lan: [RouteCandidate]
    var tail: RouteCandidate?
    var headStart: Duration
}

struct RoutePlanner {
    func schedule(for profile: MacProfile, path: PathSnapshot) -> RouteSchedule {
        var lan: [RouteCandidate] = []
        var tail: RouteCandidate?
        for candidate in candidates(for: profile) {
            switch candidate {
            case .bonjour where path.isCellularOnly: continue
            case .address(let endpoint) where endpoint.kind == .tailscale: tail = candidate
            default: lan.append(candidate)
            }
        }
        let delay: Duration = lan.isEmpty || tail == nil ? .zero : .milliseconds(path.isCellularOnly ? 350 : 450)
        return RouteSchedule(lan: lan, tail: tail, headStart: delay)
    }

    func candidates(for profile: MacProfile) -> [RouteCandidate] {
        var routes: [RouteCandidate] = []
        if profile.routePreference != .tailscaleOnly {
            if let service = profile.bonjourService { routes.append(.bonjour(service)) }
            if let host = profile.lanHost {
                routes.append(.address(RouteEndpoint(kind: .lan, host: host, port: profile.lanPort)))
            }
        }
        if profile.routePreference != .lanOnly, let host = profile.tailscaleHost {
            routes.append(.address(RouteEndpoint(kind: .tailscale, host: host, port: profile.tailscalePort)))
        }
        return routes
    }
}

struct EndpointResolver: Sendable {
    func resolve(_ candidate: RouteCandidate, deadline: ContinuousClock.Instant) async throws -> RouteEndpoint {
        switch candidate {
        case .address(var endpoint):
            guard let host = RouteEndpoint.normalizedHost(endpoint.host), RouteEndpoint.validHost(host),
                  endpoint.port > 0 else { throw SessionError.noRoute }
            endpoint.host = host
            return endpoint
        case .bonjour(let service):
            let endpoint = NWEndpoint.service(name: service.name, type: service.type, domain: service.domain,
                                              interface: nil)
            return try await ProbeSocket.run(endpoint, deadline: deadline) { connection, finish in
                guard case let .hostPort(host, port)? = connection.currentPath?.remoteEndpoint else {
                    finish(.failure(SessionError.unreachable))
                    return
                }
                switch host {
                case .ipv4, .ipv6:
                    finish(.success(RouteEndpoint(kind: .lan, host: String(describing: host), port: port.rawValue)))
                default:
                    finish(.failure(SessionError.unreachable))
                }
            }
        }
    }
}

enum SessionError: LocalizedError, Equatable {
    case noRoute, unreachable, connectionRefused, timeout, permissionDenied, invalidBanner, unsupportedSecurity
    case screenUpdateTimeout, wifiOrAddressRequired, handshakeFailed, missingPassword, fixedCredentialField, authentication, disconnected

    var isTransportFailure: Bool {
        switch self {
        case .unreachable, .connectionRefused, .timeout, .permissionDenied: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .wifiOrAddressRequired: String(localized: "Connect to Wi-Fi or add an address for this Mac.")
        case .noRoute: String(localized: "Add a connection address for this Mac.")
        case .unreachable: String(localized: "Make sure your Mac is on with Screen Sharing enabled, then check the network and port.")
        case .connectionRefused: String(localized: "The Mac refused the connection. Check that Screen Sharing is on.")
        case .timeout: String(localized: "The connection timed out. Check your network and try again.")
        case .screenUpdateTimeout: String(localized: "The Mac accepted the connection but didn’t finish sending a screen update. Try waking its display, then reconnect.")
        case .permissionDenied: String(localized: "Allow PocketScreen to access the local network in Settings, or connect using Tailscale.")
        case .invalidBanner: String(localized: "This address doesn’t support the expected screen sharing protocol. Check the address and port.")
        case .unsupportedSecurity: String(localized: "This Mac doesn’t offer the selected sign-in method. Check your sign-in settings.")
        case .missingPassword: String(localized: "Enter the password for this Mac account.")
        case .fixedCredentialField: String(localized: "Types 30 and 33 require a username and password of up to 63 UTF-8 bytes each, without null characters. You can select Type 36 instead.")
        case .handshakeFailed: String(localized: "Couldn’t start Screen Sharing. Check the Mac address and sign-in method.")
        case .authentication: String(localized: "Check your Mac username, password, and Screen Sharing permissions.")
        case .disconnected: String(localized: "The connection to your Mac ended.")
        }
    }
}
