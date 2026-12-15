// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// One prompt per request. Keep LAContext on the main actor even when a
/// different executor cancels the request. Only the key goes to the signer.
@MainActor private final class IOSTabPresence {
    let context = LAContext()

    init(pairing: Bool) {
        context.localizedReason = pairing ? "Pair this iPhone with Vapor Browser." : "Open the shared tab in Vapor Browser."
        context.touchIDAuthenticationAllowableReuseDuration = 0
    }
}

/// The representation only restores the key on the Secure Enclave that created it.
struct IOSTabKey: Codable, Sendable {
    let representation: Data
    let publicKey: Data

    static func generate() throws -> Self {
        guard SecureEnclave.isAvailable,
              let protection = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                              [.privateKeyUsage, .userPresence], nil)
        else { throw IOSTabError.presence }
        let key = try SecureEnclave.P256.Signing.PrivateKey(compactRepresentable: false, accessControl: protection)
        return Self(representation: key.dataRepresentation, publicKey: key.publicKey.x963Representation)
    }

    // spec[impl view.remote.biometric-presence+2]
    // No cached context, software key fallback, or general-purpose authentication result.
    @MainActor func sign(_ statement: Data, pairing: Bool) async throws -> Data {
        try Task.checkCancellation()
        let prompt = IOSTabPresence(pairing: pairing)
        defer { prompt.context.invalidate() }
        let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: representation,
                                                           authenticationContext: prompt.context)
        guard key.publicKey.x963Representation == publicKey else { throw IOSTabError.storage }
        return try await withTaskCancellationHandler { @Sendable [key] in
            try Task.checkCancellation()
            let signature = try await Task.detached(priority: .userInitiated) { @Sendable [key] in
                try key.signature(for: statement).derRepresentation
            }.value
            try Task.checkCancellation()
            return signature
        } onCancel: {
            Task { @MainActor in prompt.context.invalidate() }
        }
    }
}

struct IOSTabPin: Codable, Sendable {
    let hostKey: Data
    let key: IOSTabKey
}

/// Scope the pin to this device authorization and the exact bytes of one host ID.
/// A new phone login cannot inherit authority, even if the same Mac name appears again.
struct IOSTabKeychain: Sendable {
    private static let service = "town.vapor.browser.peer"
    private let account: String

    init(deviceAuthorization: String, hostID: String) {
        let key = SymmetricKey(data: Data(deviceAuthorization.utf8))
        let label = Data("vapor-browser-pairing-v1\u{0}\(hostID)".utf8)
        account = Data(HMAC<SHA256>.authenticationCode(for: label, using: key)).base64EncodedString()
    }

    private static var serviceQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrSynchronizable as String: false]
    }

    private var query: [String: Any] {
        var query = Self.serviceQuery
        query[kSecAttrAccount as String] = account
        return query
    }

    func load() throws -> IOSTabPin? {
        var query = self.query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecItemNotFound: return nil
        case errSecSuccess:
            guard let data = result as? Data, data.count <= 4096,
                  let pin = try? JSONDecoder().decode(IOSTabPin.self, from: data)
            else { throw IOSTabError.storage }
            return pin
        default: throw IOSTabError.storage
        }
    }

    func save(_ pin: IOSTabPin) throws {
        var attributes = query
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        attributes[kSecValueData as String] = try JSONEncoder().encode(pin)
        // SecItemAdd prevents another scene from silently replacing a trusted key.
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw IOSTabError.storage }
    }

    func forget() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw IOSTabError.storage }
    }

    static func signedOut() {
        SecItemDelete(serviceQuery as CFDictionary)
    }
}
