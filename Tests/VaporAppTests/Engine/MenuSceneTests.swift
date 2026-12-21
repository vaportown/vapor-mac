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
                      id: String = "proof", host: String = "studio", session: String = "one") -> TaskRecord {
        TaskRecord(id: id, prompt: "Compare the two covers", title: title, provider: .codex, cwd: "/fixture",
                   project: "Books", rexSession: session, state: .working, headline: label, createdAtSecs: 100,
                   updatedAtSecs: 120, hostId: host)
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
            let reading = try row(task("Reading files"))
            a.offer(reading, scheme: .dark, contrast: .standard)
            b.offer(try row(task(title: "Order paper", id: "order")), scheme: .dark, contrast: .standard)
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
            for _ in 0..<120 { a.offer(reading, scheme: .dark, contrast: .standard) }
            XCTAssertFalse(first.frameRequested || clock.frameRequested)
            a.offer(try row(task("Searching")), scheme: .dark, contrast: .standard)
            a.offer(try row(task("Editing files")), scheme: .dark, contrast: .standard)
            a.offer(try row(task("Thinking")), scheme: .dark, contrast: .standard)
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
            a.offer(reading, scheme: .light, contrast: .increased)
            a.detach()
            clock.flushFrame()
            XCTAssertNil(first.scene)
            XCTAssertTrue(first.slots.isEmpty)
        }
    }

    // spec[verify markdown.rich.shared]
    func testRichBandsRemoveTheirLiteralLabelsIncludingEquivalentUnicodeSpellings() throws {
        var builder = VaporScene.FrameBuilder()
        func publish(_ row: VaporScene.CompactRow) -> VaporScene.Frame? {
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
