// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import QuartzCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class ReaderDisplayPassTests: XCTestCase {
    func testWheelVisitsTheSameExtentAtEveryDisplayRate() throws {
        for hz in 1...120 {
            let count = try XCTUnwrap(ScrollCadence(maximum: hz)).framesPerPass
            let positions = (0...count).map { ReaderDisplayPass.position($0, count: count) }
            XCTAssertEqual(positions.first, 0)
            XCTAssertEqual(positions[count / 2], 360)
            XCTAssertEqual(positions.last, 0)
            XCTAssertTrue(zip(positions, positions.dropFirst()).allSatisfy { $0 != $1 })
        }
    }

    // spec[ref session.timeline.chapter-reader] spec[ref session.grid.scale]
    func testOffscreenSelectionFirstReplyAndContinuousWheelKeepTheSameSession() async throws {
        let app = NSApplication.shared
        let original = app.activationPolicy()
        _ = app.setActivationPolicy(.prohibited)
        defer { _ = app.setActivationPolicy(original) }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected an offscreen reader") }
        VaporFonts.register()
        let rect = NSRect(origin: .zero, size: ReaderDisplayPass.size)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let cadence = try XCTUnwrap(ScrollCadence(maximum: 120))
        let pass = try ReaderDisplayPass(window: window, cadence: cadence)
        let deadline = ContinuousClock.now + .seconds(20)
        while !pass.finished, ContinuousClock.now < deadline {
            pass.host.layoutSubtreeIfNeeded()
            pass.advance(target: CACurrentMediaTime() + 1.0 / Double(cadence.hz))
            try await Task.sleep(for: .milliseconds(6))
        }
        XCTAssertFalse(window.isVisible)
        guard pass.finished else {
            let details = pass.failureDetails()
            return XCTFail("The hidden reader did not finish the wheel sweep. \(details)")
        }
        let data = try await pass.receipt()
        let start = try XCTUnwrap(data["firstWheelIndex"] as? Int)
        XCTAssertGreaterThanOrEqual(start, 2)
        XCTAssertEqual(data["visibleThroughout"] as? Bool, false)
        XCTAssertEqual(data["deadlineStatus"] as? String, "unscored")
        XCTAssertEqual(data["presentationMeasured"] as? Bool, false)
        XCTAssertGreaterThan(try XCTUnwrap(data["selectionCostMs"] as? Double), 0)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(data))
        for key in ["targetLeadMs", "moveCostMs", "measuredIntervalsMs", "mainThreadMs"] {
            XCTAssertEqual((data[key] as? [Double])?.count, start + cadence.framesPerPass, key)
        }
    }
}
