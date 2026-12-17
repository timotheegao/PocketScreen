import Foundation

struct ConnectionIssue: Equatable {
    let title: String
    let suggestion: String
    let offersSettings: Bool

    init(_ error: SessionError, profile: MacProfile, currentRoute: RouteKind? = nil) {
        offersSettings = error == .permissionDenied
        let hasLAN = profile.routePreference != .tailscaleOnly && (profile.bonjourService != nil || profile.lanHost != nil)
        let hasTailscale = profile.routePreference != .lanOnly && profile.tailscaleHost != nil
        let networkHint: String
        if currentRoute == .tailscale || (currentRoute == nil && hasTailscale && !hasLAN) {
            networkHint = String(localized: "Make sure your Mac is on and both devices are connected to the same Tailscale network.")
        } else if currentRoute == .lan || !hasTailscale {
            networkHint = String(localized: "Make sure your Mac is on, Screen Sharing is turned on, and both devices are on the same Wi-Fi.")
        } else {
            networkHint = String(localized: "Make sure your Mac is on and Screen Sharing is enabled. At home, check that both devices are on the same Wi-Fi. Away from home, check that both are online in Tailscale.")
        }

        switch error {
        case .timeout:
            title = String(localized: "Connection Timed Out")
            suggestion = networkHint
        case .screenUpdateTimeout:
            title = String(localized: "Screen Update Timed Out")
            suggestion = error.errorDescription ?? ""
        case .unreachable:
            title = String(localized: "Mac Unreachable")
            suggestion = networkHint
        case .connectionRefused:
            title = String(localized: "Mac Refused the Connection")
            suggestion = String(localized: "On your Mac, check that Screen Sharing is on in System Settings → General → Sharing.")
        case .authentication:
            title = String(localized: "Mac Sign-In Failed")
            suggestion = String(localized: "Check your Mac username and password, and make sure the account is allowed in Screen Sharing settings.")
        case .permissionDenied:
            title = String(localized: "Local Network Access Is Off")
            suggestion = String(localized: "Allow PocketScreen to access your local network in Settings, then reconnect to your Mac on the same Wi-Fi.")
        case .wifiOrAddressRequired:
            title = String(localized: "Mac Unreachable")
            suggestion = error.errorDescription ?? ""
        case .noRoute:
            title = String(localized: "Mac Address Required")
            suggestion = String(localized: "Edit this Mac and choose a nearby device or enter an address.")
        case .invalidBanner:
            title = String(localized: "Screen Sharing Unavailable at This Address")
            suggestion = String(localized: "Check the Mac’s address and port. Built-in Screen Sharing usually uses port 5900.")
        case .unsupportedSecurity, .handshakeFailed:
            title = String(localized: "Couldn’t Start Screen Sharing")
            suggestion = String(localized: "Make sure Screen Sharing is on, and set Sign-In Method to Automatic in Advanced Options.")
        case .missingPassword:
            title = String(localized: "Mac Password Required")
            suggestion = String(localized: "Reconnect using the password you normally use to sign in to this Mac.")
        case .fixedCredentialField:
            title = String(localized: "This Sign-In Method Doesn’t Support These Credentials")
            suggestion = String(localized: "Try choosing Apple SRP (Type 36) in Advanced Options.")
        case .disconnected:
            title = String(localized: "Disconnected from Mac")
            suggestion = networkHint
        }
    }
}
