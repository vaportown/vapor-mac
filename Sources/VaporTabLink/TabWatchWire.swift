// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit)
import CryptoKit
import Foundation

/// A local selection includes the pairing and the visit that granted access.
/// A handoff names its tab on the host. Session, tab and origin must also
/// come from the authenticated Browser channel, never from a relay hint.
struct TabWatchTarget: Equatable, Sendable {
    let peer: TabPeer
    let visit: UUID
    let session, tab, handoff: Data
    let page: TabWatchPage
    let origin: String

    init(peer: TabPeer, visit: UUID, session: String, tab: String, handoff: String,
         page: TabWatchPage, origin: String) throws {
        for id in [peer.context.hostDeviceID, peer.context.deviceID, session, tab, handoff] {
            guard (1...64).contains(id.utf8.count),
                  !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw TabLinkError.invalid }
        }
        guard TabFrame.validOrigin(origin) else { throw TabLinkError.invalid }
        self.peer = peer
        self.visit = visit
        self.session = Data(session.utf8)
        self.tab = Data(tab.utf8)
        self.handoff = Data(handoff.utf8)
        self.page = page
        self.origin = origin
    }
}

/// The host challenge and the local offer are fixed before asking for presence.
/// The viewer's per-view signing key stays with the owner of the offer.
struct TabWatchOffer: Sendable {
    let target: TabWatchTarget
    let view, challenge, fingerprint, viewerKey: Data
    let requestedAt: ContinuousClock.Instant
    let expiresInMS: UInt64
}

struct TabWatchAnswer: Sendable {
    let hostKey, payload, signature: Data
}

/// Rust vapor_view::wire uses length-prefixed bytes, including the domain
/// and the timestamp. TabLink's stills transcript has a different encoding.
// spec[ref view.remote.biometric-presence+2]
enum TabWatchWire {
    private static func statement(_ fields: Data...) throws -> Data {
        var result = Data()
        for field in fields {
            guard field.count <= 12 * 1024 else { throw TabLinkError.invalid }
            result.append(bytes(UInt32(field.count)))
            result.append(field)
        }
        return result
    }

    static func presence(_ target: TabWatchTarget, _ offer: TabWatchOffer, at milliseconds: UInt64) throws -> Data {
        let context = target.peer.context
        return try statement(Data("vapor-view-presence-v2".utf8),
                             Data(context.hostDeviceID.utf8), Data(context.deviceID.utf8), offer.challenge,
                             Data("open".utf8), Data("watch".utf8), Data("handoff".utf8), target.handoff,
                             offer.fingerprint, offer.viewerKey, bytes(milliseconds))
    }

    static func opened(_ target: TabWatchTarget, _ offer: TabWatchOffer,
                       fingerprint: Data, answer: TabWatchAnswer) throws -> Data {
        let context = target.peer.context
        return try statement(Data("vapor-view-host-open-v1".utf8),
                             Data(context.hostDeviceID.utf8), Data(context.deviceID.utf8), offer.view,
                             offer.challenge, offer.fingerprint, fingerprint, answer.hostKey, answer.payload)
    }

    static func checkKey(_ key: Data, for peer: TabPeer) throws {
        guard key != peer.viewerPublicKey, key != peer.hostPublicKey else { throw TabLinkError.unauthorized }
        _ = try Pins.key(key)
    }

    /// Only read fields after checking the host signature on the original payload.
    /// The transport must have negotiated this exact answer and checked its SDP
    /// with wire::fingerprint_digest. The receiver never opens TURN URLs.
    private struct Answer: Decodable {
        let view: String
        let seq: UInt64
        let body: Open

        struct Open: Decodable {
            let kind, host_view_key, answer: String
            let limits: Limits
        }

        struct Limits: Decodable { let idle_ms, absolute_ms: UInt64 }
    }

    static func check(_ target: TabWatchTarget, offer: TabWatchOffer, proof: Data, at timeMS: UInt64,
                      fingerprint: Data, answer: TabWatchAnswer) throws -> Duration {
        let peer = target.peer
        let pins = try Pins(hostID: peer.context.hostID, host: peer.hostPublicKey, viewer: peer.viewerPublicKey)
        try Pins.verify(proof, for: presence(target, offer, at: timeMS), by: pins.viewer)
        try checkKey(answer.hostKey, for: peer)
        guard answer.hostKey != offer.viewerKey, fingerprint.count == 32, fingerprint != offer.fingerprint,
              !fingerprint.allSatisfy({ $0 == 0 }) else { throw TabLinkError.unauthorized }
        let signed = try opened(target, offer, fingerprint: fingerprint, answer: answer)
        try Pins.verify(answer.signature, for: signed, by: pins.host)
        let key = answer.hostKey.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        guard let accepted = try? JSONDecoder().decode(Answer.self, from: answer.payload),
              Data(accepted.view.utf8) == offer.view, accepted.seq == 1, accepted.body.kind == "open",
              accepted.body.host_view_key == key, (1...8192).contains(accepted.body.answer.utf8.count),
              accepted.body.answer.utf8.filter({ $0 == 10 }).count < 256 else { throw TabLinkError.invalid }
        // A watch cannot reset the idle deadline by receiving media.
        let limits = accepted.body.limits
        let bound = min(limits.idle_ms, limits.absolute_ms, 120_000)
        guard bound > 0 else { throw TabLinkError.expired }
        return .milliseconds(Int64(bound))
    }
}
#endif
