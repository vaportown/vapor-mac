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
        var now: ContinuousClock.Instant
        var pulse: Data?
        var selected: TabWatchTarget?
        var live: TabWatchVisit.Selection?
        var offer: TabWatchOffer?
        var connection: TabWatchConnection?
        var queued: TabWatchPicture?
        var onTake: (@Sendable () -> Void)?
        var withdrawOnTake = false
        var deselectOnTake = false
        var reads = 0
        var closes = 0
    }

    let state: OSAllocatedUnfairLock<State>
    let host = P256.Signing.PrivateKey()
    let viewer = P256.Signing.PrivateKey()
    let signer = P256.Signing.PrivateKey()
    var hostKey: Data { signer.publicKey.x963Representation }
    static let handoff = "ABCDEFFF-1234-4A56-8AB0-0123456789AB"
    static let request = "78dae8626c4899b496a49d379ee14ac6fd3a450666817627bb2b3cb6bad81645"
    let target: TabWatchTarget
    let original: TabWatchVisit.Selection
    let offer: TabWatchOffer
    let answerFingerprint: Data

    init(offerDigest: Data = Data(repeating: 1, count: 32), answerDigest: Data = Data(repeating: 2, count: 32),
         ttl: UInt64 = 60_000, handoff: String = TabWatchFixture.handoff, visit: UUID = UUID()) throws {
        let context = try TabContext(ownerID: "sample", hostID: "studio",
                                     hostDeviceID: "dev_host", deviceID: "dev_phone")
        let peer = try TabPeer(context: context, hostPublicKey: host.publicKey.x963Representation,
                               viewerPublicKey: viewer.publicKey.x963Representation)
        target = try TabWatchTarget(peer: peer, visit: visit, session: "s7", tab: "t7",
                                    handoff: handoff, page: TabWatchPage(task: "task7", document: "doc7", profile: "café"),
                                    origin: "https://example.invalid")
        original = try TabWatchVisit.Selection(accountVisit: UUID(), visit: target.visit, peer: peer, owner: "sample",
                                                host: "studio", session: "s7", task: "task7", createdAt: 42,
                                                tab: "t7", request: Self.request)
        let instant = ContinuousClock.now
        let key = P256.Signing.PrivateKey().publicKey.x963Representation
        offer = TabWatchOffer(target: target, view: Data("v7".utf8), challenge: random32(), fingerprint: offerDigest,
                              viewerKey: key, requestedAt: instant, expiresInMS: ttl)
        answerFingerprint = answerDigest
        state = OSAllocatedUnfairLock(initialState: State(now: instant, selected: target, live: original, offer: offer))
    }

    var selected: TabWatchTarget? { state.withLock { $0.selected } }
    func claim() -> TabWatchOffer? {
        state.withLock {
            let offer = $0.offer
            $0.offer = nil
            return offer
        }
    }

    func current() -> TabWatchConnection? {
        state.withLock { $0.connection }
    }

    func take() throws -> TabWatchPicture {
        try state.withLock {
            $0.reads += 1
            guard let picture = $0.queued else { throw TabLinkError.unavailable }
            $0.queued = nil
            $0.onTake?()
            $0.onTake = nil
            if $0.withdrawOnTake { $0.selected = nil }
            if $0.deselectOnTake { $0.live = nil }
            return picture
        }
    }

    func end() {
        state.withLock {
            $0.closes += 1
            $0.onTake = nil
            $0.selected = nil
            $0.queued = nil
            $0.connection = nil
            $0.pulse = nil
        }
    }

    func begin(_ selection: TabWatchVisit.Selection? = nil) async throws -> TabVideoWatch {
        let visit = TabWatchVisit(target: target, original: selection ?? original, current: { self.state.withLock { $0.live } })
        return try await TabVideoWatch.begin(visit, from: self, now: { self.state.withLock { $0.now } })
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

    func media(_ connection: TabWatchConnection? = nil) throws -> TabWatchMedia {
        guard let source = connection ?? current() else { throw TabLinkError.expired }
        return try TabWatchMedia(source, offer: offer, hostKey: hostKey)
    }

    func pulse(_ watch: TabVideoWatch) async throws {
        let nonce = try await watch.requestPulse()
        let signature = try signer.signature(for: media().pulse(nonce)).derRepresentation
        try await watch.acceptPulse(signature)
        state.withLock { $0.pulse = nonce }
    }

    func opened() async throws -> TabVideoWatch {
        let watch = try await begin()
        try await watch.open(proof: proof(watch), answer: answer())
        try await pulse(watch)
        return watch
    }

    func queue(_ annexB: Data, revision: UInt64, on connection: TabWatchConnection? = nil,
               timestamp: UInt32 = 0) throws {
        let media = try media(connection)
        let nonce = state.withLock { $0.pulse } ?? random32()
        let statement = media.picture(nonce, revision: revision, timestamp: timestamp, annexB: annexB)
        let metadata = try bytes(revision) + signer.signature(for: statement).derRepresentation
        try state.withLock {
            guard $0.connection != nil, $0.queued == nil else { throw TabLinkError.expired }
            $0.queued = TabWatchPicture(connection: media.connection, arrivedAt: $0.now,
                                         timestamp: timestamp, metadata: metadata, annexB: annexB)
        }
    }
}
#endif
