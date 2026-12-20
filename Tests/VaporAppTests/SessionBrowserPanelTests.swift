// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

/// No application windows are ordered on screen and no browser service is started.
@MainActor @Observable
private final class BrowserPanelFixture: SessionTabSource {
    let link = BrowserSessionLink(sessionId: "wrapper", taskId: "task")
    let subject = SessionApprovalSubject(hostID: "desk", taskID: "task", createdAtSecs: 41, sessionID: "wrapper")
    let document = UUID().uuidString
    let picked = UUID().uuidString
    var request = String(repeating: "e", count: 64)
    var listed: [SessionBrowserTab] = []
    var react: BrowserReactContext?

    func includeReact() throws {
        let data = Data(#"{"components":["ExportButton","Report"],"source":"ExportButton.tsx:17:8"}"#.utf8)
        react = try JSONDecoder().decode(BrowserReactContext.self, from: data)
    }
    var online = true
    var fresh = true
    var onCheck: (() -> Void)?
    var frame: (() throws -> String?)?
    var calls: [String] = []
    var sent: [String] = []

    func row(need: String? = nil) -> TaskRecord {
        var task = TaskRecord(id: subject.taskID, prompt: "", title: "Review the export page", provider: .codex,
                              cwd: "/fixture", project: "reports", rexSession: "", sessionId: subject.sessionID,
                              pid: 11, state: need == nil ? .idle : .working, headline: "", createdAtSecs: 41,
                              updatedAtSecs: 62, hostId: subject.hostID,
                              attention: need.map { _ in .init(kind: .question, message: "Open Vapor Browser", sinceSecs: 62) })
        if let need {
            task.facets["vapor.browser"] = .object(["request_id": .string(request), "kind": .string(need),
                                                   "primary": .bool(true), "count": .int(1), "shared": .bool(false)])
        }
        return task
    }

    func tab(id: String = "report", documentID: String? = nil, need: String? = nil, selected: String? = nil,
             owner: BrowserSessionLink? = nil, picking: Bool = false) -> SessionBrowserTab {
        let element = BrowserPickedElement(tag: "button", role: "button", selector: "body>header>nav>button:nth-child(2)",
                                           label: "Export report", react: react)
        return SessionBrowserTab(tabId: id, link: owner ?? link, documentId: documentID ?? document,
            origin: "https://reports.example", profile: "work", requestId: need == nil ? nil : request,
            requestKind: need, canPick: need == nil && !picking, canPreview: need == nil && !picking,
            selection: selected.map { .init(id: $0, element: element) })
    }

    func link(for task: TaskRecord) -> BrowserSessionLink? {
        online && task.hostId == subject.hostID && task.id == subject.taskID ? link : nil
    }

    func tabs(for task: TaskRecord) -> [SessionBrowserTab] { listed }

    func open(_ link: BrowserSessionLink) async throws -> SessionBrowserTab {
        XCTAssertEqual(link, self.link)
        calls.append("open")
        let created = tab()
        listed = [created]
        return created
    }

    func perform(_ action: String, on tab: SessionBrowserTab) async throws -> SessionBrowserResult {
        calls.append(action + "." + tab.tabId)
        if action == "preview" { return .init(tab: tab, preview: try frame?()) }
        if action == "point" {
            let busy = self.tab(picking: true)
            listed = [busy]
            return .init(tab: busy, selectionId: picked)
        }
        return .init(tab: tab)
    }

    func focusRequest(for task: TaskRecord) async throws {
        XCTAssertEqual(task.browserNeed?.requestId, request)
        calls.append("request")
    }

    func refresh() async -> Bool {
        calls.append("refresh")
        onCheck?()
        return fresh
    }

    func editor(host: String = "desk", submitted: Bool = false) -> SessionInput {
        let key = SessionApprovalSubject(hostID: host, taskID: subject.taskID,
                                         createdAtSecs: subject.createdAtSecs, sessionID: subject.sessionID)
        return SessionInput(subject: key) { args, data, _ in
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            if args[2] == "read" {
                let id = String(repeating: "f", count: 32)
                return try JSONSerialization.data(withJSONObject: [
                    "idle": true, "prompt_revision": 2,
                    "target": ["subject": body, "instance": id, "generation": id]
                ])
            }
            XCTAssertEqual(args[2], "send")
            self.sent.append(try XCTUnwrap(body["text"] as? String))
            return try JSONSerialization.data(withJSONObject: ["request_id": body["request_id"]!,
                                                               "phase": submitted ? "submitted" : "queued"])
        }
    }
}

@MainActor
final class SessionBrowserPanelTests: XCTestCase {
    func testBothReferencesNeedAConfirmedReplyToTheSameSession() async throws {
        for element in [false, true] {
            let browser = BrowserPanelFixture(), editor = browser.editor()
            try browser.includeReact()
            let tab = browser.tab(selected: browser.picked)
            browser.listed = [tab]
            let attachment = try XCTUnwrap(SessionBrowserAttachment(source: browser, task: browser.row(), tab: tab, useElement: element))
            let other = browser.editor(host: "second")
            other.attach(attachment)
            XCTAssertNil(other.browserAttachment)
            await editor.read { true }
            editor.draft = "Increase the contrast."
            let prior = try XCTUnwrap(editor.intent)
            editor.attach(attachment)
            await editor.send(prior) { true }
            XCTAssertTrue(browser.sent.isEmpty)
            let draft = try XCTUnwrap(editor.intent)
            await editor.send(draft) { true }
            await editor.send(draft) { true }
            XCTAssertEqual(browser.sent, ["Increase the contrast. Browser context: vapor-browser context " +
                                         (element ? browser.picked : browser.document)])
            let receipt = try XCTUnwrap(editor.items.first)
            XCTAssertEqual(receipt.text, "Increase the contrast.")
            XCTAssertTrue(receipt.hasBrowserContext)
            XCTAssertEqual(receipt.phase, .queued)
            XCTAssertEqual(browser.calls, ["refresh"])
            XCTAssertNil(editor.browserAttachment)
            XCTAssertTrue(editor.draft.isEmpty)
            editor.draft = "Increase the contrast."
            editor.attach(attachment)
            XCTAssertNil(editor.intent, "A second view cannot repeat a queued reply")
            editor.removeBrowserAttachment()
            XCTAssertNotNil(editor.intent, "Text alone is a different instruction")
            editor.draft = try XCTUnwrap(browser.sent.first)
            XCTAssertNil(editor.intent, "The host would receive the same bytes even without an attachment")
            XCTAssertEqual(browser.sent.count, 1)
        }
    }

    func testReceiptShowsTheMessageAndAttachmentWithoutTheCommand() async throws {
        let browser = BrowserPanelFixture()
        let editor = browser.editor(submitted: true)
        let tab = browser.tab(selected: browser.picked)
        browser.listed = [tab]
        let window = offscreen(browser, editor: editor, width: 320, inWindow: true)
        defer { window.contentView = nil }
        let host = try XCTUnwrap(window.contentView)
        _ = try SnapshotRenderer.element(in: host, id: "vapor.session.input.send", text: "Reply")
        let attachment = try XCTUnwrap(SessionBrowserAttachment(source: browser, task: browser.row(), tab: tab, useElement: false))
        editor.draft = "Check the contrast."
        editor.attach(attachment)
        try press("vapor.session.input.send", in: host)
        try await wait { editor.submittedReplyID != nil }
        XCTAssertEqual(browser.sent, ["Check the contrast. " + attachment.reference])
        _ = try SnapshotRenderer.element(in: host, id: "vapor.session.input.status", text: "Submitted")
        _ = try SnapshotRenderer.element(in: host, id: "vapor.session.input.submitted", text: "Check the contrast.")
        _ = try SnapshotRenderer.element(in: host, id: "vapor.session.input.attached", text: "Browser context")
        try SnapshotRenderer.rejectChapterText(["vapor-browser context", browser.document], in: host)
        window.contentView = nil
        let reopened = offscreen(browser, editor: editor, width: 320, inWindow: true)
        defer { reopened.contentView = nil }
        let reader = try XCTUnwrap(reopened.contentView)
        _ = try SnapshotRenderer.element(in: reader, id: "vapor.session.input.status", text: "Submitted",
                                         excluding: "vapor.session.input.submitted")
        try SnapshotRenderer.rejectChapterText(["Check the contrast.", "vapor-browser context", browser.document], in: reader)
        XCTAssertEqual(browser.sent.count, 1)
    }

    func testAChangedComponentDoesNotReuseAnAttachment() throws {
        let browser = BrowserPanelFixture()
        try browser.includeReact()
        let tab = browser.tab(selected: browser.picked)
        browser.listed = [tab]
        let attachment = try XCTUnwrap(SessionBrowserAttachment(source: browser, task: browser.row(), tab: tab, useElement: true))
        XCTAssertTrue(attachment.available)
        browser.react = nil
        browser.listed = [browser.tab(selected: browser.picked)]
        XCTAssertFalse(attachment.available)
        XCTAssertEqual(attachment.reference, "Browser context: vapor-browser context " + browser.picked)
    }

    func testNavigationReassignmentAndAnUnavailableBrowserLeaveTheDraft() async throws {
        let browser = BrowserPanelFixture(), editor = browser.editor()
        let tab = browser.tab(selected: browser.picked)
        browser.listed = [tab]
        await editor.read { true }
        editor.draft = "Use the first option."
        editor.attach(try XCTUnwrap(SessionBrowserAttachment(source: browser, task: browser.row(), tab: tab, useElement: true)))
        let intent = try XCTUnwrap(editor.intent)
        for changed in [[], [tab, tab], [browser.tab(documentID: UUID().uuidString, selected: browser.picked)],
                        [browser.tab(need: "handoff", selected: browser.picked)], [browser.tab(selected: UUID().uuidString)],
                        [browser.tab(selected: browser.picked, owner: BrowserSessionLink(taskId: "other"))]] {
            browser.onCheck = { browser.listed = changed }
            await editor.send(intent) { true }
            XCTAssertNil(editor.intent)
            XCTAssertTrue(browser.sent.isEmpty)
            browser.listed = [tab]
        }
        browser.onCheck = nil
        browser.fresh = false
        await editor.send(intent) { true }
        XCTAssertTrue(editor.browserCheckFailed)
        browser.fresh = true
        browser.onCheck = { editor.removeBrowserAttachment() }
        await editor.send(intent) { true }
        browser.onCheck = nil
        XCTAssertNil(editor.browserAttachment)
        XCTAssertTrue(browser.sent.isEmpty)
        XCTAssertEqual(editor.draft, "Use the first option.")
        XCTAssertNotNil(editor.intent)
    }

    func testTheReferenceCountsAgainstTheReplyBudgetAndCommandsCannotComeFromThePage() async throws {
        let browser = BrowserPanelFixture(), editor = browser.editor()
        for tab in [browser.tab(documentID: "invalid"), browser.tab(need: "pick"),
                    browser.tab(picking: true), browser.tab(owner: BrowserSessionLink(sessionId: "other"))] {
            browser.listed = [tab]
            XCTAssertNil(SessionBrowserAttachment(source: browser, task: browser.row(), tab: tab, useElement: false))
        }
        for invalid in ["", "@group", "x\n", UUID().uuidString + "\u{0}extra"] {
            let tab = browser.tab(selected: invalid)
            browser.listed = [tab]
            XCTAssertNil(SessionBrowserAttachment(source: browser, task: browser.row(), tab: tab, useElement: true))
        }
        let tab = browser.tab()
        browser.listed = [tab]
        let context = try XCTUnwrap(SessionBrowserAttachment(source: browser, task: browser.row(), tab: tab, useElement: false))
        editor.attach(context)
        await editor.read { true }
        editor.draft = String(repeating: "a", count: 499 - context.reference.utf8.count)
        XCTAssertNotNil(editor.intent)
        editor.draft += "é"
        XCTAssertNil(editor.intent)
        XCTAssertNotNil(editor.draftCorrection)
        editor.removeBrowserAttachment()
        XCTAssertNotNil(editor.intent)
        editor.attach(context)
        editor.invalidate()
        XCTAssertNil(editor.browserAttachment)
    }

    func testOnlyCurrentBrowserWorkAppearsOutsideSessionDetails() {
        let browser = BrowserPanelFixture()
        let other = BrowserSessionLink(sessionId: "elsewhere", taskId: "other")
        let unrelated = browser.tab(owner: other)
        XCTAssertFalse(SessionBrowserPanel.needsSessionSpace(task: browser.row(), link: browser.link, tabs: []))
        XCTAssertFalse(SessionBrowserPanel.needsSessionSpace(task: browser.row(), link: browser.link, tabs: [unrelated]))
        XCTAssertTrue(SessionBrowserPanel.needsSessionSpace(task: browser.row(need: "pick"), link: browser.link, tabs: []))
        XCTAssertTrue(SessionBrowserPanel.needsSessionSpace(task: browser.row(), link: browser.link, tabs: [browser.tab()]))
        XCTAssertTrue(browser.calls.isEmpty)
    }

    // spec[verify ui.action.gesture] spec[verify ui.action.primary]
    func testPointReviewAndRemoveInTheNarrowAndWideReplyEditors() async throws {
        for width: CGFloat in [320, 688] {
            let browser = BrowserPanelFixture()
            let editor = browser.editor()
            editor.draft = "Increase the contrast."
            await editor.read { true }
            let window = offscreen(browser, editor: editor, width: width)
            defer { window.contentView = nil }
            let host = try XCTUnwrap(window.contentView)
            try press("vapor.session.browser.open", in: host)
            try await wait { browser.calls == ["open"] }
            try press("vapor.session.browser.point", in: host)
            try await wait { browser.calls == ["open", "point.report"] }
            XCTAssertNil(editor.browserAttachment)
            try browser.includeReact()
            browser.listed = [browser.tab(selected: browser.picked)]
            try await wait { editor.browserAttachment?.selection?.id == browser.picked }
            XCTAssertEqual(editor.browserAttachment?.selection?.element.react?.description,
                           "React · ExportButton ← Report · ExportButton.tsx:17:8")
            try snapshot("attached-\(Int(width))", in: host)
            try press("vapor.session.context.review", in: host)
            _ = try XCTUnwrap(try? SnapshotRenderer.element(in: host, id: "vapor.session.context.reference"),
                              "The review should expose the exact reference")
            _ = try SnapshotRenderer.element(in: host, id: "vapor.session.context.react")
            if ProcessInfo.processInfo.environment["VLINT_WALK_DIR"] != nil {
                // Record the settled disclosure, after its reveal animation.
                try await Task.sleep(for: .milliseconds(450))
            }
            try snapshot("review-\(Int(width))", in: host)
            try press("vapor.session.context.remove", in: host)
            XCTAssertNil(editor.browserAttachment)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.session.browser.element", enabled: true)
            try snapshot("selection-\(Int(width))", in: host)
            try press("vapor.session.browser.element", in: host)
            XCTAssertEqual(editor.browserAttachment?.selection?.id, browser.picked)
            try press("vapor.session.context.remove", in: host)
            try press("vapor.session.browser.attach", in: host)
            XCTAssertTrue(editor.browserAttachment?.reference.hasSuffix(browser.document) == true)
            XCTAssertEqual(editor.draft, "Increase the contrast.")
            XCTAssertTrue(browser.sent.isEmpty)
        }
    }

    func testEditsCancellationAndOtherSelectionsNeverAdoptAStalePick() async throws {
        for change in ["edited", "cancelled", "different", "navigation"] {
            let browser = BrowserPanelFixture()
            let editor = browser.editor()
            editor.draft = "Try a darker blue."
            browser.listed = [browser.tab()]
            let window = offscreen(browser, editor: editor, width: 320)
            defer { window.contentView = nil }
            let host = try XCTUnwrap(window.contentView)
            try await wait { editor.browserIntent != nil }
            try press("vapor.session.browser.point", in: host)
            try await wait { browser.calls == ["point.report"] }
            if change == "edited" { editor.draft = "Try a lighter blue." }
            let selection = change == "different" ? UUID().uuidString : browser.picked
            let document = change == "navigation" ? UUID().uuidString : browser.document
            browser.listed = [browser.tab(documentID: document, selected: change == "cancelled" ? nil : selection)]
            _ = try XCTUnwrap(try? SnapshotRenderer.element(in: host, id: "vapor.session.browser.point", enabled: true), change)
            XCTAssertNil(editor.browserAttachment, change)
            XCTAssertTrue(browser.sent.isEmpty)
        }
    }

    func testMenuOnlyHidesTheTabWithAMatchingSessionAction() {
        let browser = BrowserPanelFixture()
        let row = browser.row(need: "pick")
        let selected = browser.tab(need: "pick")
        let other = BrowserPanelFixture()
        other.request = String(repeating: "a", count: 64)
        let another = other.tab(id: "other", need: "pick")
        let source = SessionBrowserStore(preview: [another, selected])

        XCTAssertEqual(source.tabIDsWithActions(in: []), [])
        XCTAssertEqual(source.tabIDsWithActions(in: [browser.row()]), [])
        XCTAssertEqual(source.tabIDsWithActions(in: [browser.row(need: "handoff")]), [])
        XCTAssertEqual(source.tabIDsWithActions(in: [row], hiding: { $0.id == row.id }), [])
        XCTAssertEqual(source.tabIDsWithActions(in: [browser.row(), row]), [selected.tabId])
        let stale = SessionBrowserStore(preview: [another])
        XCTAssertEqual(stale.tabIDsWithActions(in: [row]), [])
        let unrelated = SessionBrowserStore(preview: [
            browser.tab(need: "pick", owner: BrowserSessionLink(sessionId: "another-wrapper"))
        ])
        XCTAssertEqual(unrelated.tabIDsWithActions(in: [row]), [])
    }

    func testOnlyTheRequestedTabOpensAndAnAbsentRequestCannotFallBackToAnotherTab() async throws {
        for kind in ["handoff", "pick"] {
            let browser = BrowserPanelFixture()
            let unrelated = browser.tab(id: "elsewhere", documentID: UUID().uuidString)
            browser.listed = [unrelated]
            let window = offscreen(browser, need: kind, width: 320)
            defer { window.contentView = nil }
            let host = try XCTUnwrap(window.contentView)
            try press("vapor.session.browser.request", in: host)
            try await wait { browser.calls == ["request"] }
            try press("vapor.session.browser.refresh", in: host)
            try await wait { browser.calls == ["request", "refresh"] }
            browser.listed = [unrelated, browser.tab(need: kind)]
            _ = try SnapshotRenderer.element(in: host, id: "vapor.session.browser.focus", enabled: true)
            try snapshot(kind, in: host)
            try press("vapor.session.browser.focus", in: host)
            try await wait { browser.calls == ["request", "refresh", "focus.report"] }
        }
    }

    func testExplicitPinSwitchesWithoutOverwritingUnpinnedSelectionOrFallingBack() {
        let browser = BrowserPanelFixture()
        let first = browser.tab(id: "a")
        let second = browser.tab(id: "b", need: "pick")
        let other = browser.tab(id: "c", owner: BrowserSessionLink(taskId: "unrelated"))
        func selected(_ pin: String?, duplicates: Bool = false) -> SessionBrowserTab? {
            SessionBrowserPanel.selection(in: [first, second, other] + (duplicates ? [second] : []),
                link: browser.link, pinned: pin, selected: "a", requested: second)
        }
        XCTAssertEqual(selected("b"), second)
        XCTAssertEqual(selected("a"), first)
        XCTAssertNil(selected("c"))
        XCTAssertNil(selected("missing"))
        XCTAssertNil(selected("b", duplicates: true))
        XCTAssertEqual(selected(nil), first)
    }

    func testPinnedTabMissingAndRecoveryDoNotRedirectToLiveRequest() async throws {
        let browser = BrowserPanelFixture()
        let live = browser.tab(id: "other", need: "pick")
        browser.listed = [live]
        let window = offscreen(browser, need: "pick", pin: "report", width: 320)
        defer { window.contentView = nil }
        let host = try XCTUnwrap(window.contentView)
        _ = try SnapshotRenderer.element(in: host, id: "vapor.session.browser.missing")
        browser.onCheck = { [weak browser] in
            guard let browser else { return }
            browser.listed = [live, browser.tab(picking: true)]
        }
        try press("vapor.session.browser.refresh", in: host)
        try await wait { browser.calls == ["refresh"] }
        try press("vapor.session.browser.focus", in: host)
        try await wait { browser.calls == ["refresh", "focus.report"] }
        browser.listed = [live]
        _ = try SnapshotRenderer.element(in: host, id: "vapor.session.browser.missing")
    }

    private func offscreen(_ browser: BrowserPanelFixture, editor: SessionInput? = nil, need: String? = nil,
                           pin: String? = nil, width: CGFloat, inWindow: Bool = false) -> NSWindow {
        let view = VStack(alignment: .leading, spacing: 18) {
            SessionBrowserPanel(source: browser, task: browser.row(need: need), link: browser.link,
                                editor: editor, current: { true }, pinnedTab: pin)
            if let editor {
                SessionInputControl(editor: editor, boundedFeedback: inWindow, accepting: true, visible: true,
                                    state: .idle, current: { true })
            }
        }
        .padding(MainWindowMetrics.detailPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VaporTheme.panelBg)
        .environment(VaporOverlayCoordinator())
        .environment(\.scenePhase, .active)
        .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let frame = NSRect(x: 0, y: 0, width: width, height: need == nil ? 390 : 158)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: SnapshotRenderer.snapshotAppearance)
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        return window
    }

    private func press(_ id: String, in host: NSView) throws {
        let button = try XCTUnwrap(try? SnapshotRenderer.element(in: host, id: id, enabled: true), id)
        XCTAssertTrue(button.accessibilityPerformPress?() == true, id)
    }

    private func wait(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready())
    }

    private func snapshot(_ name: String, in host: NSView) throws {
        guard let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"] else { return }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let url = URL(fileURLWithPath: folder).appendingPathComponent("session-browser-\(name).png")
        try SnapshotRenderer.writePNG(host, to: url, size: host.bounds.size)
    }

    func testHiddenSessionNeverAsksForPixels() async throws {
        for width: CGFloat in [320, 688] {
            let browser = BrowserPanelFixture()
            let editor = browser.editor()
            browser.listed = [browser.tab()]
            let window = offscreen(browser, editor: editor, width: width)
            defer { window.contentView = nil }
            let host = try XCTUnwrap(window.contentView)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.session.browser.point", enabled: true)
            try snapshot("tab-\(Int(width))", in: host)
            try press("vapor.session.browser.focus", in: host)
            try await wait { browser.calls == ["focus.report"] }
            XCTAssertFalse(window.isVisible)
        }
    }

    func testPreviewExpandsInPlaceAndCanBeCollapsedWithTheSameControl() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 840, height: 560, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        for compact in [true, false] {
            var expanded = false
            let control = SessionPreviewImage(image: image, compact: compact,
                                              expanded: .init(get: { expanded }, set: { expanded = $0 }))
            let view = control.environment(VaporOverlayCoordinator())
                .environment(\.accessibilityEnabled, true)
            let host = NSHostingView(rootView: view)
            let frame = NSRect(x: 0, y: 0, width: compact ? 244 : 560, height: 366)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.frame = frame
            host.layoutSubtreeIfNeeded()
            try press("vapor.session.browser.preview", in: host)
            XCTAssertTrue(expanded)
            host.rootView = view
            host.layoutSubtreeIfNeeded()
            try press("vapor.session.browser.preview", in: host)
            XCTAssertFalse(expanded)
            XCTAssertFalse(window.isVisible)
        }
    }

    func testPreviewRecoversAfterAMissingFrameOrFailureAndStopsOnNavigation() async throws {
        let browser = BrowserPanelFixture()
        let tab = browser.tab()
        browser.listed = [tab]
        let jpeg = try sample(width: 360, type: .jpeg)
        var pauses = 0
        var frames: [Int?] = []
        browser.frame = {
            if pauses == 1 { return nil }
            if pauses == 3 { throw URLError(.timedOut) }
            return jpeg
        }

        let preview = SessionTabPreview(tab: tab, source: browser, task: browser.row(), compact: true,
                                        expanded: .constant(false))
        await preview.follow(isVisible: { pauses < 6 }, show: { frames.append($0?.width) }) {
            pauses += 1
            if pauses == 5 { browser.listed = [browser.tab(documentID: UUID().uuidString)] }
        }
        XCTAssertEqual(frames, [360, nil, 360, nil, 360])
        XCTAssertEqual(pauses, 5)
        XCTAssertEqual(browser.calls, Array(repeating: "preview.report", count: 5))
    }

    private func sample(width: Int, type: NSBitmapImageRep.FileType) throws -> String {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 180, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: 180))
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        let data = try XCTUnwrap(bitmap.representation(using: type, properties: [:]))
        return data.base64EncodedString()
    }

    func testThumbnailOnlyAcceptsBoundedJPEGs() async throws {
        let thumbnail = await SessionTabPreview.thumbnail(try sample(width: 360, type: .jpeg))
        XCTAssertEqual(thumbnail?.width, 360)
        XCTAssertEqual(thumbnail?.height, 180)
        let large = await SessionTabPreview.thumbnail(try sample(width: 1008, type: .jpeg))
        XCTAssertEqual(large?.width, 840)
        for invalid in [try sample(width: 1025, type: .jpeg), try sample(width: 360, type: .png)] {
            let image = await SessionTabPreview.thumbnail(invalid)
            XCTAssertNil(image)
        }
        for data in ["not base64", "AA==", String(repeating: "A", count: 360_000)] {
            let image = await SessionTabPreview.thumbnail(data)
            XCTAssertNil(image)
        }
    }
}
