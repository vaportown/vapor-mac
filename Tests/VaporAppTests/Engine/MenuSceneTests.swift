// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class MenuSceneTests: XCTestCase {
    private let size = CGSize(width: 320, height: VaporScene.CompactRow.height)

    private func task(_ label: String = "Working", title: String = "Check proofs",
                      id: String = "proof", host: String = "studio", session: String = "one",
                      attention: TaskAttention? = nil) -> TaskRecord {
        TaskRecord(id: id, prompt: "Compare the two covers", title: title, provider: .codex, cwd: "/fixture",
                   project: "Books", rexSession: session, state: .working, headline: label, createdAtSecs: 100,
                   updatedAtSecs: 120, hostId: host, attention: attention)
    }

    private func row(_ task: TaskRecord, detail: String = "Books", plain: Bool = true) throws -> VaporScene.CompactRow {
        try XCTUnwrap(VaporScene.CompactRow(task: task, display: SessionDisplay(task),
                                           slots: EnvironmentValues().vaporSessionSlotProjection,
                                           detail: detail, plainDetail: plain, plainTitle: true))
    }

    private func hidden(_ run: (NSView) throws -> Void) throws {
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        if policy != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if policy != .prohibited { _ = app.setActivationPolicy(policy) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Hidden menu required.") }
        let rect = CGRect(x: 0, y: 0, width: 396, height: 172)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: rect)
        window.contentView = root
        defer {
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
            window.close()
        }
        try run(root)
    }

    // spec[verify session.live.menu] spec[verify session.grid.activity]
    func testOnlyTheExpandedMenuTitleCanReceiveActivity() throws {
        let task = task("Searching")
        let resting = try row(task)
        let active = try XCTUnwrap(VaporScene.CompactRow(task: task, display: SessionDisplay(task),
            slots: EnvironmentValues().vaporSessionSlotProjection,
            detail: "Books", plainDetail: true, plainTitle: true, active: true))
        XCTAssertFalse(resting.matches(active))
        for width in [108.0, 320.0] {
            let size = CGSize(width: width, height: VaporScene.CompactRow.height)
            let before = resting.nodes(size: size) { _, _ in 70 }
            let after = active.nodes(size: size) { _, _ in 70 }
            XCTAssertTrue(before.allSatisfy { $0.motion == nil })
            XCTAssertEqual(after.filter { $0.motion != nil }.map(\.id), ["menu.title"])
            XCTAssertEqual(before.map(\.rect), after.map(\.rect))
            XCTAssertEqual(before.map(\.text), after.map(\.text))
        }
    }

    // spec[verify session.live.menu]
    func testActiveAndClosedSectionsUseOneClockInTheSameMenu() throws {
        try hidden { root in
            let menu = MenuScrollFixture.host(closed: 2)
            root.addSubview(menu)
            let deadline = ContinuousClock.now + .seconds(3)
            var surfaces = [VaporSceneView]()
            repeat {
                menu.layoutSubtreeIfNeeded()
                surfaces = SnapshotRenderer.flushScenes(in: menu).filter { $0.isDecoration }
                let names = Set(surfaces.compactMap { $0.slots["menu.title"]?.node.text })
                if names.contains("Session 0"), names.contains("Session 10") {
                    let clocks = surfaces.filter { $0.enqueueFrame == nil }
                    XCTAssertEqual(clocks.count, 1)
                    XCTAssertNil(clocks.first?.scene)
                    XCTAssertNotNil(clocks.first?.onFrame)
                    XCTAssertTrue(surfaces.allSatisfy { !$0.frameRequested })
                    return
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            } while ContinuousClock.now < deadline
            XCTFail("Expected both a working session and a closed session in the document.")
        }
    }

    // spec[verify session.menu-bar.summaries] spec[verify session.live.menu]
    func testTwoVisibleRowsShareOneTickAndOnlyTheEditedLabelReflows() throws {
        try hidden { root in
            let clock = VaporSceneView(frame: root.bounds)
            let queue = MenuSceneFrames()
            queue.attach(clock)
            root.addSubview(clock)
            let first = VaporSceneView(frame: CGRect(origin: .zero, size: size))
            let next = VaporSceneView(frame: CGRect(origin: .init(x: 0, y: 48), size: size))
            let a = MenuSceneSurface.Driver()
            let b = MenuSceneSurface.Driver()
            a.attach(first, frames: queue)
            b.attach(next, frames: queue)
            defer { a.detach(); b.detach() }
            root.addSubview(first)
            root.addSubview(next)
            let sample = task("Reading files")
            let second = task(title: "Order paper", id: "order")
            let store = SnapshotRenderer.makeStore(nowSecs: 130, tasks: [sample, second])
            let firstOffer = MenuSessionOffer(sample, in: store)
            let reading = try row(sample)
            a.offer(reading, for: firstOffer, scheme: .dark, contrast: .standard)
            b.offer(try row(second), for: MenuSessionOffer(second, in: store), scheme: .dark, contrast: .standard)
            XCTAssertTrue(clock.frameRequested)
            clock.flushFrame()
            XCTAssertFalse(clock.frameRequested || first.frameRequested || next.frameRequested)
            XCTAssertEqual(first.textLayouts, 3)
            XCTAssertFalse(first.acceptsFirstResponder || first.isAccessibilityElement())
            XCTAssertNil(first.hitTest(CGPoint(x: 48, y: 14)))
            let title = try XCTUnwrap(first.slots["menu.title"])
            let badge = try XCTUnwrap(first.slots["menu.mark"]?.artwork?.layer)
            let initial = try XCTUnwrap(first.scene?.revision)
            let peer = try XCTUnwrap(next.scene?.revision)
            for _ in 0..<120 { a.offer(reading, for: firstOffer, scheme: .dark, contrast: .standard) }
            XCTAssertFalse(first.frameRequested || clock.frameRequested)
            a.offer(try row(task("Searching")), for: firstOffer, scheme: .dark, contrast: .standard)
            a.offer(try row(task("Editing files")), for: firstOffer, scheme: .dark, contrast: .standard)
            a.offer(try row(task("Thinking")), for: firstOffer, scheme: .dark, contrast: .standard)
            XCTAssertEqual(first.scene?.revision, initial)
            XCTAssertTrue(first.frameRequested && clock.frameRequested)
            clock.flushFrame()
            XCTAssertEqual(first.scene?.revision, initial + 1)
            XCTAssertEqual(first.slots["menu.progress"]?.node.text, "Thinking")
            XCTAssertEqual(first.scene?.changed, ["menu.progress"])
            XCTAssertEqual(first.textLayouts, 1)
            XCTAssertTrue(first.slots["menu.title"] === title)
            XCTAssertTrue(first.slots["menu.mark"]?.artwork?.layer === badge)
            XCTAssertEqual(next.scene?.revision, peer)
            XCTAssertFalse(clock.frameRequested)
            first.setFrameSize(CGSize(width: 132, height: size.height))
            clock.flushFrame()
            let visible = try XCTUnwrap(first.scene)
            XCTAssertEqual(visible.size.width, 132)
            XCTAssertTrue(visible.nodes.allSatisfy { $0.visibleRect.isEmpty || first.bounds.contains($0.visibleRect) })
            a.offer(reading, for: firstOffer, scheme: .light, contrast: .increased)
            let replacement = task(title: "New session", session: "two")
            store.state.tasks = [replacement, second]
            let newOffer = MenuSessionOffer(replacement, in: store)
            a.offer(try row(replacement), for: newOffer, scheme: .light, contrast: .increased)
            XCTAssertNil(firstOffer.current(in: store))
            XCTAssertNotNil(newOffer.current(in: store))
            XCTAssertTrue(first.slots.isEmpty)
            XCTAssertNil(first.scene)
            clock.flushFrame()
            XCTAssertFalse(first.slots["menu.title"] === title)
            XCTAssertEqual(first.slots["menu.title"]?.node.text, "New session")
            a.offer(try row(task("Searching", title: "New session", session: "two")),
                    for: newOffer, scheme: .light, contrast: .increased)
            a.detach()
            clock.flushFrame()
            XCTAssertNil(first.scene)
            XCTAssertTrue(first.slots.isEmpty)
        }
    }

    func testReplacingClockOrMovingRowCannotDrainTheNewQueueThroughARetiredClock() throws {
        try hidden { root in
            let first = VaporSceneView(frame: root.bounds)
            let second = VaporSceneView(frame: root.bounds)
            let view = VaporSceneView(frame: CGRect(origin: .zero, size: size))
            let a = MenuSceneClock.Coordinator()
            let b = MenuSceneClock.Coordinator()
            let shared = MenuSceneFrames()
            let other = MenuSceneFrames()
            let driver = MenuSceneSurface.Driver()
            a.bind(first, to: shared)
            driver.attach(view, frames: shared)
            defer {
                driver.detach()
                a.bind(first, to: nil)
                b.bind(second, to: nil)
            }
            root.addSubview(first)
            root.addSubview(second)
            root.addSubview(view)
            let sample = task("Reading files")
            let store = SnapshotRenderer.makeStore(nowSecs: 130, tasks: [sample])
            let offer = MenuSessionOffer(sample, in: store)
            driver.offer(try row(sample), for: offer, scheme: .dark, contrast: .standard)
            let stale = try XCTUnwrap(first.onFrame)
            a.bind(first, to: nil)
            XCTAssertFalse(first.frameRequested)
            a.bind(first, to: shared)
            stale()
            XCTAssertNil(view.scene)
            XCTAssertTrue(first.frameRequested)
            let replaced = try XCTUnwrap(first.onFrame)
            b.bind(second, to: shared)
            replaced()
            first.flushFrame()
            XCTAssertNil(view.scene)
            a.bind(first, to: nil)
            second.flushFrame()
            XCTAssertEqual(view.slots["menu.progress"]?.node.text, "Reading files")

            driver.offer(try row(task("Thinking")), for: offer, scheme: .dark, contrast: .standard)
            driver.bind(to: other)
            a.bind(first, to: other)
            second.flushFrame()
            XCTAssertNil(view.scene)
            XCTAssertTrue(first.frameRequested)
            first.flushFrame()
            XCTAssertEqual(view.slots["menu.progress"]?.node.text, "Thinking")
            XCTAssertFalse(view.frameRequested || first.frameRequested || second.frameRequested)
        }
    }

    // spec[verify session.menu-bar.opens-app]
    func testReturnFollowsActivityButRequiresOneCurrentSession() {
        let original = task("Reading files")
        let store = SnapshotRenderer.makeStore(nowSecs: 130, tasks: [original])
        let target = MenuSessionTarget(.task(original, key: original.hostIdentity))
        var opened = [String]()
        store.onOpenMainWindow = { _, id in if let id { opened.append(id) } }
        @MainActor func pressReturn() {
            target.open(in: store, closed: false, recentLimit: TaskPresentation.recentLimit)
        }
        store.state.tasks = [task("Searching")]
        pressReturn()
        XCTAssertEqual(opened, [original.hostIdentity])
        store.sessionsLoaded = false
        pressReturn()
        store.sessionsLoaded = true
        store.state.subscriptionRequired = true
        pressReturn()
        store.state.subscriptionRequired = false
        store.state.tasks = [original, original]
        pressReturn()
        store.state.tasks = [task(session: "replacement")]
        pressReturn()
        XCTAssertEqual(opened, [original.hostIdentity])
        store.state.tasks = [original]
        pressReturn()
        XCTAssertEqual(opened, [original.hostIdentity, original.hostIdentity])
    }

    // spec[verify session.menu-bar.last-turn]
    func testRealMenuTitleAndModelRetainTheirLayersWhenControlsAreDisabled() throws {
        try hidden { root in
            let sample = task("Reading files")
            let store = SnapshotRenderer.makeStore(nowSecs: 130, tasks: [sample])
            let parts = TaskPresentation.metaSegments(task: sample, modelLabel: "GPT-5.2")
            let detail = parts.menuStatus("Reading files", hostName: nil)
            let content = try row(sample, detail: detail)
            let offer = MenuSessionOffer(sample, in: store)
            let view = VaporSceneView(frame: CGRect(origin: .zero, size: size))
            let driver = MenuSceneSurface.Driver()
            driver.attach(view, frames: nil)
            defer { driver.detach() }
            root.addSubview(view)
            var prior: [String: VaporSceneLayer] = [:]
            for enabled in [true, false, true] {
                driver.offer(content, for: offer, scheme: .dark, contrast: .standard, enabled: enabled)
                XCTAssertTrue(view.frameRequested)
                view.flushFrame()
                let frame = try XCTUnwrap(view.scene)
                XCTAssertEqual(view.slots["menu.title"]?.node.text, "Check proofs")
                XCTAssertEqual(view.slots["menu.detail"]?.node.text, "Reading files · GPT-5.2 · Books")
                XCTAssertEqual(view.slots["menu.provider"]?.node.ornament, .provider(sample.provider.rawValue))
                XCTAssertEqual(frame.changed, Set(view.slots.keys))
                XCTAssertTrue(frame.nodes.allSatisfy { $0.enabled == enabled && $0.target == nil })
                XCTAssertNil(view.hitTest(CGPoint(x: 48, y: 14)))
                XCTAssertFalse(view.isAccessibilityElement() || view.acceptsFirstResponder)
                if !prior.isEmpty { XCTAssertEqual(view.textLayouts, 0) }
                for (key, slot) in view.slots {
                    if !prior.isEmpty { XCTAssertTrue(prior[key] === slot) }
                    let face = try XCTUnwrap(slot.clip.sublayers?.first)
                    XCTAssertEqual(face.opacity, enabled ? 1 : 0.52, accuracy: 0.001)
                }
                prior = view.slots
            }
        }
    }

    func testNarrowMenusKeepAnIdentifyingTitleBeforeToolHistoryAndLongActivity() throws {
        let record = task("Waiting for client status", title: "Review print register before the final run")
        let row = try XCTUnwrap(VaporScene.CompactRow(
            task: record, display: SessionDisplay(record), slots: EnvironmentValues().vaporSessionSlotProjection,
            detail: "Books", plainDetail: true, plainTitle: true, recent: [.file, .edit, .terminal]))
        // Force long labels in points independent of installed fonts.
        let widths: [CGFloat] = [36, 64, 112, 160, 248, 320]
        for width in widths {
            let nodes = row.nodes(size: CGSize(width: width, height: 31)) { _, role in
                role == .menuTitle ? 258 : 512
            }
            let title = try XCTUnwrap(nodes.first { $0.id == "menu.title" })
            let available = width - row.indent
            XCTAssertGreaterThanOrEqual(title.visibleRect.width, min(available, max(64, floor(available / 2))))
            for node in nodes where node.id == "menu.progress" || node.id.hasPrefix("menu.tool.") {
                XCTAssertGreaterThanOrEqual(node.rect.minX, title.rect.maxX)
                XCTAssertLessThanOrEqual(node.rect.maxX, width)
            }
        }
    }

    // spec[verify markdown.rich.shared]
    func testRichBandsRemoveTheirLiteralLabelsIncludingEquivalentUnicodeSpellings() throws {
        var builder = VaporScene.FrameBuilder()
        @MainActor func publish(_ row: VaporScene.CompactRow) -> VaporScene.Frame? {
            builder.publish(row.nodes(size: size) { value, _ in CGFloat(value.count * 7) }, size: size)
        }
        let old = try row(task(), detail: "café")
        let composed = try row(task(), detail: "cafe\u{301}")
        XCTAssertFalse(old.matches(composed))
        XCTAssertNotNil(publish(old))
        XCTAssertNil(publish(old))
        let correction = try XCTUnwrap(publish(composed))
        XCTAssertEqual(correction.changed, ["menu.detail"])
        XCTAssertEqual(correction.nodes.first { $0.id == "menu.detail" }?.text.utf16.count, 5)
        let linked = try row(task(), detail: "See https://example.invalid/print", plain: false)
        let second = try XCTUnwrap(publish(linked))
        XCTAssertEqual(second.removed, ["menu.provider", "menu.detail"])
        let richTitle = try row(task(title: "Review [paper](https://example.invalid/paper)"))
        let last = try XCTUnwrap(publish(richTitle))
        XCTAssertEqual(last.removed, ["menu.title", "menu.progress"])
        XCTAssertEqual(last.nodes.map(\.id), ["menu.mark"])
        XCTAssertNil(last.hit(CGPoint(x: 6, y: 6)))
        XCTAssertTrue(last.nodes.allSatisfy { $0.text.isEmpty && $0.label.isEmpty && $0.role == nil })
    }

    func testAReplacedQuestionOrBrowserRequestCannotInheritAnActionOnTheSameRow() {
        let prompt = TaskAttention(kind: .question, message: "Confirm the café proof", sinceSecs: 116)
        let first = task(attention: prompt)
        let store = SnapshotRenderer.makeStore(nowSecs: 130, tasks: [first])
        let old = MenuSessionOffer(first, in: store)
        XCTAssertNotNil(old.current(in: store))
        store.state.tasks = [task(attention: .init(kind: .question, message: "Confirm the cafe\u{301} proof",
                                                 sinceSecs: 116))]
        XCTAssertNil(old.current(in: store))

        @MainActor func picking(_ digit: String) -> TaskRecord {
            var row = first
            row.facets["vapor.browser"] = .object([
                "kind": .string("pick"), "request_id": .string(String(repeating: digit, count: 64)),
                "primary": .bool(true), "shared": .bool(false), "count": .int(1)
            ])
            return row
        }
        let original = picking("a")
        store.state.tasks = [original]
        let offer = MenuSessionOffer(original, in: store)
        XCTAssertNotNil(offer.current(in: store)?.browserNeed)
        store.state.tasks = [picking("b")]
        XCTAssertNil(offer.current(in: store))
        let current = MenuSessionOffer(picking("b"), in: store)
        XCTAssertNotNil(current.current(in: store))
        store.state.subscriptionRequired = true
        XCTAssertNil(current.current(in: store))
    }

    // spec[verify session.menu-bar.opens-app] spec[verify ui.row.context-actions]
    func testOldOfferCannotFollowHostConversationWithdrawalOrAnotherVisit() throws {
        let original = task()
        let store = SnapshotRenderer.makeStore(nowSecs: 130, tasks: [original])
        XCTAssertFalse(store.allowConnections)
        let offer = MenuSessionOffer(original, in: store)
        XCTAssertNotNil(offer.current(in: store))
        store.state.tasks = [task("Searching")]
        XCTAssertEqual(offer.current(in: store)?.headline, "Searching")
        for records in [[task(host: "other")], [task(session: "replacement")], [original, original], []] {
            store.state.tasks = records
            XCTAssertNil(offer.current(in: store))
        }
        store.state.tasks = [original]
        store.browsingPromptHistory = true
        XCTAssertNil(offer.current(in: store))
        store.browsingPromptHistory = false
        store.isPopoverOpen = true
        let shown = MenuSessionOffer(original, in: store)
        XCTAssertNotNil(shown.current(in: store))
        store.isPopoverOpen = false
        store.isPopoverOpen = true
        defer { store.isPopoverOpen = false }
        XCTAssertNil(shown.current(in: store))
        XCTAssertNotNil(MenuSessionOffer(original, in: store).current(in: store))
        store.sessionsLoaded = false
        XCTAssertNil(MenuSessionOffer(original, in: store).current(in: store))
    }
}
