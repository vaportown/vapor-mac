// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if os(macOS) || os(iOS)
import Security

/// Secure Keychain storage for `vapor.town` Cloud Relay Bearer tokens (never `UserDefaults`).
public struct KeychainTokenStore: Sendable {
    public let service: String
    public let account: String

    public init(
        service: String = "town.vapor.cloud",
        account: String = "cloud-relay-token"
    ) {
        self.service = service
        self.account = account
    }

    public func save(token: String) throws {
        let data = Data(token.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw NSError(
                    domain: NSOSStatusErrorDomain,
                    code: Int(addStatus),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to save token in Keychain (\(addStatus))."]
                )
            }
            return
        }

        throw NSError(
            domain: NSOSStatusErrorDomain,
            code: Int(updateStatus),
            userInfo: [NSLocalizedDescriptionKey: "Failed to update token in Keychain (\(updateStatus))."]
        )
    }

    public func load() -> String? {
        try? loadIfAvailable()
    }

    /// Distinguish an empty store from a locked or unreadable one before an irreversible submission.
    public func loadIfAvailable() throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        guard let data = result as? Data,
              let token = String(data: data, encoding: .utf8), !token.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return token
    }

    public func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
#endif
