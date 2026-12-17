// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit) && canImport(VideoToolbox)
import CryptoKit
import Foundation
import XCTest
@testable import VaporTabLink

// spec[verify view.remote.biometric-presence+2]
// spec[ref view.browser.embedded]
extension TabVideoTests {
    func refused(_ operation: () async throws -> Void, file: StaticString = #filePath,
                         line: UInt = #line) async throws {
        do {
            try await operation()
            XCTFail("Unexpected access", file: file, line: line)
        } catch is TabLinkError {}
    }

    func testWatchStatementsMatchRust() throws {
        let peer = try TabWatchFixture(handoff: "h7")
        let offer = TabWatchOffer(target: peer.target, view: Data("v7".utf8), challenge: Data(repeating: 7, count: 32),
                                  fingerprint: peer.offer.fingerprint, viewerKey: Data("viewer-key".utf8),
                                  requestedAt: .now, expiresInMS: 60_000)
        let answer = TabWatchAnswer(hostKey: Data("host-key".utf8), payload: Data("test-answer".utf8), signature: Data())
        let presence = try TabWatchWire.presence(peer.target, offer, at: 5)
        let opened = try TabWatchWire.opened(peer.target, offer, fingerprint: peer.answerFingerprint, answer: answer)
        func hex(_ data: Data) -> String { digest(data).map { String(format: "%02x", $0) }.joined() }
        // Raw bytes from vapor_view::wire::{presence_statement, host_open_statement}.
        XCTAssertEqual(presence.count, 183)
        XCTAssertEqual(hex(presence), "53ef25508892156560541c412481b6f1fc17f199d645853c185165f53da38570")
        XCTAssertEqual(opened.count, 193)
        XCTAssertEqual(hex(opened), "cb86b50b60a0e9ffdd92a4c678103ae09dbbc287184368a14908996e0984f434")
    }

    func testWatchClaimsOnceAndDeliversOnlyIncreasingImages() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.begin()
        try await refused { _ = try await source.begin() }
        let response = try source.answer()
        let proof = try source.proof(watch)
        try await watch.open(proof: proof, answer: response)
        try await source.pulse(watch)
        for (revision, bytes, white) in [(1, key, false), (2, delta, true), (9, key, false)] {
            try source.queue(bytes, revision: UInt64(revision))
            let display = try await watch.receive()
            let pixels = await watch.pixels(for: display)
            XCTAssertEqual(display.origin, source.target.origin)
            XCTAssertEqual(try intensity(XCTUnwrap(pixels)) > 200, white)
        }
        try source.queue(key, revision: 9)
        try await refused { _ = try await watch.receive() }
        try await refused { try await watch.open(proof: proof, answer: response) }
        await watch.close()
        XCTAssertEqual(source.state.withLock { $0.closes }, 1)
        XCTAssertNil(source.current())
    }

    func testWatchRejectsAnAlteredProofOrAnswerAndConsumesTheAttempt() async throws {
        for change in 0..<5 {
            let source = try TabWatchFixture()
            let watch = try await source.begin()
            let response = try source.answer()
            var signature = response.signature
            var proof = try source.proof(watch)
            var payload = response.payload
            switch change {
            case 0: proof = try source.host.signature(for: watch.presence).derRepresentation
            case 1: proof = try source.viewer.signature(for: watch.presence + Data([0])).derRepresentation
            case 2: signature[0] ^= 1
            case 3:
                payload.append(32) // Same JSON, different signed bytes.
                _ = try source.signed(key: source.hostKey, payload: payload)
            default: signature = Data(repeating: 0, count: 73)
            }
            let wrong = TabWatchAnswer(hostKey: response.hostKey, payload: payload, signature: signature)
            try await refused { try await watch.open(proof: proof, answer: wrong) }
            try await refused { try await watch.open(proof: source.proof(watch), answer: response) }
            XCTAssertEqual(source.state.withLock { $0.closes }, 1)
            XCTAssertEqual(source.state.withLock { $0.reads }, 0)
        }
    }

    func testWatchRefusesWrongSignedFieldsAndUnusableViewKeys() async throws {
        let responses: [(TabWatchFixture) throws -> TabWatchAnswer] = [
            { try $0.answer(view: "v8") }, { try $0.answer(sequence: 2) }, { try $0.answer(kind: "restart") },
            { try $0.answer(idle: 0) }, { try $0.answer(absolute: 0) },
            { try $0.answer(key: Data(repeating: 4, count: 65)) }, { try $0.answer(key: $0.offer.viewerKey) },
            { try $0.answer(key: $0.target.peer.hostPublicKey) }, { try $0.answer(key: $0.target.peer.viewerPublicKey) },
            { try $0.signed(key: $0.hostKey, payload: $0.answer(key: $0.offer.viewerKey).payload) }
        ]
        for reply in responses {
            let source = try TabWatchFixture()
            let watch = try await source.begin()
            let answer = try reply(source)
            try await refused { try await watch.open(proof: source.proof(watch), answer: answer) }
            XCTAssertEqual(source.state.withLock { $0.reads }, 0)
        }
    }

    func testWatchRequiresFreshChallengeAndValidOfferBeforePresence() async throws {
        for ttl: UInt64 in [0, 60_001] {
            let source = try TabWatchFixture(ttl: ttl)
            try await refused { _ = try await source.begin() }
            XCTAssertEqual(source.state.withLock { $0.closes }, 1)
        }
        for fingerprint in [Data(count: 32), Data(repeating: 1, count: 31)] {
            let source = try TabWatchFixture(offerDigest: fingerprint)
            try await refused { _ = try await source.begin() }
        }
        let source = try TabWatchFixture(ttl: 10)
        let watch = try await source.begin()
        let response = try source.answer()
        source.state.withLock { $0.now += .milliseconds(10) }
        try await refused { try await watch.open(proof: source.proof(watch), answer: response) }
    }

    func testWatchRefusesMismatchedAndReplacedConnections() async throws {
        for change in 0..<4 {
            let source = try TabWatchFixture()
            let watch = try await source.begin()
            let response = try source.answer()
            let old = try XCTUnwrap(source.current())
            let other = TabWatchConnection(id: UUID(), target: old.target, view: old.view,
                                           offerFingerprint: change == 0 ? random32() : old.offerFingerprint,
                                           answerFingerprint: change == 1 ? random32() : old.answerFingerprint,
                                           payloadDigest: old.payloadDigest)
            if change < 2 {
                source.state.withLock { $0.connection = other }
                try await refused { try await watch.open(proof: source.proof(watch), answer: response) }
            } else {
                try await watch.open(proof: source.proof(watch), answer: response)
                try await source.pulse(watch)
                if change == 2 { source.state.withLock { $0.connection = other } }
                try source.queue(key, revision: 1, on: change == 2 ? old : other)
                try await refused { _ = try await watch.receive() }
            }
            XCTAssertEqual(source.state.withLock { $0.closes }, 1)
        }
    }

    func testWatchRejectsAChangedSelectionBeforeTheNextRead() async throws {
        for change in 0..<5 {
            let source = try TabWatchFixture()
            let watch = try await source.opened()
            try source.queue(key, revision: 1)
            let changed = try TabWatchTarget(peer: source.target.peer, visit: change == 0 ? UUID() : source.target.visit,
                                             session: change == 1 ? "s8" : "s7", tab: change == 2 ? "t8" : "t7",
                                             handoff: change == 3 ? "h8" : TabWatchFixture.handoff,
                                             page: source.target.page, origin: change == 4 ? "https://other.invalid" : "https://example.invalid")
            source.state.withLock { $0.selected = changed }
            try await refused { _ = try await watch.receive() }
            XCTAssertEqual(source.state.withLock { $0.reads }, 0)
            XCTAssertNil(source.state.withLock { $0.queued })
        }
    }

    func testWatchDiscardsAnInFlightPictureOnWithdrawal() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.opened()
        try source.queue(key, revision: 1)
        source.state.withLock { $0.withdrawOnTake = true }
        try await refused { _ = try await watch.receive() }
        XCTAssertEqual(source.state.withLock { $0.reads }, 1)
        XCTAssertEqual(source.state.withLock { $0.closes }, 1)
    }

    func testWatchRequiresIndependentHostPulseBeforeAnyRead() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.begin()
        try await watch.open(proof: source.proof(watch), answer: source.answer())
        try source.queue(key, revision: 1)
        try await refused { _ = try await watch.receive() }
        XCTAssertEqual(source.state.withLock { $0.reads }, 0)
        XCTAssertEqual(source.state.withLock { $0.closes }, 1)
    }

    func testWatchMediaNeverRenewsADeadline() async throws {
        for (idle, absolute, end) in [(120_000, 600_000, 8_000), (20, 30, 20), (30, 20, 20)] {
            let source = try TabWatchFixture()
            let watch = try await source.begin()
            let response = try source.answer(idle: idle, absolute: absolute)
            try await watch.open(proof: source.proof(watch), answer: response)
            try await source.pulse(watch)
            source.state.withLock { $0.now += .milliseconds(end - 1) }
            try source.queue(key, revision: 1)
            _ = try await watch.receive()
            source.state.withLock { $0.now += .milliseconds(1) }
            try await refused { _ = try await watch.receive() }
            XCTAssertEqual(source.state.withLock { $0.reads }, 1)
        }
    }

    func testWatchEndsIdleConnectionAndDiscardsQueuedPictureWithoutARead() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.opened()
        try source.queue(key, revision: 1)
        source.state.withLock { $0.now += .seconds(8) }
        let timeout = ContinuousClock.now + .seconds(2)
        while source.current() != nil, ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(source.current())
        XCTAssertNil(source.state.withLock { $0.queued })
        XCTAssertEqual(source.state.withLock { $0.reads }, 0)
        await watch.close()
        XCTAssertEqual(source.state.withLock { $0.closes }, 1)
    }

    func testWatchCannotReviveAnExpiredHeartbeatAfterSuspension() async throws {
        for elapsed in [7_999, 8_000] {
            let source = try TabWatchFixture()
            let watch = try await source.opened()
            source.state.withLock { $0.now += .milliseconds(elapsed) }
            if elapsed == 8_000 {
                try await refused { try await source.pulse(watch) }
                XCTAssertEqual(source.state.withLock { $0.reads }, 0)
            } else {
                try await source.pulse(watch)
                try source.queue(key, revision: 1)
                _ = try await watch.receive()
                source.state.withLock { $0.now += .milliseconds(2) }
                try source.queue(delta, revision: 2)
                let display = try await watch.receive()
                let pixels = await watch.pixels(for: display)
                XCTAssertGreaterThan(try intensity(XCTUnwrap(pixels)), 225)
            }
            await watch.close()
        }
    }
}
#endif
