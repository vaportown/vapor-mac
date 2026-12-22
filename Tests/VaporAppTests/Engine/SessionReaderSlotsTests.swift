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

    func testOnlyOfferToFoldWhenAnotherRowFitsInTheRecoveredSpace() {
        let row = SessionReaderLayout.foldedHeight
        XCTAssertFalse(SessionReaderLayout.canFold(0))
        XCTAssertFalse(SessionReaderLayout.canFold(2 * row - 0.5))
        XCTAssertTrue(SessionReaderLayout.canFold(2 * row))
        XCTAssertFalse(SessionReaderLayout.canFold(SessionReaderLayout.cardHeight(in: 264, document: 400)))
        XCTAssertEqual(SessionReaderLayout.cardHeight(in: 240, document: row), 0)
        XCTAssertEqual(SessionReaderLayout.cardHeight(in: 345, document: 400), 115)
        XCTAssertEqual(SessionReaderLayout.cardHeight(in: 345, document: row), 28)
    }

    // spec[verify session.timeline.chapter-reader] spec[verify session.timeline.composer]
    func testFoldingTallCardsMakesTheSummaryReachableAboveABusyReply() throws {
        let engine = VaporScene.Engine()
        let draft = "Which\nblue?"
        var reader = VaporScene.Reader(id: "proof", epoch: 5, title: "Field guide", status: "Working",
                                       chapter: "Checked the cover.", latest: "Long proof",
                                       composer: .init(epoch: 9, draft: draft, canSubmit: false,
                                                       note: "Keep the reply on one line."))
        reader.hasWindowHeader = true
        reader.chapterText = .init(revision: 41, text: reader.chapter, runs: [])
        reader.responseText = .init(revision: 42, text: reader.latest, runs: [])
        func draw() throws -> VaporScene.Frame {
            try XCTUnwrap(engine.draw(card: { _ in nil }, measure: { text, _, _ in text == "Long proof" ? 990 : 18 }))
        }
        func resize(_ document: CGFloat) {
            let height = 345 - SessionReaderLayout.cardHeight(in: 345, document: document)
            engine.resize(.init(width: 320, height: height), surface: .reader)
        }
        resize(400)
        engine.show(reader)
        let open = try draw()
        XCTAssertFalse(open.nodes.contains { $0.id == "reader.toSummary" })
        let editor = try XCTUnwrap(open.nodes.first { $0.id == "composer.editor" }?.target)
        let selection = NSRange(location: 6, length: 4)
        XCTAssertNil(engine.input(.draft(editor, draft, selection)))
        resize(SessionReaderLayout.foldedHeight)
        let jump = try XCTUnwrap(draw().nodes.first { $0.id == "reader.toSummary" }?.target)
        XCTAssertNil(engine.input(.activate(jump)))
        let summary = try draw()
        let chapter = try XCTUnwrap(summary.nodes.first { $0.id == "chapter" })
        XCTAssertEqual(chapter.visibleRect, chapter.rect)
        XCTAssertEqual(summary.focus, editor.id)
        XCTAssertEqual(summary.selection, selection)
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

    private func row(_ prompt: String = "Check café.", session: String = "wrapper") -> TaskRecord {
        TaskRecord(id: "proof", prompt: prompt, title: "Review", provider: .codex,
                   cwd: "/fixture", project: "press", rexSession: "proof", accountId: "studio",
                   sessionId: session, pid: 41, state: .idle, headline: "Ready",
                   createdAtSecs: 1, updatedAtSecs: 3, hostId: "studio")
    }

    // spec[verify plugin.region.compose-data]
    func testFoldBelongsToTheLiveWrapperAndGrant() async throws {
        let task = row()
        let replacement = row(session: "new-wrapper")
        let first = await reply(for: task, card: "View proof")
        let revised = await reply(for: task, card: "View revised proof")
        let sameLabels = await reply(for: replacement, card: "View proof")
        let store = SnapshotRenderer.makeStore(nowSecs: 100, tasks: [task], mode: .local(.defaultLocal))
        store.isMainWindowOpen = true
        defer { store.isMainWindowOpen = false }
        let model = MainWindowModel(defaults: nil)
        model.select(task.hostIdentity, store: store)
        let reader = SessionReaderSlots(task: task, store: store, model: model)
        let publication = SessionSlotLoader.Publication()
        let request = publication.currentRequest(.init(pool: store.state, mode: store.connectionMode))
        let ticket = publication.begin(request)
        let live = publication.presented(request)
        publication.publish(first, ticket: ticket)
        let original = try XCTUnwrap(reader.cardVisit(in: live))
        let fold = SessionReaderSlots.Fold()
        let hide = reader.disclosureAction(in: live, fold: fold)
        hide()
        hide()
        XCTAssertTrue(fold.collapsed)
        let show = reader.disclosureAction(in: live, fold: fold)
        publication.publish(revised, ticket: ticket)
        XCTAssertEqual(reader.cardVisit(in: live), original)
        publication.publish(first, ticket: ticket)
        XCTAssertEqual(reader.cardVisit(in: live), original)

        // Both replacements publish identical controls before the next frame.
        store.state.tasks = [replacement]
        let next = SessionReaderSlots(task: replacement, store: store, model: model)
        let input = SessionSlotLoader.Input(pool: store.state, mode: store.connectionMode)
        let changed = publication.currentRequest(input)
        let current = publication.begin(changed)
        publication.publish(sameLabels, ticket: current)
        let rebound = publication.presented(changed)
        let visit = try XCTUnwrap(next.cardVisit(in: rebound))
        XCTAssertEqual(original.visit, visit.visit)
        XCTAssertNotEqual(original, visit)
        XCTAssertNil(reader.cardVisit(in: live))
        show()
        XCTAssertTrue(fold.collapsed)

        let fresh = SessionReaderSlots.Fold()
        let oldGrant = next.disclosureAction(in: rebound, fold: fresh)
        publication.grantsChanged(for: input)
        let granted = publication.currentRequest(input)
        let newTicket = publication.begin(granted)
        publication.publish(sameLabels, ticket: newTicket)
        let renewed = publication.presented(granted)
        let renewedVisit = try XCTUnwrap(next.cardVisit(in: renewed))
        XCTAssertEqual(visit.visit, renewedVisit.visit)
        XCTAssertNotEqual(visit, renewedVisit)
        XCTAssertNil(next.cardVisit(in: rebound))
        oldGrant()
        XCTAssertFalse(fresh.collapsed)
        next.disclosureAction(in: renewed, fold: fresh)()
        XCTAssertTrue(fresh.collapsed)
    }

    // spec[verify plugin.region.compose-data]
    func testDetailCardsExplainUnavailableActionsWithoutOfferingAnotherCommand() async throws {
        let task = row("")
        let slots = await reply(for: task, card: "View proof")
        let copy = "session.copy_prompt"
        let footer = VaporSlotId.sessionDetailFooter
        let mac = VaporSessionSlot(footer, task: task, onAction: { _ in XCTFail("Displayed a command") })
            .renderer(in: slots)
        let phone = VaporSessionSlot(footer, task: task, currentSession: { XCTFail("Consulted the session"); return nil },
                                     copyPrompt: { _ in XCTFail("Copied while displaying") }).renderer(in: slots)
        for renderer in [mac, phone] {
            XCTAssertEqual(renderer.node, .actionButton(id: copy, label: "Copy request"))
            let actions = try XCTUnwrap(renderer.detailActions)
            XCTAssertEqual(actions.unavailableReason(for: copy), "No prompt to copy")
            XCTAssertEqual(actions.unavailableReason(for: "session.archive"), "Unavailable here")
            let child = renderer.rendering(.actionButton(id: copy, label: "Nested request"))
            XCTAssertEqual(child.detailActions?.unavailableReason(for: copy), "No prompt to copy")
        }
        XCTAssertNil(mac.detailActions?.unavailableReason(for: "session.open"))
        XCTAssertEqual(phone.detailActions?.unavailableReason(for: "session.open"), "Unavailable here")
        let header = VaporSessionSlot(.sessionDetailHeaderVisual, task: task).renderer(in: slots)
        XCTAssertEqual(header.detailActions?.unavailableReason(for: "session.open"), "Unavailable here")
        let attention = VaporSessionSlot(.sessionDetailAttentionCard, task: task).renderer(in: slots)
        XCTAssertEqual(attention.detailActions?.unavailableReason(for: copy), "Unavailable here")
        XCTAssertNil(VaporSessionSlot(.sessionRowTitle, task: task).renderer(in: slots).detailActions)
    }

    private func attention(for task: TaskRecord) async -> VaporSessionSlotProjection {
        await VaporSessionSlotProjection.resolve(tasks: [task], hostId: task.hostId, remote: true,
                                                 runtime: VaporAppCoreBridge()) { _, _, _ in
            [task.id: [VaporSlotId.sessionDetailAttentionCard.rawValue: .object([
                "kind": .string("action_button"), "id": .string("session.copy_prompt"), "label": .string("Copy for review")
            ])]]
        }
    }

    // spec[verify plugin.region.compose-data] spec[verify plugin.permission.scopes]
    func testAttentionCardCannotReuseACopyAfterWithdrawalAndRestoration() async throws {
        let task = row()
        let slot = VaporSlotId.sessionDetailAttentionCard
        let copy = "session.copy_prompt"
        let offer = await attention(for: task)
        let store = SnapshotRenderer.makeStore(nowSecs: 100, tasks: [task], mode: .local(.defaultLocal))
        store.isMainWindowOpen = true
        defer { store.isMainWindowOpen = false }
        let model = MainWindowModel(defaults: nil)
        model.select(task.hostIdentity, store: store)
        let reader = SessionReaderSlots(task: task, store: store, model: model)
        var copies = [String]()
        let handle = SessionActions.slotHandler(for: task, store: store, copyPrompt: { copies.append($0) })
        let card = VaporSessionSlot(slot, task: task, onAction: handle)
        let publication = SessionSlotLoader.Publication()
        let request = publication.request(.init(pool: store.state, mode: store.connectionMode), grants: 0)
        let ticket = publication.begin(request)
        let live = publication.presented(request)
        XCTAssertFalse(task.needsYou)
        XCTAssertNil(reader.cardVisit(in: live))
        publication.publish(offer, ticket: ticket)
        let visit = try XCTUnwrap(reader.cardVisit(in: live))
        let original = try XCTUnwrap(card.renderer(in: live).onAction)
        publication.publish(offer, ticket: ticket)
        original(copy)
        XCTAssertEqual(copies, [task.prompt])
        publication.publish(.init(), ticket: ticket)
        XCTAssertNil(reader.cardVisit(in: live))
        original(copy)
        publication.publish(offer, ticket: ticket)
        XCTAssertEqual(reader.cardVisit(in: live), visit)
        original(copy)
        XCTAssertEqual(copies, [task.prompt])
        let restored = try XCTUnwrap(card.renderer(in: live).onAction)
        restored(copy)
        _ = publication.begin(publication.request(request.input, grants: 1))
        publication.publish(offer, ticket: ticket)
        XCTAssertNil(reader.cardVisit(in: live))
        restored(copy)
        XCTAssertEqual(copies, [task.prompt, task.prompt])
    }

    // spec[verify plugin.region.compose-data] spec[verify sync.compat.released-apps+2]
    func testMovingCopyBetweenDetailSlotsRetiresOnlyTheOldOffer() async throws {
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
        XCTAssertEqual(button(body).node, .actionButton(id: "session.open", label: "View proof"))
        XCTAssertEqual(button(body).detailActions?.unavailableReason(for: "session.open"), "Unavailable here")
        XCTAssertNil(try XCTUnwrap(button(footer).detailActions).unavailableReason(for: copy))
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
        // Navigating away and back within one frame retires a press
        // even if the window and both advertised controls are unchanged.
        let visit = reader.visit
        let card = try XCTUnwrap(reader.slot(.sessionDetailBodyCards, in: live))
        let actions = try XCTUnwrap(card.renderer(in: live).detailActions)
        XCTAssertNil(actions.unavailableReason(for: "session.open"))
        XCTAssertNil(actions.unavailableReason(for: "session.copy_prompt"))
        let previous = try XCTUnwrap(card.action)
        model.select("another")
        model.select(task.hostIdentity, store: store)
        XCTAssertNotEqual(visit, reader.visit)
        previous("session.open")
        XCTAssertTrue(opened.isEmpty)
        let fold = SessionReaderSlots.Fold()
        let pressed = try XCTUnwrap(reader.slot(.sessionDetailBodyCards, in: live, fold: fold)?.action)
        fold.toggle()
        XCTAssertNil(reader.slot(.sessionDetailBodyCards, in: live, fold: fold))
        XCTAssertNil(reader.slot(.sessionDetailFooter, in: live, fold: fold))
        pressed("session.open")
        fold.toggle()
        pressed("session.open")
        XCTAssertTrue(opened.isEmpty)
        let original = try XCTUnwrap(reader.slot(.sessionDetailBodyCards, in: live, fold: fold)?.action)
        let footer = try XCTUnwrap(reader.slot(.sessionDetailFooter, in: live, fold: fold)?.action)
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

    // Observe the same grant and projection changes as the window, without host reads.
    private struct LiveCards: ViewModifier {
        let publication: SessionSlotLoader.Publication
        let input: SessionSlotLoader.Input

        func body(content: Content) -> some View {
            let request = publication.currentRequest(input)
            content.environment(\.vaporSessionSlotProjection, publication.presented(request))
        }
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
            .modifier(LiveCards(publication: publication, input: request.input))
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
            for label in ["View proof", "Copy request", "Copy for review"] {
                XCTAssertNil(try? SnapshotRenderer.element(in: host, text: label, timeout: .zero), label)
            }
        }
        @MainActor func disclosure(_ label: String? = nil) -> AnyObject? {
            try? SnapshotRenderer.element(in: host, id: "vapor.reader.appCards", text: label, timeout: .zero)
        }
        @MainActor func toggle(_ label: String) async throws {
            _ = try await wait(for: label) { _ in disclosure(label) != nil }
            let control = try XCTUnwrap(disclosure(label))
            XCTAssertEqual(control.accessibilityPerformPress?(), true)
        }

        XCTAssertNil(disclosure())
        let unsupported = await reply(for: task, card: nil, footer: ("session.export", "Export proof"))
        publication.publish(unsupported, ticket: ticket)
        let explanation = "Export proof. Unavailable here"
        _ = try await wait(for: explanation) { _ in
            (try? SnapshotRenderer.element(in: host, text: explanation, inScroll: true, timeout: .zero)) != nil
        }
        let notice = try SnapshotRenderer.element(in: host, text: explanation, inScroll: true, timeout: .zero)
        XCTAssertEqual(notice.accessibilityRole?(), .staticText)
        XCTAssertNil(try? SnapshotRenderer.element(in: host, text: "Export proof", timeout: .zero))
        checkEditor()

        let footer = await reply(for: task, card: nil)
        let both = await reply(for: task, card: "View proof")
        publication.publish(footer, ticket: ticket)
        try await expectControls(["Copy request"])
        XCTAssertNil(try? SnapshotRenderer.element(in: host, text: explanation, timeout: .zero))
        XCTAssertNil(try? SnapshotRenderer.element(in: host, text: "View proof", timeout: .zero))
        XCTAssertNil(disclosure())
        XCTAssertLessThan(reader.bounds.height, box.height)
        try capture("reader-footer")
        checkEditor()

        // The app can move its only action into an attention card on an ordinary row.
        let review = await attention(for: task)
        publication.publish(review, ticket: ticket)
        try await expectControls(["Copy for review"])
        XCTAssertNil(try? SnapshotRenderer.element(in: host, text: "Copy request", timeout: .zero))
        XCTAssertNil(disclosure())
        checkEditor()
        publication.publish(both, ticket: ticket)
        try await expectControls(["View proof", "Copy request"])
        XCTAssertNil(try? SnapshotRenderer.element(in: host, text: "Copy for review", timeout: .zero))
        _ = try await wait(for: "the disclosure") { _ in disclosure("Hide app cards") != nil }
        let openHeight = reader.bounds.height
        try capture("reader-card")
        checkEditor()

        try await toggle("Hide app cards")
        _ = try await wait { $0.bounds.height == box.height - SessionReaderLayout.foldedHeight }
        checkNoControls()
        XCTAssertGreaterThanOrEqual(reader.bounds.height - openHeight, SessionReaderLayout.foldedHeight)
        try capture("reader-folded")
        checkEditor()
        publication.publish(review, ticket: ticket)
        try await toggle("Show app cards")
        try await expectControls(["Copy for review"])
        checkEditor()
        publication.publish(both, ticket: ticket)
        try await expectControls(["View proof", "Copy request"])
        _ = try await wait { $0.bounds.height == openHeight }
        checkEditor()

        // A small window can still host an editor even when there is no
        // space for another control. Enlarging it restores both controls.
        window.setContentSize(CGSize(width: box.width, height: 240))
        _ = try await wait { $0.bounds.height == 240 }
        checkNoControls()
        XCTAssertNil(disclosure())
        try capture("reader-short")
        checkEditor()
        window.setContentSize(box.size)
        try await expectControls(["View proof", "Copy request"])
        try await toggle("Hide app cards")
        _ = try await wait { $0.bounds.height == box.height - SessionReaderLayout.foldedHeight }
        checkEditor()
        publication.publish(.init(), ticket: ticket)
        _ = try await wait { $0.bounds.height == box.height }
        XCTAssertNil(disclosure())
        checkNoControls()
        publication.publish(both, ticket: ticket)
        try await expectControls(["View proof", "Copy request"])
        checkEditor()

        // A new grant can bring both controls back without an empty frame.
        try await toggle("Hide app cards")
        _ = try await wait { $0.bounds.height == box.height - SessionReaderLayout.foldedHeight }
        checkNoControls()
        publication.grantsChanged(for: request.input)
        let next = publication.currentRequest(request.input)
        let nextTicket = publication.begin(next)
        publication.publish(both, ticket: nextTicket)
        let renewed = publication.presented(next)
        try await expectControls(["View proof", "Copy request"])
        _ = try await wait { $0.bounds.height == openHeight && disclosure("Hide app cards") != nil }
        checkEditor()

        // A changed grant withdraws both controls before a new host reply.
        publication.grantsChanged(for: request.input)
        publication.publish(review, ticket: nextTicket)
        publication.publish(both, ticket: nextTicket)
        publication.publish(both, ticket: ticket)
        _ = try await wait { $0.bounds.height == box.height }
        checkNoControls()
        XCTAssertNil(disclosure())
        XCTAssertEqual(projection.node(.sessionDetailFooter, task: task), .defaultSlot)
        XCTAssertEqual(projection.node(.sessionDetailBodyCards, task: task), .defaultSlot)
        XCTAssertEqual(renewed.node(.sessionDetailAttentionCard, task: task), .defaultSlot)
        XCTAssertEqual(renewed.node(.sessionDetailFooter, task: task), .defaultSlot)
        XCTAssertEqual(renewed.node(.sessionDetailBodyCards, task: task), .defaultSlot)
        try capture("reader-revoked")
        checkEditor()
    }
}
#endif
