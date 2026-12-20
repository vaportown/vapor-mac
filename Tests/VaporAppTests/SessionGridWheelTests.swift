// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp
@testable import VaporUI

/// Both the hidden tests and the display run use the full menu, including
/// the logins and the Closed section between the prompt and footer.
@MainActor
enum MenuScrollFixture {
    static let rect = NSRect(x: 0, y: 0, width: VaporTheme.panelWidth, height: VaporTheme.panelHeight)

    static func store(linked: Bool = false, closed: Int = 20) -> PoolStore {
        let now: UInt64 = 1_799_222_400
        let tasks = (0..<(10 + closed)).map { i in
            let text = linked ? "Read https://example.invalid/releases/\(i) for details." : "Reading files"
            let question = linked && i < 10 ? TaskAttention(kind: .question, message: text, sinceSecs: now) : nil
            return TaskRecord(id: "fixture-\(i)", prompt: "Build", title: "Session \(i)", provider: .codex,
                              cwd: "/work/app", project: "app", rexSession: "fixture",
                              state: i < 10 ? (linked ? .waiting : .working) : .exited,
                              headline: text, createdAtSecs: now, updatedAtSecs: now - UInt64(i), attention: question)
        }
        return SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
    }

    static func linkCount(in view: NSView) -> Int {
        if let text = view as? MarkdownLinkView { return text.chips.count }
        return view.subviews.reduce(0) { $0 + linkCount(in: $1) }
    }

    static func host(linked: Bool = false, closed: Int = 20) -> NSView {
        let host = NSHostingView(rootView: SnapshotRenderer.makeRoot(store: store(linked: linked, closed: closed)))
        host.sizingOptions = []
        host.frame = rect
        return host
    }
}

@MainActor
final class SessionGridWheelTests: XCTestCase {
    private final class FixtureWindow: NSWindow {
        var input: NSEvent?
        override var currentEvent: NSEvent? { input ?? super.currentEvent }
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
    }

    private final class Card: NSView {
        var probes = 0
        override func hitTest(_ point: NSPoint) -> NSView? {
            probes += 1
            return super.hitTest(point)
        }
    }

    private final class WheelRecorder: VaporOverlayScrollView {
        var inputs: [NSEvent] = []
        override func scrollWheel(with event: NSEvent) { inputs.append(event) }
    }

    private func settle(_ host: NSView) async {
        for _ in 0..<12 {
            host.layoutSubtreeIfNeeded()
            await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        }
    }

    private func event(y: Int32, phase: CGScrollPhase? = nil, momentum: CGMomentumScrollPhase = .none) throws -> NSEvent {
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                         wheelCount: 2, wheel1: y, wheel2: 0, wheel3: 0))
        wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        wheel.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
        return try XCTUnwrap(NSEvent(cgEvent: wheel))
    }

    private func flick() throws -> [NSEvent] {
        try [
            event(y: -1, phase: .began), event(y: -32, phase: .changed), event(y: 0, phase: .ended),
            event(y: -14, momentum: .begin), event(y: 0, momentum: .end),
            event(y: 1, phase: .began), event(y: 0, phase: .cancelled),
        ]
    }

    // spec[verify session.grid.layout]
    func testFirstFlickAndMomentumReachTheViewportWithoutProbingCards() async throws {
        _ = NSApplication.shared
        for size in [MainWindowMetrics.compactPreviewSize, CGSize(width: 1_378, height: 934)] {
            let now: UInt64 = 1_799_222_400
            // Even the wide automatic map needs at least 200 pt of scroll range.
            let tasks = (0..<200).map { i in
                TaskRecord(id: "fixture-\(i)", prompt: "Build", title: "Session \(i)", provider: .codex,
                           cwd: "/work/app", project: "app", rexSession: "fixture", state: .idle,
                           headline: "Files reviewed", createdAtSecs: now, updatedAtSecs: now - UInt64(i))
            }
            let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
            #if DEBUG
            let previous = SessionGridMeasurement.active
            let measurement = SessionGridMeasurement()
            SessionGridMeasurement.active = measurement
            defer { SessionGridMeasurement.active = previous }
            #endif
            let host = NSHostingView(rootView: SnapshotRenderer.makeMainWindow(store: store))
            host.sizingOptions = []
            let window = FixtureWindow(contentRect: NSRect(origin: .zero, size: size),
                                       styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            await settle(host)
            func list(in parent: NSView) -> NSScrollView? {
                if let scroll = parent as? NSScrollView,
                   (scroll.documentView?.frame.height ?? 0) > scroll.bounds.height + 200 { return scroll }
                for child in parent.subviews {
                    if let found = list(in: child) { return found }
                }
                return nil
            }
            let scroll = try XCTUnwrap(list(in: host))
            #if DEBUG
            XCTAssertEqual(measurement.gridTime, now)
            let notifications = NotificationCenter.default
            notifications.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            store.nowSecs = now + 5
            await settle(host)
            XCTAssertEqual(measurement.gridTime, now)
            notifications.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            await settle(host)
            XCTAssertEqual(measurement.gridTime, now + 5)
            #endif
            let clip = scroll.contentView
            let card = Card(frame: clip.bounds)
            clip.addSubview(card)
            let point = NSPoint(x: clip.frame.midX, y: clip.frame.midY)
            XCTAssertTrue(clip.hitTest(point) === card)
            card.probes = 0
            for input in try flick() {
                window.input = input
                XCTAssertTrue(clip.hitTest(point) === clip)
            }
            XCTAssertEqual(card.probes, 0)
            XCTAssertNil(clip.hitTest(NSPoint(x: clip.frame.maxX + 1, y: point.y)))
            window.input = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                                timestamp: 1, windowNumber: window.windowNumber, context: nil,
                                                eventNumber: 1, clickCount: 1, pressure: 1)
            XCTAssertTrue(clip.hitTest(point) === card)
            card.removeFromSuperview()
        }
    }

    // spec[ref session.timeline.chapter-reader]
    func testSessionReaderRoutesTheWheelPastLinkedTextAndKeepsSelection() async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        guard NSApp.activationPolicy() == .prohibited else { return XCTFail("Expected an offscreen reader") }
        let text = "Review https://example.invalid/build/123 on the test phone."
        let task = TaskRecord(id: "reader", prompt: text, title: "Review release notes", provider: .codex,
                              cwd: "/work/app", project: "app", rexSession: "fixture", state: .working,
                              headline: "Reading files", createdAtSecs: 1, updatedAtSecs: 2)
        let store = SnapshotRenderer.makeStore(nowSecs: 60, tasks: [task])
        let model = MainWindowModel(defaults: nil)
        model.select(task.hostIdentity)
        model.openPanelNow()
        let detail = SessionDetailView(task: task, store: store, model: model)
        let host = NSHostingView(rootView: detail.environment(VaporOverlayCoordinator()))
        host.sizingOptions = []
        let size = NSRect(x: 0, y: 0, width: 380, height: 170)
        let window = FixtureWindow(contentRect: size, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settle(host)
        func paragraph(in view: NSView) -> MarkdownLinkView? {
            if let link = view as? MarkdownLinkView, !link.chips.isEmpty { return link }
            for child in view.subviews {
                if let link = paragraph(in: child) { return link }
            }
            return nil
        }
        let link = try XCTUnwrap(paragraph(in: host))
        let scroll = try XCTUnwrap(link.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let clip = scroll.contentView
        XCTAssertGreaterThan(document.frame.height, clip.bounds.height)
        let center = NSPoint(x: link.bounds.midX, y: link.bounds.midY)
        let y = document.convert(center, from: link).y - clip.bounds.height / 2
        clip.scroll(to: NSPoint(x: 0, y: min(max(y, 0), document.bounds.height - clip.bounds.height)))
        scroll.reflectScrolledClipView(clip)
        await settle(host)
        let point = scroll.convert(center, from: link)
        XCTAssertTrue(link.isSelectable)
        let selection = NSRange(location: 0, length: 6)
        XCTAssertTrue(window.makeFirstResponder(link))
        link.setSelectedRange(selection)
        XCTAssertTrue(clip.hitTest(point) === link)
        for input in try flick() {
            window.input = input
            XCTAssertTrue(clip.hitTest(point) === clip)
        }
        window.input = nil
        XCTAssertTrue(clip.hitTest(point) === link)
        XCTAssertTrue(window.firstResponder === link)
        XCTAssertEqual(link.selectedRange(), selection)
        XCTAssertFalse(window.isVisible)
    }

    // spec[verify session.grid.layout]
    func testElapsedMinuteLabelsOnlyWakeWhenTheClockCrossesTheirSecond() {
        let clock = SessionScrollActivity()
        let minute: UInt64 = 1_799_222_400
        let previous = minute - 180
        let stamps = [previous, previous + 1, previous + 2, previous + 59, minute - 59, minute + 3]
        func check(_ start: UInt64, _ finish: UInt64, _ expected: [Int], scrolling: Bool = false) {
            clock.tick(start)
            nonisolated(unsafe) var changed = Set<Int>()
            for (i, timestamp) in stamps.enumerated() {
                let value = withObservationTracking {
                    clock.displayTime(relativeTo: timestamp)
                } onChange: { changed.insert(i) }
                XCTAssertEqual(value, start)
            }
            nonisolated(unsafe) var secondChanged = false
            withObservationTracking { _ = clock.displayTime(relativeTo: nil) } onChange: { secondChanged = true }
            if scrolling {
                clock.begin()
                clock.tick(start + 1)
                clock.tick(finish)
                XCTAssertTrue(changed.isEmpty)
                XCTAssertFalse(secondChanged)
                XCTAssertEqual(clock.displayTime(relativeTo: previous), start)
                clock.finish()
            } else {
                clock.tick(finish)
            }
            XCTAssertEqual(changed, Set(expected))
            XCTAssertEqual(secondChanged, start != finish)
            for stamp in stamps {
                XCTAssertEqual(clock.displayTime(relativeTo: stamp), finish)
            }
        }

        check(minute, minute, [])
        check(minute, minute + 1, [1, 4, 5])
        check(minute + 1, minute + 2, [2, 5])
        check(minute + 58, minute + 62, [0, 1, 2, 3, 4, 5], scrolling: true)
        check(minute, minute + 4, [1, 2, 4, 5], scrolling: true)
        check(minute, minute + 60, [0, 1, 2, 3, 4, 5], scrolling: true)
        check(minute + 7, minute, [0, 1, 2, 3, 4, 5])
        check(.max - 1, .max, [])
    }

#if DEBUG
    // spec[verify session.grid.layout]
    func testOldSessionLabelsSkipUnchangedTicksAndCatchUpAtTheMinute() async {
        _ = NSApplication.shared
        for density: GridDensity in [.standard, .overview] {
            let now: UInt64 = 1_799_222_400
            let tasks = (0..<16).map { index in
                TaskRecord(id: "clock-\(index)", prompt: "Build", title: "Session \(index)", provider: .codex,
                           cwd: "/work/app", project: "app", rexSession: "fixture", state: .working,
                           headline: "Reading", createdAtSecs: now - 500, updatedAtSecs: now - 118)
            }
            let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
            let model = MainWindowModel(defaults: nil)
            model.chooseOrder(.latest)
            model.chooseDensity(density)
            let grid = SessionGridView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator())
            let host = NSHostingView(rootView: grid)
            host.sizingOptions = []
            let window = FixtureWindow(contentRect: CGRect(x: 0, y: 0, width: 1_180, height: 680),
                                       styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            await settle(host)
            let previous = SessionGridMeasurement.active
            let measurement = SessionGridMeasurement()
            SessionGridMeasurement.active = measurement
            defer { SessionGridMeasurement.active = previous }
            store.nowSecs = now + 1
            await settle(host)
            XCTAssertNil(measurement.gridTime)
            store.nowSecs = now + 2
            await settle(host)
            XCTAssertEqual(measurement.gridTime, now + 2)
            store.nowSecs = now + 3
            await settle(host)
            XCTAssertEqual(measurement.gridTime, now + 2)
            XCTAssertFalse(window.isVisible)
        }
    }
#endif

    func testSelectionWakesOnlyTheOldAndNewHighlights() {
        let model = MainWindowModel(defaults: nil)
        let ids = ["first", "second", "third"]
        func move(to next: String?, changing expected: Set<String>) {
            nonisolated(unsafe) var changed = Set<String>()
            nonisolated(unsafe) var selectionChanges = 0
            withObservationTracking { _ = model.selection } onChange: { selectionChanges += 1 }
            for id in ids {
                withObservationTracking { _ = model[highlighted: id] } onChange: { changed.insert(id) }
            }
            model.selection = next
            XCTAssertEqual(changed, expected)
            XCTAssertEqual(selectionChanges, expected.isEmpty ? 0 : 1)
            XCTAssertEqual(model.selection, next)
            XCTAssertEqual(ids.filter { model[highlighted: $0] }, next.map { [$0] } ?? [])
        }
        move(to: "first", changing: ["first"])
        move(to: "second", changing: ["first", "second"])
        move(to: "second", changing: [])
        move(to: nil, changing: ["second"])
        move(to: nil, changing: [])

        // Preserve the new spelling for actions even when the highlight
        // compares equal under Swift string equality.
        model.selection = "caf\u{00e9}"
        let other = "cafe\u{0301}"
        XCTAssertTrue(model[highlighted: other])
        model.selection = other
        XCTAssertTrue(SessionIdentity.same(model.selection, other))
        XCTAssertTrue(model[highlighted: other])
    }

#if DEBUG
    // spec[verify session.grid.layout] spec[verify session.grid.identity]
    func testArrowMovesOnlyChangeTheTwoCardsSharingTheHighlight() async throws {
        _ = NSApplication.shared
        for count in [16, 100] {
            let now: UInt64 = 1_799_222_400
            let tasks = (0..<count).map { i in
                TaskRecord(id: "fixture-\(i)", prompt: "Build", title: "Session \(i)", provider: .codex,
                           cwd: "/work/app", project: "app", rexSession: "fixture", state: .working,
                           headline: "Reading", createdAtSecs: now - 200, updatedAtSecs: now - UInt64(i))
            }
            let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
            let model = MainWindowModel(defaults: nil)
            model.chooseOrder(.latest)
            model.chooseDensity(.standard)
            let grid = SessionGridView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator())
            let host = NSHostingView(rootView: grid)
            host.sizingOptions = []
            let window = FixtureWindow(contentRect: CGRect(x: 0, y: 0, width: 1_180, height: 680),
                                       styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            await settle(host)
            let order = model.walkOrder(store)
            let first = try XCTUnwrap(order.first)
            let next = try XCTUnwrap(order.dropFirst(model.gridColumns).first)
            model.moveToBoundary(last: false, store: store)
            await settle(host)
            XCTAssertEqual(model.selection, first)
            let previous = SessionGridMeasurement.active
            let measurement = SessionGridMeasurement()
            SessionGridMeasurement.active = measurement
            defer { SessionGridMeasurement.active = previous }
            var highlights = [String: Bool]()
            measurement.observeCard = { highlights[$0] = $1 }
            for (delta, old, new) in [(1, first, next), (-1, next, first)] {
                highlights.removeAll()
                model.moveSelection(by: delta, store: store)
                await settle(host)
                XCTAssertEqual(model.selection, new)
                XCTAssertFalse(model.revealsSelection)
                XCTAssertEqual(highlights, [old: false, new: true])
                XCTAssertEqual(measurement.placements, 0)
                XCTAssertEqual(measurement.mappedFrames, 0)
            }
            XCTAssertFalse(window.isVisible)
        }
    }
#endif

    // spec[verify session.grid.recent] spec[verify session.grid.identity]
    func testLatestKeepsItsTargetsDuringLiveScrollAndCatchesUpOnRelease() async throws {
        _ = NSApplication.shared
        let now: UInt64 = 1_799_222_400
        func task(_ i: Int, edited: UInt64? = nil) -> TaskRecord {
            let title = edited == nil || i != 2 ? "Session \(i)" : "Generated title"
            return TaskRecord(id: "fixture-\(i)", prompt: "Build", title: title, provider: .codex,
                       cwd: "/work/app", project: "app", rexSession: "fixture", state: .working,
                       headline: edited == nil ? "Reading" : "Edited \(i)", createdAtSecs: now - 200,
                       updatedAtSecs: edited ?? now - UInt64(i))
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: (0..<36).map { task($0) })
        let model = MainWindowModel(defaults: nil)
        model.chooseOrder(.latest)
        model.density = .standard
        let grid = SessionGridView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator())
        let host = NSHostingView(rootView: grid)
        host.sizingOptions = []
        let window = FixtureWindow(contentRect: CGRect(x: 0, y: 0, width: 680, height: 410),
                                   styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settle(host)
        func viewport(_ parent: NSView) -> NSScrollView? {
            if let scroll = parent as? NSScrollView,
               (scroll.documentView?.frame.height ?? 0) > scroll.bounds.height + 200 { return scroll }
            for child in parent.subviews {
                if let found = viewport(child) { return found }
            }
            return nil
        }
        let scroll = try XCTUnwrap(viewport(host))
        let center = NotificationCenter.default
        let initial = model.walkOrder(store)
        XCTAssertEqual(initial, (0..<36).map { task($0).hostIdentity })
        model.select(initial[2], store: store)
        await settle(host)
        let rows = model.gridDocument(store)
        let revision = rows.activityRevision
        nonisolated(unsafe) var membershipChanged = false
        let members = withObservationTracking {
            model.selectionMembership(store)
        } onChange: { membershipChanged = true }
        XCTAssertEqual(members, Set(initial))
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 160))
        scroll.reflectScrolledClipView(scroll.contentView)
        for i in [5, 2, 7] {
            store.state.tasks[i] = task(i, edited: now + UInt64(i + 1))
            await settle(host)
            XCTAssertEqual(model.walkOrder(store), initial)
            XCTAssertEqual(rows[initial[i]]?.headline, "Edited \(i)")
            if i == 2 { XCTAssertEqual(rows[initial[i]]?.title, "Generated title") }
        }
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: NSScrollView())
        XCTAssertEqual(rows.activityRevision, revision)
        XCTAssertEqual(model.selection, initial[2])
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        await settle(host)
        XCTAssertEqual(rows.activityRevision, revision + 1)
        XCTAssertEqual(Array(model.walkOrder(store).prefix(3)), [initial[7], initial[5], initial[2]])
        XCTAssertEqual(model.selectedTask(store)?.headline, "Edited 2")
        XCTAssertFalse(membershipChanged)
        XCTAssertEqual(model.selectionMembership(store), Set(model.walkOrder(store)))
        model.filter = "Generated title"
        XCTAssertTrue(membershipChanged)
        XCTAssertEqual(model.selectionMembership(store), [initial[2]])
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(store.allowConnections)
    }

    // spec[verify session.grid.recent]
    func testLatestPublishesOnlyNewOrdersAndReleasesAnInterruptedGesture() throws {
        let now: UInt64 = 1_799_222_400
        func task(_ i: Int, _ time: UInt64) -> TaskRecord {
            TaskRecord(id: "item-\(i)", prompt: "Build", title: "Session \(i)", provider: .codex,
                       cwd: "/work/app", project: "app", rexSession: "fixture", state: .working,
                       headline: "Updated \(time)", createdAtSecs: now - 100, updatedAtSecs: time)
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: (0..<6).map { task($0, now - UInt64($0)) })
        let model = MainWindowModel(defaults: nil)
        model.chooseOrder(.latest)
        let rows = model.gridDocument(store)
        let order = model.walkOrder(store)
        let revision = rows.activityRevision
        for t in 1...6 {
            store.state.tasks[0] = task(0, now + UInt64(t))
            XCTAssertEqual(model.walkOrder(store), order)
        }
        XCTAssertEqual(rows.activityRevision, revision)
        XCTAssertEqual(rows[order[0]]?.headline, "Updated \(now + 6)")
        let scrolling = SessionScrollActivity()
        scrolling.begin(grid: rows)
        store.state.tasks[3] = task(3, now + 10)
        store.state.tasks[3] = task(3, now - 3)
        scrolling.finish()
        XCTAssertEqual(rows.activityRevision, revision)
        scrolling.begin(grid: rows)
        store.state.tasks[4] = task(4, now + 20)
        XCTAssertEqual(model.walkOrder(store), order)
        scrolling.finish(cancelled: true)
        XCTAssertEqual(model.walkOrder(store).first, order[4])
        XCTAssertEqual(rows.activityRevision, revision + 1)
        // A tied timestamp falls back to creation time and then identity.
        store.state.tasks[2] = task(2, now + 20)
        XCTAssertEqual(model.walkOrder(store).first, order[2])
        XCTAssertEqual(rows.activityRevision, revision + 2)
        XCTAssertTrue(rows === model.gridDocument(store))
    }

    func testMissionProjectAndHostInputsIgnoreUnrelatedTrafficButKeepExactPaths() throws {
        let store = MenuScrollFixture.store()
        func project(_ path: String) -> ProjectInfo {
            ProjectInfo(name: "Guide", path: path, activeRexSession: false)
        }
        store.state.projects = [project("/caf\u{e9}")]
        func invalidated(by edit: (inout PoolState) -> Void) -> Bool {
            nonisolated(unsafe) var changed = false
            withObservationTracking {
                _ = store.workspaceProjects
                _ = store.accountPresentation.selectedHostId
                _ = store.accountPresentation.hosts
            } onChange: { changed = true }
            edit(&store.state)
            return changed
        }
        XCTAssertFalse(invalidated { $0.tasks.removeLast() })
        XCTAssertFalse(invalidated { $0.metadata["version"] = "2" })
        XCTAssertTrue(invalidated { $0.projects[0] = project("/cafe\u{301}") })
        XCTAssertEqual(Array(try XCTUnwrap(store.workspaceProjects.first).path.utf8), Array("/cafe\u{301}".utf8))
        XCTAssertTrue(invalidated { $0.selectedHostId = "studio" })
        XCTAssertTrue(invalidated { $0.projects.removeAll() })
        XCTAssertTrue(store.workspaceProjects.isEmpty)
    }

    func testHarnessStatusFollowsTheConnectionWithoutObservingTheSessionList() {
        let store = MenuScrollFixture.store()
        func invalidated(by edit: (inout PoolState) -> Void) -> Bool {
            nonisolated(unsafe) var changed = false
            withObservationTracking {
                _ = MainSidebarView.HarnessStatus(store: store, accounts: store.accountPresentation.filteredAccounts)
                _ = store.statusDotColor
                _ = store.connectionSubtitle
            } onChange: { changed = true }
            edit(&store.state)
            return changed
        }
        XCTAssertFalse(invalidated { $0.tasks.removeFirst() })
        XCTAssertFalse(invalidated { $0.metadata["status"] = "ready" })
        XCTAssertTrue(invalidated { $0.accounts.removeFirst() })
        XCTAssertTrue(invalidated { $0.connection = .disconnected })
        XCTAssertFalse(invalidated { $0.tasks.removeLast() })
        XCTAssertTrue(invalidated { $0.connection = .connecting })
    }

    func testLoginRowsObserveAccountAndHostChangesIndependentlyOfSessionEdits() throws {
        let store = MenuScrollFixture.store()
        let account = try XCTUnwrap(store.state.accounts.first)
        func invalidated(by edit: (inout PoolState) -> Void) -> Bool {
            nonisolated(unsafe) var changed = false
            withObservationTracking { _ = store.accountPresentation } onChange: { changed = true }
            edit(&store.state)
            return changed
        }
        XCTAssertFalse(invalidated { $0.tasks.removeFirst() })
        XCTAssertFalse(invalidated { $0.metadata["version"] = "1.2.3" })
        XCTAssertTrue(invalidated { $0.accounts.removeFirst() })
        XCTAssertFalse(store.accountPresentation.accounts.contains(account))
        XCTAssertTrue(invalidated { $0.accounts.append(account) })
        XCTAssertTrue(invalidated {
            $0.leases.append(Lease(token: 1, sessionId: "fixture", hostId: "desk", accountId: account.id,
                                   provider: account.provider, tier: .standard, acquiredAtSecs: 1, expiresAtSecs: 2))
        })
        XCTAssertTrue(invalidated {
            $0.hosts = [HostSummary(hostId: "desk", name: "Desk", online: true, lastSeenSecs: 1,
                                    projectCount: 1, activeTasks: 1)]
        })
        XCTAssertTrue(invalidated { $0.selectedHostId = "desk" })
        XCTAssertTrue(invalidated { $0.connection = .disconnected })
        XCTAssertTrue(invalidated { $0.subscriptionRequired = true })
        XCTAssertFalse(store.accountPresentation.hasCurrentHosts)
    }

    // spec[verify session.archive.still-notifies+2]
    func testMenuSectionsFollowArchiveAndNewRequests() throws {
        let store = MenuScrollFixture.store()
        let tasks = store.state.tasks
        let first = tasks[0]
        store.marks.archive(first)
        store.marks.archive(tasks[10])
        let rows = MenuSessionsView.sections(in: store)
        XCTAssertEqual(rows.active.first?.items.count, 9)
        XCTAssertEqual(rows.closed.first?.items.count, 19)
        let request = TaskAttention(kind: .question, message: "Which build?", sinceSecs: store.nowSecs)
        store.state.tasks[0] = TaskRecord(id: first.id, prompt: first.prompt, title: first.title, provider: first.provider,
                                          cwd: first.cwd, project: first.project, rexSession: first.rexSession,
                                          state: .waiting, headline: request.message, createdAtSecs: first.createdAtSecs,
                                          updatedAtSecs: store.nowSecs, attention: request)
        let updated = MenuSessionsView.sections(in: store)
        XCTAssertEqual(updated.active.map(\.section), [.needsYou, .working])
        XCTAssertEqual(updated.closed.first?.items.count, 19)
        store.state.tasks = []
        XCTAssertTrue(MenuSessionsView.sections(in: store).active.isEmpty)
        XCTAssertTrue(MenuSessionsView.sections(in: store).closed.isEmpty)
    }

    func testMenuBoundsTheRowBufferAfterResizingAndJumpingPastBothEdges() {
        let rows = SessionRenderWindow(keyboardNavigation: { false })
        let section = CGRect(x: 0, y: 0, width: 300, height: 2_000)
        let frames = ["first": CGRect(x: 0, y: 0, width: 300, height: 40),
                      "last": CGRect(x: 0, y: 1_960, width: 300, height: 40)]
        func update(y: CGFloat, height: CGFloat) {
            let clip = CGRect(x: 0, y: y, width: 300, height: height)
            rows.update(frames: frames, clip: SessionRenderWindow.menuClip(clip, in: section), changed: false)
        }
        let entering = CGRect(x: 0, y: 0, width: 300, height: 2)
        let leaving = CGRect(x: 0, y: 1_998, width: 300, height: 2)
        for sliver in [entering, leaving] {
            XCTAssertEqual(SessionRenderWindow.menuClip(sliver, in: section, viewportHeight: 400), section)
        }
        XCTAssertEqual(SessionRenderWindow.menuClip(leaving, in: section, viewportHeight: 250),
                       CGRect(x: 0, y: 1_750, width: 300, height: 250))
        update(y: -900, height: 400)
        XCTAssertNil(rows.placeholder("first"))
        XCTAssertNil(rows.placeholder("last"))
        update(y: -900, height: 250)
        XCTAssertNil(rows.placeholder("first"))
        XCTAssertEqual(rows.placeholder("last"), 40)
        update(y: 2_400, height: 250)
        XCTAssertEqual(rows.placeholder("first"), 40)
        XCTAssertNil(rows.placeholder("last"))
        update(y: 0, height: 0)
        XCTAssertEqual(rows.placeholder("first"), 40)
        update(y: 0, height: 400)
        XCTAssertNil(rows.placeholder("first"))
        XCTAssertNil(rows.placeholder("last"))
    }

    // spec[verify session.menu-bar.opens-app] spec[verify session.menu-bar.summaries]
    func testMenuScrollKeepsShortSectionsMountedAndTargetsTheViewport() async throws {
        try await verifyMenuScroll(closed: TaskPresentation.recentLimit)
    }

    // spec[verify session.menu-bar.summaries]
    func testMenuScrollAppendsClosedSessionsWithoutDisplacingTheFirstPage() async throws {
        try await verifyMenuScroll(closed: 20)
    }

    // spec[verify session.menu-bar.summaries] spec[verify session.menu-bar.opens-app]
    func testApproachingClosedPrefetchesPartOfAPageAndAnEdgeJumpLoadsTheRest() async throws {
        for linked in [false, true] {
            try await verifyMenuScroll(closed: 20, approach: true, linked: linked)
        }
    }

    private func verifyMenuScroll(closed: Int, approach: Bool = false, linked: Bool = false) async throws {
        _ = NSApplication.shared
        let host = MenuScrollFixture.host(linked: linked, closed: closed)
        let rect = MenuScrollFixture.rect
        let window = FixtureWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func views(_ root: NSView) -> [NSView] {
            [root] + root.subviews.flatMap(views)
        }
        await settle(host)
        let scroll = try XCTUnwrap(views(host).compactMap { $0 as? NSScrollView }.first {
            ($0.documentView?.frame.height ?? 0) > $0.bounds.height + 200
        })
        let document = try XCTUnwrap(scroll.documentView)
        let clip = scroll.contentView
        // Moving across the logins must not tear down either list's
        // controls or rebind them when Closed grows near the bottom.
        func controls() -> [NSView] {
            views(document).filter { String(describing: type(of: $0)) == "RightClickCatcherView" }
        }
        func waitForPage(_ expected: Int) async throws {
            let end = ContinuousClock.now + .seconds(4)
            while controls().count < expected && ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(20))
                await settle(host)
            }
            XCTAssertEqual(controls().count, expected)
        }
        let first = controls()
        XCTAssertEqual(first.count, 10 + TaskPresentation.recentLimit)
        XCTAssertTrue(type(of: scroll).isCompatibleWithResponsiveScrolling)
        XCTAssertTrue(type(of: clip).isCompatibleWithResponsiveScrolling)
        XCTAssertTrue(type(of: document).isCompatibleWithResponsiveScrolling)
        let down = try event(y: -12)
        window.input = down
        clip.scrollWheel(with: down)
        window.input = nil
        XCTAssertGreaterThan(clip.bounds.minY, 0)
        clip.scroll(to: .zero)
        scroll.reflectScrolledClipView(clip)
        await settle(host)
        // Scroll past all but the bottom edge of the last open session.
        // A partial section must keep the same controls on the return trip.
        let bottoms = first.map { document.convert($0.bounds, from: $0).maxY }.sorted()
        let crossing = try XCTUnwrap(bottoms.dropFirst(9).first) - 3
        XCTAssertLessThan(crossing, document.bounds.height - clip.bounds.height * 1.5)
        for y in [crossing, 0] {
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            await settle(host)
            XCTAssertTrue(first.allSatisfy { $0.isDescendant(of: document) })
        }
        if approach {
            // The footer enters the prefetch margin before the clip reaches it.
            let position = document.frame.height - clip.bounds.height * 1.5 - 10
            // Reverse before the prefetch begins. The same marker can
            // request another page when the reader comes back.
            for y in [position, 0] {
                clip.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(clip)
                await settle(host)
            }
            try await Task.sleep(for: .milliseconds(270))
            await settle(host)
            XCTAssertEqual(controls().count, first.count)
            for y in [position, 0] {
                clip.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(clip)
                await settle(host)
                try await waitForPage(first.count + 3)
                XCTAssertEqual(MenuScrollFixture.linkCount(in: host), linked ? first.count + 3 : 0)
                XCTAssertTrue(first.allSatisfy { $0.isDescendant(of: document) })
                XCTAssertEqual(clip.bounds.minY, y, accuracy: 1)
            }
        }
        if closed > TaskPresentation.recentLimit {
            let counts = approach ? [10 + closed] : [10 + TaskPresentation.recentLimit + 12, 10 + closed]
            for count in counts {
                let before = document.frame.height
                let edge = before - clip.bounds.height
                clip.scroll(to: NSPoint(x: 0, y: edge))
                scroll.reflectScrolledClipView(clip)
                await settle(host)
                try await waitForPage(count)
                XCTAssertTrue(first.allSatisfy { $0.isDescendant(of: document) })
                XCTAssertEqual(MenuScrollFixture.linkCount(in: host), linked ? count : 0)
                XCTAssertEqual(clip.bounds.minY, edge, accuracy: 1)
                XCTAssertGreaterThan(document.frame.height, before)
            }
        }
        let height = document.frame.height
        let end = height - clip.bounds.height
        let initial = controls()
        XCTAssertEqual(initial.count, 10 + closed)
        for y in [end / 2, end, end / 2, 0] {
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            await settle(host)
            XCTAssertTrue(initial.allSatisfy { $0.isDescendant(of: document) })
            XCTAssertEqual(controls().count, initial.count)
            XCTAssertEqual(clip.bounds.minY, y, accuracy: 1)
            XCTAssertEqual(document.frame.height, height, accuracy: 1)
        }

        let point = NSPoint(x: clip.frame.midX, y: clip.frame.midY)
        for input in try flick() {
            window.input = input
            XCTAssertTrue(clip.hitTest(point) === clip)
        }
        window.input = nil
        XCTAssertFalse(clip.hitTest(point) === clip)
        XCTAssertFalse(window.isVisible)
    }

    // spec[verify ui.row.context-actions]
    func testMenuWaitsForItsOwnScrollToEndBeforeRevealingActionsAndUpdatingClocks() async throws {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: 100, tasks: [])
        let menu = SessionScrollActivity()
        func content(nested: Bool) -> some View {
            VaporSmoothScrollView(controller: menu.controller) {
                Color.clear.frame(height: 900)
                    .preference(key: VaporNestedScrollKey.self, value: nested)
                    .background { SessionScrollObserver(store: store, activity: menu, isOpen: store.isPopoverOpen) }
            }
        }
        let host = NSHostingView(rootView: content(nested: false))
        let window = FixtureWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 320),
                                   styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        await settle(host)
        let scroll = try XCTUnwrap(menu.controller.scrollView)
        let notifications = NotificationCenter.default
        let other = NSScrollView()
        notifications.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        var first = false, last = false
        let a = Binding(get: { first }, set: { first = $0 })
        let b = Binding(get: { last }, set: { last = $0 })
        menu.hover(true, id: "first", target: a)
        menu.hover(true, id: "last", target: b)
        menu.hover(false, id: "first", target: a)
        store.nowSecs = 104
        notifications.post(name: NSScrollView.didEndLiveScrollNotification, object: other)
        await settle(host)
        XCTAssertEqual(menu.displayTime, 100)
        XCTAssertFalse(first || last)
        notifications.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        XCTAssertEqual(menu.displayTime, 104)
        XCTAssertTrue(last)
        XCTAssertFalse(first)
        menu.hover(false, id: "last", target: b)
        menu.begin()
        menu.hover(true, id: "first", target: a)
        menu.tick(108)
        menu.finish(cancelled: true)
        menu.finish()
        XCTAssertFalse(first || last)
        XCTAssertEqual(menu.displayTime, 108)

        // A recycled card must not reveal actions requested by its previous session.
        menu.begin()
        menu.hover(true, id: "first", target: a)
        menu.cancelHover(id: "first")
        menu.finish()
        XCTAssertFalse(first)
        menu.begin()
        menu.hover(true, id: "last", target: b)
        menu.cancelHover(id: "first")
        menu.finish()
        XCTAssertTrue(last)

        // A plugin can add and remove a nested scrolling surface while the menu is open.
        let clip = scroll.contentView
        let point = NSPoint(x: clip.frame.midX, y: clip.frame.midY)
        window.input = try event(y: -12)
        XCTAssertTrue(clip.hitTest(point) === clip)
        // A plain wheel can move the clip without live-scroll notifications.
        clip.scroll(to: NSPoint(x: 0, y: 36))
        scroll.reflectScrolledClipView(clip)
        menu.tick(115)
        XCTAssertEqual(menu.displayTime, 108)
        for _ in 0..<60 where menu.displayTime != 115 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(menu.displayTime, 115)

        // A phase-bearing gesture takes over from an unphased wheel.
        clip.scroll(to: NSPoint(x: 0, y: 60))
        scroll.reflectScrolledClipView(clip)
        notifications.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        menu.tick(117)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(menu.displayTime, 115)
        notifications.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        XCTAssertEqual(menu.displayTime, 117)
        host.rootView = content(nested: true)
        await settle(host)
        XCTAssertFalse(clip.hitTest(point) === clip)
        host.rootView = content(nested: false)
        await settle(host)
        XCTAssertTrue(clip.hitTest(point) === clip)
    }

    // spec[verify session.grid.scale]
    func testMissionReaderSkipsTextProbesAndRestoresThemForAnEditor() async throws {
        _ = NSApplication.shared
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal)), host: "studio")
        let mission = try XCTUnwrap(try missionPage("studio", id: "guide").missions.first)
        model.current = mission
        model.rows = [mission]
        model.loaded = true
        model.screen = .detail
        let view = NSHostingView(rootView: MissionPageView(journey: model, fromGrid: true))
        view.sizingOptions = []
        let rect = NSRect(x: 0, y: 0, width: 610, height: 285)
        let window = FixtureWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        func reader(_ node: NSView) -> NSScrollView? {
            if let scroll = node as? VaporOverlayScrollView { return scroll }
            return node.subviews.lazy.compactMap { reader($0) }.first
        }
        for editing in [false, true, false] {
            window.input = nil
            model.screen = editing ? .editor : .detail
            await settle(view)
            let scroll = try XCTUnwrap(reader(view))
            let clip = scroll.contentView
            let card = Card(frame: clip.bounds)
            clip.addSubview(card)
            defer { card.removeFromSuperview() }
            let point = NSPoint(x: clip.frame.midX, y: clip.frame.midY)
            XCTAssertTrue(clip.hitTest(point) === card)
            card.probes = 0
            for input in try flick() {
                window.input = input
                let target = clip.hitTest(point)
                XCTAssertTrue(editing ? target === card : target === clip)
            }
            XCTAssertEqual(card.probes > 0, editing)
        }
        XCTAssertFalse(window.isVisible)
    }

    func testOnlyOptedInDocumentsForwardTheOriginalWheelEventsToAppKit() throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: 390, height: 240)
        let window = FixtureWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = WheelRecorder(frame: rect)
        window.contentView = scroll
        let card = Card(frame: rect)
        scroll.documentView = card
        scroll.layoutSubtreeIfNeeded()
        window.input = try event(y: -1, phase: .began)
        let clip = scroll.contentView
        let point = NSPoint(x: clip.frame.midX, y: clip.frame.midY)
        XCTAssertTrue(clip.hitTest(point) === card)
        XCTAssertGreaterThan(card.probes, 0)

        // Record the events at the scroll view, before AppKit enters a live tracking loop.
        let controller = VaporScrollController(wheelTargetsViewport: true)
        controller.attach(scroll)
        let inputs = try flick()
        for input in inputs {
            window.input = input
            let target = try XCTUnwrap(clip.hitTest(point))
            target.scrollWheel(with: input)
        }
        XCTAssertEqual(scroll.inputs.count, inputs.count)
        for (input, delivered) in zip(inputs, scroll.inputs) {
            XCTAssertTrue(input === delivered)
        }
    }
}
