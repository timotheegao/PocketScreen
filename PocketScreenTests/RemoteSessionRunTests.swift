import SwiftUI
import Testing
@testable import PocketScreen

@MainActor
struct RemoteSessionRunTests {
    @Test func foregroundRecoveryUsesSameRunAndReadsCredentialOnce() async throws {
        let client = RecordingMockSessionClient(drawDesktop: false)
        var reads = 0
        var commits = 0
        let run = RemoteSessionRun(request: MacProfile(name: "Fixture"), client: client, temporary: nil,
                                   usesSavedPassword: true, isSaved: { _ in true },
                                   savedPassword: { _ in reads += 1; return "fixture" },
                                   commit: { _, _ in commits += 1; return false })
        let identity = run.id
        run.pageAttached = true
        client.state = .disconnected
        client.termination = .lost(.disconnected)
        run.sessionDidChange()
        #expect(run.phase == .disconnected)
        #expect(reads == 0)
        run.setScene(.background)
        run.setScene(.inactive)
        run.setScene(.active)
        run.retry(.user)
        let deadline = ContinuousClock.now + .seconds(1)
        while run.phase == .dialing && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(run.phase == .live)
        #expect(run.id == identity)
        #expect(reads == 1)
        #expect(commits == 1)
        run.close()
        run.sessionDidChange()
        #expect(run.phase == .closing)
    }

    @Test func foregroundDoesNotRetryBlockedAuthentication() {
        let client = RecordingMockSessionClient(drawDesktop: false)
        let run = RemoteSessionRun(request: MacProfile(name: "Fixture"), client: client, temporary: "fixture",
                                   usesSavedPassword: false, isSaved: { _ in false },
                                   savedPassword: { _ in Issue.record("Unexpected credential read"); return nil },
                                   commit: { _, _ in false })
        run.pageAttached = true
        client.state = .failed(.authentication)
        client.termination = .blocked(.authentication)
        run.sessionDidChange()
        run.setScene(.background)
        run.setScene(.active)
        #expect(run.phase == .disconnected)
        run.retry(.user)
        #expect(run.phase == .awaitingCredential)
        #expect(!run.canRemember)
    }
}
