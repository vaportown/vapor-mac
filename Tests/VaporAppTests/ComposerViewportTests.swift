// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp
@testable import VaporUI

@MainActor
private final class SurroundingScroll: NSScrollView {
    var deliveries: [CGFloat] = []

    override func scrollWheel(with event: NSEvent) {
        deliveries.append(event.scrollingDeltaY)
    }
}

@MainActor
final class ComposerViewportTests: XCTestCase {
    private func editor(in node: NSView) -> VaporComposerScrollView? {
        if let scroll = node as? VaporComposerScrollView { return scroll }
        for child in node.subviews {
            if let scroll = editor(in: child) { return scroll }
        }
        return nil
    }

    // spec[verify ui.action.check-before-repeat] spec[verify writing.send.draft-only]
    func testReplyNeedsItsOwnKeyboardAndNeverSubmitsThroughTheWindow() throws {
        let app = NSApplication.shared
        let prior = app.activationPolicy()
        _ = app.setActivationPolicy(.prohibited)
        defer { _ = app.setActivationPolicy(prior) }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected an offscreen editor") }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = VaporComposerScrollView()
        let field = scroll.composerTextView
        field.destination = .sessionReply
        var submissions = [String]()
        field.onSubmit = { [weak field] in
            if let field { submissions.append(field.string) }
        }
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertFalse(window.isVisible)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let draft = "Cafe\u{301} and a second line\n/command"
        pasteboard.setString(draft, forType: .string)
        field.pasteTextOnly(from: pasteboard)
        XCTAssertTrue(field.string.utf8.elementsEqual(draft.utf8))
        XCTAssertFalse(SessionInput.valid(field.string))
        VaporComposerTextView.submit(in: window)
        VaporComposerTextView.submit(in: window, onDevice: true)
        XCTAssertTrue(submissions.isEmpty)
        func enter(_ modifiers: NSEvent.ModifierFlags = [], repeating: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: repeating, keyCode: 36))
        }
        field.selectAll(nil)
        field.insertText("Review", replacementRange: field.selectedRange())
        field.setMarkedText("確認", selectedRange: NSRange(location: 2, length: 0),
                            replacementRange: field.selectedRange())
        XCTAssertTrue(field.hasMarkedText())
        XCTAssertFalse(field.performKeyEquivalent(with: try enter(.command)))
        XCTAssertTrue(submissions.isEmpty)
        field.unmarkText()
        XCTAssertTrue(field.performKeyEquivalent(with: try enter(.command)))
        field.keyDown(with: try enter(.command, repeating: true))
        XCTAssertEqual(submissions, ["Review確認"])
        field.isEditable = false
        field.keyDown(with: try enter())
        XCTAssertEqual(submissions.count, 1)
    }

    func testWindowSendUsesTheOnlyVisiblePrompt() {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 420, height: 240)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: frame)
        window.contentView = root
        var first = 0
        var second = 0
        let a = VaporComposerScrollView()
        a.frame = CGRect(x: 0, y: 0, width: 420, height: 100)
        let b = VaporComposerScrollView()
        b.frame = CGRect(x: 0, y: 120, width: 420, height: 100)
        a.composerTextView.onSubmit = { first += 1 }
        b.composerTextView.onSubmit = { second += 1 }
        root.addSubview(a)
        root.addSubview(b)
        root.layoutSubtreeIfNeeded()
        // Neither a missing editor nor two visible editors can authorize a send.
        VaporComposerTextView.submit(in: window)
        XCTAssertEqual(first + second, 0)
        b.isHidden = true
        VaporComposerTextView.submit(in: window)
        XCTAssertEqual(first, 1)
        a.composerTextView.isEditable = false
        VaporComposerTextView.submit(in: window)
        XCTAssertEqual(first, 1)
        a.removeFromSuperview()
        VaporComposerTextView.submit(in: window)
        XCTAssertEqual(first + second, 1)
        b.isHidden = false
        VaporComposerTextView.submit(in: window)
        XCTAssertEqual(second, 1)
    }

    // spec[verify writing.send.draft-only]
    func testCommandReturnRequiresTheDisplayedMacAndModel() async throws {
        _ = NSApplication.shared
        let first = "café", next = "cafe\u{301}"
        for menu in [true, false] {
            let store = SnapshotRenderer.makeStore(nowSecs: 1_000, tasks: [], dispatchPrompt: "Keep this draft")
            store.state.hosts = [first, next].map {
                HostSummary(hostId: $0, name: "Studio", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
            }
            store.selectHost(first)
            let root = menu ? AnyView(DispatchBar(store: store, overlayCoordinator: VaporOverlayCoordinator()))
                : SnapshotRenderer.makeMainWindow(store: store)
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            let frame = CGRect(origin: .zero, size: MainWindowMetrics.compactPreviewSize)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            func settle() async {
                for _ in 0..<8 {
                    host.layoutSubtreeIfNeeded()
                    await Task.yield()
                }
            }
            await settle()
            let editor = try XCTUnwrap(editor(in: host)?.composerTextView)
            let submit = try XCTUnwrap(editor.onSubmit)
            XCTAssertTrue(DispatchBar.canDispatch(store))
            store.selectHost(next)
            // A faulty callback must never reach a provider during the test.
            store.isBusy = true
            VaporComposerTextView.submit(in: window)
            XCTAssertEqual(store.notice?.message, "The host changed. Review the draft before sending.")
            store.dismissNotice()
            submit()
            XCTAssertEqual(store.notice?.message, "The host changed. Review the draft before sending.")
            store.dismissNotice()
            await settle()
            // A retained callback must not adopt the new destination after rendering.
            submit()
            XCTAssertEqual(store.notice?.message, "The host changed. Review the draft before sending.")
            store.dismissNotice()
            try XCTUnwrap(editor.onSubmit)()
            XCTAssertNil(store.notice)
            // Stay on the same Mac while switching model, speed, and provider.
            func checkSelection(_ change: () -> Void) async throws {
                let earlier = try XCTUnwrap(editor.onSubmit)
                change()
                earlier()
                XCTAssertEqual(store.notice?.message, "The model changed. Review the draft before sending.")
                store.dismissNotice()
                await settle()
                try XCTUnwrap(editor.onSubmit)()
                XCTAssertNil(store.notice)
            }
            try await checkSelection { store.modelPreference = .init(choice: .opus) }
            try await checkSelection { store.modelPreference.ultra = true }
            try await checkSelection { store.selectedProvider = .claude }
            try await checkSelection { store.selectedProvider = .codex }
            XCTAssertTrue(store.pendingDispatches.unsettled.isEmpty)
            XCTAssertEqual(store.dispatchPrompt, "Keep this draft")

            // Typing may outrun a redraw. Only changing documents retires Send.
            let writing = try XCTUnwrap(editor.onSubmit)
            store.dispatchPrompt += " open"
            writing()
            XCTAssertNil(store.notice)
            XCTAssertTrue(store.currentDraft.replaceDocument(text: "Another prompt"))
            VaporComposerTextView.submit(in: window)
            XCTAssertEqual(store.notice?.message, "The draft changed. Review it before sending.")
            store.dismissNotice()
            await settle()
            writing()
            XCTAssertEqual(store.notice?.message, "The draft changed. Review it before sending.")
            store.dismissNotice()
            let replacement = try XCTUnwrap(editor.onSubmit)
            replacement()
            XCTAssertNil(store.notice)
            let previous = try XCTUnwrap(store.currentDraft.previous(.unsent))
            XCTAssertTrue(store.currentDraft.use(previous))
            XCTAssertEqual(store.dispatchPrompt, "Keep this draft open")
            replacement()
            XCTAssertEqual(store.notice?.message, "The draft changed. Review it before sending.")
            store.dismissNotice()
            await settle()
            try XCTUnwrap(editor.onSubmit)()
            XCTAssertNil(store.notice)
            XCTAssertTrue(store.pendingDispatches.unsettled.isEmpty)
        }
    }

    func testPromptScrollsAtTheBoxEdgeAndWrapsAtTheControlInset() async throws {
        _ = NSApplication.shared
        let prompt = String(repeating: "Review the selected branch and list the changes.\n", count: 24)
        let margin = VaporTheme.horizontalMargin
        for style: DispatchBar.Style in [.flush, .field] {
            let store = SnapshotRenderer.makeStore(nowSecs: 1_000, tasks: [], dispatchPrompt: prompt)
            let view = DispatchBar(store: store, overlayCoordinator: VaporOverlayCoordinator(), style: style)
            let host = NSHostingView(rootView: view)
            let frame = NSRect(x: 0, y: 0, width: 420, height: 350)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            let edge: CGFloat = style == .field ? margin : 0
            for width: CGFloat in [420, 320, 980, 420] {
                window.setContentSize(NSSize(width: width, height: frame.height))
                for _ in 0..<10 {
                    host.layoutSubtreeIfNeeded()
                    await Task.yield()
                }
                let scroll = try XCTUnwrap(editor(in: host))
                let rail = try XCTUnwrap(scroll.verticalScroller)
                let document = scroll.composerTextView
                XCTAssertTrue(document.frame.height > scroll.contentView.bounds.height + 4)
                XCTAssertEqual(document.string, prompt)
                let text = document.convert(document.bounds, to: host)
                XCTAssertEqual(text.maxX, width - edge - margin, accuracy: 0.5)
                let container = try XCTUnwrap(document.textContainer)
                XCTAssertEqual(text.minX + container.lineFragmentPadding, edge + margin + DispatchBar.promptTextLeading, accuracy: 0.5)
                XCTAssertEqual(container.size.width, text.width, accuracy: 0.5)
                let right = rail.convert(rail.bounds, to: host).maxX
                XCTAssertEqual(right, width - edge, accuracy: 0.5, "Rail at \(style) width \(width)")
                XCTAssertEqual(scroll.contentView.bounds.minX, 0, accuracy: 0.5)
                XCTAssertEqual(scroll.scrollerStyle, .overlay)
            }
        }
    }

    func testAContinuousScrollAndItsMomentumStayInTheSameView() {
        var gesture = ComposerWheelGesture()
        func sendsToPage(_ dy: CGFloat, _ phase: NSEvent.Phase, _ momentum: NSEvent.Phase = [],
                         at y: CGFloat, height: CGFloat = 160, nested: Bool = true) -> Bool {
            gesture.routeToPage(delta: dy, phase: phase, momentum: momentum, top: y,
                                maximum: height, nested: nested)
        }

        XCTAssertFalse(sendsToPage(0, .mayBegin, at: 0))
        XCTAssertFalse(sendsToPage(-4, .began, at: 0))
        XCTAssertFalse(sendsToPage(-12, .changed, at: 160))
        XCTAssertFalse(sendsToPage(0, .ended, at: 160))
        XCTAssertFalse(sendsToPage(-8, [], .began, at: 160))
        XCTAssertFalse(sendsToPage(-4, [], .changed, at: 160))
        XCTAssertFalse(sendsToPage(0, [], .ended, at: 160))
        XCTAssertTrue(sendsToPage(-4, .began, at: 160))
        XCTAssertTrue(sendsToPage(3, .changed, at: 160))
        XCTAssertTrue(sendsToPage(0, .ended, at: 160))
        XCTAssertTrue(sendsToPage(8, [], .began, at: 160))
        XCTAssertTrue(sendsToPage(1, [], .changed, at: 160))
        XCTAssertFalse(sendsToPage(4, .began, at: 160))
        XCTAssertFalse(sendsToPage(0, .cancelled, at: 160))
        XCTAssertFalse(sendsToPage(0, .began, at: 0))
        XCTAssertTrue(sendsToPage(2, .changed, at: 0))
        XCTAssertFalse(sendsToPage(1, [], at: 0, nested: false))
        XCTAssertTrue(sendsToPage(-1, [], at: 0, height: 0))
        XCTAssertFalse(sendsToPage(1, [], at: 42))
    }

    func testWheelAtTheBeginningOrEndContinuesThroughThePage() throws {
        _ = NSApplication.shared
        let page = SurroundingScroll(frame: NSRect(x: 0, y: 0, width: 390, height: 300))
        let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: 390, height: 900))
        page.documentView = wrapper
        let scroll = VaporComposerScrollView()
        wrapper.addSubview(scroll)
        scroll.frame = NSRect(x: 0, y: 300, width: 260, height: 80)
        scroll.composerTextView.string = String(repeating: "Check progress\n", count: 45)
        scroll.layoutSubtreeIfNeeded()
        scroll.composerTextView.sizeToFit()
        scroll.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        let bottom = scroll.composerTextView.frame.height - clip.bounds.height
        XCTAssertGreaterThan(bottom, 100)
        func wheel(_ amount: Int32, at position: CGFloat) throws {
            clip.scroll(to: NSPoint(x: 0, y: position))
            scroll.reflectScrolledClipView(clip)
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                              wheelCount: 1, wheel1: amount, wheel2: 0, wheel3: 0))
            let event = try XCTUnwrap(NSEvent(cgEvent: wheel))
            XCTAssertEqual(event.phase, [])
            XCTAssertEqual(event.momentumPhase, [])
            scroll.scrollWheel(with: event)
        }
        try wheel(10, at: 0)
        XCTAssertEqual(page.deliveries.count, 1)
        try wheel(-10, at: 0)
        try wheel(10, at: bottom)
        try wheel(10, at: bottom / 2)
        XCTAssertEqual(page.deliveries.count, 1)
        try wheel(-10, at: bottom)
        XCTAssertEqual(page.deliveries.count, 2)
        XCTAssertGreaterThan(page.deliveries.first ?? 0, 0)
        XCTAssertLessThan(page.deliveries.last ?? 0, 0)
    }
}
