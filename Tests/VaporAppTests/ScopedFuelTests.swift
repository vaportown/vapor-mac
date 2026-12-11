// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporMacCore
@testable import VaporUI

private enum FuelFixture {
    static let grant = "f-" + String(repeating: "a", count: 32)
    static let start = 1_800_000_000
    static func id(_ n: Int) -> String { "m-" + String(format: "%032x", n) }
    static func revision(_ n: Int) -> String { "v-" + String(format: "%032x", n) }
    static func mark(_ i: Int, revision: Int = 1) -> [String: Any] {
        ["id": id(i), "revision": self.revision(revision), "start_secs": start + 100 * i,
         "measured_microfuel": i == 0 ? "455000" : "0", "measured_passes": (i == 0 || i == 2) ? 1 : 0,
         "unpriced_passes": i == 1 ? 1 : 0]
    }
    static func series(changed: Bool = false) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["window": ["start_secs": start, "bucket_secs": 100, "buckets": 4],
            "marks": (0..<4).map { mark($0, revision: changed && $0 == 0 ? 2 : 1) }])
    }
}
private actor FuelWrites {
    var operations: [String] = []
    func send(_ op: ScopedFuelField.Operation, _ body: Data) throws -> Data {
        operations.append(op.rawValue)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        switch op {
        case .prepare:
            return try JSONSerialization.data(withJSONObject: [
                "request_id": try XCTUnwrap(json["request_id"]), "receipt": "p-" + String(repeating: "a", count: 32),
                "mark": FuelFixture.mark(0), "end_secs": FuelFixture.start + 100])
        case .save: throw ScopedSessionsReaderError.unavailable // acknowledgement lost after commit
        case .status: return Data(#"{"state":"saved"}"#.utf8)
        default: throw ScopedSessionsReaderError.unavailable
        }
    }
}
private actor DelayedFuelRead {
    var waiting = false
    var continuation: CheckedContinuation<Data, Never>?
    func read() async -> Data {
        await withCheckedContinuation { waiting = true; continuation = $0 }
    }
    func finish(_ data: Data) { continuation?.resume(returning: data); continuation = nil }
}

@MainActor
final class ScopedFuelTests: XCTestCase {
    func testPublishedUnitsWideIntegerBoundsAndEditGrammar() throws {
        let bytes = try FuelFixture.series()
        let series = try ScopedFuelSeries(canonical: bytes)
        XCTAssertEqual(series.quantity, "0.455 Fuel measured · 2 measured passes · 1 unpriced")
        XCTAssertEqual(series.marks[1].quantity, "Fuel unknown · 0 measured passes · 1 unpriced")
        XCTAssertEqual(series.marks[2].quantity, "0 Fuel measured · 1 measured pass · 0 unpriced")
        XCTAssertEqual(series.marks[3].quantity, "0 Fuel · 0 measured passes · 0 unpriced")
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var marks = try XCTUnwrap(wire["marks"] as? [[String: Any]])
        marks[0]["measured_microfuel"] = "18446744073709551614"
        marks[0]["measured_passes"] = 2
        wire["marks"] = marks
        let large = try ScopedFuelSeries(canonical: JSONSerialization.data(withJSONObject: wire))
        XCTAssertTrue(large.quantity.hasPrefix("18446744073709.551614 Fuel measured"))
        marks.swapAt(0, 1); wire["marks"] = marks
        XCTAssertThrowsError(try ScopedFuelSeries(canonical: JSONSerialization.data(withJSONObject: wire)))
        XCTAssertThrowsError(try ScopedFuelSeries(canonical: Data(repeating: 32, count: 16_385)))
        let layout = try ScopedSessionsLayout.validated(nil)
        let edit = ScopedFuelPresentation.document(revision: layout.revision)
        let instance = UUID(), generation = UUID()
        func accepts(_ source: String) -> Bool {
            ScopedFuelPresentation(source: source, layout: layout, instance: instance, generation: generation) != nil
        }
        XCTAssertTrue(accepts(edit))
        for bad in [edit.replacingOccurrences(of: "sessions", with: "\u{feff}sessions"),
                    edit.replacingOccurrences(of: "showFuelWindow", with: "\u{feff}showFuelWindow"),
                    edit.replacingOccurrences(of: "\"sessions\"", with: "\"missions\""),
                    edit.replacingOccurrences(of: ":\"showFuelWindow\"", with: ":\"showFuelWindow\",\"host\":\"other\""),
                    edit.replacingOccurrences(of: "\"baseRevision\":1", with: "\"baseRevision\":1.0"),
                    edit.replacingOccurrences(of: "\"viewId\":", with: "\"viewId\":\"sessions\",\"viewId\":")] {
            XCTAssertFalse(accepts(bad))
        }
    }

    func testNewMountOfflineAndChangedRevisionWithdrawSelectionAndOldResponses() async throws {
        let source = try ScopedFuelSource(host: "studio", grant: FuelFixture.grant)
        let old = DelayedFuelRead()
        let display = ScopedFuelDisplay()
        let slow = Task { await display.read(ScopedFuelReader(source: source) { await old.read() }) }
        while !(await old.waiting) { await Task.yield() }
        await display.read(ScopedFuelReader(source: source) { try FuelFixture.series(changed: true) })
        let newer = try XCTUnwrap(display.series?.marks.first)
        display.select(newer)
        await old.finish(try FuelFixture.series())
        await slow.value
        XCTAssertEqual(display.selectedPoint?.revision, FuelFixture.revision(2))
        await display.read(ScopedFuelReader(source: source) { try FuelFixture.series() }, backgroundRefresh: true)
        XCTAssertNil(display.selection)
        let current = try XCTUnwrap(display.series?.marks.first)
        display.select(current)
        let different = try ScopedFuelSource(host: "other", grant: FuelFixture.grant)
        await display.read(ScopedFuelReader(source: different) { try FuelFixture.series() })
        XCTAssertNil(display.selectedPoint)
        await display.read(ScopedFuelReader(source: different) { throw ScopedSessionsReaderError.unavailable })
        XCTAssertEqual(display.phase, .unavailable)
        XCTAssertNil(display.series)
    }

    func testPrepareAndSaveRequireSeparateActionsAndLostAcknowledgementOnlyReadsStatus() async throws {
        let owner = FuelWrites()
        let field = ScopedFuelField { operation, body in try await owner.send(operation, body) }
        let source = try ScopedFuelSource(host: "studio", grant: FuelFixture.grant)
        let reader = ScopedFuelReader(source: source) { try FuelFixture.series() }
        let model = ScopedFuelDisplay()
        await model.read(reader)
        model.select(try XCTUnwrap(model.series?.marks.first))
        let instance = UUID()
        await model.prepare(field: field, source: source, project: "*", comment: "", instance: instance, layoutRevision: 1)
        var calls = await owner.operations
        XCTAssertEqual(calls, [])
        await model.prepare(field: field, source: source, project: "review", comment: "Decide after the measured pass",
                            instance: instance, layoutRevision: 1)
        XCTAssertEqual(model.saveState, .review)
        XCTAssertEqual(model.review?.comment, "Decide after the measured pass")
        await model.save(field: field)
        XCTAssertEqual(model.saveState, .uncertain)
        XCTAssertNil(model.review)
        await model.save(field: field)
        await model.read(reader)
        await model.check(field: field)
        XCTAssertEqual(model.saveState, .saved)
        calls = await owner.operations
        XCTAssertEqual(calls, ["prepare", "save", "status"])
    }

    func testReviewingRemovalUsesOnlyTheLastAuthorizedPage() throws {
        let id = String(repeating: "1", count: 32)
        let item: [String: Any] = ["request_id": id, "source": ["host_id": "studio", "project": "review",
            "grant_id": FuelFixture.grant, "mark_id": FuelFixture.id(0), "revision": FuelFixture.revision(1)],
            "comment": "Review sample", "surface": ["view_id": "sessions", "instance_id": "test", "revision": 1,
            "component_id": "point"], "mark": FuelFixture.mark(0), "end_secs": FuelFixture.start + 100]
        func result(_ items: [[String: Any]]) throws -> ScopedFuelField.Page {
            try JSONDecoder().decode(ScopedFuelField.Page.self, from: JSONSerialization.data(withJSONObject: ["items": items]))
        }
        var selection = SavedFuelPointSelection()
        let full = try result([item])
        for replaced in [try result([]), nil] {
            selection.replace(with: full)
            selection.review(id)
            XCTAssertEqual(selection.selected?.comment, "Review sample")
            selection.replace(with: replaced)
            XCTAssertNil(selection.selected)
            XCTAssertNil(selection.takeRemoval())
            selection.replace(with: full)
            XCTAssertNil(selection.selected)
        }
        selection.review(id)
        XCTAssertEqual(selection.takeRemoval(), id)
        XCTAssertNil(selection.takeRemoval())
    }

    func testRenderedNativeChartSelectsAnExactPointWithoutAnyWriteCapability() async throws {
        let source = try ScopedFuelSource(host: "studio", grant: FuelFixture.grant)
        let reader = ScopedFuelReader(source: source) { try FuelFixture.series() }
        let instance = UUID()
        func mounted(_ reader: ScopedFuelReader) -> some View {
            ScopedFuelView(approvedReader: reader, instance: instance, revision: 1)
                .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
        }
        let root = mounted(reader)
        let rect = NSRect(x: 0, y: 0, width: 355, height: 680)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root)
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }
        func match(_ id: String, _ element: NSObject) -> NSObject? {
            var visited = Set<ObjectIdentifier>()
            func visit(_ item: NSObject) -> NSObject? {
                guard visited.count < 512, visited.insert(ObjectIdentifier(item)).inserted else { return nil }
                if (item as AnyObject).accessibilityIdentifier?() == id { return item }
                for name in ["accessibilityChildrenInNavigationOrder", "accessibilityChildren"] {
                    let selector = NSSelectorFromString(name)
                    guard item.responds(to: selector),
                          let children = item.perform(selector)?.takeUnretainedValue() as? NSArray else { continue }
                    for case let child as NSObject in children { if let node = visit(child) { return node } }
                }
                return nil
            }
            return visit(element)
        }
        func wait(_ id: String) async throws -> NSObject {
            let clock = ContinuousClock(), deadline = ContinuousClock.now + .seconds(4)
            while clock.now < deadline {
                host.layoutSubtreeIfNeeded()
                if let node = match(id, host) { return node }
                try await Task.sleep(for: .milliseconds(16))
            }
            return try XCTUnwrap(match(id, host), "Missing " + id)
        }
        let point = try await wait("scoped-fuel-" + FuelFixture.id(0))
        XCTAssertTrue((point as AnyObject).accessibilityPerformPress?() == true)
        _ = try await wait("scoped-fuel-read-only")
        XCTAssertNil(match("scoped-fuel-confirm", host))
        if let output = ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] {
            let raster = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: raster)
            try XCTUnwrap(raster.representation(using: .png, properties: [:])).write(
                to: URL(fileURLWithPath: output).appendingPathComponent("native-reviewed-fuel.png"))
        }
        // Same host, grant and outer view shape. Only the substituted reader changes.
        let delayed = DelayedFuelRead()
        let replacement = DelayedFuelRead()
        host.rootView = mounted(ScopedFuelReader(source: source) { await delayed.read() })
        func waitForRead(_ read: DelayedFuelRead) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await read.waiting), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let waiting = await read.waiting
            XCTAssertTrue(waiting, "Replacement reader must mount")
        }
        try await waitForRead(delayed)
        XCTAssertNil(match("scoped-fuel-read-only", host))
        host.rootView = mounted(ScopedFuelReader(source: source) { await replacement.read() })
        try await waitForRead(replacement)
        await delayed.finish(try FuelFixture.series())
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(match("scoped-fuel-total", host))
        await replacement.finish(try FuelFixture.series(changed: true))
        _ = try await wait("scoped-fuel-total")
        XCTAssertNil(match("scoped-fuel-read-only", host))
    }
}
