// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import Foundation
import XCTest
@testable import VaporMacCore

final class PairedDeviceCacheTests: XCTestCase, @unchecked Sendable {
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
