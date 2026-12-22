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
    // spec[verify plugin.region.compose-data] spec[verify session.timeline.composer]
    func testOnlyPresentCardsTakeSpaceFromTheConversation() {
        // Empty slots and a short window both leave every point to the reader.
        XCTAssertEqual(SessionReaderLayout.cardHeight(in: 540, document: 0), 0)
        XCTAssertEqual(SessionReaderLayout.cardHeight(in: 240, document: 80), 0)
        XCTAssertEqual(SessionReaderLayout.cardHeight(in: 263.5, document: 80), 0)
        XCTAssertEqual(SessionReaderLayout.cardHeight(in: 264, document: 80), 40)
        XCTAssertEqual(SessionReaderLayout.cardHeight(in: 300, document: 400), 76)
        XCTAssertEqual(SessionReaderLayout.cardHeight(in: 541, document: 400), 180)
        XCTAssertEqual(SessionReaderLayout.cardHeight(in: 541, document: 64), 64)
        XCTAssertEqual(SessionReaderLayout.cardHeight(in: 541, document: 32), 32)
    }

    private func reply(for task: TaskRecord, card: String?,
                       footer: (id: String, label: String) = ("session.copy_prompt", "Copy request")) async -> VaporSessionSlotProjection {
        await VaporSessionSlotProjection.resolve(tasks: [task], hostId: task.hostId, remote: true,
                                                 runtime: VaporAppCoreBridge()) { _, _, _ in
            var nodes = [VaporSlotId.sessionDetailFooter.rawValue: JSONValue.object([
                "kind": .string("action_button"), "id": .string(footer.id), "label": .string(footer.label)
            ])]
            if let card {
                nodes[VaporSlotId.sessionDetailBodyCards.rawValue] = .object([
                    "kind": .string("action_button"), "id": .string("session.open"), "label": .string(card)
                ])
            }
            return [task.id: nodes]
        }
    }

    // spec[verify plugin.region.compose-data] spec[verify sync.compat.released-apps+2]
    func testMovingCopyBetweenDetailSlotsRetiresOnlyTheOldOffer() async throws {
        func row(_ prompt: String = "Check café.", session: String = "wrapper") -> TaskRecord {
            TaskRecord(id: "proof", prompt: prompt, title: "Review", provider: .codex,
                       cwd: "/fixture", project: "press", rexSession: "proof", accountId: "studio",
                       sessionId: session, pid: 41, state: .idle, headline: "Ready",
                       createdAtSecs: 1, updatedAtSecs: 3, hostId: "studio")
        }
        let task = row()
        let body = VaporSlotId.sessionDetailBodyCards
        let footer = VaporSlotId.sessionDetailFooter
        let copy = "session.copy_prompt"
        func offer(_ slot: VaporSlotId) async -> VaporSessionSlotProjection {
            await VaporSessionSlotProjection.resolve(tasks: [task], hostId: task.hostId, remote: true,
                                                     runtime: VaporAppCoreBridge()) { _, _, _ in
                [task.id: [slot.rawValue: .object([
                    "kind": .string("action_button"), "id": .string(copy), "label": .string("Copy request")
                ])]]
            }
        }
        let card = await offer(body)
        let bottom = await offer(footer)
        let both = await reply(for: task, card: "View proof")
        var pool = PoolState()
        pool.tasks = [task]
        var selection = CompanionSessionSelection()
        selection.open(task)
        var current = true
        var copies = [String]()
        let publication = SessionSlotLoader.Publication()
        let request = publication.request(.init(pool: pool, mode: nil), grants: 0)
        let ticket = publication.begin(request)
        let live = publication.presented(request)
        func button(_ slot: VaporSlotId) -> VaporSlotRenderer<EmptyView> {
            VaporSessionSlot(slot, task: task, currentSession: {
                current ? (pool, selection) : nil
            }, copyPrompt: { copies.append($0) }).renderer(in: live)
        }
        publication.publish(card, ticket: ticket)
        let original = try XCTUnwrap(button(body).onAction)
        XCTAssertEqual(button(footer).node, .defaultSlot)
        publication.publish(card, ticket: ticket)
        original(copy)
        XCTAssertEqual(copies, [task.prompt])

        publication.publish(bottom, ticket: ticket)
        XCTAssertEqual(button(body).node, .defaultSlot)
        let moved = try XCTUnwrap(button(footer).onAction)
        original(copy)
        moved("session.open")
        XCTAssertEqual(copies.count, 1)
        publication.publish(both, ticket: ticket)
        moved(copy)
        XCTAssertEqual(copies.count, 2)

        publication.publish(card, ticket: ticket)
        original(copy)
        moved(copy)
        XCTAssertEqual(copies.count, 2)
        let restored = try XCTUnwrap(button(body).onAction)
        for rows in [[], [row("Check cafe\u{301}.")], [row(session: "other")], [task, task]] {
            pool.tasks = rows
            restored(copy)
        }
        pool.tasks = [task]
        pool.selectedHostId = "another"
        restored(copy)
        pool.selectedHostId = nil
        pool.subscriptionRequired = true
        restored(copy)
        pool.subscriptionRequired = false
        for reader in [CompanionSessionSelection.Reader.history, .archive] {
            selection.reader = reader
            XCTAssertEqual(selection.detail?.matches(task), true)
            restored(copy)
        }
        selection.reader = nil
        selection.dismiss()
        restored(copy)
        selection.open(task)
        current = false
        restored(copy)
        XCTAssertEqual(copies.count, 2)
        current = true
        let fresh = try XCTUnwrap(button(body).onAction)
        fresh(copy)
        XCTAssertEqual(copies, Array(repeating: task.prompt, count: 3))
        _ = publication.begin(publication.request(request.input, grants: 1))
        publication.publish(card, ticket: ticket)
        fresh(copy)
        XCTAssertEqual(button(body).node, .defaultSlot)
        XCTAssertEqual(copies.count, 3)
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

        // Exercise both actions through the synthetic window, without using the clipboard.
        let first = await reply(for: task, card: "View proof", footer: ("session.open", "View request"))
        let second = await reply(for: task, card: "View revised proof", footer: ("session.open", "View request"))
        publication.publish(first, ticket: ticket)
        let original = try XCTUnwrap(reader.slot(.sessionDetailBodyCards, in: live)?.action)
        let footer = try XCTUnwrap(reader.slot(.sessionDetailFooter, in: live)?.action)
        publication.publish(first, ticket: ticket)
        original("session.open")
        XCTAssertEqual(opened, [task.hostIdentity])

        // The task and the action ID are unchanged. Only the offered card differs.
        publication.publish(second, ticket: ticket)
        original("session.open")
        XCTAssertEqual(opened, [task.hostIdentity])
        let replacement = try XCTUnwrap(reader.slot(.sessionDetailBodyCards, in: live)?.action)
        replacement("session.open")
        XCTAssertEqual(opened, [task.hostIdentity, task.hostIdentity])

        // Even an identical restoration cannot revive the first card.
        // The footer remained present through both card changes.
        publication.publish(first, ticket: ticket)
        original("session.open")
        XCTAssertEqual(opened.count, 2)
        footer("session.open")
        XCTAssertEqual(opened.count, 3)

        let restored = try XCTUnwrap(reader.slot(.sessionDetailBodyCards, in: live)?.action)
        publication.publish(.init(), ticket: ticket)
        XCTAssertNil(reader.slot(.sessionDetailBodyCards, in: live))
        XCTAssertNil(reader.slot(.sessionDetailFooter, in: live))
        publication.publish(first, ticket: ticket)
        restored("session.open")
        footer("session.open")
        XCTAssertEqual(opened.count, 3)
        let freshCard = try XCTUnwrap(reader.slot(.sessionDetailBodyCards, in: live)?.action)
        let freshFooter = try XCTUnwrap(reader.slot(.sessionDetailFooter, in: live)?.action)
        freshCard("session.open")
        freshFooter("session.open")
        XCTAssertEqual(opened, Array(repeating: task.hostIdentity, count: 5))

        _ = publication.begin(publication.request(request.input, grants: 1))
        publication.publish(second, ticket: ticket)
        XCTAssertNil(reader.slot(.sessionDetailBodyCards, in: live))
        XCTAssertNil(reader.slot(.sessionDetailFooter, in: live))
        replacement("session.open")
        freshCard("session.open")
        freshFooter("session.open")
        XCTAssertEqual(opened, Array(repeating: task.hostIdentity, count: 5))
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
        @MainActor func wait(for state: String = "its expected size and input state",
                             _ condition: (VaporSceneView) -> Bool) async throws -> VaporSceneView {
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                host.layoutSubtreeIfNeeded()
                if let view = SnapshotRenderer.flushScenes(in: host).first, condition(view) { return view }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            throw SnapshotRenderer.failure("The reader did not reach " + state)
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

        @MainActor func expectControls(_ labels: [String]) async throws {
            // The scroll document delivers its new height on the main actor.
            // Yield between checks so the second row can grow into view.
            _ = try await wait(for: labels.joined(separator: " and ")) { _ in
                labels.allSatisfy { label in
                    (try? SnapshotRenderer.element(in: host, text: label, inScroll: true,
                                                   enabled: true, timeout: .zero)) != nil
                }
            }
            XCTAssertGreaterThanOrEqual(reader.bounds.height, box.height * 2 / 3)
        }
        @MainActor func checkNoControls() {
            for label in ["View proof", "Copy request"] {
                XCTAssertNil(try? SnapshotRenderer.element(in: host, text: label, timeout: .zero), label)
            }
        }

        let footer = await reply(for: task, card: nil)
        let both = await reply(for: task, card: "View proof")
        publication.publish(footer, ticket: ticket)
        try await expectControls(["Copy request"])
        XCTAssertNil(try? SnapshotRenderer.element(in: host, text: "View proof", timeout: .zero))
        XCTAssertLessThan(reader.bounds.height, box.height)
        try capture("reader-footer")
        checkEditor()
        publication.publish(both, ticket: ticket)
        try await expectControls(["View proof", "Copy request"])
        try capture("reader-card")
        checkEditor()

        // A small window can still host an editor even when there is no
        // space for another control. Enlarging it restores both controls.
        window.setContentSize(CGSize(width: box.width, height: 240))
        _ = try await wait { $0.bounds.height == 240 }
        checkNoControls()
        try capture("reader-short")
        checkEditor()
        window.setContentSize(box.size)
        try await expectControls(["View proof", "Copy request"])
        checkEditor()

        // A changed grant withdraws both controls before a new host reply.
        _ = publication.begin(publication.request(request.input, grants: 1))
        publication.publish(both, ticket: ticket)
        _ = try await wait { $0.bounds.height == box.height }
        checkNoControls()
        XCTAssertEqual(projection.node(.sessionDetailFooter, task: task), .defaultSlot)
        XCTAssertEqual(projection.node(.sessionDetailBodyCards, task: task), .defaultSlot)
        try capture("reader-revoked")
        checkEditor()
    }
}
#endif
