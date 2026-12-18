// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import CryptoKit
import SwiftUI
@testable import VaporApp
import Foundation
import XCTest
import VaporMacCore
@testable import VaporUI

/// Return a synthetic response only after the other request has reached the UI.
@MainActor final class PausedPanelRead {
    private(set) var started = false
    private var released = false
    private var returned = false

    func pause() async {
        started = true
        let deadline = ContinuousClock.now + .seconds(6)
        while !released, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(released || Task.isCancelled)
        returned = true
    }

    func waitForStart() { wait { started } }
    func resume() {
        released = true
        wait { returned }
    }

    private func wait(_ ready: () -> Bool) {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(ready())
    }
}

@MainActor func openDuringPageRead(_ panel: some View, prefix: String, first: String, last: String,
                                   page: PausedPanelRead, test: @MainActor (NSView) throws -> Void) throws {
    let host = NSHostingView(rootView: panel.environment(\.accessibilityEnabled, true))
    host.sizingOptions = []
    let rect = NSRect(x: 0, y: 0, width: 620, height: 460)
    let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    host.frame = rect
    defer { window.contentView = nil }
    _ = try SnapshotRenderer.element(in: host, id: prefix + ".item." + first, inScroll: true)
    try SnapshotRenderer.scrollNoteLibrary(in: host) { page.started }
    let row = try SnapshotRenderer.element(in: host, id: prefix + ".item." + last, inScroll: true, enabled: true)
    XCTAssertTrue(row.accessibilityPerformPress?() == true)
    try test(host)
}

@MainActor
func checkPanelBack<Panel: View>(_ panel: Panel, width: CGFloat, prefix: String, first: String, appended: String,
                                 detail: String) throws {
    let host = NSHostingView(rootView: panel.environment(\.accessibilityEnabled, true))
    host.sizingOptions = []
    let rect = NSRect(x: 0, y: 0, width: width, height: 386)
    let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    host.frame = rect
    defer { window.contentView = nil }
    func list(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? VaporOverlayScrollView { return scroll }
        for child in view.subviews { if let scroll = list(child) { return scroll } }
        return nil
    }
    func row(_ id: String, line: UInt = #line) throws -> AnyObject {
        try XCTUnwrap(try? SnapshotRenderer.element(in: host, id: prefix + ".item." + id, inScroll: true, enabled: true),
                      "Expected a visible row in \(prefix) at offset \(list(host)?.contentView.bounds.minY ?? -1)", line: line)
    }
    func wait(_ condition: () -> Bool, line: UInt = #line) {
        let end = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(condition(), "The panel did not finish laying out the requested rows", line: line)
    }
    wait { (list(host)?.documentView?.bounds.height ?? 0) > 600 }
    _ = try row(first)
    let scroll = try XCTUnwrap(list(host))
    let document = try XCTUnwrap(scroll.documentView)
    let clip = scroll.contentView
    let height = document.bounds.height
    func move(_ y: CGFloat) {
        clip.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(clip)
        host.layoutSubtreeIfNeeded()
    }
    move(height - clip.bounds.height)
    wait { document.bounds.height > height * 1.25 }
    move(height - 100)
    let offset = clip.bounds.minY
    let control = try row(appended)
    XCTAssertTrue(control.accessibilityPerformPress?() == true)
    _ = try SnapshotRenderer.element(in: host, text: detail)
    let back = try SnapshotRenderer.element(in: host, id: prefix + ".back", enabled: true)
    XCTAssertTrue(back.accessibilityPerformPress?() == true)
    _ = try row(appended)
    XCTAssertTrue(list(host)?.contentView === clip)
    XCTAssertEqual(clip.bounds.minY, offset, accuracy: 1)
    let refresh = try SnapshotRenderer.element(in: host, id: prefix + ".refresh", enabled: true)
    XCTAssertTrue(refresh.accessibilityPerformPress?() == true)
    _ = try row(first)
    XCTAssertFalse(list(host)?.contentView === clip)
}

@MainActor final class PanelFileTests: XCTestCase {
    let scope = FieldSubject(kind: .session, id: "review", host: "east", project: "demo")
    let id = "f_" + String(repeating: "1", count: 26)
    let content = Data("[Details](file:///tmp/fixture)".utf8)

    private func row(name: String = "Report.md", mime: String = "text/markdown", bytes: Int? = nil) -> PanelFile {
        let digest = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        return PanelFile(id: id, name: name, mime: mime, bytes: bytes ?? content.count, sha256: digest)
    }

    func testPreviewDoesNotGrantAReadAndClosingTheFileRetiresApproval() throws {
        @MainActor final class Calls { var approvals = 0; var renamed = false }
        enum Scenario { case delayed, shared, unsafe, renamed }
        for scenario in [Scenario.delayed, .shared, .unsafe, .renamed] {
            let delayed = scenario == .delayed
            let entry = row(name: scenario == .unsafe ? "Report-\(id).md" : "Report.md")
            let calls = Calls()
            let publisher = NearbyFilePreview.Publisher()
            let check = PausedPanelRead()
            publisher.attach(UUID(), subject: scope) { _, index in
                XCTAssertNil(index)
                calls.approvals += 1
                if delayed { await check.pause() }
                return Data()
            }
            let source = PanelLibrary(links: false, preview: publisher) { [self] _, action, _, _ in
                switch action {
                case .meta: return try JSONEncoder().encode(calls.renamed ? row(name: "Changed.md") : entry)
                case .files: return try JSONEncoder().encode(PanelFile.Page(files: [], next_cursor: nil))
                case .cat: return content
                default: throw CancellationError()
                }
            }
            let host = NSHostingView(rootView: FilesPanel(source: source, subject: scope, target: id)
                .environment(\.accessibilityEnabled, true))
            host.sizingOptions = []
            let rect = NSRect(x: 0, y: 0, width: 580, height: 400)
            let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.frame = rect
            defer { window.contentView = nil }
            func press(_ id: String) throws {
                let control = try SnapshotRenderer.element(in: host, id: "vapor.files." + id, enabled: true)
                XCTAssertTrue(control.accessibilityPerformPress?() == true)
            }
            try press("share")
            let notice = scenario == .unsafe ? "The file name will stay on this Mac."
                : "The iPhone will also see the name “Report.md”."
            _ = try SnapshotRenderer.element(in: host, text: notice)
            XCTAssertNil(publisher.offer)
            XCTAssertEqual(calls.approvals, 0)
            calls.renamed = scenario == .renamed
            try press("send")
            if calls.renamed {
                _ = try SnapshotRenderer.element(in: host, text:
                    "This Mac couldn’t share the selected file. Refresh the preview and check access.")
                XCTAssertEqual(calls.approvals, 0)
                XCTAssertNil(publisher.offer)
                continue
            }
            if delayed { check.waitForStart() }
            else {
                _ = try SnapshotRenderer.element(in: host, id: "vapor.files.withdraw", enabled: true)
                XCTAssertEqual(publisher.offer?.format, .markdown)
                XCTAssertEqual(publisher.offer?.name, scenario == .unsafe ? nil : "Report.md")
            }
            try press("back")
            _ = try SnapshotRenderer.element(in: host, text: "No files available on this Mac.")
            if delayed { check.resume() }
            XCTAssertNil(publisher.offer)
            XCTAssertEqual(calls.approvals, 1)
        }
    }

    // spec[verify files.preview.panel]
    func testVerifiedFileDataStaysLiteralAndIsBoundToHostAndFile() async throws {
        let entry = row()
        let source = PanelLibrary(links: false) { [self] subject, action, file, input in
            XCTAssertEqual(subject, scope)
            XCTAssertTrue(input.isEmpty)
            if action == .files {
                XCTAssertNil(file)
                return try JSONEncoder().encode(PanelFile.Page(files: [entry], next_cursor: entry.id))
            }
            XCTAssertEqual(file, entry.id)
            if action == .meta { return try JSONEncoder().encode(entry) }
            XCTAssertEqual(action, .cat)
            return content
        }
        let page = try await PanelFile.list(source, scope, after: nil)
        let file = try await PanelFile.read(source, scope, id: entry.id)
        XCTAssertEqual(page.files, [file])
        guard case .text(let text) = try await file.preview(source, scope, includeMedia: false) else {
            return XCTFail("Expected plain UTF-8")
        }
        XCTAssertEqual(Data(text.utf8), content)
        let malformed = PanelLibrary(links: false) { _, _, _, _ in Data(repeating: 42, count: entry.bytes) }
        do {
            _ = try await file.preview(malformed, scope, includeMedia: false)
            XCTFail("Accepted bytes that did not match the digest")
        } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile) }
    }

    // spec[verify files.preview.panel]
    func testPageDenialWithdrawsAnOpenFileOrStopsItsPendingRead() throws {
        @MainActor final class Calls { var files = 0; var bytes = 0 }
        let entry = row()
        for code in [401, 403, 404, 503] {
            let calls = Calls()
            let page = PausedPanelRead()
            let metadata = PausedPanelRead()
            let pending = code == 403
            let source = PanelLibrary(links: false) { [self] _, action, cursor, _ in
                switch action {
                case .files:
                    calls.files += 1
                    if cursor != nil {
                        await page.pause()
                        throw VaporClientError.httpError(statusCode: code, message: "")
                    }
                    let rows = calls.files == 1 ? PanelFile.Page(files: [entry], next_cursor: entry.id)
                                                : PanelFile.Page(files: [], next_cursor: nil)
                    return try JSONEncoder().encode(rows)
                case .meta:
                    if pending { await metadata.pause() }
                    return try JSONEncoder().encode(entry)
                case .cat:
                    calls.bytes += 1
                    return content
                default: throw CancellationError()
                }
            }
            let panel = FilesPanel(source: source, subject: scope, target: nil)
            try openDuringPageRead(panel, prefix: "vapor.files", first: entry.id, last: entry.id, page: page) { host in
                if pending { metadata.waitForStart() }
                else { _ = try SnapshotRenderer.element(in: host, text: "Text preview") }
                page.resume()
                if code == 503 {
                    _ = try SnapshotRenderer.element(in: host, text: "Text preview")
                    let back = try SnapshotRenderer.element(in: host, id: "vapor.files.back", enabled: true)
                    XCTAssertTrue(back.accessibilityPerformPress?() == true)
                    _ = try SnapshotRenderer.element(in: host, text: "Retry", enabled: true)
                } else {
                    _ = try SnapshotRenderer.element(in: host, id: "vapor.files.failed")
                    if pending { metadata.resume() }
                    try SnapshotRenderer.rejectChapterText([entry.name, "Text preview"], in: host)
                    XCTAssertEqual(calls.files, 2)
                    let refresh = try SnapshotRenderer.element(in: host, id: "vapor.files.refresh", enabled: true)
                    XCTAssertTrue(refresh.accessibilityPerformPress?() == true)
                    _ = try SnapshotRenderer.element(in: host, text: "No files available on this Mac.")
                }
                XCTAssertEqual(calls.bytes, pending ? 0 : 1)
            }
        }
    }

    // spec[verify files.preview.panel]
    func testShortFilesListRetriesOneCursorAndNeverOpensAFileOnScroll() throws {
        @MainActor final class Reads { var cursors: [String?] = [] }
        let reads = Reads()
        let first = row()
        let last = PanelFile(id: "f_" + String(repeating: "2", count: 26), name: "Older.md",
                             mime: first.mime, bytes: first.bytes, sha256: first.sha256)
        let source = PanelLibrary(links: false) { [self] subject, action, cursor, _ in
            XCTAssertEqual(subject, scope)
            XCTAssertEqual(action, .files)
            reads.cursors.append(cursor)
            if reads.cursors.count == 2 { throw URLError(.networkConnectionLost) }
            let result = PanelFile.Page(files: [cursor == nil ? first : last], next_cursor: cursor == nil ? first.id : nil)
            return try JSONEncoder().encode(result)
        }
        let host = NSHostingView(rootView: FilesPanel(source: source, subject: scope, target: nil)
            .environment(\.accessibilityEnabled, true))
        let rect = NSRect(x: 0, y: 0, width: 360, height: 360)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }
        let retry = try SnapshotRenderer.element(in: host, text: "Retry", inScroll: true, enabled: true)
        _ = try SnapshotRenderer.element(in: host, id: "vapor.files.item." + first.id, inScroll: true)
        XCTAssertEqual(reads.cursors, [nil, first.id])
        XCTAssertTrue(retry.accessibilityPerformPress?() == true)
        for item in [first, last] {
            _ = try SnapshotRenderer.element(in: host, id: "vapor.files.item." + item.id, inScroll: true)
        }
        XCTAssertEqual(reads.cursors, [nil, first.id, first.id])
    }

    // spec[verify files.preview.panel]
    func testBackKeepsSecondFilePageAndScrollPosition() throws {
        @MainActor final class Reads { var cursors: [String?] = [] }
        let reads = Reads()
        let base = row()
        let rows = (1...24).map { index in
            PanelFile(id: "f_" + String(format: "%026d", index), name: "Report \(index).md",
                      mime: base.mime, bytes: base.bytes, sha256: base.sha256)
        }
        let source = PanelLibrary(links: false) { [self] subject, action, cursor, _ in
            XCTAssertEqual(subject, scope)
            switch action {
            case .files:
                reads.cursors.append(cursor)
                let page = PanelFile.Page(files: Array(cursor == nil ? rows.prefix(12) : rows.suffix(12)),
                                          next_cursor: cursor == nil ? rows[11].id : nil)
                return try JSONEncoder().encode(page)
            case .meta:
                XCTAssertEqual(cursor, rows[12].id)
                return try JSONEncoder().encode(rows[12])
            case .cat: return content
            default: throw CancellationError()
            }
        }
        try checkPanelBack(FilesPanel(source: source, subject: scope, target: nil), width: 334,
                           prefix: "vapor.files", first: rows[0].id, appended: rows[12].id, detail: "Text preview")
        XCTAssertEqual(reads.cursors, [nil, rows[11].id, nil])
    }

    // spec[verify files.preview.panel]
    func testReconnectInvalidatesAnOpenFileAndItsRetainedRows() throws {
        let first = row()
        let second = PanelFile(id: "f_" + String(repeating: "2", count: 26), name: "Replacement.md",
                               mime: first.mime, bytes: first.bytes, sha256: first.sha256)
        func panel(generation: UInt64) -> some View {
            let source = PanelLibrary(links: false, host: scope.host, generation: generation) { [self] _, action, file, _ in
                switch action {
                case .files:
                    XCTAssertNil(file)
                    let rows = PanelFile.Page(files: [generation == 1 ? first : second], next_cursor: nil)
                    return try JSONEncoder().encode(rows)
                case .meta:
                    XCTAssertEqual(generation, 1)
                    return try JSONEncoder().encode(first)
                case .cat: return content
                default: throw CancellationError()
                }
            }
            return FilesPanel(source: source, subject: scope, target: nil).environment(\.accessibilityEnabled, true)
        }
        let host = NSHostingView(rootView: panel(generation: 1))
        let rect = NSRect(x: 0, y: 0, width: 360, height: 364)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }
        let row = try SnapshotRenderer.element(in: host, id: "vapor.files.item." + first.id, enabled: true)
        XCTAssertTrue(row.accessibilityPerformPress?() == true)
        _ = try SnapshotRenderer.element(in: host, text: "Text preview")
        host.rootView = panel(generation: 2)
        _ = try SnapshotRenderer.element(in: host, id: "vapor.files.item." + second.id, enabled: true)
    }

    func testChipsOnlyAcceptCompleteOpaqueFileIDsAndReuseTheSameTab() throws {
        XCTAssertEqual(PanelFileChips.ids(in: "Open [\(id)], \u{60}\(id)\u{60} or \(id)."), [id])
        XCTAssertEqual(PanelFileChips.ids(in: "https://example.org/\(id) /\(id) ../\(id) \(id)1 x\(id)"), [])
        let body = Data(#"{"host_id":"east","kind":"session","id":"review","revision":0,"tabs":[]}"#.utf8)
        let panel = try ConversationPanel.read(body, for: scope)
        XCTAssertNil(panel.pinningFile("../../data"))
        let next = try XCTUnwrap(panel.pinningFile(id))
        XCTAssertEqual(next.tabs.first?.app, .files)
        XCTAssertEqual(next.tabs.first?.target, id)
        XCTAssertEqual(next.focus, next.tabs.first?.id)
        XCTAssertEqual(next.pinningFile(id), next)
    }

    func testFileChipsKeepTheReadersTokenBoundaries() {
        let next = "f_" + String(repeating: "2", count: 26)
        let examples = [
            "f_bad [\(id)] ‘\(next)’",
            "🧑🏾‍💻\u{2003}\(id).\r\n\(next)",
            "\(id),\(id);(\(next))",
            "f_f_ \(id)\u{00a0}\"\(next).\"",
        ]
        for text in examples {
            XCTAssertEqual(PanelFileChips.ids(in: text), [id, next], text)
        }
        for token in ["\(id)..", "\(id).md", "./\(id)", "é\(id)", "\(id)é",
                      "\(id)\u{301}", "\u{600}\(id)", "\(id).\u{301}", "(\u{301}\(id)",
                      String(id.dropLast()) + "📝", String(id.dropLast()) + "u"] {
            XCTAssertEqual(PanelFileChips.ids(in: token + " " + next), [next], token)
        }
    }

    func testFileChipsLimitTheReplyBytesAndReturnTheFirstEightDistinctIDsInOrder() {
        let ids = (0..<10).map { "f_" + String(repeating: String($0), count: 26) }
        let many = ([id, id] + ids).joined(separator: " ")
        XCTAssertEqual(PanelFileChips.ids(in: many), [id, ids[0]] + Array(ids[2...7]))
        let tail = " " + id
        let reply = "é" + String(repeating: "x", count: 1_048_576 - 2 - tail.utf8.count) + tail
        XCTAssertEqual(PanelFileChips.ids(in: reply), [id])
        XCTAssertEqual(PanelFileChips.ids(in: reply + " "), [])
    }

    func testInspectFileNeedsAnExplicitSecondPressToPinIt() throws {
        @MainActor final class History {
            var actions = [String]()
        }
        let history = History()
        let file = row()
        let destination = LinkDestination(subject: scope, open: { _ in XCTFail("Unexpected link") },
                                         openFile: { history.actions.append("open:" + $0) })
        let library = PanelLibrary(links: false) { [self] subject, action, target, _ in
            XCTAssertEqual(subject, scope)
            XCTAssertEqual(action, .meta)
            XCTAssertEqual(target, id)
            history.actions.append("inspect")
            return try JSONEncoder().encode(file)
        }
        let chip = PanelFileChips("Open \(id).")
            .environment(\.panelLibrary, library).environment(\.linkDestination, destination)
            .environment(\.accessibilityEnabled, true)
        let view = NSHostingView(rootView: chip)
        let frame = NSRect(x: 0, y: 0, width: 324, height: 100)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = view
        view.frame = frame
        let inspect = try SnapshotRenderer.element(in: view, id: "vapor.files.inspect." + id, enabled: true)
        XCTAssertTrue(history.actions.isEmpty)
        XCTAssertTrue(inspect.accessibilityPerformPress?() == true)
        let open = try SnapshotRenderer.element(in: view, id: "vapor.files.open." + id, enabled: true)
        XCTAssertEqual(history.actions, ["inspect"])
        XCTAssertTrue(open.accessibilityPerformPress?() == true)
        XCTAssertEqual(history.actions, ["inspect", "open:" + id])
    }

    func testOversizeMediaUnknownTypesAndUntrustedTargetsMakeNoRead() async throws {
        let unused = PanelLibrary(links: false) { _, _, _, _ in XCTFail("Unexpected host read"); return Data() }
        for item in [row(mime: "video/mp4"), row(mime: "application/x-other"),
                     row(mime: "image/png", bytes: 20_000_000), row(bytes: 300_000)] {
            guard case .details = try await item.preview(unused, scope, includeMedia: false) else {
                return XCTFail("Unexpected automatic preview")
            }
        }
        for id in ["/tmp/file", "https://example.org", "f_" + String(repeating: "I", count: 26)] {
            do {
                _ = try await PanelFile.read(unused, scope, id: id)
                XCTFail("Accepted an untrusted file reference")
            } catch { XCTAssertEqual((error as? CocoaError)?.code, .coderInvalidValue) }
        }
        XCTAssertEqual(row(mime: "text/plain").typeLabel, "Text")
        XCTAssertEqual(row(mime: "application/pdf").typeLabel, "PDF")
        XCTAssertEqual(row(mime: "application/vnd.vapor.music+json").typeLabel, "Music")
        XCTAssertEqual(row(mime: "audio/wav").typeLabel, "WAV")
        XCTAssertFalse(row(name: "../file").valid)
        XCTAssertFalse(row(name: "\u{202e}exe").valid)
        XCTAssertNil(SelectedMediaSource.openVerifiedMedia(content, ext: "mp4"))
    }

    func testRepeatedRowsStaleCursorsAndUnreadableNamesFailClosed() async throws {
        let file = row()
        for page in [PanelFile.Page(files: [file, file], next_cursor: nil),
                     .init(files: [file], next_cursor: "f_" + String(repeating: "2", count: 26)),
                     .init(files: [row(name: "line\nbreak")], next_cursor: nil)] {
            let source = PanelLibrary(links: false) { _, _, _, _ in try JSONEncoder().encode(page) }
            do {
                _ = try await PanelFile.list(source, scope, after: nil)
                XCTFail("Unreadable host page")
            } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile) }
        }
    }
}
#endif
