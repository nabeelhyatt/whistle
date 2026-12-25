// KeychainConductorCredentialStore.swift
// Keychain-backed `ConductorCredentialStore`: one generic-password item
// holding the JSON blob. Only read when a Conductor call needs a token, never
// at launch (AGENTS.md keychain rule).

import Foundation
import Security
import WhistleCore

final class KeychainConductorCredentialStore: ConductorCredentialStore, @unchecked Sendable {
    struct KeychainError: Error {
        let status: OSStatus
    }

    private let service: String
    private let account = "credentials"

    init(service: String = "build.conductor.whistle.conductor-mcp") {
        self.service = service
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func load() throws -> ConductorCredentials? {
        var search = query
        search[kSecReturnData as String] = true
        var result: AnyObject?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return try JSONDecoder().decode(ConductorCredentials.self, from: data)
    }

    func save(_ credentials: ConductorCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}
