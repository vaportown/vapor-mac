// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporApp

final class LocalSystemReadingsTests: XCTestCase {
    private func sample(_ fields: [String: Any] = [:], at now: Date) throws -> Data {
        var wire: [String: Any] = ["version": 1, "observed_at_unix_ms": Int64(now.timeIntervalSince1970 * 1_000),
                                    "interval_ms": 250, "power": [String: Any]()]
        wire.merge(fields) { _, new in new }
        return try JSONSerialization.data(withJSONObject: wire)
    }

    func testDistinguishesZeroUnknownAndFreeMemory() throws {
        let now = Date()
        let data = try sample(["power": ["external_power": false, "battery_percent": 0],
                               "cpu_busy_basis_points": 0, "memory_total_bytes": 8_000_000,
                               "memory_free_bytes": 2_000_000, "thermal_pressure": "serious"], at: now)
        let rows = try LocalSystemReading.read(data, at: now).rows
        let values = Dictionary(uniqueKeysWithValues: rows.map { ($0.label, $0.value) })
        XCTAssertEqual(values["Power"], "On battery · 0%")
        XCTAssertEqual(values["CPU busy"], "0%")
        XCTAssertNotNil(values["Memory free"])
        XCTAssertNil(values["Memory available"])
        XCTAssertEqual(values["Upload"], "Unavailable")
        XCTAssertEqual(values["Thermal state"], "Serious")
    }

    func testMissingVaporDirectoryLabelsTheVolumeActuallyMeasured() throws {
        let now = Date()
        for (location, label) in [("existing_ancestor", "Vapor parent volume available"), ("existing_directory", "Vapor disk available")] {
            let data = try sample(["vapor_data_filesystem": ["total_bytes": 10_000, "available_bytes": 0,
                                                              "location": location]], at: now)
            let rows = try LocalSystemReading.read(data, at: now).rows
            let disk = try XCTUnwrap(rows.first { $0.label == label })
            XCTAssertNotEqual(disk.value, "Unavailable")
        }
    }

    func testRejectsStaleUnsupportedAndOversizedOutput() throws {
        let now = Date()
        for data in [try sample(at: now.addingTimeInterval(-16)), try sample(at: now.addingTimeInterval(3)),
                     try sample(["interval_ms": 0], at: now), try sample(["version": 2], at: now),
                     Data(repeating: 32, count: 16_385)] {
            XCTAssertThrowsError(try LocalSystemReading.read(data, at: now))
        }
    }
}
