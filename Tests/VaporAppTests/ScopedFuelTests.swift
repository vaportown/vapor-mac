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
    static var savedPoint: [String: Any] {
        ["request_id": String(repeating: "1", count: 32), "source": ["host_id": "studio", "project": "review",
            "grant_id": FuelFixture.grant, "mark_id": FuelFixture.id(0), "revision": FuelFixture.revision(1)],
            "comment": "Review sample", "surface": ["view_id": "sessions", "instance_id": "test", "revision": 1,
            "component_id": "point"], "mark": FuelFixture.mark(0), "end_secs": FuelFixture.start + 100]
    }
    static func series(changed: Bool = false) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["window": ["start_secs": start, "bucket_secs": 100, "buckets": 4],
            "marks": (0..<4).map { mark($0, revision: changed && $0 == 0 ? 2 : 1) }])
    }
}
private actor FuelWrites {
    var operations: [String] = []
    var requests: [String] = []
    private var prepared: Bool
    init(prepared: Bool = false) { self.prepared = prepared }
    func send(_ op: ScopedFuelField.Operation, _ body: Data) throws -> Data {
        operations.append(op.rawValue)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        requests.append(try XCTUnwrap(json["request_id"] as? String))
        switch op {
        case .prepare:
            return try JSONSerialization.data(withJSONObject: [
                "request_id": try XCTUnwrap(json["request_id"]), "receipt": "p-" + String(repeating: "a", count: 32),
                "mark": FuelFixture.mark(0), "end_secs": FuelFixture.start + 100])
        case .save: throw ScopedSessionsReaderError.unavailable // acknowledgement lost after commit
        case .status:
            XCTAssertEqual(Set(json.keys), ["host_id", "request_id"])
            XCTAssertEqual(json["host_id"] as? String, "studio")
            if prepared {
                prepared = false
                return Data(#"{"state":"prepared"}"#.utf8)
            }
            return Data(#"{"state":"saved"}"#.utf8)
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

// spec[verify ui.action.check-before-repeat]
@MainActor
final class ScopedFuelReplacementTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/fixture/replacement.json")

    private func activeChart() async throws -> ScopedFuelFileState {
        let source = try ScopedFuelSource(host: "studio", grant: FuelFixture.grant)
        let reader = ScopedFuelReader(source: source, usesManagedLocalHost: true) { try FuelFixture.series() }
        let chart = ScopedFuelFileState(reader: reader)
        await chart.display.read(reader)
        chart.display.select(try XCTUnwrap(chart.display.series?.marks.first))
        chart.project = "review"
        chart.comment = "My note"
        return chart
    }

    private func replacement() throws -> ScopedFuelReader {
        let other = try ScopedFuelSource(host: "office", grant: "f-" + String(repeating: "b", count: 32))
        return ScopedFuelReader(source: other) { try FuelFixture.series(changed: true) }
    }

    private func review(_ chart: ScopedFuelFileState, through field: ScopedFuelField) async throws -> String {
        let source = try XCTUnwrap(chart.reader?.source)
        await chart.display.prepare(field: field, source: source, project: chart.project, comment: chart.comment,
                                    instance: UUID(), layoutRevision: 1)
        return try XCTUnwrap(chart.display.review?.request_id)
    }

    func testRejectedFileAndFailedFirstReadKeepTheCurrentChart() async throws {
        for rejectsFile in [true, false] {
            let chart = try await activeChart()
            let old = chart.display
            let original = chart.reader?.mountID
            let source = try replacement().source
            chart.choose(url)
            await chart.openFile { _ in
                if rejectsFile { throw ScopedSessionsReaderError.unavailable }
                return ScopedFuelReader(source: source) { throw ScopedSessionsReaderError.unavailable }
            }
            XCTAssertTrue(chart.sourceError)
            XCTAssertTrue(chart.display === old)
            XCTAssertEqual(chart.display.phase, .ready)
            XCTAssertEqual(chart.display.selectedPoint?.id, FuelFixture.id(0))
            XCTAssertEqual(chart.reader?.mountID, original)
            XCTAssertEqual(chart.project, "review")
            XCTAssertEqual(chart.comment, "My note")
        }
    }

    func testAReplacementCannotLoseTheOnlyStatusKeyOrRepeatTheSave() async throws {
        let chart = try await activeChart()
        let owner = FuelWrites(prepared: true)
        let field = ScopedFuelField { try await owner.send($0, $1) }
        let request = try await review(chart, through: field)
        let original = chart.reader?.mountID
        await chart.display.save(field: field, requestID: request)
        XCTAssertEqual(chart.display.saveState, .uncertain)
        for _ in 0..<2 {
            chart.choose(url)
            await chart.openFile { _ in
                XCTFail("The original request needs a status check before changing files")
                throw ScopedSessionsReaderError.unavailable
            }
            XCTAssertEqual(chart.reader?.mountID, original)
            XCTAssertEqual(chart.display.saveState, .uncertain)
            await chart.display.check(field: field)
        }
        XCTAssertEqual(chart.display.saveState, .saved)
        let calls = await owner.operations
        let ids = await owner.requests
        XCTAssertEqual(calls, ["prepare", "save", "status", "status"])
        XCTAssertEqual(ids, Array(repeating: request, count: 4))
        let other = try replacement()
        chart.choose(url)
        await chart.openFile { _ in other }
        XCTAssertEqual(chart.reader?.mountID, other.mountID)
        XCTAssertEqual(chart.display.saveState, .idle)
        await chart.display.check(field: field)
        let finalCalls = await owner.operations
        XCTAssertEqual(finalCalls, calls)
    }

    func testPendingReplacementCannotOvertakeASaveDuringItsFirstRead() async throws {
        let chart = try await activeChart()
        let old = chart.display
        let original = chart.reader?.mountID
        let owner = FuelWrites()
        let field = ScopedFuelField { try await owner.send($0, $1) }
        let request = try await review(chart, through: field)
        let source = try replacement().source
        chart.choose(url)
        await chart.openFile { _ in
            ScopedFuelReader(source: source) {
                await old.save(field: field, requestID: request)
                return try FuelFixture.series(changed: true)
            }
        }
        XCTAssertEqual(chart.reader?.mountID, original)
        XCTAssertEqual(chart.display.saveState, .uncertain)
        await chart.display.check(field: field)
        XCTAssertEqual(chart.display.saveState, .saved)
        let calls = await owner.operations
        XCTAssertEqual(calls, ["prepare", "save", "status"])
    }

    func testLateStatusFinishesOnTheOriginalChart() async throws {
        let chart = try await activeChart()
        let original = chart.reader?.mountID
        let owner = FuelWrites()
        let file = url
        let field = ScopedFuelField { op, body in
            if op == .status { await chart.choose(file) }
            return try await owner.send(op, body)
        }
        let request = try await review(chart, through: field)
        await chart.display.save(field: field, requestID: request)
        await chart.display.check(field: field)
        await chart.openFile { _ in
            XCTFail("A selection made during the status call must be discarded")
            throw ScopedSessionsReaderError.unavailable
        }
        XCTAssertEqual(chart.reader?.mountID, original)
        XCTAssertEqual(chart.display.saveState, .saved)
        let ids = await owner.requests
        XCTAssertEqual(ids, Array(repeating: request, count: 3))
    }

    func testOnlyTheLatestChoiceCanInstallAReader() async throws {
        let chart = try await activeChart()
        let file = url
        let newer = try replacement()
        let earlier = try XCTUnwrap(chart.reader)
        chart.choose(file)
        await chart.openFile { _ in
            await chart.choose(file)
            await chart.openFile { _ in newer }
            return earlier
        }
        XCTAssertEqual(chart.reader?.mountID, newer.mountID)
        XCTAssertEqual(chart.display.phase, .ready)
        XCTAssertEqual(chart.display.series?.marks.first?.revision, FuelFixture.revision(2))
        XCTAssertNil(chart.display.selectedPoint)
        XCTAssertNil(chart.display.review)
        XCTAssertFalse(chart.sourceError)
        XCTAssertEqual(chart.project, "")
        XCTAssertEqual(chart.comment, "")
    }

    func testLeavingTheViewDuringTheFirstReadRetiresTheCandidate() async throws {
        let chart = try await activeChart()
        let original = chart.reader?.mountID
        let source = try replacement().source
        chart.choose(url)
        await chart.openFile { _ in
            ScopedFuelReader(source: source) {
                await chart.stop()
                return try FuelFixture.series(changed: true)
            }
        }
        XCTAssertEqual(chart.reader?.mountID, original)
        XCTAssertNil(chart.display.series)
        XCTAssertFalse(chart.sourceError)
    }
}

@MainActor
final class ScopedFuelSendReplacementTests: XCTestCase {
    func testReplacingTheFileCannotOrphanAnUnconfirmedSend() async throws {
        let owner = FuelDisclosureFixture(expiresAt: 4_000_000_000)
        let access = ScopedFuelDisclosure { try await owner.operate($0, $1, $2) }
        let source = try ScopedFuelSource(host: "studio", grant: FuelFixture.grant)
        let reader = ScopedFuelReader(source: source, usesManagedLocalHost: true) { try FuelFixture.series() }
        let chart = ScopedFuelFileState(reader: reader)
        await chart.display.read(reader)
        let mark = try XCTUnwrap(chart.display.series?.marks.first)
        chart.display.select(mark)
        let request = try XCTUnwrap(ScopedFuelDisclosure.Request(source: source, mark: mark, project: "sample", session: "existing"))
        let preview = try await access.prepare(request)
        let send = try XCTUnwrap(chart.display.submit(.send(preview), request: request, through: access))
        let file = URL(fileURLWithPath: "/fixture/replacement.json")
        chart.choose(file)
        await send.value
        chart.choose(file)
        await chart.openFile { _ in
            XCTFail("Only the source of the original line can offer its status")
            throw ScopedSessionsReaderError.unavailable
        }
        XCTAssertEqual(chart.reader?.mountID, reader.mountID)
        XCTAssertEqual(chart.display.delivery?.outcome, .unconfirmed)
        let other = ScopedFuelDisclosure { _, _, _ in
            XCTFail("A different account cannot read the receipt")
            throw ScopedSessionsReaderError.unavailable
        }
        XCTAssertNil(chart.display.check(request.receipt, through: other))
        let status = chart.display.check(request.receipt, through: access)
        XCTAssertNotNil(status)
        await status?.value
        XCTAssertEqual(chart.display.delivery?.outcome, .received(.delivered))
        let ids = await owner.requests
        let calls = await owner.operations
        XCTAssertEqual(ids, Array(repeating: request.id, count: 3))
        XCTAssertEqual(calls, ["prepare", "confirm", "status"])
        chart.display.dismiss(request.receipt)
        let next = ScopedFuelReader(source: source) { try FuelFixture.series() }
        chart.choose(file)
        await chart.openFile { _ in next }
        XCTAssertEqual(chart.reader?.mountID, next.mountID)
        XCTAssertNil(chart.display.delivery)
        XCTAssertNil(chart.display.check(request.receipt, through: access))
    }
}

@MainActor
final class ScopedFuelTests: XCTestCase {
    // spec[verify files.ingest.regular-only]
    func testFuelReaderRequiresIndependentFilesWithMatchingHostAndSocketBytes() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions.json")
        let fuel = root.appendingPathComponent("fuel.json")
        let socket = "unix:///fixture/caf\u{e9}.sock"
        let other = "unix:///fixture/cafe\u{301}.sock"
        func write(_ url: URL, _ endpoint: String, host: String = "studio") throws {
            let isFuel = url == fuel
            let reader: [String: Any] = [
                "version": 1, "host_id": host,
                "grant_id": (isFuel ? "f-" : "g-") + String(repeating: "a", count: 32),
                "credential": (isFuel ? "vapor-fuel-" : "vapor-view-") + String(repeating: "f", count: 64),
            ]
            let profile: [String: Any] = ["endpoint": endpoint, "reader": reader]
            try JSONSerialization.data(withJSONObject: profile).write(to: url)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        try write(sessions, socket)
        try write(fuel, socket)
        XCTAssertEqual(try ScopedFuelReaders.local(sessions: sessions, fuel: fuel).source.host, "studio")
        XCTAssertThrowsError(try ScopedFuelReaders.local(sessions: sessions, fuel: sessions))
        let link = root.appendingPathComponent("link")
        try files.createSymbolicLink(at: link, withDestinationURL: fuel)
        XCTAssertThrowsError(try ScopedFuelReaders.local(sessions: sessions, fuel: link))
        try write(fuel, socket, host: "other")
        XCTAssertThrowsError(try ScopedFuelReaders.local(sessions: sessions, fuel: fuel))
        try write(sessions, socket, host: "caf\u{e9}")
        try write(fuel, socket, host: "cafe\u{301}")
        XCTAssertThrowsError(try ScopedFuelReaders.local(sessions: sessions, fuel: fuel))
        try write(sessions, socket)
        XCTAssertEqual(socket, other)
        XCTAssertFalse(socket.utf8.elementsEqual(other.utf8))
        try write(fuel, other)
        XCTAssertThrowsError(try ScopedFuelReaders.local(sessions: sessions, fuel: fuel))
        for address in ["http://127.0.0.1:7845", "http://127.0.0.1:1"] {
            try write(sessions, address)
            try write(fuel, address)
            let reader = try ScopedFuelReaders.local(sessions: sessions, fuel: fuel)
            XCTAssertEqual(reader.usesManagedLocalHost, address == "http://127.0.0.1:7845")
        }
    }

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
        let request = try XCTUnwrap(model.review?.request_id)
        await model.save(field: field, requestID: request)
        XCTAssertEqual(model.saveState, .uncertain)
        XCTAssertNil(model.review)
        await model.save(field: field, requestID: request)
        await model.read(reader)
        await model.check(field: field)
        XCTAssertEqual(model.saveState, .saved)
        calls = await owner.operations
        XCTAssertEqual(calls, ["prepare", "save", "status"])
    }

    func testPreparedStatusAfterTimeoutKeepsTheSameReceiptUntilSaved() async throws {
        let owner = FuelWrites(prepared: true)
        let field = ScopedFuelField { try await owner.send($0, $1) }
        let source = try ScopedFuelSource(host: "studio", grant: FuelFixture.grant)
        let reader = ScopedFuelReader(source: source) { try FuelFixture.series() }
        let model = ScopedFuelDisplay()
        await model.read(reader)
        model.select(try XCTUnwrap(model.series?.marks.first))
        let instance = UUID()
        await model.prepare(field: field, source: source, project: "review", comment: "", instance: instance, layoutRevision: 1)
        let request = try XCTUnwrap(model.review?.request_id)
        await model.save(field: field, requestID: request)
        await model.check(field: field)
        XCTAssertEqual(model.saveState, .uncertain)
        XCTAssertNil(model.review)
        model.select(try XCTUnwrap(model.series?.marks.last))
        await model.prepare(field: field, source: source, project: "review", comment: "new", instance: instance, layoutRevision: 1)
        await model.save(field: field, requestID: request)
        await model.check(field: field)
        XCTAssertEqual(model.saveState, .saved)
        let operations = await owner.operations
        let requests = await owner.requests
        XCTAssertEqual(operations, ["prepare", "save", "status", "status"])
        XCTAssertEqual(requests, Array(repeating: request, count: 4))
    }

    func testDelayedSaveTapCannotCommitAReplacementReview() async throws {
        let owner = FuelWrites()
        let field = ScopedFuelField { try await owner.send($0, $1) }
        let source = try ScopedFuelSource(host: "studio", grant: FuelFixture.grant)
        let reader = ScopedFuelReader(source: source) { try FuelFixture.series() }
        let model = ScopedFuelDisplay()
        await model.read(reader)
        model.select(try XCTUnwrap(model.series?.marks.first))
        let instance = UUID()
        await model.prepare(field: field, source: source, project: "review", comment: "first", instance: instance, layoutRevision: 1)
        let first = try XCTUnwrap(model.review?.request_id)
        let tap = { await model.save(field: field, requestID: first) }
        model.clearPreview()
        await model.prepare(field: field, source: source, project: "review", comment: "second", instance: instance, layoutRevision: 1)
        let second = try XCTUnwrap(model.review?.request_id)
        XCTAssertNotEqual(first, second)
        await tap()
        let cancelled = Task { await model.save(field: field, requestID: second) }
        cancelled.cancel()
        await cancelled.value
        let calls = await owner.operations
        XCTAssertEqual(calls, ["prepare", "prepare"])
        XCTAssertEqual(model.saveState, .review)
        XCTAssertEqual(model.review?.request_id, second)
        await model.save(field: field, requestID: second)
        let sent = await owner.requests
        XCTAssertEqual(sent, [first, second, second])
    }

    func testReviewingRemovalUsesOnlyTheLastAuthorizedPage() throws {
        let id = String(repeating: "1", count: 32)
        func result(_ items: [[String: Any]]) throws -> ScopedFuelField.Page {
            try JSONDecoder().decode(ScopedFuelField.Page.self, from: JSONSerialization.data(withJSONObject: ["items": items]))
        }
        var selection = SavedFuelPointSelection()
        let full = try result([FuelFixture.savedPoint])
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

    private func match(_ id: String, _ element: NSObject) -> NSObject? {
        var visited = Set<ObjectIdentifier>()
        func visit(_ item: NSObject) -> NSObject? {
            guard visited.count < 512, visited.insert(ObjectIdentifier(item)).inserted else { return nil }
            let node = item as AnyObject
            if node.accessibilityIdentifier?() == id || node.accessibilityLabel?() == id { return item }
            if item.responds(to: NSSelectorFromString("accessibilityValue")),
               item.value(forKey: "accessibilityValue") as? String == id { return item }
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

    private func waitFor(_ id: String, in host: NSView) async throws -> NSObject {
        let clock = ContinuousClock(), deadline = ContinuousClock.now + .seconds(4)
        while clock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if let node = match(id, host) { return node }
            try await Task.sleep(for: .milliseconds(16))
        }
        return try XCTUnwrap(match(id, host), "Missing " + id)
    }

    func testAViewWithoutAFuelSourceOpenerKeepsOnlyItsTableActions() async throws {
        let picker = ScopedSessionsLayoutPicker(choose: {}, restore: {})
        let root = ScopedSessionsView(scopeID: UUID(), layoutPicker: picker) { _ in
            throw ScopedSessionsReaderError.unavailable
        }
        .environment(\.accessibilityEnabled, true)
        .environment(\.scenePhase, .active)
        let rect = NSRect(x: 0, y: 0, width: 355, height: 540)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root)
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }
        _ = try await waitFor("scoped-sessions-open-layout", in: host)
        _ = try await waitFor("scoped-sessions-refresh", in: host)
        XCTAssertNil(match("scoped-fuel-edit", host))
        XCTAssertNil(match("scoped-fuel-open", host))
        XCTAssertFalse(window.isVisible)
    }

    func testFuelReviewStaysInTheSessionsPaneUntilApplied() async throws {
        let root = ScopedSessionsView(scopeID: UUID(), openFuel: { _ in
            XCTFail("Reviewing the edit must not import a Fuel source.")
            throw ScopedSessionsReaderError.unavailable
        }) { _ in
            throw ScopedSessionsReaderError.unavailable
        }
        .environment(\.accessibilityEnabled, true)
        .environment(\.scenePhase, .active)
        let rect = NSRect(x: 0, y: 0, width: 355, height: 540)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root)
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }

        @MainActor func press(_ id: String) async throws {
            let item = try await waitFor(id, in: host)
            XCTAssertEqual((item as AnyObject).accessibilityPerformPress?(), true, id)
        }
        try await press("scoped-fuel-edit")
        try await press("scoped-fuel-review")
        _ = try await waitFor("scoped-fuel-apply", in: host)
        XCTAssertNil(window.attachedSheet)
        XCTAssertNil(match("scoped-sessions-refresh", host))
        try await press("scoped-fuel-cancel")
        _ = try await waitFor("scoped-sessions-refresh", in: host)
        XCTAssertNil(match("scoped-fuel-open", host))

        try await press("scoped-fuel-edit")
        try await press("scoped-fuel-review")
        XCTAssertNil(match("scoped-fuel-open", host))
        try await press("scoped-fuel-apply")
        _ = try await waitFor("scoped-fuel-open", in: host)
        XCTAssertNil(match("scoped-sessions-refresh", host))
        XCTAssertNil(match("scoped-fuel-refresh", host))
        try await press("scoped-fuel-restore")
        _ = try await waitFor("scoped-sessions-refresh", in: host)
        XCTAssertNil(match("scoped-fuel-open", host))
        XCTAssertFalse(window.isVisible)
    }

    // spec[verify field.browse.per-host]
    func testSavedPointsScrollToTheSheetEdge() async throws {
        let points = (0..<6).map { index in
            var point = FuelFixture.savedPoint
            point["request_id"] = String(format: "%032x", index + 1)
            return point
        }
        let page = try JSONSerialization.data(withJSONObject: ["items": points])
        let field = ScopedFuelField { operation, _ in
            XCTAssertEqual(operation, .search)
            return page
        }
        let root = SavedFuelPoints(access: .init(host: "studio", field: field), project: "review")
            .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
        let rect = NSRect(x: 0, y: 0, width: 320, height: 360)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }

        func pointsList(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.hasVerticalScroller { return scroll }
            for child in view.subviews {
                if let scroll = pointsList(child) { return scroll }
            }
            return nil
        }
        _ = try await waitFor("Review sample", in: host)
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(pointsList(host))
        let bounds = host.convert(scroll.bounds, from: scroll)
        XCTAssertEqual(bounds.maxX, host.bounds.maxX, accuracy: 0.5)
        XCTAssertGreaterThan(bounds.height, 0)
        XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).bounds.height, bounds.height)
        XCTAssertFalse(window.isVisible)
    }

    // spec[verify field.browse.per-host]
    func testEmptySavedPointPagesCanLeadToLaterMatches() async throws {
        let finalPage = try JSONSerialization.data(withJSONObject: ["items": [FuelFixture.savedPoint]])
        let field = ScopedFuelField { operation, body in
            XCTAssertEqual(operation, .search)
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(input["host_id"] as? String, "studio")
            XCTAssertEqual(input["project"] as? String, "review")
            switch input["before"] as? Int {
            case nil: return Data(#"{"items":[],"next_before":13}"#.utf8)
            case 13: return Data(#"{"items":[],"next_before":5}"#.utf8)
            case 5: return finalPage
            default: throw ScopedSessionsReaderError.unavailable
            }
        }
        let root = SavedFuelPoints(access: .init(host: "studio", field: field), project: "review")
            .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
        let rect = NSRect(x: 0, y: 0, width: 425, height: 650)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root)
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }

        for page in 1...2 {
            if page == 2 { _ = try await waitFor("First page", in: host) }
            _ = try await waitFor("No matching Fuel points on this page.", in: host)
            let more = try await waitFor("More points", in: host)
            XCTAssertTrue((more as AnyObject).accessibilityPerformPress?() == true)
        }
        _ = try await waitFor("Review sample", in: host)
        XCTAssertNil(match("More points", host))
    }

    // spec[verify ui.selection.exact-source]
    func testDisclosureNeedsLocalSupportBeforeAskingForAProjectOrSession() async throws {
        let access = ScopedFuelDisclosure { _, _, _ in
            XCTFail("Opening the form must not send a point or contact a session")
            throw ScopedSessionsReaderError.unavailable
        }
        let source = try ScopedFuelSource(host: "studio", grant: FuelFixture.grant)
        let chart = ScopedFuelDisplay()
        await chart.read(ScopedFuelReader(source: source, usesManagedLocalHost: true) { try FuelFixture.series() })
        chart.select(try XCTUnwrap(chart.series?.marks.first))
        let root = ScopedFuelDisclosureView(access: access, display: chart, source: source)
            .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
        let rect = NSRect(x: 0, y: 0, width: 355, height: 540)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root)
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }
        let open = try await waitFor("scoped-fuel-model-open", in: host)
        XCTAssertTrue((open as AnyObject).accessibilityPerformPress?() == true)
        let clock = ContinuousClock(), deadline = clock.now + .seconds(4)
        while match("scoped-fuel-model-prepare", host) == nil,
              match("scoped-fuel-model-unavailable", host) == nil, clock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }
        let preview = match("scoped-fuel-model-prepare", host)
        let blocked = match("scoped-fuel-model-unavailable", host)
        XCTAssertTrue(preview != nil || blocked != nil)
        XCTAssertNil(preview)
        XCTAssertNotNil(blocked)
        XCTAssertNil(chart.delivery)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    private final class SupportCheck {
        private(set) var hosts = [String]()
        private(set) var pending: CheckedContinuation<ScopedFuelDisclosure.Availability, Never>?

        func read(_ host: String) async -> ScopedFuelDisclosure.Availability {
            hosts.append(host)
            if hosts.count == 1 { return await withCheckedContinuation { pending = $0 } }
            return hosts.count == 2 ? .update : .available
        }

        func finishFirst() {
            pending?.resume(returning: .available)
            pending = nil
        }
    }

    // spec[verify ui.selection.exact-source]
    func testCancellingTheHostCheckKeepsALateReplyOutOfTheNextReview() async throws {
        let check = SupportCheck()
        defer { check.finishFirst() }
        let access = ScopedFuelDisclosure(availability: { await check.read($0) }) { _, _, _ in
            XCTFail("Checking support cannot prepare or send a line")
            throw ScopedSessionsReaderError.unavailable
        }
        let source = try ScopedFuelSource(host: "studio", grant: FuelFixture.grant)
        let chart = ScopedFuelDisplay()
        await chart.read(ScopedFuelReader(source: source, usesManagedLocalHost: true) { try FuelFixture.series() })
        chart.select(try XCTUnwrap(chart.series?.marks.first))
        let root = ScopedFuelDisclosureView(access: access, display: chart, source: source)
            .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
        let rect = NSRect(x: 0, y: 0, width: 355, height: 540)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root)
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }
        func press(_ id: String) async throws {
            let button = try await waitFor("scoped-fuel-model-" + id, in: host)
            XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() == true)
        }
        try await press("open")
        _ = try await waitFor("scoped-fuel-model-check-cancel", in: host)
        let deadline = ContinuousClock.now + .seconds(4)
        while check.pending == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(16)) }
        _ = try XCTUnwrap(check.pending)
        try await press("check-cancel")
        try await press("open")
        _ = try await waitFor("scoped-fuel-model-update", in: host)
        check.finishFirst()
        await Task.yield()
        XCTAssertNil(match("scoped-fuel-model-prepare", host))
        try await press("unavailable")
        _ = try await waitFor("scoped-fuel-model-prepare", in: host)
        XCTAssertEqual(check.hosts, ["studio", "studio", "studio"])
        XCTAssertNil(chart.delivery)
        XCTAssertFalse(window.isVisible)
    }

    func testChangingPointsLeavesOnlyTheOriginalModelReceiptAvailable() async throws {
        let owner = FuelDisclosureFixture(expiresAt: 4_000_000_000)
        let access = ScopedFuelDisclosure { try await owner.operate($0, $1, $2) }
        let source = try ScopedFuelSource(host: "studio", grant: FuelFixture.grant)
        let chart = ScopedFuelDisplay()
        await chart.read(ScopedFuelReader(source: source, usesManagedLocalHost: true) { try FuelFixture.series() })
        let point = try XCTUnwrap(chart.series?.marks.first)
        chart.select(point)
        let root = ScopedFuelDisclosureView(access: access, display: chart, source: source)
            .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
        let rect = NSRect(x: 0, y: 0, width: 355, height: 540)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root)
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }
        _ = try await waitFor("scoped-fuel-model-open", in: host)
        let request = try XCTUnwrap(ScopedFuelDisclosure.Request(source: source, mark: point, project: "sample", session: "existing"))
        let preview = try await access.prepare(request)
        let submission = try XCTUnwrap(chart.submit(.send(preview), request: request, through: access))
        await submission.value
        chart.select(try XCTUnwrap(chart.series?.marks.last))
        _ = try await waitFor("Receipt " + request.id, in: host)
        XCTAssertNil(match("scoped-fuel-model-confirm", host))
        XCTAssertNil(match("scoped-fuel-model-open", host))
        chart.stop()
        let status = try await waitFor("scoped-fuel-model-status", in: host)
        XCTAssertTrue((status as AnyObject).accessibilityPerformPress?() == true)
        _ = try await waitFor("Delivered to the enrolled session.", in: host)
        let operations = await owner.operations
        let requests = await owner.requests
        XCTAssertEqual(operations, ["prepare", "confirm", "status"])
        XCTAssertEqual(requests, Array(repeating: request.id, count: 3))
        XCTAssertFalse(window.isVisible)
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
        let point = try await waitFor("scoped-fuel-" + FuelFixture.id(0), in: host)
        XCTAssertTrue((point as AnyObject).accessibilityPerformPress?() == true)
        _ = try await waitFor("scoped-fuel-read-only", in: host)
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
        _ = try await waitFor("scoped-fuel-total", in: host)
        XCTAssertNil(match("scoped-fuel-read-only", host))
    }
}
