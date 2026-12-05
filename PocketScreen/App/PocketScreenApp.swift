import SwiftUI

@main
struct PocketScreenApp: App {
    private let fixture: String?
    @State private var model: PocketScreenModel

    init() {
        // v0.1.52 consults its launch environment before the configured securityPolicy.
        // Strip diagnostic auth and capture switches before creating any library objects.
        for key in ProcessInfo.processInfo.environment.keys where Self.isLibraryOverride(key) {
            unsetenv(key)
        }
        let args = ProcessInfo.processInfo.arguments
        let fixture = args.firstIndex(of: "-ui-fixture").flatMap { args.dropFirst($0 + 1).first }
        self.fixture = fixture
        _model = State(initialValue: PocketScreenModel(fixture: fixture))
    }

    static func isLibraryOverride(_ name: String) -> Bool {
        name == "ROOTSHELL_VNC_SECURITY_TYPE" || name == "ROOTSHELL_VNC_FRAME_OUT_DIR"
            || name.hasPrefix("ROOTSHELL_VNC_TYPE33_") || name.hasPrefix("ROOTSHELL_VNC_TRACE_")
            || name.hasPrefix("ROOTSHELL_VNC_DUMP_")
    }

    private var hostFixtureAppearance: ColorScheme? {
        guard fixture == "hosts" || fixture == "empty" else { return nil }
        return ProcessInfo.processInfo.arguments.contains("-dark-fixture") ? .dark : .light
    }

    var body: some Scene {
        WindowGroup {
            if fixture == "desktop" {
                DesktopFixtureView()
            } else {
                HostListView(model: model)
                    .preferredColorScheme(hostFixtureAppearance)
            }
        }
    }
}

@MainActor @Observable
final class PocketScreenModel {
    let profiles: MacProfileStore
    let discovery: BonjourDiscoveryService
    let credentials: any CredentialStoring
    let session: any RemoteSessionClient
    var connectingName: String?
    var remote: MacProfile?
    var error: String?
    private(set) var connectionIssue: ConnectionIssue?
    private var connection: Task<Void, Never>?
    private var connectionID = UUID()

    init(fixture: String?, credentialStore: (any CredentialStoring)? = nil, fixtureFailure: SessionError? = nil) {
        if fixture == "hosts" || fixture == "desktop" || fixture == "empty" {
            var profile = MacProfile(name: String(localized: "Studio Mac"), username: "studio")
            profile.lanHost = "studio.local"
            profile.tailscaleHost = "studio.tailnet.invalid"
            if fixture == "hosts",
               let value = ProcessInfo.processInfo.environment["POCKETSCREEN_UI_PROFILE_STORE"],
               let id = UUID(uuidString: value) {
                let file = URL.temporaryDirectory.appendingPathComponent("ui-hosts-\(id).json")
                let store = MacProfileStore(file: file)
                if !FileManager.default.fileExists(atPath: file.path) { try? store.save(profile) }
                profiles = store
                credentials = credentialStore ?? KeychainCredentialStore(service: "PocketScreen.ui-test.\(id)")
            } else {
                profiles = MacProfileStore(fixture: fixture == "empty" ? [] : [profile])
                credentials = credentialStore ?? FixtureCredentialStore()
            }
            discovery = BonjourDiscoveryService(fixture: fixture == "empty" ? [] : [
                BonjourServiceIdentity(name: String(localized: "Living Room Mac"), type: "_rfb._tcp", domain: "local.")
            ])
            let failure = fixtureFailure ?? (ProcessInfo.processInfo.arguments.contains("-timeout-fixture") ? .timeout : nil)
            session = RecordingMockSessionClient(connectionFailure: failure)
        } else {
            profiles = MacProfileStore()
            discovery = BonjourDiscoveryService()
            credentials = credentialStore ?? KeychainCredentialStore()
            session = RootshellSessionClient()
        }
    }

    func hasSavedPassword(_ profile: MacProfile) -> Bool {
        profile.rememberPassword && ((try? credentials.contains(profileID: profile.id, username: profile.username)) == true)
    }

    func connect(_ profile: MacProfile, password: String? = nil, route: RoutePreference? = nil,
                 rememberPassword: Bool = false) {
        cancelConnection()
        dismissError()
        var request = profile
        if let route { request.routePreference = route }
        let id = UUID()
        connectionID = id
        connectingName = profile.name
        connection = Task {
            defer {
                if connectionID == id {
                    connectingName = nil
                    connection = nil
                }
            }
            do {
                try Task.checkCancellation()
                guard connectionID == id else { return }
                try await session.connect(to: request) {
                    if let password, !password.isEmpty { return password }
                    if profile.rememberPassword,
                       let secret = try self.credentials.password(profileID: profile.id, username: profile.username) {
                        return secret
                    }
                    throw SessionError.missingPassword
                }
                guard connectionID == id, !Task.isCancelled else { return }
                var connected = profile
                connected.lastConnectedAt = Date()
                connected.lastRouteKind = session.diagnostics?.endpoint.kind
                if var saved = profiles.profiles.first(where: { $0.id == profile.id }) {
                    saved.lastConnectedAt = connected.lastConnectedAt
                    saved.lastRouteKind = connected.lastRouteKind
                    if rememberPassword, let password, !password.isEmpty, saved.username == profile.username {
                        saved.rememberPassword = true
                        do {
                            try archive(saved, newPassword: password)
                            connected.rememberPassword = true
                        } catch {
                            self.error = String(localized: "Connected, but the password couldn’t be saved. Check Keychain and try again.")
                        }
                    } else {
                        do { try profiles.save(saved) }
                        catch { self.error = String(localized: "Couldn’t update the last connection.") }
                    }
                }
                remote = connected
            } catch is CancellationError {
                return
            } catch {
                guard connectionID == id else { return }
                if let error = error as? KeychainError { self.error = error.errorDescription }
                else { connectionIssue = ConnectionIssue(error as? SessionError ?? .handshakeFailed, profile: request) }
            }
        }
    }

    func dismissError() {
        error = nil
        connectionIssue = nil
    }

    func cancelConnection() {
        connectionID = UUID()
        connection?.cancel()
        connection = nil
        connectingName = nil
        session.disconnect()
    }

    func closeRemote() {
        cancelConnection()
        remote = nil
    }

    func saveModes(for id: UUID, performance: ConnectionPerformanceMode, sizing: DisplaySizingMode) throws {
        guard var saved = profiles.profiles.first(where: { $0.id == id }) else { return }
        saved.performanceMode = performance
        saved.displaySizingMode = sizing
        try profiles.save(saved)
    }

    func archive(_ profile: MacProfile, newPassword: String) throws {
        let prior = profiles.profiles.first { $0.id == profile.id }
        // Stage the credential before saving the profile so a Keychain failure stays in the editor.
        let changedSecret = profile.rememberPassword && !newPassword.isEmpty
        let removedSecret = (prior?.username != profile.username || !profile.rememberPassword)
            && prior?.rememberPassword == true
        let priorSecret = if let prior, removedSecret || changedSecret {
            try credentials.password(profileID: prior.id, username: prior.username)
        } else {
            nil as String?
        }
        var wroteSecret = false
        var removedPrior = false
        do {
            if changedSecret {
                try credentials.save(newPassword, profileID: profile.id, username: profile.username)
                wroteSecret = true
            }
            if removedSecret, let prior {
                try credentials.remove(profileID: prior.id, username: prior.username)
                removedPrior = true
            }
            try profiles.save(profile)
        } catch {
            let overwrotePrior = wroteSecret && prior?.username == profile.username && priorSecret != nil
            if wroteSecret && !overwrotePrior {
                try credentials.remove(profileID: profile.id, username: profile.username)
            }
            if removedPrior || overwrotePrior, let prior, let priorSecret {
                try credentials.save(priorSecret, profileID: prior.id, username: prior.username)
            }
            throw error
        }
    }

    func forget(_ profile: MacProfile) {
        do {
            try credentials.remove(profileID: profile.id, username: profile.username)
            try profiles.remove(profile.id)
        } catch {
            self.error = (error as? KeychainError)?.errorDescription ?? String(localized: "Couldn’t remove this Mac.")
        }
    }
}
