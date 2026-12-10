// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import Foundation
import XCTest
@testable import VaporMacCore

final class CompanionProjectPaletteTests: XCTestCase {
    func testPairsKeepProjectSlotsAcrossRestartAndDeleteOnlyTheirOwnRecord() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = try XCTUnwrap(URL(string: "https://fixture.invalid"))
        let first = RelayConnectionMode.cloudRelay(baseURL: base, token: "fixture-one")
        let second = RelayConnectionMode.cloudRelay(baseURL: base, token: "fixture-two")
        let early = ProjectPalette.Sighting(project: "Client-North-Work", firstSeenAtMs: 1, lastActiveAtMs: 5)
        let late = ProjectPalette.Sighting(project: "Client-South-Work", firstSeenAtMs: 2, lastActiveAtMs: 5)
        let writer = CompanionProjectPalette(directory: directory)
        let initial = try await writer.slots([late, early], nowMs: 5, mode: first)
        XCTAssertEqual(initial, [early.project: 1, late.project: 2])
        let restored = CompanionProjectPalette(directory: directory)
        let reopened = try await restored.slots([late], nowMs: 6, mode: first)
        XCTAssertEqual(reopened, initial)
        let other = try await restored.slots([late], nowMs: 6, mode: second)
        XCTAssertEqual(other, [late.project: 1])
        try await restored.eraseLocalData(for: first)
        let removed = try await writer.slots([], nowMs: 7, mode: first)
        let retained = try await writer.slots([], nowMs: 7, mode: second)
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(retained, other)

        let opaqueFiles = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey])!
        let stored = try XCTUnwrap(opaqueFiles.compactMap { $0 as? URL }.first {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        })
        let bytes = try Data(contentsOf: stored)
        XCTAssertNil(bytes.range(of: Data(late.project.utf8)))
        let damaged = Data(bytes.dropLast())
        try damaged.write(to: stored)
        do {
            _ = try await restored.slots([early], nowMs: 8, mode: second)
            XCTFail("A damaged record must be preserved")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: stored), damaged)
    }
}
#endif
