import Foundation
import Security

@MainActor
protocol CredentialStoring {
    func contains(profileID: UUID, username: String) throws -> Bool
    func password(profileID: UUID, username: String) throws -> String?
    func save(_ password: String, profileID: UUID, username: String) throws
    func remove(profileID: UUID, username: String) throws
}

struct KeychainCredentialStore: CredentialStoring {
    let service: String

    // An existing installation keeps its Keychain lookup when signed with the same bundle ID.
    init(service: String = "\(Bundle.main.bundleIdentifier ?? "org.pocketscreen.PocketScreen").mac-account") {
        self.service = service
    }

    private func query(_ id: UUID, _ username: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "\(id.uuidString)/\(username)"
        ]
    }

    func contains(profileID: UUID, username: String) throws -> Bool {
        let status = SecItemCopyMatching(query(profileID, username) as CFDictionary, nil)
        if status == errSecItemNotFound { return false }
        try check(status)
        return true
    }

    func password(profileID: UUID, username: String) throws -> String? {
        var request = query(profileID, username)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let bytes = result as? Data, let secret = String(data: bytes, encoding: .utf8) else {
            throw KeychainError(status: errSecDecode)
        }
        return secret
    }

    func save(_ password: String, profileID: UUID, username: String) throws {
        var item = query(profileID, username)
        let attributes: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: Data(password.utf8)
        ]
        let result = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        if result == errSecItemNotFound {
            item.merge(attributes) { _, value in value }
            try check(SecItemAdd(item as CFDictionary, nil))
        } else {
            try check(result)
        }
    }

    func remove(profileID: UUID, username: String) throws {
        let status = SecItemDelete(query(profileID, username) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }
}

struct KeychainError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? { String(localized: "Couldn’t access Keychain. Unlock this device and try again.") }
}
