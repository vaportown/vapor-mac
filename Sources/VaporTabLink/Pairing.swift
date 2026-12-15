// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit)
import CryptoKit
import Foundation

/// Only the QR contains the symmetric secret. The request proves both sight
/// of this code and possession of the phone's signing key.
struct Invitation {
    private static let prefix = "vapor-tab-v1:"
    private let secret: SymmetricKey
    let host: Data
    let expires: UInt64

    init(host: Data, now: Date) throws {
        self.host = host
        expires = try milliseconds(now) + 120_000
        secret = SymmetricKey(size: .bits256)
    }

    var qr: String {
        let data = Data([1]) + bytes(expires) + host + secret.withUnsafeBytes { Data($0) }
        return Self.prefix + data.base64EncodedString()
    }

    init(qr: String, now: Date) throws {
        guard qr.utf8.count <= 256, qr.hasPrefix(Self.prefix),
              let data = Data(base64Encoded: String(qr.dropFirst(Self.prefix.count))),
              data.count == 106, qr == Self.prefix + data.base64EncodedString()
        else { throw TabLinkError.invalid }
        var reader = Reader(data)
        guard try reader.number(UInt8.self) == 1 else { throw TabLinkError.invalid }
        expires = try reader.number(UInt64.self)
        host = try reader.take(65)
        secret = SymmetricKey(data: try reader.take(32))
        try LinkClock.viewer.check(expiry: expires, lifetimeMS: 120_000, now: now)
    }

    func check(_ now: Date) throws {
        try LinkClock.host.check(expiry: expires, lifetimeMS: 120_000, now: now)
    }

    func proof(pins: Pins, nonce: Data) -> Data {
        let auth = transcript("pair-code", pins.identity, bytes(expires), nonce)
        return Data(HMAC<SHA256>.authenticationCode(for: auth, using: secret))
    }

    func verify(_ reader: inout Reader, context: TabContext) throws -> (TabPeer, Pins) {
        let viewer = try reader.take(65)
        let pins = try Pins(hostID: context.hostID, host: host, viewer: viewer)
        let nonce = try reader.take(32)
        let tag = try reader.take(32)
        let auth = transcript("pair-code", pins.identity, bytes(expires), nonce)
        guard HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: auth, using: secret)
        else { throw TabLinkError.unauthorized }
        let proof = transcript("pair-viewer", pins.identity, nonce, tag)
        try Pins.verify(reader.rest(limit: 72), for: proof, by: pins.viewer)
        return (try TabPeer(context: context, hostPublicKey: host, viewerPublicKey: viewer), pins)
    }
}

/// A successful enrollment returns a public pin. Opening a view always
/// requires a separate challenge and a new presence signature.
@available(macOS 26, iOS 26, *)
@MainActor public final class TabPairing {
    private let pins: Pins
    private let expires: UInt64
    private var unsigned: Data?
    private var confirmation: Data?
    public let statement: Data

    public init(qr: String, hostID: String, viewerPublicKey: Data, now: Date) throws {
        let invitation = try Invitation(qr: qr, now: now)
        pins = try Pins(hostID: hostID, host: invitation.host, viewer: viewerPublicKey)
        expires = invitation.expires
        let nonce = random32()
        let tag = invitation.proof(pins: pins, nonce: nonce)
        statement = transcript("pair-viewer", pins.identity, nonce, tag)
        unsigned = Packet.pair.header + viewerPublicKey + nonce + tag
    }

    public func request(signature: Data) throws -> Data {
        guard let unsigned else { throw TabLinkError.unavailable }
        self.unsigned = nil
        try Pins.verify(signature, for: statement, by: pins.viewer)
        let request = unsigned + signature
        confirmation = transcript("pair-host", pins.identity, digest(request))
        return request
    }

    public func accept(_ reply: Data, now: Date) throws -> Data {
        guard let confirmation else { throw TabLinkError.unavailable }
        self.confirmation = nil
        try LinkClock.viewer.check(expiry: expires, lifetimeMS: 120_000, now: now)
        var reader = Reader(reply)
        guard try reader.header(limit: 74) == .paired else { throw TabLinkError.invalid }
        try Pins.verify(reader.rest(limit: 72), for: confirmation, by: pins.host)
        return pins.host.x963Representation
    }
}
#endif
