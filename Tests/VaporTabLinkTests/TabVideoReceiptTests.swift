// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit) && canImport(VideoToolbox)
import CryptoKit
import Foundation
import XCTest
import os
@testable import VaporTabLink

// spec[ref view.remote.biometric-presence+2]
// spec[ref view.browser.embedded]
extension TabVideoTests {
    /// Shared with Vapor Browser. The four disposable X9.63 public keys
    /// and independent SHA-256 vectors fix the byte order across both packages.
    func testWatchMediaTranscriptMatchesBothPackages() throws {
        let host = try XCTUnwrap(Data(base64Encoded: "BAsMkz3GhPo1uuHZEDmyQbs7mzelhc9ad5sQe3uFBeT7+1h4iIn4kr3sN1hDEn3atGSjhdpky/9yL2aooZoGMZY="))
        let viewer = try XCTUnwrap(Data(base64Encoded: "BFbrwvqqznLzJvTw8LCEdsoIXoXQP2rU47aAa8jCdz2yM5FeeYtzKEWgQGDfQMg4GzEbNiEhXI2BJj4x3XyyIqs="))
        let viewerKey = try XCTUnwrap(Data(base64Encoded: "BNgWs/Tr727xc6CcPL60IjsNc8McDzzwvbqeflCXL7/yBzfVvHZdDww85GOJk09fnlyzV/x0wnJ6tbzlCN9mG0Y="))
        let hostKey = try XCTUnwrap(Data(base64Encoded: "BAEA3ocRj9xKmBEOX76GJBdSEiEjjDX2z+YZkqgGqYhKF1sgpzHUP3fyATny/R0DcTIH1nU1VBVl3TsBnFpQzpY="))
        let context = try TabContext(ownerID: "sample", hostID: "studio", hostDeviceID: "dev_host", deviceID: "dev_phone")
        let peer = try TabPeer(context: context, hostPublicKey: host, viewerPublicKey: viewer)
        let visit = try XCTUnwrap(UUID(uuidString: "12345678-9ABC-4DEF-ABCD-0123456789AB"))
        let id = try XCTUnwrap(UUID(uuidString: "ABCDEF12-3456-4789-A123-456789ABCDEF"))
        let handoff = "ABCDEFFF-1234-4A56-8AB0-0123456789AB"
        let view = Data("v7".utf8)
        let challenge = Data(repeating: 7, count: 32)
        let offer = Data(repeating: 1, count: 32)
        let answer = Data(repeating: 2, count: 32)
        let payload = Data("test-answer".utf8)
        let target = try TabWatchTarget(peer: peer, visit: visit, session: "s7", tab: "t7", handoff: handoff,
                                        page: TabWatchPage(task: "task7", document: "doc7", profile: "café"),
                                        origin: "https://example.invalid")
        let request = TabWatchOffer(target: target, view: view, challenge: challenge, fingerprint: offer,
                                    viewerKey: viewerKey, requestedAt: .now, expiresInMS: 60_000)
        let observed = TabWatchConnection(id: id, target: target, view: view, offerFingerprint: offer,
                                          answerFingerprint: answer, payloadDigest: digest(payload))
        let media = try TabWatchMedia(observed, offer: request, hostKey: hostKey)
        let nonce = Data(repeating: 8, count: 32)
        let picture = media.picture(nonce, revision: 0x0102_0304_0506_0708, timestamp: 0x90ab_cdef,
                                    annexB: Data([0, 0, 0, 1, 0x65, 0xab]))
        func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
        XCTAssertEqual(hex(media.binding), "b1295e2c42055619527dcda61cf3ee9406dd30b213ae6af01b42b80f6620a506")
        XCTAssertEqual(hex(digest(media.pulse(nonce))), "b5c313ce1851e228303dd672408ad6bf89891c346f5de67ad24006f11347807e")
        XCTAssertEqual(hex(digest(picture)), "5bc732b8e36b579e5a0a082a2849abab8acd5db2a0dd7a762084d508fc066c50")
    }

    func testWatchHostPulsesCannotKeepAStalePictureVisible() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.opened()
        try source.queue(key, revision: 1)
        let display = try await watch.receive()
        source.state.withLock { $0.now += .milliseconds(2_999) }
        try await source.pulse(watch)
        let live = await watch.pixels(for: display)
        XCTAssertNotNil(live)
        source.state.withLock { $0.now += .milliseconds(1) }
        let withdrawn = await watch.pixels(for: display)
        XCTAssertNil(withdrawn)
        XCTAssertNil(source.current())
        await watch.close()
    }

    func testWatchRejectsAStaleQueuedPictureBeforeDecode() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.opened()
        try source.queue(key, revision: 1)
        source.state.withLock { $0.now += .seconds(3) }
        try await refused { _ = try await watch.receive() }
        XCTAssertNil(source.current())
    }

    func testWatchPulseOverlappingDecodeKeepsTheSameConnection() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.opened()
        let nonce = try await watch.requestPulse()
        let signature = try source.signer.signature(for: source.media().pulse(nonce)).derRepresentation
        let update = OSAllocatedUnfairLock<Task<Void, Error>?>(initialState: nil)
        try source.queue(key, revision: 1)
        source.state.withLock { state in
            state.onTake = {
                update.withLock { $0 = Task { try await watch.acceptPulse(signature) } }
            }
        }
        let display = try await watch.receive()
        let task = try XCTUnwrap(update.withLock { $0 })
        try await task.value
        let pixels = await watch.pixels(for: display)
        XCTAssertLessThan(try intensity(XCTUnwrap(pixels)), 30)
        source.state.withLock { $0.pulse = nonce }
        try source.queue(delta, revision: 2)
        _ = try await watch.receive()
        await watch.close()
    }

    func testWatchPulseRefusesAnOverlapWrongKeyReplayOrLostSelection() async throws {
        for change in 0..<6 {
            let source = try TabWatchFixture()
            let watch = try await source.opened()
            try source.queue(key, revision: 1)
            let display = try await watch.receive()
            let nonce = try await watch.requestPulse()
            let statement = try source.media().pulse(nonce)
            let key = change == 0 ? source.host : source.signer
            let signature = try key.signature(for: statement).derRepresentation
            switch change {
            case 0: break // Pairing key in place of the signed view key.
            case 1:
                try await watch.acceptPulse(signature)
                _ = try await watch.requestPulse()
            case 2:
                try await refused { _ = try await watch.requestPulse() }
            case 3: source.state.withLock { $0.selected = nil }
            case 4: source.state.withLock { $0.now += .seconds(8) }
            default: source.state.withLock { $0.connection = nil }
            }
            try await refused { try await watch.acceptPulse(signature) }
            let withdrawn = await watch.pixels(for: display)
            XCTAssertNil(withdrawn)
            XCTAssertEqual(source.state.withLock { $0.closes }, 1)
        }
    }

    func testWatchDelayedPulseCannotExtendItsOwnChallenge() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.opened()
        let nonce = try await watch.requestPulse()
        let signature = try source.signer.signature(for: source.media().pulse(nonce)).derRepresentation
        source.state.withLock { $0.now += .milliseconds(7_999) }
        try await watch.acceptPulse(signature)
        source.state.withLock { $0.now += .milliseconds(1) }
        let live = await watch.revalidate()
        XCTAssertFalse(live)
        XCTAssertNil(source.current())
    }

    func testWatchAcceptsTimestampWrapAndRepeatedBytesWithFreshMetadata() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.opened()
        for (revision, timestamp) in [(1, UInt32.max), (2, 0), (9, 1)] {
            try source.queue(key, revision: UInt64(revision), timestamp: timestamp)
            let display = try await watch.receive()
            let pixels = await watch.pixels(for: display)
            XCTAssertLessThan(try intensity(XCTUnwrap(pixels)), 30)
        }
        await watch.close()
    }

    func testWatchRejectsChangedPictureBytesTimestampRevisionSignatureOrPulse() async throws {
        for change in 0..<8 {
            let source = try TabWatchFixture()
            let watch = try await source.opened()
            try source.queue(key, revision: 1)
            let display = try await watch.receive()
            try source.queue(delta, revision: 2, timestamp: 19)
            let original = try XCTUnwrap(source.state.withLock { $0.queued })
            var metadata = original.metadata
            switch change {
            case 0, 1: break
            case 2: metadata[7] ^= 1
            case 3: metadata[8] ^= 1
            case 4: metadata = Data(count: 7)
            case 5: metadata.append(0)
            case 6: metadata = Data(count: 81)
            default: try await source.pulse(watch)
            }
            let changed = TabWatchPicture(connection: original.connection, arrivedAt: original.arrivedAt,
                                          timestamp: change == 0 ? 20 : 19,
                                          metadata: metadata, annexB: change == 1 ? key : delta)
            source.state.withLock { $0.queued = changed }
            try await refused { _ = try await watch.receive() }
            let withdrawn = await watch.pixels(for: display)
            XCTAssertNil(withdrawn)
            XCTAssertNil(source.current())
        }
    }

    func testWatchRejectsMetadataFromAnotherBindingOnTheSameTick() async throws {
        for change in 0..<8 {
            let source = try TabWatchFixture()
            let watch = try await source.opened()
            let live = try XCTUnwrap(source.current())
            let page = try TabWatchPage(task: "task7", document: change == 0 ? "doc8" : "doc7",
                                        profile: change == 1 ? "cafe\u{301}" : "café")
            let target = try TabWatchTarget(peer: live.target.peer, visit: change == 2 ? UUID() : live.target.visit,
                                            session: "s7", tab: "t7", handoff: TabWatchFixture.handoff,
                                            page: page, origin: change == 3 ? "https://other.invalid" : live.target.origin)
            let old = TabWatchConnection(id: change == 4 ? UUID() : live.id, target: target, view: live.view,
                                         offerFingerprint: change == 5 ? random32() : live.offerFingerprint,
                                         answerFingerprint: change == 6 ? random32() : live.answerFingerprint,
                                         payloadDigest: change == 7 ? random32() : live.payloadDigest)
            try source.queue(key, revision: 1, on: old)
            // Keep the observed connection, tick, revision, and bytes identical.
            let oldPicture = try XCTUnwrap(source.state.withLock { $0.queued })
            let mixed = TabWatchPicture(connection: live, arrivedAt: oldPicture.arrivedAt,
                                        timestamp: oldPicture.timestamp,
                                        metadata: oldPicture.metadata, annexB: oldPicture.annexB)
            source.state.withLock { $0.queued = mixed }
            try await refused { _ = try await watch.receive() }
            XCTAssertNil(source.current())
        }
    }
}
#endif
