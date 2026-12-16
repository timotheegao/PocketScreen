import Foundation
import Testing
@testable import PocketScreen

struct ConnectionIssueTests {
    @Test func cellularBonjourHintOffersAnAddressOrWiFi() {
        let issue = ConnectionIssue(.wifiOrAddressRequired, profile: MacProfile(name: "Fixture"), currentRoute: .lan)
        #expect(issue.suggestion == SessionError.wifiOrAddressRequired.errorDescription)
        #expect(!issue.offersSettings)
    }

    @Test func connectionHintsFollowTheChosenRoute() {
        var profile = MacProfile(name: "Studio")
        profile.lanHost = "studio.local"
        profile.tailscaleHost = "studio.tailnet.invalid"

        let automatic = ConnectionIssue(.timeout, profile: profile)
        #expect(automatic.suggestion == String(localized: "Make sure your Mac is on and Screen Sharing is enabled. At home, check that both devices are on the same Wi-Fi. Away from home, check that both are online in Tailscale."))

        profile.routePreference = .lanOnly
        let local = ConnectionIssue(.unreachable, profile: profile)
        #expect(local.suggestion == String(localized: "Make sure your Mac is on, Screen Sharing is turned on, and both devices are on the same Wi-Fi."))

        profile.routePreference = .tailscaleOnly
        let remote = ConnectionIssue(.timeout, profile: profile)
        #expect(remote.suggestion == String(localized: "Make sure your Mac is on and both devices are connected to the same Tailscale network."))

        profile.routePreference = .auto
        let interrupted = ConnectionIssue(.disconnected, profile: profile, currentRoute: .tailscale)
        #expect(interrupted.suggestion == remote.suggestion)
    }

    @Test func distinctErrorsPointToSettingsSharingOrCredentials() {
        let profile = MacProfile(name: "Studio")
        let refused = ConnectionIssue(.connectionRefused, profile: profile)
        let rejected = ConnectionIssue(.authentication, profile: profile)
        let permission = ConnectionIssue(.permissionDenied, profile: profile)
        #expect(refused.suggestion == String(localized: "On your Mac, check that Screen Sharing is on in System Settings → General → Sharing."))
        #expect(rejected.suggestion == String(localized: "Check your Mac username and password, and make sure the account is allowed in Screen Sharing settings."))
        #expect(permission.offersSettings)
        #expect(!refused.offersSettings && !rejected.offersSettings)
    }
}
