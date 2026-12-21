// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp
@testable import VaporUI

@MainActor
final class SessionReaderSlotsTests: XCTestCase {
    private func reply(for task: TaskRecord, card: String?) async -> VaporSessionSlotProjection {
        await VaporSessionSlotProjection.resolve(tasks: [task], hostId: task.hostId, remote: true,
                                                 runtime: VaporAppCoreBridge()) { _, _, _ in
            var nodes = [VaporSlotId.sessionDetailFooter.rawValue: JSONValue.object([
                "kind": .string("action_button"), "id": .string("session.copy_prompt"), "label": .string("Copy request")
            ])]
            if let card {
                nodes[VaporSlotId.sessionDetailBodyCards.rawValue] = .object([
                    "kind": .string("action_button"), "id": .string("session.open"), "label": .string(card)
                ])
            }
            return [task.id: nodes]
        }
    }

    // spec[verify plugin.region.compose-data]
    func testRetainedCardActionStopsAtReplacementAndGrantWithdrawal() async throws {
        let task = TaskRecord(id: "proof", prompt: "Check the cover.", title: "Review", provider: .codex,
                              cwd: "/fixture", project: "press", rexSession: "proof", accountId: "studio",
                              sessionId: "wrapper", pid: 41, state: .idle, headline: "Ready",
                              createdAtSecs: 1, updatedAtSecs: 3, hostId: "studio")
        let store = SnapshotRenderer.makeStore(nowSecs: 100, tasks: [task], mode: .local(.defaultLocal))
        store.isMainWindowOpen = true
        var opened = [String?]()
        store.onOpenMainWindow = { _, key in opened.append(key) }
        defer {
            store.onOpenMainWindow = nil
            store.isMainWindowOpen = false
        }
        let model = MainWindowModel(defaults: nil)
        model.select(task.hostIdentity, store: store)
        let reader = SessionReaderSlots(task: task, store: store, model: model)
        let publication = SessionSlotLoader.Publication()
        let request = publication.request(.init(pool: store.state, mode: store.connectionMode), grants: 0)
        let ticket = publication.begin(request)
        let live = publication.presented(request)
        XCTAssertNil(reader.slot(.sessionDetailBodyCards, in: live))

        let first = await reply(for: task, card: "View proof")
        let second = await reply(for: task, card: "View revised proof")
        publication.publish(first, ticket: ticket)
        let original = try XCTUnwrap(reader.slot(.sessionDetailBodyCards, in: live)?.action)
        original("session.open")
        XCTAssertEqual(opened, [task.hostIdentity])

        // The task and the action ID are unchanged. Only the offered card differs.
        publication.publish(second, ticket: ticket)
        original("session.open")
        XCTAssertEqual(opened, [task.hostIdentity])
        let replacement = try XCTUnwrap(reader.slot(.sessionDetailBodyCards, in: live)?.action)
        replacement("session.open")
        XCTAssertEqual(opened, [task.hostIdentity, task.hostIdentity])

        _ = publication.begin(publication.request(request.input, grants: 1))
        publication.publish(second, ticket: ticket)
        XCTAssertNil(reader.slot(.sessionDetailBodyCards, in: live))
        replacement("session.open")
        XCTAssertEqual(opened, [task.hostIdentity, task.hostIdentity])
    }

    // spec[verify plugin.region.compose-data] spec[verify session.timeline.composer]
    func testLiveCardsAndFooterComeAndGoDuringMarkedInput() async throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        if previous != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if previous != .prohibited { _ = app.setActivationPolicy(previous) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected a hidden process") }
        VaporFonts.register()
        let output = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        let scratch = temporarySnapshotURL()

        let fixture = try SnapshotRenderer.SceneFixture(count: 1)
        defer { fixture.close() }
        let store = fixture.store
        let task = fixture.task
        let model = MainWindowModel(defaults: nil)
        model.select(fixture.selected, store: store)
        var mounts = 0
        model.observeReaderMount = { _, _ in mounts += 1 }
        let publication = SessionSlotLoader.Publication()
        let request = publication.request(.init(pool: store.state, mode: store.connectionMode), grants: 0)
        let ticket = publication.begin(request)
        let projection = publication.presented(request)
        let panel = SessionScenePanel(task: task, store: store, model: model)
            .environment(\.sessionSceneSnapshot, fixture)
            .environment(\.vaporSessionSlotProjection, projection)
            .environment(\.accessibilityEnabled, true)
            .environment(\.scenePhase, .background)
            .transaction { $0.disablesAnimations = true }
        let host = NSHostingView(rootView: panel)
        host.sizingOptions = []
        let box = CGRect(x: 0, y: 0, width: 520, height: 540)
        let window = NSWindow(contentRect: box, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
            window.close()
        }
        @MainActor func wait(_ condition: (VaporSceneView) -> Bool) async throws -> VaporSceneView {
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                host.layoutSubtreeIfNeeded()
                if let view = SnapshotRenderer.flushScenes(in: host).first, condition(view) { return view }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            throw SnapshotRenderer.failure("The reader did not reach its expected size and input state")
        }
        let reader = try await wait { $0.editor != nil && $0.bounds.height == box.height && fixture.reads > 0 }
        @MainActor func capture(_ name: String) throws {
            guard !window.isVisible, !window.isKeyWindow else {
                throw SnapshotRenderer.failure("Expected the session card replay to stay offscreen.")
            }
            try SnapshotRenderer.writePNG(host, to: output?.appendingPathComponent(name + ".png") ?? scratch,
                                          size: host.bounds.size)
        }
        let reads = fixture.reads
        let editor = try XCTUnwrap(reader.editor?.textView)
        let input = store.sessionInputs.editor(try XCTUnwrap(store.inputMount(task)))
        XCTAssertTrue(window.makeFirstResponder(editor))
        let replacement = NSRange(location: NSNotFound, length: 0)
        let draft = "Check the cover."
        editor.insertText(draft, replacementRange: replacement)
        _ = try await wait { $0.slots[VaporScene.Conversation.editorID]?.node.text == draft }
        editor.setSelectedRange(NSRange(location: 6, length: 0))
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: replacement)
        let selection = editor.selectedRange()
        let marked = editor.markedRange()
        @MainActor func checkEditor() {
            XCTAssertEqual(mounts, 1)
            XCTAssertEqual(fixture.reads, reads)
            XCTAssertTrue(reader.editor?.textView === editor)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertTrue(editor.hasMarkedText())
            XCTAssertEqual(editor.markedRange(), marked)
            XCTAssertEqual(editor.selectedRange(), selection)
            XCTAssertEqual(editor.string, "Check にthe cover.")
            XCTAssertEqual(input.draft, draft)
            XCTAssertTrue(fixture.submissions.isEmpty)
        }
        checkEditor()

        let footer = await reply(for: task, card: nil)
        let both = await reply(for: task, card: "View proof")
        publication.publish(footer, ticket: ticket)
        _ = try SnapshotRenderer.element(in: host, text: "Copy request", inScroll: true, enabled: true)
        XCTAssertLessThan(reader.bounds.height, box.height)
        try capture("reader-footer")
        checkEditor()
        publication.publish(both, ticket: ticket)
        _ = try SnapshotRenderer.element(in: host, text: "View proof", inScroll: true, enabled: true)
        _ = try SnapshotRenderer.element(in: host, text: "Copy request", inScroll: true, enabled: true)
        try capture("reader-card")
        checkEditor()

        // A small window can still host an editor even when there is no
        // space for another control. Enlarging it restores both controls.
        window.setContentSize(CGSize(width: box.width, height: 240))
        _ = try await wait { $0.bounds.height == 240 }
        try capture("reader-short")
        checkEditor()
        window.setContentSize(box.size)
        _ = try SnapshotRenderer.element(in: host, text: "View proof", inScroll: true, enabled: true)
        checkEditor()

        // A changed grant withdraws both controls before a new host reply.
        _ = publication.begin(publication.request(request.input, grants: 1))
        publication.publish(both, ticket: ticket)
        _ = try await wait { $0.bounds.height == box.height }
        XCTAssertEqual(projection.node(.sessionDetailFooter, task: task), .defaultSlot)
        XCTAssertEqual(projection.node(.sessionDetailBodyCards, task: task), .defaultSlot)
        try capture("reader-revoked")
        checkEditor()
    }
}
#endif
