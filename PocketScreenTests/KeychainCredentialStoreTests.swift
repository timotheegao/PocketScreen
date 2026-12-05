import Foundation
import Security
import Testing
@testable import PocketScreen

@MainActor
struct KeychainCredentialStoreTests {
    @Test func defaultServiceUsesTheHostBundleIdentifier() throws {
        let bundleID = try #require(Bundle.main.bundleIdentifier)
        #expect(KeychainCredentialStore().service == "\(bundleID).mac-account")
    }

    @Test func addReadUpdateDeleteAndIsolateAccount() throws {
        let id = UUID()
        let otherID = UUID()
        let service = "PocketScreen.Tests.\(UUID())"
        let store = KeychainCredentialStore(service: service)
        let otherStore = KeychainCredentialStore(service: service + ".other")
        defer {
            for user in ["alice", "bob"] {
                try? store.remove(profileID: id, username: user)
            }
        }
        #expect(try !store.contains(profileID: id, username: "alice"))
        try store.save("initial", profileID: id, username: "alice")
        #expect(try store.contains(profileID: id, username: "alice"))
        #expect(try store.password(profileID: id, username: "alice") == "initial")
        try store.save("changed", profileID: id, username: "alice")
        try store.save("isolated", profileID: id, username: "bob")
        #expect(try store.password(profileID: id, username: "alice") == "changed")
        #expect(try store.password(profileID: id, username: "bob") == "isolated")
        #expect(try store.password(profileID: otherID, username: "alice") == nil)
        #expect(try otherStore.password(profileID: id, username: "alice") == nil)
        try store.remove(profileID: id, username: "alice")
        try store.remove(profileID: id, username: "alice")
        #expect(try !store.contains(profileID: id, username: "alice"))
        #expect(try store.password(profileID: id, username: "bob") == "isolated")
    }

    @Test func profileRenameOptOutAndForgetRemoveRememberedCredentials() throws {
        let model = PocketScreenModel(fixture: "hosts")
        var profile = MacProfile(name: "Test", username: "first")
        profile.lanHost = "localhost"
        profile.rememberPassword = true
        try model.archive(profile, newPassword: "one")
        profile.username = "second"
        try model.archive(profile, newPassword: "two")
        #expect(try !model.credentials.contains(profileID: profile.id, username: "first"))
        #expect(model.hasSavedPassword(profile))
        profile.rememberPassword = false
        try model.archive(profile, newPassword: "")
        #expect(try !model.credentials.contains(profileID: profile.id, username: "second"))
        profile.rememberPassword = true
        try model.archive(profile, newPassword: "three")
        model.forget(profile)
        #expect(try !model.credentials.contains(profileID: profile.id, username: "second"))
        #expect(!model.profiles.profiles.contains { $0.id == profile.id })
    }

    @Test func failedCredentialUpdatePreservesWorkingPassword() throws {
        let credentials = FailingCredentialStore()
        let model = PocketScreenModel(fixture: "hosts", credentialStore: credentials)
        var profile = MacProfile(name: "Existing", username: "user")
        profile.rememberPassword = true
        try model.archive(profile, newPassword: "original")
        credentials.rejectWrites = true
        #expect(throws: KeychainError.self) { try model.archive(profile, newPassword: "replacement") }
        #expect(try credentials.password(profileID: profile.id, username: profile.username) == "original")
    }

    @Test(arguments: [false, true])
    func passwordPromptPersistsOnlyWhenSelected(remember: Bool) async throws {
        let credentials = KeychainCredentialStore(service: "PocketScreen.Tests.\(UUID())")
        let model = PocketScreenModel(fixture: "hosts", credentialStore: credentials)
        let profile = try #require(model.profiles.profiles.first)
        defer { try? credentials.remove(profileID: profile.id, username: profile.username) }

        model.connect(profile, password: "fixture", rememberPassword: remember)
        try await waitForConnection(model)

        let connected = try #require(model.remote)
        let saved = try #require(model.profiles.profiles.first)
        #expect(saved.rememberPassword == remember)
        #expect(connected.rememberPassword == remember)
        #expect(try credentials.password(profileID: profile.id, username: profile.username) == (remember ? "fixture" : nil))
    }

    @Test func failedAuthenticationDoesNotRememberPassword() async throws {
        let credentials = FixtureCredentialStore()
        let model = PocketScreenModel(fixture: "hosts", credentialStore: credentials, fixtureFailure: .authentication)
        let profile = try #require(model.profiles.profiles.first)

        model.connect(profile, password: "rejected", rememberPassword: true)
        try await waitForConnection(model)

        #expect(model.remote == nil)
        #expect(model.connectionIssue != nil)
        #expect(model.profiles.profiles.first?.rememberPassword == false)
        #expect(try !credentials.contains(profileID: profile.id, username: profile.username))
    }

    @Test func keychainFailureKeepsTheSessionAndDoesNotOptIn() async throws {
        let credentials = FailingCredentialStore()
        credentials.rejectWrites = true
        let model = PocketScreenModel(fixture: "hosts", credentialStore: credentials)
        let profile = try #require(model.profiles.profiles.first)

        model.connect(profile, password: "fixture", rememberPassword: true)
        try await waitForConnection(model)

        #expect(model.remote?.rememberPassword == false)
        #expect(model.profiles.profiles.first?.rememberPassword == false)
        #expect(model.error != nil)
    }

    @Test func storesDeviceOnlyItemAndProfileJSONContainsNoCredential() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Macs.json")
        let profile = MacProfile(name: "Mac", username: "alice")
        let service = "PocketScreen.Tests.\(UUID())"
        let store = KeychainCredentialStore(service: service)
        defer { try? store.remove(profileID: profile.id, username: profile.username) }
        try store.save("fixture-only-password", profileID: profile.id, username: profile.username)
        let profiles = MacProfileStore(file: file)
        try profiles.save(profile)
        #expect(!((try String(contentsOf: file, encoding: .utf8)).contains("fixture-only-password")))
        #expect(MacProfileStore(file: file).profiles == [profile])

        let request = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true
        ] as [String: Any]
        var result: CFTypeRef?
        #expect(SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess)
        let attributes = result as? [String: Any]
        #expect(attributes?[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        #expect(attributes?[kSecValueData as String] == nil)
    }

    private func waitForConnection(_ model: PocketScreenModel) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while model.connectingName != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(model.connectingName == nil)
    }
}

@MainActor
private final class FailingCredentialStore: CredentialStoring {
    private let store = FixtureCredentialStore()
    var rejectWrites = false

    func contains(profileID: UUID, username: String) throws -> Bool {
        try store.contains(profileID: profileID, username: username)
    }

    func password(profileID: UUID, username: String) throws -> String? {
        try store.password(profileID: profileID, username: username)
    }

    func save(_ password: String, profileID: UUID, username: String) throws {
        if rejectWrites { throw KeychainError(status: errSecInteractionNotAllowed) }
        store.save(password, profileID: profileID, username: username)
    }

    func remove(profileID: UUID, username: String) throws {
        try store.remove(profileID: profileID, username: username)
    }
}
