import Foundation

struct BonjourServiceIdentity: Codable, Identifiable, Equatable, Hashable, Sendable {
    let name: String
    let type: String
    let domain: String
    var id: Self { self }
}

enum RouteKind: String, Codable, Sendable {
    case lan, tailscale
    var title: String { self == .lan ? String(localized: "Local Wi-Fi") : "Tailscale" }
    var connectionTitle: String { self == .lan ? String(localized: "Direct Wi-Fi") : String(localized: "Remote via Tailscale") }
    var explanation: String {
        self == .lan ? String(localized: "Connect on the same Wi-Fi as your Mac for a fast, direct connection.")
            : String(localized: "Connect away from home. Both devices must be on the same Tailscale network.")
    }
    var addressPrompt: String { self == .lan ? String(localized: "Local Mac address") : String(localized: "Mac’s Tailscale address") }
}

enum RoutePreference: String, Codable, CaseIterable, Sendable {
    case auto, lanOnly, tailscaleOnly

    var title: String {
        switch self {
        case .auto: String(localized: "Automatic (Wi-Fi First)")
        case .lanOnly: String(localized: "Local Wi-Fi Only")
        case .tailscaleOnly: String(localized: "Tailscale Only")
        }
    }
}

enum SecurityMethodPreference: String, Codable, CaseIterable, Sendable {
    case auto, macAuth33, ard30, appleSRP36

    var title: String {
        switch self {
        case .auto: String(localized: "Automatic (Recommended)")
        case .macAuth33: String(localized: "Apple Encryption (Type 33)")
        case .ard30: String(localized: "Apple Remote Desktop (Type 30)")
        case .appleSRP36: String(localized: "Apple SRP (Type 36)")
        }
    }
}

enum InputMode: String, Codable, CaseIterable, Sendable {
    case trackpad, directTouch

    var title: String { self == .trackpad ? String(localized: "Trackpad") : String(localized: "Direct Touch") }
    var icon: String { self == .trackpad ? "cursorarrow" : "hand.tap" }
    var switchHint: String { self == .trackpad ? String(localized: "Switch to tapping directly on the Mac screen") : String(localized: "Switch to moving the pointer by sliding your finger") }
}

enum ConnectionPerformanceMode: String, Codable, CaseIterable, Sendable {
    case autoHighPerformance, lowBandwidth, standard

    var prefersVideo: Bool { self != .standard }

    var title: String {
        switch self {
        case .autoHighPerformance: String(localized: "Auto (High Performance)")
        case .lowBandwidth: String(localized: "Low Bandwidth Video")
        case .standard: String(localized: "Standard Compatibility")
        }
    }
}

enum DisplaySizingMode: String, Codable, CaseIterable, Sendable {
    case matchClient, physical

    var title: String { self == .matchClient ? String(localized: "Match Window (Default)") : String(localized: "Use Mac Display Size") }
}

struct MacProfile: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var username = ""
    var bonjourService: BonjourServiceIdentity?
    var lanHost: String?
    var lanPort: UInt16 = 5900
    var tailscaleHost: String?
    var tailscalePort: UInt16 = 5900
    var routePreference: RoutePreference = .auto
    var securityPreference: SecurityMethodPreference = .auto
    var preferredInputMode: InputMode = .trackpad
    var performanceMode: ConnectionPerformanceMode = .autoHighPerformance
    var displaySizingMode: DisplaySizingMode = .matchClient
    var rememberPassword = false
    var lastConnectedAt: Date?
    var lastRouteKind: RouteKind?

    init(id: UUID = UUID(), name: String, username: String = "") {
        self.id = id
        self.name = name
        self.username = username
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        username = try values.decode(String.self, forKey: .username)
        bonjourService = try values.decodeIfPresent(BonjourServiceIdentity.self, forKey: .bonjourService)
        lanHost = try values.decodeIfPresent(String.self, forKey: .lanHost)
        lanPort = try values.decode(UInt16.self, forKey: .lanPort)
        tailscaleHost = try values.decodeIfPresent(String.self, forKey: .tailscaleHost)
        tailscalePort = try values.decode(UInt16.self, forKey: .tailscalePort)
        routePreference = try values.decode(RoutePreference.self, forKey: .routePreference)
        securityPreference = try values.decode(SecurityMethodPreference.self, forKey: .securityPreference)
        preferredInputMode = try values.decode(InputMode.self, forKey: .preferredInputMode)
        rememberPassword = try values.decode(Bool.self, forKey: .rememberPassword)
        lastConnectedAt = try values.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        lastRouteKind = try values.decodeIfPresent(RouteKind.self, forKey: .lastRouteKind)
        performanceMode = try values.decodeIfPresent(ConnectionPerformanceMode.self, forKey: .performanceMode) ?? .autoHighPerformance
        displaySizingMode = try values.decodeIfPresent(DisplaySizingMode.self, forKey: .displaySizingMode) ?? .matchClient
    }

    var hasPermittedRoute: Bool {
        let hasLAN = bonjourService != nil || lanHost != nil
        switch routePreference {
        case .auto: return hasLAN || tailscaleHost != nil
        case .lanOnly: return hasLAN
        case .tailscaleOnly: return tailscaleHost != nil
        }
    }
}
