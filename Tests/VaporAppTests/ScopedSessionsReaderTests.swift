// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporApp
@testable import VaporMacCore
@testable import VaporUI

private final class ControlledSessionsReader: ScopedSessionsReading, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: CheckedContinuation<String?, Never>?
    private var queue: [String] = []
    private var current = #"{"kind":"loading"}"#
    private var ended = false
    private var targets: [(String, String)] = []
    private var offsets: [UInt16] = []
    var requests: [UInt16] { lock.withLock { offsets } }
    var waiting: Bool { lock.withLock { pending != nil } }
    var stopped: Bool { lock.withLock { ended } }
    var lastTarget: (String, String)? { lock.withLock { targets.last } }

    func nextMessage() async -> String? {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if ended { continuation.resume(returning: nil) }
                else if !queue.isEmpty { continuation.resume(returning: queue.removeFirst()) }
                else { pending = continuation }
            }
        }
    }
    func currentMessage() -> String { lock.withLock { current } }
    func page(offset: UInt16) -> Bool {
        lock.withLock { offsets.append(offset); current = #"{"kind":"loading"}"#; return !ended }
    }
    func locate(id: String, revision: String) -> Bool {
        lock.withLock {
            targets.append((id, revision))
            current = #"{"kind":"loading"}"#
            return !ended
        }
    }
    func stop() {
        lock.withLock {
            ended = true
            pending?.resume(returning: nil)
            pending = nil
        }
    }
    func emit(_ frame: String) {
        lock.withLock {
            current = frame
            if let continuation = pending {
                pending = nil
                continuation.resume(returning: frame)
            } else { queue.append(frame) }
        }
    }
}

@MainActor
final class ScopedSessionsReaderTests: XCTestCase {
    private func eventually(_ check: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !check() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(check(), file: file, line: line)
    }

    private func snapshot(_ names: [(Int, String, Int)], offset: Int = 0, total: Int? = nil) throws -> String {
        let rows: [[String: Any]] = names.map { number, name, rev in
            ["id": "r-" + String(format: "%032x", number), "revision": "v-" + String(format: "%032x", rev),
             "name": name, "project": "Example", "status": "working", "mode": "live"]
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: [
            "kind": "snapshot", "offset": offset, "total": total ?? rows.count, "rows": rows,
            "previous": NSNull(), "cursor": "c-" + String(repeating: "1", count: 32), "reset": false
        ] as [String: Any]), as: UTF8.self)
    }

    func testSelectionFollowsAdmittedIdentityAndReopenHidesAQueuedOlderPage() async throws {
        let reader = ControlledSessionsReader()
        let model = ScopedSessionsDisplay(scope: UUID())
        let run = Task { await model.read { _ in reader } }
        try await eventually { reader.waiting }
        let first = try snapshot([(1, "Release notes", 11), (2, "Tests", 22)])
        reader.emit(first)
        try await eventually { model.rows.count == 2 && reader.waiting }
        let id = model.rows[0].id, revision = model.rows[0].revision
        model.select(id)
        model.save()
        reader.emit(try snapshot([(2, "Tests", 22), (1, "Release notes", 11)]))
        try await eventually { model.rows.first?.name == "Tests" && reader.waiting }
        XCTAssertEqual(model.selected, id)
        XCTAssertEqual(model.reference?.revision, revision)

        // A pre-navigation frame already resumed nextMessage, but its main-actor continuation
        // cannot run until after this synchronous action hides the previous page.
        reader.emit(first)
        model.reopen()
        XCTAssertEqual(model.state, .loading)
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertEqual(reader.lastTarget?.0, id)
        try await eventually { reader.waiting }
        XCTAssertTrue(model.rows.isEmpty)
        reader.emit(try snapshot([(1, "Release notes", 11)], offset: 50, total: 51))
        try await eventually { model.offset == 50 }
        XCTAssertEqual(model.selected, id)
        reader.emit(try snapshot([(1, "New revision", 12)], offset: 50, total: 51))
        try await eventually { model.reference == nil }
        model.save()
        reader.emit(try snapshot([]))
        try await eventually { model.rows.isEmpty && model.state == .page }
        XCTAssertNil(model.reference)
        XCTAssertNil(model.selected)
        model.stop()
        await run.value
        XCTAssertTrue(reader.stopped)
    }

    func testDeniedOfflineAndAReplacedReaderDropRowsAndAuthority() async throws {
        let old = ControlledSessionsReader(), replacement = ControlledSessionsReader()
        let model = ScopedSessionsDisplay(scope: UUID())
        let previous = Task { await model.read { _ in old } }
        try await eventually { old.waiting }
        old.emit(try snapshot([(1, "First account", 1)]))
        try await eventually { model.rows.count == 1 && old.waiting }
        model.select(model.rows[0].id)
        model.save()
        // A cancelled refresh can first reach the actor after its successor mounted.
        let cancelled = Task { await model.read { _ in XCTFail("Cancelled mount opened a reader"); return old } }
        cancelled.cancel()
        await cancelled.value
        XCTAssertFalse(old.stopped)
        XCTAssertEqual(model.reference?.rowID, model.rows.first?.id)
        let newer = Task { await model.read { _ in replacement } }
        try await eventually { old.stopped && replacement.waiting }
        await previous.value
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertNil(model.reference)
        replacement.emit(try snapshot([(1, "Second account", 1)]))
        try await eventually { model.rows.first?.name == "Second account" }
        replacement.emit(#"{"kind":"offline"}"#)
        try await eventually { model.state == .offline && model.rows.isEmpty }
        replacement.emit(#"{"kind":"unavailable"}"#)
        try await eventually { model.state == .unavailable }
        XCTAssertNil(model.reference)
        model.stop()
        await newer.value
    }

    func testLegacyHeadingsFailClosedWithoutRewritingThePreference() throws {
        let suite = "test.vapor.layout." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "vapor.sessions.table.columns"
        func apply(_ edits: [[String: String]], revision: NSNumber = 1) -> ScopedSessionsLayoutSource {
            defaults.set(["batch": ["viewId": "sessions", "baseRevision": revision, "edits": edits] as [String: Any]], forKey: key)
            let saved = defaults.object(forKey: key) as? NSDictionary
            let result = ScopedSessionsWindow.savedLayout(defaults: defaults)
            XCTAssertEqual(defaults.object(forKey: key) as? NSDictionary, saved)
            return result
        }
        func rename(_ text: String) -> [String: String] {
            ["op": "renameColumn", "id": "session-name", "label": text]
        }
        let full = String(repeating: "🍒", count: 48)
        XCTAssertNotEqual(apply([rename(full)]), .unavailable)
        for invalid in [full + "x", "", " \u{FEFF} ", "a\u{061C}b", "a\u{2066}b", "a\u{007F}b"] {
            XCTAssertEqual(apply([rename(invalid)]), .unavailable)
        }
        XCTAssertEqual(apply([rename("A"), rename("B")]), .unavailable)
        XCTAssertEqual(apply([["op": "hideColumn", "id": "session-name"]]), .unavailable)
        XCTAssertEqual(apply([], revision: 2), .unavailable)
        XCTAssertEqual(apply([], revision: true), .unavailable)
    }

    func testPreviousPersonalHeadingsAndAtomicPortableLayoutReplacement() async throws {
        let suite = "test.vapor.layout." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference: [String: Any] = [
            "batch": ["viewId": "sessions", "baseRevision": 1,
                      "edits": [["op": "hideColumn", "id": "session-project"],
                                ["op": "renameColumn", "id": "session-name", "label": "Conversation"]]]
        ]
        defaults.set(preference, forKey: "vapor.sessions.table.columns")
        let presentation = ScopedSessionsPresentation()
        await presentation.replace(with: ScopedSessionsWindow.savedLayout(defaults: defaults))
        let personal = try XCTUnwrap(presentation.layout)
        XCTAssertEqual(personal.columns.map(\.label), ["Conversation", "Status"])
        let valid = try JSONEncoder().encode(personal)
        let raw = String(decoding: valid, as: UTF8.self)
        for bad in [raw.replacingOccurrences(of: "sessions.list", with: "other.list"),
                    raw.replacingOccurrences(of: "session-status", with: "session-name"),
                    raw.replacingOccurrences(of: #""field":"name""#, with: #""field":"prompt""#),
                    raw.replacingOccurrences(of: #""title":"Sessions""#, with: #""title":"Sessions","title":"Changed""#),
                    String(repeating: "x", count: 16 * 1024 + 1)] {
            await presentation.replace(with: .document(Data(bad.utf8)))
            XCTAssertEqual(presentation.layout, personal)
            XCTAssertTrue(presentation.rejected)
        }
        await presentation.replace(with: .shipped)
        XCTAssertEqual(presentation.layout?.columns.map(\.label), ["Session", "Status", "Project"])
        XCTAssertTrue(presentation.isShipped)
        XCTAssertFalse(presentation.rejected)
        defaults.set(["batch": ["baseRevision": 2]], forKey: "vapor.sessions.table.columns")
        XCTAssertEqual(ScopedSessionsWindow.savedLayout(defaults: defaults), .unavailable)
    }

    // spec[verify files.ingest.regular-only]
    func testPrivateHelperFileAndEntrypointFailClosed() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let file = base.appendingPathComponent("reader.json")
        let credential = "vapor-view-" + String(repeating: "a", count: 64)
        let payload = #"{"endpoint":"unix:///fixture.sock","reader":{"version":1,"host_id":"fixture","grant_id":"g-00000000000000000000000000000001","credential":"CREDENTIAL"}}"#
            .replacingOccurrences(of: "CREDENTIAL", with: credential)
        func write(_ text: String) throws {
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        try write(payload)
        XCTAssertEqual(try PrivateSessionsProfile.read(file).endpoint, "unix:///fixture.sock")
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try PrivateSessionsProfile.read(link))
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        XCTAssertThrowsError(try PrivateSessionsProfile.read(file))
        for version in ["1.0", "1e0", "1.00000000000000002", "-1", "0", "2", "256"] {
            try write(payload.replacingOccurrences(of: #""version":1"#, with: #""version":\#(version)"#))
            XCTAssertThrowsError(try PrivateSessionsProfile.read(file), "Accepted reader version \(version)")
        }
        for bad in [payload.replacingOccurrences(of: #""version":1"#, with: #""version":1,"version":1"#),
                    payload.replacingOccurrences(of: #""version":1"#, with: #""extra":1,"version":1"#),
                    String(repeating: "x", count: 8193)] {
            try write(bad)
            XCTAssertThrowsError(try PrivateSessionsProfile.read(file))
        }
        XCTAssertNil(ScopedSessionsLaunch(arguments: ["Vapor"]))
        XCTAssertEqual(ScopedSessionsLaunch(arguments: ["Vapor", "--sessions-view"]), .choose)
        XCTAssertEqual(ScopedSessionsLaunch(arguments: ["Vapor", "--sessions-view", file.path]), .profile(file))
        XCTAssertEqual(ScopedSessionsLaunch(arguments: ["Vapor", "--sessions-view", file.path, "other"]), .invalid)
        XCTAssertEqual(ScopedSessionsLaunch(arguments: ["Vapor", "other", "--sessions-view"]), .invalid)
    }
}

extension ScopedSessionsReaderTests {
    private func nativeNode(_ suffix: String, in host: NSView) -> NSObject? {
        let id = "scoped-sessions-" + suffix
        var seen = Set<ObjectIdentifier>()
        @MainActor func visit(_ node: NSObject) -> NSObject? {
            guard seen.count < 512, seen.insert(ObjectIdentifier(node)).inserted else { return nil }
            if (node as AnyObject).accessibilityIdentifier?() == id { return node }
            for name in ["accessibilityChildrenInNavigationOrder", "accessibilityChildren"] {
                let selector = NSSelectorFromString(name)
                guard node.responds(to: selector),
                      let children = node.perform(selector)?.takeUnretainedValue() as? NSArray else { continue }
                for case let child as NSObject in children {
                    if let found = visit(child) { return found }
                }
            }
            return nil
        }
        host.layoutSubtreeIfNeeded()
        return visit(host)
    }

    // spec[verify ui.surfaces.shared]
    func testScrollingARestrictedTableKeepsTheClipAndReauthorizesRowsInBothDirections() async throws {
        try await checkRestrictedScroll(height: 580)
    }

    func testScrollingATallRestrictedTableAfterSelection() async throws {
        try await checkRestrictedScroll(height: 1_460)
    }

    func testNextAndReopenedReferencesAllowScrollingBackAcrossTheGrant() async throws {
        try await checkRestrictedScroll(height: 580, jumpTo: 86)
    }

    func testAShortFinalGrantStillOpensAtTheTopAndScrollsBack() async throws {
        try await checkRestrictedScroll(height: 580, jumpTo: 51, total: 52)
    }

    func testCancellingLayoutReviewReturnsToTheSameAuthorizedRowsWithoutASelection() async throws {
        try await checkRestrictedScroll(height: 580, reviewLayout: true)
    }

    func testReversingADragDuringARestrictedReadFollowsTheLatestPosition() async throws {
        let reader = ControlledSessionsReader()
        let display = ScopedSessionsDisplay(scope: UUID())
        let run = Task { await display.read { _ in reader } }
        defer { display.stop(); run.cancel() }
        func emit(_ start: Int) throws {
            reader.emit(try snapshot((start..<(start + 50)).map { ($0, "Row \($0)", $0 + 1) },
                                     offset: start, total: 200))
        }
        try await eventually { reader.waiting }
        try emit(0)
        try await eventually { display.state == .page && reader.waiting }
        display.moved(visible: CGRect(x: 0, y: 1900, width: 550, height: 450),
                      height: 2350, forward: true, heights: [:])
        try await eventually { reader.requests == [25] && display.rows.isEmpty }
        display.moved(visible: CGRect(x: 0, y: 0, width: 550, height: 450),
                      height: 2350, forward: false, heights: [:])
        XCTAssertEqual(reader.requests, [25], "One grant at a time")
        try emit(25)
        try await eventually { reader.requests == [25, 0] && display.rows.isEmpty }
        try emit(0)
        try await eventually { display.rows.first?.name == "Row 0" && display.state == .page }
        XCTAssertEqual(reader.requests, [25, 0])
    }

    private func checkRestrictedScroll(height: CGFloat, reviewLayout: Bool = false,
                                       jumpTo: Int? = nil, total: Int = 100) async throws {
        let reader = ControlledSessionsReader()
        let fuel: ScopedFuelOpener = { _ in
            XCTFail("Cancelling review must not open the Fuel reader")
            throw ScopedSessionsReaderError.unavailable
        }
        let view = ScopedSessionsView(scopeID: UUID(), openFuel: reviewLayout ? fuel : nil) { _ in reader }
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let frame = CGRect(x: 0, y: 0, width: 550, height: height)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        defer { window.contentView = nil; reader.stop() }

        func emit(_ start: Int) throws {
            let end = min(start + 50, total)
            reader.emit(try snapshot((start..<end).map { ($0, "Row \($0)", $0 + 1) },
                                     offset: start, total: total))
        }
        func findRow(_ index: Int) -> NSObject? {
            nativeNode("row-r-" + String(format: "%032x", index), in: host)
        }
        func viewport(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? VaporOverlayScrollView { return scroll }
            for child in view.subviews {
                if let scroll = viewport(child) { return scroll }
            }
            return nil
        }
        try await eventually { reader.waiting }
        try emit(0)
        try await eventually { findRow(0) != nil && reader.waiting }
        if let jumpTo {
            func press(_ suffix: String) throws {
                let element = try XCTUnwrap(nativeNode(suffix, in: host))
                XCTAssertTrue((element as AnyObject).accessibilityPerformPress?() == true, suffix)
            }
            try press("next")
            try await eventually { reader.requests == [50] && findRow(0) == nil }
            for reopen in [false, true] {
                if reopen {
                    try press("reopen")
                    try await eventually { reader.lastTarget != nil && findRow(0) == nil }
                }
                try emit(50)
                try await eventually { findRow(50) != nil && reader.waiting }
                let table = try XCTUnwrap(viewport(host))
                let clip = table.contentView
                try await eventually { clip.bounds.minY >= 50 * 47 - 1 }
                if reopen {
                    try await eventually { clip.bounds.maxY >= CGFloat(jumpTo * 47 + 44) - 1 }
                } else {
                    XCTAssertEqual(clip.bounds.minY, 50 * 47, accuracy: 1)
                    let row = try XCTUnwrap(findRow(jumpTo))
                    XCTAssertTrue((row as AnyObject).accessibilityPerformPress?() == true)
                    try await eventually { (self.nativeNode("save", in: host) as AnyObject?)?.isAccessibilityEnabled?() == true }
                    try press("save")
                }
                let previous: [UInt16] = reopen ? [50, 0] : [50]
                XCTAssertEqual(reader.requests, previous, "A jump must not issue another read")
                clip.scroll(to: .zero)
                table.reflectScrolledClipView(clip)
                try await eventually { reader.requests == previous + [0] && findRow(50) == nil }
                try emit(0)
                try await eventually { findRow(0) != nil && reader.waiting }
            }
            XCTAssertEqual(reader.requests, [50, 0, 0])
            return
        }
        let scroll = try XCTUnwrap(viewport(host))
        let clip = scroll.contentView
        let document = try XCTUnwrap(scroll.documentView)
        try await eventually { document.bounds.height > 2_000 }
        let first = document.bounds.height
        let y = first - clip.bounds.height - 55
        clip.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(clip)
        try await eventually { reader.requests.count == 1 && findRow(0) == nil && findRow(49) == nil }
        let next = try XCTUnwrap(reader.requests.first)
        XCTAssertTrue((1...25).contains(Int(next)))
        XCTAssertEqual(clip.bounds.minY, y, accuracy: 1)
        try emit(Int(next))
        try await eventually { findRow(50) != nil && findRow(49) != nil && document.bounds.height > first }
        XCTAssertNil(findRow(0))
        XCTAssertTrue(viewport(host) === scroll)
        XCTAssertEqual(clip.bounds.minY, y, accuracy: 1)
        if reviewLayout {
            for id in ["scoped-fuel-edit", "scoped-fuel-cancel"] {
                let button = try SnapshotRenderer.element(in: host, id: id, enabled: true)
                XCTAssertTrue(button.accessibilityPerformPress?() == true, id)
            }
            try await eventually { findRow(49) != nil }
            let restored = try XCTUnwrap(viewport(host))
            XCTAssertEqual(restored.contentView.bounds.minY, y, accuracy: 1)
            XCTAssertEqual(reader.requests, [next])
            return
        }
        let focus = try XCTUnwrap(findRow(46))
        XCTAssertEqual((focus as AnyObject).accessibilityPerformPress?(), true)
        try await eventually { (self.nativeNode("save", in: host) as AnyObject?)?.isAccessibilityEnabled?() == true }
        XCTAssertEqual(reader.requests, [next])
        clip.scroll(to: .zero)
        scroll.reflectScrolledClipView(clip)
        try await eventually { reader.requests == [next, 0] && findRow(50) == nil }
        try emit(0)
        try await eventually { findRow(0) != nil && findRow(50) == nil }
        reader.emit(#"{"kind":"unavailable"}"#)
        try await eventually { self.nativeNode("state", in: host) != nil && findRow(0) == nil }
        XCTAssertEqual(reader.requests, [next, 0])
    }

    private func withFixture(_ mode: String, perform: @MainActor (URL, URL) async throws -> Void) async throws {
        let directory = URL(fileURLWithPath: "/private/tmp/vsr-" + UUID().uuidString.prefix(12))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let socket = directory.appendingPathComponent("reader.sock")
        let credential = "vapor-view-" + String(repeating: "a", count: 64)
        let profile = directory.appendingPathComponent("view.json")
        let contents: [String: Any] = [
            "endpoint": "unix://" + socket.path,
            "reader": ["version": 1, "host_id": "fixture", "grant_id": "g-" + String(repeating: "1", count: 32), "credential": credential]
        ]
        try JSONSerialization.data(withJSONObject: contents).write(to: profile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profile.path)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-I", root.appendingPathComponent("scripts/tests/scoped-sessions-fixture.py").path, directory.path, mode]
        server.environment = ["HOME": directory.path, "PATH": "/bin:/usr/bin", "TMPDIR": directory.path]
        let lifetime = Pipe()
        server.standardInput = lifetime
        try server.run()
        defer {
            try? lifetime.fileHandleForWriting.close()
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }
        let deadline = ContinuousClock.now + .seconds(15)
        while server.isRunning, !FileManager.default.fileExists(atPath: socket.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard server.isRunning, FileManager.default.fileExists(atPath: socket.path) else {
            let state = server.isRunning ? "readiness timed out" : "exited with status \(server.terminationStatus)"
            return XCTFail("Private Sessions fixture " + state)
        }
        try await perform(directory, profile)
    }

    // spec[ref ui.query.one-socket+2]
    func testSDKAndNativeWindowSelectPageLocateAndWithdrawThroughOneSocket() async throws {
        try await withFixture("live") { directory, profile in
            let document = directory.appendingPathComponent("personal.json")
            let layout = try ScopedSessionsLayout.personalHeadings(["session-name": "Conversation"], hidden: ["session-project"])
            try layout.write(to: document)
            guard case .layout(let url, let file) = ScopedSessionsLaunch(arguments: [
                "Vapor", "--sessions-view", profile.path, "--layout", document.path
            ]) else { return XCTFail("Expected the restricted launch mode and its chosen layout") }
            VaporFonts.register()
            let view = ScopedSessionsWindowContent(profileURL: url, layout: .file(file)).environment(\.accessibilityEnabled, true)
            let host = NSHostingView(rootView: view)
            let frame = CGRect(x: 0, y: 0, width: 550, height: 580)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.frame = frame
            defer { window.contentView = nil }
            @MainActor func find(_ suffix: String) -> NSObject? { nativeNode(suffix, in: host) }
            @MainActor func press(_ id: String) async throws {
                try await eventually { find(id) != nil }
                let node = try XCTUnwrap(find(id), "Missing control " + id)
                XCTAssertEqual((node as AnyObject).accessibilityPerformPress?(), true, id)
            }
            @MainActor func capture(_ name: String) throws {
                guard let folder = ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] else { return }
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
            }
            let saved = "row-r-" + String(format: "%032x", 1)
            let other = "row-r-" + String(format: "%032x", 51)
            try await press(saved)
            let privateProject = "Release review"
            let spoken = try XCTUnwrap((find(saved) as AnyObject?)?.accessibilityLabel?())
            XCTAssertTrue(spoken.contains("Conversation, Quarterly estimates"))
            XCTAssertFalse(spoken.contains(privateProject))
            try await press("save")
            try capture("scoped-sessions-saved")
            try await press("next")
            try await eventually { find(other) != nil && find(saved) == nil }
            try await press("reopen")
            try await eventually { find(saved) != nil && find(other) == nil }
            @MainActor func readerScroll(_ origin: NSView) -> NSScrollView? {
                if let scroll = origin as? NSScrollView { return scroll }
                return origin.subviews.compactMap { readerScroll($0) }.first
            }
            try await eventually {
                guard let scroll = readerScroll(host), let doc = scroll.documentView else { return false }
                return doc.bounds.height > 2000 && scroll.documentVisibleRect.maxY >= doc.bounds.maxY - 1
            }
            try capture("scoped-sessions-reopened")
            try await press("restore-layout")
            try await eventually {
                (find(saved) as AnyObject?)?.accessibilityLabel?()?.contains("Project, " + privateProject) == true
            }
            try capture("scoped-sessions-shipped")
            try Data().write(to: directory.appendingPathComponent("withdraw"))
            try await eventually { find("state") != nil && find(saved) == nil && find("reopen") == nil }
            let trace = try String(contentsOf: directory.appendingPathComponent("requests"), encoding: .utf8)
                .split(separator: "\n").map(String.init)
            XCTAssertEqual(trace, ["GET /v2/subscriptions", "page 0", "unsubscribe", "page 50", "unsubscribe", "locate exact saved row"])
        }
    }

    func testNarrowWindowImportsPreviousPortableDocumentAndRejectsBeforeOpeningTheReader() async throws {
        try await withFixture("live") { directory, profile in
            let invalid = directory.appendingPathComponent("invalid.json")
            try Data(#"{"schema":3}"#.utf8).write(to: invalid)
            let fixture = #"{"schema":1,"id":"sessions","revision":1,"query":"sessions.list","title":"Sessions","columns":[{"id":"session-name","field":"name","label":"Conversation"},{"id":"session-status","field":"status","label":"Status"},{"id":"session-project","field":"project","label":"Project"}]}"#
            let exported = directory.appendingPathComponent("personal-view.json")
            if let source = ProcessInfo.processInfo.environment["VAPOR_TEST_SESSION_LAYOUT"] {
                let bytes = try ScopedSessionsFile.read(URL(fileURLWithPath: source), maximum: 16 * 1024, credential: false)
                XCTAssertEqual(bytes, Data(fixture.utf8), "Expected the generated previous-version fixture")
                try bytes.write(to: exported)
            } else {
                try Data(fixture.utf8).write(to: exported)
            }
            @MainActor func root(_ file: URL) -> some View {
                ScopedSessionsWindowContent(profileURL: profile, layout: .file(file))
                    .id(file).environment(\.accessibilityEnabled, true)
            }
            let frame = CGRect(x: 0, y: 0, width: 312, height: 610)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: root(invalid))
            window.contentView = host
            host.frame = frame
            defer { window.contentView = nil }
            try await eventually { self.nativeNode("layout-error", in: host) != nil }
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("requests").path))
            host.rootView = root(exported)
            let firstRow = "row-r-" + String(format: "%032x", 1)
            try await eventually {
                let label = (self.nativeNode(firstRow, in: host) as AnyObject?)?.accessibilityLabel?()
                return label == "Conversation, Quarterly estimates. Status, Working · Saved. Project, Release review"
            }
            if let folder = ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] {
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent("scoped-sessions-narrow.png"))
            }
            let trace = try String(contentsOf: directory.appendingPathComponent("requests"), encoding: .utf8)
            XCTAssertEqual(trace, "GET /v2/subscriptions\npage 0\n")
        }
    }

    func testOldHostAndDeniedGrantNeverOpenTheOwnerFeed() async throws {
        for mode in ["old", "denied"] {
            try await withFixture(mode) { directory, profile in
                let display = ScopedSessionsDisplay(scope: UUID())
                let run = Task { await display.read { mount in try ScopedSessionsReaders.local(profileURL: profile, mount: mount) } }
                try await eventually { display.state == .unavailable }
                XCTAssertTrue(display.rows.isEmpty)
                XCTAssertNil(display.reference)
                display.stop()
                await run.value
                let trace = try String(contentsOf: directory.appendingPathComponent("requests"), encoding: .utf8)
                    .split(separator: "\n").map(String.init)
                XCTAssertEqual(trace, mode == "old" ? ["GET /v2/subscriptions", "POST /v2/queries/read"] : ["GET /v2/subscriptions"])
            }
        }
    }
}
