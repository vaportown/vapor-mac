// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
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

    @MainActor
    private func element(_ item: NSObject, _ id: String, depth: Int = 0) -> AnyObject? {
        guard depth < 24 else { return nil }
        if (item as AnyObject).accessibilityIdentifier?() == id { return item }
        let selector = NSSelectorFromString("accessibilityChildren")
        guard item.responds(to: selector),
              let children = item.perform(selector)?.takeUnretainedValue() as? NSArray else { return nil }
        for case let child as NSObject in children {
            if let found = element(child, id, depth: depth + 1) { return found }
        }
        return nil
    }
    @MainActor
    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate())
    }

    @MainActor
    func testNativeDisclosureStartsAndCancelsOneRead() async throws {
        var starts = 0
        var cancellations = 0
        let view = LocalSystemReadingsSection(visible: true) {
            starts += 1
            do { try await Task.sleep(for: .seconds(30)) }
            catch { cancellations += 1; throw error }
            throw CancellationError()
        }
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        let frame = NSRect(x: 0, y: 0, width: 480, height: 320)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(starts, 0)
        let show = try XCTUnwrap(element(host, "vapor.settings.systemReadings"))
        XCTAssertEqual(show.accessibilityPerformPress?(), true)
        try await wait { starts == 1 }
        let hide = try XCTUnwrap(element(host, "vapor.settings.systemReadings"))
        XCTAssertEqual(hide.accessibilityPerformPress?(), true)
        try await wait { cancellations == 1 }
        XCTAssertEqual(starts, 1)
        withExtendedLifetime(window) {}
    }
    @MainActor
    func testOldValuesDisappearWhileNextReaderIsStillRunning() async throws {
        var reads = 0
        let view = LocalSystemReadingsSection(visible: true, refreshInterval: .milliseconds(15)) {
            reads += 1
            if reads == 1 { return try self.sample(at: Date().addingTimeInterval(-14)) }
            try await Task.sleep(for: .seconds(30))
            throw CancellationError()
        }
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        let frame = NSRect(x: 0, y: 0, width: 480, height: 520)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        let show = try XCTUnwrap(element(host, "vapor.settings.systemReadings"))
        XCTAssertEqual(show.accessibilityPerformPress?(), true)
        try await wait { reads == 2 && self.element(host, "vapor.settings.systemReadings.values") != nil }
        try await wait { self.element(host, "vapor.settings.systemReadings.values") == nil
            && self.element(host, "vapor.settings.systemReadings.status") != nil }
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(show.accessibilityPerformPress?(), true)
        withExtendedLifetime(window) {}
    }

    @MainActor
    func testCurrentCLIReadingAppearsInTheNativeCard() async throws {
        var commands = 0
        let view = LocalSystemReadingsSection(visible: true) {
            commands += 1
            if let program = ProcessInfo.processInfo.environment["VAPOR_TEST_HOST_HEALTH_CLI"] {
                return try await CloudHostLinker.run(executable: program, arguments: ["host", "health", "--json"],
                                                     endpoint: .defaultLocal, timeout: .seconds(3))
            }
            return try self.sample(["cpu_busy_basis_points": 1250, "power": ["external_power": true]], at: Date())
        }
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        let frame = NSRect(x: 0, y: 0, width: 460, height: 520)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        let button = try XCTUnwrap(element(host, "vapor.settings.systemReadings"))
        XCTAssertEqual(button.accessibilityPerformPress?(), true)
        try await wait { self.element(host, "vapor.settings.systemReadings.values") != nil }
        XCTAssertEqual(commands, 1)
        XCTAssertEqual(button.accessibilityPerformPress?(), true)
        try await wait { self.element(host, "vapor.settings.systemReadings.values") == nil }
        withExtendedLifetime(window) {}
    }

}
