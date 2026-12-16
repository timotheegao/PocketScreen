import CryptoKit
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
    var activeRun: RemoteSessionRun?
    let path: any NetworkPathProviding
    var error: String?
    private(set) var connectionIssue: ConnectionIssue?
    @ObservationIgnored private var connection: Task<Void, Never>?
    @ObservationIgnored private var connectionID = UUID()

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
            path = FixturePathSource()
            session = RecordingMockSessionClient(connectionFailure: failure)
        } else {
            profiles = MacProfileStore()
            discovery = BonjourDiscoveryService()
            credentials = credentialStore ?? KeychainCredentialStore()
            let source = NetworkPathSource()
            path = source
            session = RootshellSessionClient(routes: RouteOrchestrator(path: { source.current }))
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
                var submittedDigest: SHA256.Digest?
                try await session.connect(to: request) {
                    if let password, !password.isEmpty {
                        if rememberPassword { submittedDigest = RemoteSessionRun.passwordDigest(password) }
                        return password
                    }
                    if profile.rememberPassword,
                       let secret = try self.credentials.password(profileID: profile.id, username: profile.username) {
                        submittedDigest = RemoteSessionRun.passwordDigest(secret)
                        return secret
                    }
                    throw SessionError.missingPassword
                }
                guard connectionID == id, !Task.isCancelled else { return }
                var connected = profile
                connected.lastConnectedAt = Date()
                connected.lastRouteKind = session.diagnostics?.endpoint.kind
                let entered = password.flatMap { $0.isEmpty ? nil : $0 }
                var usesSaved = entered == nil && profile.rememberPassword
                var notice: String?
                do {
                    if try commitSuccess(connected, remembered: rememberPassword ? entered : nil) {
                        connected.rememberPassword = true
                        usesSaved = true
                    }
                } catch {
                    notice = rememberPassword
                        ? String(localized: "Connected, but the password couldn’t be saved. Check Keychain and try again.")
                        : String(localized: "Couldn’t update the last connection.")
                }
                request.rememberPassword = connected.rememberPassword
                let run = makeRun(request: request, temporary: usesSaved ? nil : entered,
                                  usesSaved: usesSaved, digest: usesSaved ? submittedDigest : nil)
                run.error = notice
                error = notice
                remote = connected
                activeRun = run
            } catch is CancellationError {
                return
            } catch {
                guard connectionID == id else { return }
                if let error = error as? KeychainError { self.error = error.errorDescription }
                else { connectionIssue = ConnectionIssue(error as? SessionError ?? .handshakeFailed, profile: request, currentRoute: session.failedRoute) }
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
        activeRun?.close()
        activeRun = nil
        remote = nil
        dismissError()
    }

    private func makeRun(request: MacProfile, temporary: String?, usesSaved: Bool,
                         digest: SHA256.Digest?) -> RemoteSessionRun {
        RemoteSessionRun(request: request, client: session, temporary: temporary, usesSavedPassword: usesSaved,
                         authenticatedDigest: digest,
                         isSaved: { [weak self] in self?.savedProfile(matching: $0) != nil },
                         savedPassword: { [weak self] profile in
            guard let self, self.savedProfile(matching: profile)?.rememberPassword == true else { return nil }
            return try self.credentials.password(profileID: profile.id, username: profile.username)
        }, commit: { [weak self] profile, remembered in
            guard let self else { return false }
            return try self.commitSuccess(profile, remembered: remembered)
        })
    }

    private func savedProfile(matching request: MacProfile) -> MacProfile? {
        profiles.profiles.first { $0.id == request.id && $0.username == request.username }
    }

    func savePreferences(for id: UUID, _ value: SessionPreferences) throws {
        guard let run = activeRun, run.request.id == id else { return }
        run.updatePreferences(value)
        guard var saved = savedProfile(matching: run.request) else { return }
        saved.sessionPreferences = value
        try profiles.save(saved)
    }

    private func commitSuccess(_ profile: MacProfile, remembered: String?) throws -> Bool {
        guard var saved = savedProfile(matching: profile) else { return false }
        saved.lastConnectedAt = Date()
        saved.lastRouteKind = session.diagnostics?.endpoint.kind
        if let remembered, !remembered.isEmpty {
            saved.rememberPassword = true
            try archive(saved, newPassword: remembered)
            return true
        }
        try profiles.save(saved)
        return false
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
