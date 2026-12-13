// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import Foundation
import XCTest
@testable import VaporMacCore

final class PairedDeviceCacheTests: XCTestCase, @unchecked Sendable {
    func testForumRefusalOnlyRemovesTheDeniedHostAfterQueuedSaves() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.test")!, token: "fixture")
        let cache = try XCTUnwrap(PairedDeviceCache(mode: mode, root: root))
        let denied = "forum:host:café", other = "forum:host:cafe\u{301}"
        cache.save("sessions", name: "sessions")
        cache.save("other", name: other)
        cache.save("private", name: denied)
        cache.clear(name: denied)
        let reopened = try XCTUnwrap(PairedDeviceCache(mode: mode, root: root))
        let removed = await reopened.load(String.self, name: denied)
        let kept = await reopened.load(String.self, name: other)
        let sessions = await reopened.load(String.self, name: "sessions")
        XCTAssertNil(removed)
        XCTAssertEqual(kept, "other")
        XCTAssertEqual(sessions, "sessions")
        reopened.save("fresh", name: denied)
        let refreshed = await reopened.load(String.self, name: denied)
        XCTAssertEqual(refreshed, "fresh")
    }

    func testConfirmedReadsStayWithinPairingAndOriginAndClearOnRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func cache(_ token: String, _ origin: String = "https://example.test") throws -> PairedDeviceCache {
            try XCTUnwrap(PairedDeviceCache(mode: .cloudRelay(baseURL: URL(string: origin)!, token: token), root: root))
        }
        let own = try cache("paired-test-one")
        own.save("private sample", name: "sessions")
        let revived = await (try cache("paired-test-one")).load(String.self, name: "sessions")
        XCTAssertEqual(revived, "private sample")
        let other = await (try cache("paired-test-two")).load(String.self, name: "sessions")
        let alternate = await (try cache("paired-test-one", "https://other.test")).load(String.self, name: "sessions")
        XCTAssertNil(other)
        XCTAssertNil(alternate)
        own.clear()
        let after = await own.load(String.self, name: "sessions")
        XCTAssertNil(after)
    }
}
#endif
