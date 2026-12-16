// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit)
import CryptoKit
import Foundation

/// The viewer generates one hybrid key for one open. The host signs the
/// encapsulation and the challenge before the phone asks for user presence.
// spec[impl view.remote.biometric-presence+2]
@available(macOS 26, iOS 26, *)
struct Offer {
    private let key: XWingMLKEM768X25519.PrivateKey
    let request: Data

    init(pins: Pins) throws {
        key = try .generate()
        let offer = key.publicKey.rawRepresentation
        guard offer.count == 1216 else { throw TabLinkError.unavailable }
        request = Packet.challenge.header + offer + Self.binding(pins, offer)
    }

    static func binding(_ pins: Pins, _ offer: Data) -> Data {
        digest(transcript("offer", pins.identity, offer))
    }

    func verify(_ reply: Data, pins: Pins, now: Date) throws -> Challenge {
        var reader = Reader(reply)
        guard try reader.header(limit: 2048) == .challenged else { throw TabLinkError.invalid }
        let encapsulated = try reader.take(1120)
        let encrypted = try reader.take(Challenge.sealedSize)
        let transport = Challenge.transportDigest(pins: pins, offer: key.publicKey.rawRepresentation,
                                                  encapsulated: encapsulated)
        let signed = transcript("host-challenge", pins.identity, transport, encrypted)
        try Pins.verify(reader.rest(limit: 72), for: signed, by: pins.host)
        let secret = try key.decapsulate(encapsulated)
        var body = Reader(encrypted)
        let box = RecordKey(secret: secret, salt: transport, purpose: "target", binding: pins.identity)
        let clear = try box.open(&body, sequence: 0, header: Packet.challenged.header, limit: Challenge.size)
        let challenge = try Challenge(clear, secret: secret, pins: pins, transport: transport)
        try challenge.check(now, clock: .viewer)
        return challenge
    }
}

@available(macOS 26, iOS 26, *)
struct Challenge {
    // Random view id, challenge, handoff UUID, and expiry. The relay never
    // needs the target id, even while the viewer is deciding whether to open.
    static let size = 32 + 32 + 16 + 8
    static let sealedSize = size + 8 + 16
    let target: UUID
    let stream: TabStream?
    let presence: Data
    let pins: Pins
    let input: RecordKey
    let output: RecordKey
    private let expires: UInt64
    private let confirmation: RecordKey

    static func transportDigest(pins: Pins, offer: Data, encapsulated: Data) -> Data {
        digest(transcript("StillsKemTranscriptDigest", pins.identity, offer, encapsulated))
    }

    init(_ clear: Data, secret: SymmetricKey, pins: Pins, transport: Data) throws {
        var reader = Reader(clear)
        let view = try reader.take(32)
        let challenge = try reader.take(32)
        let uuid = try reader.take(16)
        target = UUID(uuid: uuid.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) })
        expires = try reader.number(UInt64.self)
        try reader.finish()
        self.pins = pins
        presence = transcript("presence", pins.identity, view, challenge, Data("open".utf8),
                              Data("control".utf8), Data("handoff".utf8), uuid, bytes(expires), transport)
        let binding = transcript("view", view, digest(challenge), digest(presence))
        stream = TabStream(view: view, secret: secret, salt: transport, binding: binding)
        confirmation = RecordKey(secret: secret, salt: transport, purpose: "confirmation", binding: binding)
        input = RecordKey(secret: secret, salt: transport, purpose: "viewer-input", binding: binding)
        output = RecordKey(secret: secret, salt: transport, purpose: "host-frames", binding: binding)
    }

    static func answer(_ reader: inout Reader, target: UUID, pins: Pins, now: Date,
                       streaming: Bool, sign: (Data) throws -> Data) throws -> (Challenge, Data) {
        let offer = try reader.take(1216)
        guard try reader.take(32) == Offer.binding(pins, offer) else { throw TabLinkError.unauthorized }
        try reader.finish()
        let result = try XWingMLKEM768X25519.PublicKey(rawRepresentation: offer).encapsulate()
        guard result.encapsulated.count == 1120 else { throw TabLinkError.unavailable }
        let transport = transportDigest(pins: pins, offer: offer, encapsulated: result.encapsulated)
        let expiry = try milliseconds(now) + 60_000
        let clear = TabStream.viewID(advertise: streaming) + random32() + withUnsafeBytes(of: target.uuid) { Data($0) } + bytes(expiry)
        let challenge = try Challenge(clear, secret: result.sharedSecret, pins: pins, transport: transport)
        let key = RecordKey(secret: result.sharedSecret, salt: transport, purpose: "target", binding: pins.identity)
        let header = Packet.challenged.header
        let ciphertext = try key.seal(clear, sequence: 0, header: header).dropFirst(header.count)
        let signed = transcript("host-challenge", pins.identity, transport, ciphertext)
        let signature = try sign(signed)
        try Pins.verify(signature, for: signed, by: pins.host)
        return (challenge, header + result.encapsulated + ciphertext + signature)
    }

    func check(_ now: Date, clock: LinkClock) throws {
        try clock.check(expiry: expires, lifetimeMS: 60_000, now: now)
    }

    func verifyPresence(_ signature: Data, now: Date, clock: LinkClock) throws {
        try check(now, clock: clock)
        try Pins.verify(signature, for: presence, by: pins.viewer)
    }

    func open(_ reader: inout Reader, now: Date, sign: (Data) throws -> Data) throws -> Data {
        let proof = try reader.rest(limit: 72)
        try verifyPresence(proof, now: now, clock: .host)
        let signed = transcript("host-open", presence, proof)
        let signature = try sign(signed)
        try Pins.verify(signature, for: signed, by: pins.host)
        return try confirmation.seal(signature, sequence: 0, header: Packet.opened.header, requestHash: digest(proof))
    }

    func verifyOpen(_ reply: Data, proof: Data, now: Date) throws {
        try check(now, clock: .viewer)
        var reader = Reader(reply)
        guard try reader.header(limit: 128) == .opened else { throw TabLinkError.invalid }
        let signature = try confirmation.open(&reader, sequence: 0, header: Packet.opened.header,
                                               requestHash: digest(proof), limit: 72)
        try Pins.verify(signature, for: transcript("host-open", presence, proof), by: pins.host)
    }
}
#endif
