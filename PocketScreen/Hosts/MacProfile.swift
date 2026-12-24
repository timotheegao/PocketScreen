import Foundation

struct BonjourServiceIdentity: Codable, Identifiable, Equatable, Hashable, Sendable {
    let name: String
    let type: String
    let domain: String
    var id: Self { self }
}

enum RouteKind: String, Codable, Sendable {
    case lan, tailscale
    var title: String { self == .lan ? String(localized: "Local Network") : "Tailscale" }
    var connectionTitle: String { self == .lan ? String(localized: "Direct Connection") : String(localized: "Remote via Tailscale") }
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
    case autoHighPerformance, standard

    var title: String { self == .autoHighPerformance ? String(localized: "Auto (High Performance)") : String(localized: "Standard Compatibility") }
}

enum DisplaySizingMode: String, Codable, CaseIterable, Sendable {
    case matchClient, physical

    var title: String { self == .matchClient ? String(localized: "Match Window (Default)") : String(localized: "Use Mac Display Size") }
}

enum BandwidthPreference: String, Codable, CaseIterable, Sendable {
    case auto, full, constrained

    var title: String {
        switch self {
        case .auto: String(localized: "Automatic (Recommended)")
        case .full: String(localized: "High Bitrate (Full)")
        case .constrained: String(localized: "Data Saver (Constrained)")
        }
    }
}

struct SessionPreferences: Equatable, Sendable {
    var performanceMode = ConnectionPerformanceMode.autoHighPerformance
    var displaySizingMode = DisplaySizingMode.matchClient
    var playRemoteAudio = false
    var bandwidthPreference = BandwidthPreference.auto
    var autoReceiveClipboard = false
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
    var preferredInputMode: InputMode = .directTouch
    // Older builds wrote "trackpad" even when the user had never chosen a
    // mode. Preserve that preference for older clients. The new desktop starts
    // in direct touch until a default is explicitly selected in its editor.
    private var hasDesktopInputChoice: Bool?
    var desktopInputMode: InputMode {
        get { hasDesktopInputChoice == true ? preferredInputMode : .directTouch }
        set {
            preferredInputMode = newValue
            hasDesktopInputChoice = true
        }
    }
    var performanceMode: ConnectionPerformanceMode = .autoHighPerformance
    var displaySizingMode: DisplaySizingMode = .matchClient
    var playRemoteAudio = false
    var bandwidthPreference = BandwidthPreference.auto
    var autoReceiveClipboard = false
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
        hasDesktopInputChoice = try values.decodeIfPresent(Bool.self, forKey: .hasDesktopInputChoice)
        rememberPassword = try values.decode(Bool.self, forKey: .rememberPassword)
        lastConnectedAt = try values.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        lastRouteKind = try values.decodeIfPresent(RouteKind.self, forKey: .lastRouteKind)
        performanceMode = try values.decodeIfPresent(ConnectionPerformanceMode.self, forKey: .performanceMode) ?? .autoHighPerformance
        displaySizingMode = try values.decodeIfPresent(DisplaySizingMode.self, forKey: .displaySizingMode) ?? .matchClient
        playRemoteAudio = try values.decodeIfPresent(Bool.self, forKey: .playRemoteAudio) ?? false
        bandwidthPreference = try values.decodeIfPresent(String.self, forKey: .bandwidthPreference)
            .flatMap(BandwidthPreference.init(rawValue:)) ?? .auto
        autoReceiveClipboard = try values.decodeIfPresent(Bool.self, forKey: .autoReceiveClipboard) ?? false
    }

    var sessionPreferences: SessionPreferences {
        get {
            .init(performanceMode: performanceMode, displaySizingMode: displaySizingMode,
                  playRemoteAudio: playRemoteAudio, bandwidthPreference: bandwidthPreference,
                  autoReceiveClipboard: autoReceiveClipboard)
        }
        set {
            performanceMode = newValue.performanceMode
            displaySizingMode = newValue.displaySizingMode
            playRemoteAudio = newValue.playRemoteAudio
            bandwidthPreference = newValue.bandwidthPreference
            autoReceiveClipboard = newValue.autoReceiveClipboard
        }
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
