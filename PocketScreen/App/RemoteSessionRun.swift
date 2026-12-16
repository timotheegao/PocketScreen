import CryptoKit
import SwiftUI

enum SessionTermination: Equatable {
    case lost(SessionError), blocked(SessionError), user, superseded
}

enum RetryTrigger { case user, foreground }
enum RunPhase: Equatable { case live, disconnected, dialing, awaitingCredential, closing }

@MainActor @Observable
final class RemoteSessionRun: Identifiable {
    let id = UUID()
    private(set) var request: MacProfile
    private(set) var phase = RunPhase.live
    private(set) var issue: SessionError?
    var error: String?
    private(set) var usesSavedPassword: Bool
    var isBlocked = false
    var pageAttached = false
    var canRemember: Bool { isSaved(request) }

    private let client: any RemoteSessionClient
    private let savedPassword: (MacProfile) throws -> String?
    private let isSaved: (MacProfile) -> Bool
    private let commit: (MacProfile, String?) throws -> Bool
    private let grace: Duration
    @ObservationIgnored private var temporary: String?
    @ObservationIgnored private var authenticatedDigest: SHA256.Digest?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var graceTask: Task<Void, Never>?
    @ObservationIgnored private var token = UUID()
    private var scene = ScenePhase.active
    private var consumed = false
    private var returnedFromBackground = false
    private var hasForegroundOpportunity = false

    init(request: MacProfile, client: any RemoteSessionClient, temporary: String?, usesSavedPassword: Bool,
         authenticatedDigest: SHA256.Digest? = nil, grace: Duration = .seconds(3), isSaved: @escaping (MacProfile) -> Bool,
         savedPassword: @escaping (MacProfile) throws -> String?, commit: @escaping (MacProfile, String?) throws -> Bool) {
        self.request = request
        self.client = client
        self.temporary = temporary
        self.usesSavedPassword = usesSavedPassword
        self.authenticatedDigest = authenticatedDigest
        self.grace = grace
        self.isSaved = isSaved
        self.savedPassword = savedPassword
        self.commit = commit
    }

    func updatePreferences(_ preferences: SessionPreferences) {
        request.sessionPreferences = preferences
    }

    func readAuthenticatedSavedPassword() throws -> String? {
        guard usesSavedPassword, let authenticatedDigest, let password = try savedPassword(request),
              Self.passwordDigest(password) == authenticatedDigest else { return nil }
        return password
    }

    nonisolated static func passwordDigest(_ password: String) -> SHA256.Digest {
        SHA256.hash(data: Data(password.utf8))
    }

    func setScene(_ phase: ScenePhase) {
        let previous = scene
        guard previous != phase else { return }
        scene = phase
        if phase != .active {
            if phase == .background { returnedFromBackground = true }
            clearOpportunity()
            if phase == .background, self.phase == .dialing {
                cancelAttempt()
                client.cancelReconnect()
                self.phase = .disconnected
            }
            return
        }
        let eligibleEdge = returnedFromBackground
        returnedFromBackground = false
        guard pageAttached, !isBlocked, !consumed, self.phase != .closing, eligibleEdge else { return }
        hasForegroundOpportunity = true
        let grace = self.grace
        graceTask = Task { [weak self] in
            do { try await Task.sleep(for: grace) } catch { return }
            self?.clearOpportunity()
        }
        // Scene activation and the terminal state can arrive in the same
        // SwiftUI pass. Consume the loss before publishing a recovery card.
        if self.phase == .live { sessionDidChange() }
        else { retry(.foreground) }
    }

    func sessionDidChange() {
        guard phase != .closing else { return }
        if client.isInputReady {
            guard phase != .dialing || task == nil else { return }
            if phase != .live {
                consumed = false
                issue = nil
                phase = .live
                clearOpportunity()
            }
            client.clearBackdrop()
            return
        }
        let failure: SessionError
        switch client.state {
        case .failed(let error): failure = error
        case .disconnected: failure = .disconnected
        default: return
        }
        guard task == nil, phase != .awaitingCredential else { return }
        if issue == nil { issue = failure }
        if failure == .authentication {
            temporary = nil
            usesSavedPassword = false
            authenticatedDigest = nil
        }
        phase = .disconnected
        retry(.foreground)
    }

    func retry(_ trigger: RetryTrigger) {
        guard phase == .disconnected, task == nil, scene == .active, pageAttached, !isBlocked else { return }
        if trigger == .foreground {
            guard hasForegroundOpportunity, !consumed, case .lost = client.termination,
                  temporary != nil || usesSavedPassword else { return }
        }
        consumed = true
        clearOpportunity()
        if issue == .authentication || issue == .missingPassword || (temporary == nil && !usesSavedPassword) {
            if trigger == .user { phase = .awaitingCredential }
            return
        }
        dial(remember: false)
    }

    func cancelCredential() {
        if phase == .awaitingCredential { phase = .disconnected }
    }

    func submit(password: String, remember: Bool) {
        guard phase == .awaitingCredential, scene == .active, !password.isEmpty else { return }
        temporary = password
        usesSavedPassword = false
        authenticatedDigest = nil
        dial(remember: remember && canRemember)
    }

    private func dial(remember: Bool) {
        phase = .dialing
        error = nil
        issue = nil
        let token = UUID()
        self.token = token
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.token == token {
                    task = nil
                    sessionDidChange()
                }
            }
            do {
                var submittedDigest: SHA256.Digest?
                try await client.connect(to: request) {
                    if let temporary = self.temporary {
                        if remember { submittedDigest = Self.passwordDigest(temporary) }
                        return temporary
                    }
                    if self.usesSavedPassword, let password = try self.savedPassword(self.request), !password.isEmpty {
                        submittedDigest = Self.passwordDigest(password)
                        return password
                    }
                    throw SessionError.missingPassword
                }
                while !client.isInputReady {
                    try Task.checkCancellation()
                    if case .failed(let failure) = client.state { throw failure }
                    if client.state == .disconnected { throw SessionError.disconnected }
                    try await Task.sleep(for: .milliseconds(25))
                }
                guard self.token == token, !Task.isCancelled else { return }
                do {
                    if try commit(request, remember ? temporary : nil), remember {
                        usesSavedPassword = true
                        temporary = nil
                    }
                    if usesSavedPassword { authenticatedDigest = submittedDigest }
                } catch {
                    self.error = (error as? KeychainError)?.errorDescription
                        ?? String(localized: "Couldn’t update the last connection.")
                }
            } catch is CancellationError {
                if self.token == token { phase = .disconnected }
            } catch {
                guard self.token == token else { return }
                let failure = (error as? SessionError) ?? .missingPassword
                if failure == .authentication || failure == .missingPassword {
                    temporary = nil
                    usesSavedPassword = false
                    authenticatedDigest = nil
                }
                issue = failure
                self.error = (error as? KeychainError)?.errorDescription
                phase = .disconnected
            }
        }
    }

    func close() {
        guard phase != .closing else { return }
        phase = .closing
        clearOpportunity()
        cancelAttempt()
        temporary = nil
        authenticatedDigest = nil
        client.releaseAllInput()
        client.setPageAttached(false)
        client.disconnect()
        client.clearBackdrop()
    }

    private func cancelAttempt() {
        token = UUID()
        task?.cancel()
        task = nil
    }

    private func clearOpportunity() {
        hasForegroundOpportunity = false
        graceTask?.cancel()
        graceTask = nil
    }
}
