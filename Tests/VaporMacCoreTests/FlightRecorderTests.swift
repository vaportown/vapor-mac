// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class FlightRecorderTests: XCTestCase {
    func testRingBufferCapsAtMaxEventsAndHonorsLimit() {
        let recorder = FlightRecorder(logFileURL: nil, maxEvents: 200)
        for i in 0..<250 {
            recorder.record(
                level: i % 2 == 0 ? .info : .debug,
                event: "evt_\(i)",
                detail: "detail_\(i)",
                ms: i,
                nowSecs: UInt64(1_765_000_000 + i)
            )
        }

        let all = recorder.recent(limit: 500)
        XCTAssertEqual(all.count, 200)
        XCTAssertEqual(all.first?.event, "evt_50")
        XCTAssertEqual(all.last?.event, "evt_249")

        let tail = recorder.recent(limit: 5)
        XCTAssertEqual(tail.count, 5)
        XCTAssertEqual(tail.map(\.event), ["evt_245", "evt_246", "evt_247", "evt_248", "evt_249"])

        XCTAssertTrue(recorder.recent(limit: 0).isEmpty)
    }

    func testJSONLWritingAndAutoTruncationAtSizeCap() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vapor-flight-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logURL = tmpDir.appendingPathComponent("vapor-mac.jsonl")
        let recorder = FlightRecorder(logFileURL: logURL, maxEvents: 200, maxFileBytes: 512)
        XCTAssertEqual(FlightRecorder.defaultMaxFileBytes, 2 * 1024 * 1024)

        recorder.record(level: .info, event: "ws_connected", detail: "http://127.0.0.1:7845", nowSecs: 100)
        recorder.record(level: .warn, event: "ws_decode_error", detail: "bad json", ms: 4, nowSecs: 101)

        let initialRaw = try String(contentsOf: logURL, encoding: .utf8)
        let initialLines = initialRaw.split(separator: "\n")
        XCTAssertEqual(initialLines.count, 2)

        let decoder = JSONDecoder()
        let first = try decoder.decode(FlightEvent.self, from: Data(initialLines[0].utf8))
        let second = try decoder.decode(FlightEvent.self, from: Data(initialLines[1].utf8))
        XCTAssertEqual(first, FlightEvent(ts: 100, level: .info, event: "ws_connected", detail: "http://127.0.0.1:7845", ms: nil))
        XCTAssertEqual(second, FlightEvent(ts: 101, level: .warn, event: "ws_decode_error", detail: "bad json", ms: 4))

        // Write enough events to exceed the 512-byte cap and trigger auto-truncation.
        for i in 0..<25 {
            recorder.record(
                level: .info,
                event: "burst_\(i)",
                detail: String(repeating: "x", count: 40),
                ms: i,
                nowSecs: UInt64(200 + i)
            )
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
        let finalSize = try XCTUnwrap(attrs[.size] as? UInt64)
        XCTAssertLessThanOrEqual(finalSize, 512)

        let finalRaw = try String(contentsOf: logURL, encoding: .utf8)
        let finalLines = finalRaw.split(separator: "\n")
        XCTAssertFalse(finalLines.isEmpty)
        let lastEvent = try decoder.decode(FlightEvent.self, from: Data(finalLines.last!.utf8))
        XCTAssertEqual(lastEvent.event, "burst_24")

        let previousURL = logURL.appendingPathExtension("1")
        let previousRaw = try String(contentsOf: previousURL, encoding: .utf8)
        XCTAssertFalse(previousRaw.isEmpty, "The rolled-over history is kept in <name>.1.")
        XCTAssertLessThanOrEqual(try XCTUnwrap(FileManager.default.attributesOfItem(atPath: previousURL.path)[.size] as? UInt64), 512)
    }

    func testDiagnosticsSnapshotEncodingRoundTrip() throws {
        let events = [
            FlightEvent(ts: 1_765_000_001, level: .info, event: "ws_connected", detail: "http://127.0.0.1:17845", ms: 12),
            FlightEvent(ts: 1_765_000_002, level: .error, event: "probe_failed", detail: "HTTP 503", ms: 85),
        ]
        let snapshot = DiagnosticsSnapshot(
            capturedAtSecs: 1_765_000_010,
            daemonURL: "http://127.0.0.1:17845",
            browserURL: "http://127.0.0.1:17846",
            connectionState: "connected",
            accountCount: 3,
            readyAccountCount: 2,
            activeTaskCount: 1,
            totalTaskCount: 2,
            browserSummary: "running v0.1.0 (2 tabs, 2 profiles)",
            errorMessage: nil,
            recentEvents: events
        )

        let data = try snapshot.prettyJSONData()
        let decoded = try JSONDecoder().decode(DiagnosticsSnapshot.self, from: data)
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.version, VaporMacVersion.current)
        XCTAssertEqual(decoded.buildNumber, VaporMacVersion.buildNumber)
    }

    func testDefaultPaths() {
        let logURL = FlightRecorder.defaultLogFileURL(homeDirectory: "/Users/dev")
        XCTAssertEqual(logURL.path, "/Users/dev/Library/Logs/vapor-mac.jsonl")
        let stateURL = FlightRecorder.defaultStateFileURL(homeDirectory: "/Users/dev")
        XCTAssertEqual(stateURL.path, "/Users/dev/Library/Logs/vapor-mac-state.json")
    }
}
