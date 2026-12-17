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
