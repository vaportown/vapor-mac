// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit) && canImport(VideoToolbox)
import CryptoKit
import Foundation
import os
@testable import VaporTabLink

/// An authenticated queue in memory. No account, device key, SDP exchange,
/// clock adjustment or display. The tests move only this fixture's clock.
final class TabWatchFixture: TabWatchSource {
    struct State: Sendable {
        var now, pulse: ContinuousClock.Instant
        var selected: TabWatchTarget?
        var offer: TabWatchOffer?
        var connection: TabWatchConnection?
        var queued: TabWatchPicture?
        var withdrawOnTake = false
        var reads = 0
        var closes = 0
    }

    let state: OSAllocatedUnfairLock<State>
    let host = P256.Signing.PrivateKey()
    let viewer = P256.Signing.PrivateKey()
    let hostKey = P256.Signing.PrivateKey().publicKey.x963Representation
    let target: TabWatchTarget
    let offer: TabWatchOffer
    let answerFingerprint: Data

    init(offerDigest: Data = Data(repeating: 1, count: 32), answerDigest: Data = Data(repeating: 2, count: 32),
         ttl: UInt64 = 60_000) throws {
        let context = try TabContext(ownerID: "sample", hostID: "studio",
                                     hostDeviceID: "dev_host", deviceID: "dev_phone")
        let peer = try TabPeer(context: context, hostPublicKey: host.publicKey.x963Representation,
                               viewerPublicKey: viewer.publicKey.x963Representation)
        target = try TabWatchTarget(peer: peer, visit: UUID(), session: "s7", tab: "t7",
                                    handoff: "h7", origin: "https://example.invalid")
        let instant = ContinuousClock.now
        let key = P256.Signing.PrivateKey().publicKey.x963Representation
        offer = TabWatchOffer(view: Data("v7".utf8), challenge: random32(), fingerprint: offerDigest,
                              viewerKey: key, requestedAt: instant, expiresInMS: ttl)
        answerFingerprint = answerDigest
        state = OSAllocatedUnfairLock(initialState: State(now: instant, pulse: instant, selected: target, offer: offer))
    }

    var selected: TabWatchTarget? { state.withLock { $0.selected } }
    func claim() -> TabWatchOffer? {
        state.withLock {
            let offer = $0.offer
            $0.offer = nil
            return offer
        }
    }

    func current() -> (TabWatchConnection, heartbeat: ContinuousClock.Instant)? {
        state.withLock { state in state.connection.map { ($0, state.pulse) } }
    }

    func take() throws -> TabWatchPicture {
        try state.withLock {
            $0.reads += 1
            guard let picture = $0.queued else { throw TabLinkError.unavailable }
            $0.queued = nil
            if $0.withdrawOnTake { $0.selected = nil }
            return picture
        }
    }

    func end() {
        state.withLock {
            $0.closes += 1
            $0.selected = nil
            $0.queued = nil
            $0.connection = nil
        }
    }

    func begin() async throws -> TabVideoWatch {
        try await TabVideoWatch.begin(target, from: self, now: { self.state.withLock { $0.now } })
    }

    func proof(_ watch: TabVideoWatch) throws -> Data {
        try viewer.signature(for: watch.presence).derRepresentation
    }

    func answer(key: Data? = nil, view: String = "v7", sequence: UInt64 = 1, idle: Int = 120_000,
                absolute: Int = 600_000, kind: String = "open") throws -> TabWatchAnswer {
        let key = key ?? hostKey
        let encoded = key.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let payload = try JSONSerialization.data(withJSONObject: [
            "view": view, "seq": sequence, "body": ["kind": kind, "host_view_key": encoded,
                "answer": "v=0\r\ns=synthetic\r\n", "limits": ["idle_ms": idle, "absolute_ms": absolute]]
        ])
        return try signed(key: key, payload: payload)
    }

    func signed(key: Data, payload: Data) throws -> TabWatchAnswer {
        let unsigned = TabWatchAnswer(hostKey: key, payload: payload, signature: Data())
        let bytes = try TabWatchWire.opened(target, offer, fingerprint: answerFingerprint, answer: unsigned)
        let connection = TabWatchConnection(id: UUID(), target: target, view: offer.view,
                                            offerFingerprint: offer.fingerprint, answerFingerprint: answerFingerprint,
                                            payloadDigest: digest(payload))
        state.withLock { $0.connection = connection }
        return TabWatchAnswer(hostKey: key, payload: payload, signature: try host.signature(for: bytes).derRepresentation)
    }

    func queue(_ bytes: Data, revision: UInt64, on connection: TabWatchConnection? = nil) throws {
        try state.withLock {
            guard let source = connection ?? $0.connection else { throw TabLinkError.expired }
            $0.queued = TabWatchPicture(connection: source, revision: revision, annexB: bytes)
        }
    }
}
#endif
