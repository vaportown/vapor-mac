// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit)
import CryptoKit
import Foundation

/// The encrypted 32-byte view ID is opaque to older viewers. A host can
/// advertise incremental frames in its namespace and retain a random 192-bit
/// suffix. The separate, single-use presence challenge stays 256 random bits.
// spec[impl view.remote.biometric-presence+2]
@available(macOS 26, iOS 26, *)
public struct TabStream: Sendable {
    private static let namespace = Data("vapor-r1".utf8)

    static func viewID(advertise: Bool) -> Data {
        guard advertise else { return random32() }
        return namespace + random32().dropFirst(namespace.count)
    }

    // A different service name and a separate outer key for every opening.
    // The service instance name contains no stable pairing identifier.
    let name: String
    let key: SymmetricKey

    init?(view: Data, secret: SymmetricKey, salt: Data, binding: Data) {
        guard view.starts(with: Self.namespace) else { return nil }
        name = digest(transcript("local-service", binding)).prefix(16).map { String(format: "%02x", $0) }.joined()
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: salt,
                                     info: transcript("local-transport", binding), outputByteCount: 32)
    }
}
#endif
