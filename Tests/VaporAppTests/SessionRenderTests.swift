// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

// A hidden test window supplies the same viewport signal as the display
// runner. It never needs focus, a daemon connection, or a high-refresh panel.
@MainActor
private final class SessionMeasurementWindow: NSWindow {
    override var occlusionState: NSWindow.OcclusionState { [.visible] }
}

@MainActor
final class SessionRenderTests: XCTestCase {
    func testSyntheticDisplayUsesTheSameRenderWindowWithoutLoadingSummaries() async throws {
        _ = NSApplication.shared
        let now: UInt64 = 1_799_222_400
        let tasks = SnapshotRenderer.gridTasks(count: 100, nowSecs: now)
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: tasks)
        XCTAssertFalse(store.allowConnections)
        let band = SessionRenderWindow(keyboardNavigation: { false })
        let content = VaporSmoothScrollView {
            VStack(spacing: 0) {
                ForEach(tasks, id: \.hostIdentity) { task in
                    SessionRenderSlot(window: band, id: task.hostIdentity, keep: false) {
                        Text(verbatim: task.title).frame(maxWidth: .infinity).frame(height: 44)
                    }
                    .summaryRow(task)
                }
            }.summaryDocument(store, renderWindow: band)
        }
        let host = NSHostingView(rootView: content)
        let bounds = NSRect(x: 0, y: 0, width: 390, height: 440)
        let window = SessionMeasurementWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        func layout() async {
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
        }
        func scrollView(_ node: NSView) -> NSScrollView? {
            if let scroll = node as? NSScrollView { return scroll }
            for child in node.subviews {
                if let scroll = scrollView(child) { return scroll }
            }
            return nil
        }

        await layout()
        let first = try XCTUnwrap(tasks.first).hostIdentity
        let last = try XCTUnwrap(tasks.last).hostIdentity
        let scroll = try XCTUnwrap(scrollView(host))
        let document = try XCTUnwrap(scroll.documentView)
        let originalHeight = document.frame.height
        XCTAssertNil(band.placeholder(first))
        XCTAssertEqual(band.placeholder(last), 44)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: originalHeight - scroll.contentView.bounds.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        await layout()
        XCTAssertNil(band.placeholder(last))
        XCTAssertEqual(band.placeholder(first), 44)
        XCTAssertEqual(document.frame.height, originalHeight)
    }

    // spec[verify session.grid.activity] spec[verify session.archive.list]
    func testCachedGridRechecksTitlesMarksArchiveAndTasks() throws {
        let now: UInt64 = 1_799_222_400
        let tasks = SnapshotRenderer.gridTasks(count: 6, nowSecs: now)
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: tasks)
        let model = MainWindowModel(defaults: nil)
        model.filter = "Release archive checksums"
        XCTAssertTrue(model.layout(store).isEmpty)
        SnapshotRenderer.installChapterExamples(in: store)
        XCTAssertEqual(model.layout(store).sessions.map(\.id), ["grid-0"])
        nonisolated(unsafe) var invalidations = 0
        withObservationTracking { _ = model.layout(store) } onChange: { invalidations += 1 }
        store.summaries.installFixture([], store: store)
        XCTAssertEqual(invalidations, 1)
        XCTAssertTrue(model.layout(store).isEmpty)
        model.filter = ""
        let last = try XCTUnwrap(model.layout(store).sessions.last)
        model.togglePin(last, store: store)
        XCTAssertEqual(model.layout(store).pinned.map(\.id), [last.id])
        store.marks.archive(last)
        XCTAssertTrue(model.layout(store).pinned.isEmpty)
        model.toggleArchive()
        XCTAssertEqual(model.layout(store).archived.map(\.id), [last.id])
        store.state.tasks.removeAll()
        XCTAssertTrue(model.layout(store).isEmpty)
    }

    func testGridDropsPrivateRowsWhenTheMacChangesOrTheListIsCleared() throws {
        let now: UInt64 = 1_799_222_400
        let model = MainWindowModel(defaults: nil)
        let hosts = ["café", "cafe\u{301}"]
        let rows = hosts.map { host in
            TaskRecord(id: "shared", prompt: host, title: "", provider: .codex, cwd: "/w", project: "p",
                       rexSession: "", state: .working, headline: "", createdAtSecs: now, updatedAtSecs: now,
                       hostId: host)
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: rows)
        for host in hosts {
            store.state.selectedHostId = host
            XCTAssertNil(store.sessionArrangement)
            let prompt = try XCTUnwrap(model.layout(store).sessions.first).prompt
            XCTAssertEqual(Data(prompt.utf8), Data(host.utf8))
            XCTAssertNotNil(store.sessionArrangement)
            store.state.accounts = []
            XCTAssertNotNil(store.sessionArrangement)
        }
        store.state.tasks.removeLast()
        XCTAssertNil(store.sessionArrangement)
        XCTAssertTrue(model.layout(store).isEmpty)
        store.state = PoolState()
        XCTAssertNil(store.sessionArrangement)
    }

    func testRecentHeadingsDoNotObserveEverySecond() throws {
        let noon = try XCTUnwrap(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0,
                                                      of: Date(timeIntervalSince1970: 1_799_222_400)))
        let store = SnapshotRenderer.makeStore(nowSecs: UInt64(noon.timeIntervalSince1970), page: .pool, tasks: [])
        let day = store.startOfTodaySecs
        nonisolated(unsafe) var days = 0
        withObservationTracking { _ = store.startOfTodaySecs } onChange: { days += 1 }
        store.nowSecs += 1
        XCTAssertEqual(days, 0)
        store.nowSecs += 86_400
        XCTAssertEqual(days, 1)
        XCTAssertGreaterThan(store.startOfTodaySecs, day)
        store.nowSecs = 0
        XCTAssertEqual(store.startOfTodaySecs, 0)
    }

    // spec[verify ui.grid.assistive]
    func testOffscreenRowsKeepTheirSizeAndMountForSelectionOrAccessibility() {
        _ = NSApplication.shared
        let window = SessionRenderWindow(keyboardNavigation: { false })
        let frame = CGRect(x: 0, y: 1_000, width: 200, height: 46)
        window.update(frames: ["row": frame], clip: CGRect(x: 0, y: 0, width: 200, height: 240), changed: true)
        func height(keep: Bool = false, accessible: Bool = false) -> CGFloat {
            let slot = SessionRenderSlot(window: window, id: "row", keep: keep) {
                Text(verbatim: "Open session").frame(height: 58)
            }
            let host = NSHostingView(rootView: slot.environment(\.accessibilityEnabled, accessible))
            return host.fittingSize.height
        }
        XCTAssertEqual(height(keep: true), 58)
        XCTAssertEqual(height(accessible: true), 58)
        if !NSWorkspace.shared.isVoiceOverEnabled && !NSWorkspace.shared.isSwitchControlEnabled {
            XCTAssertEqual(height(), 46)
        }
        window.update(frames: ["row": frame], clip: frame, changed: false)
        XCTAssertEqual(height(), 58)
    }

    // spec[verify ui.grid.assistive]
    func testKeyboardNavigationKeepsAllTabTargetsEvenWhenTheViewportDidNotMove() {
        final class Setting { var enabled = false }
        let setting = Setting()
        let window = SessionRenderWindow(keyboardNavigation: { setting.enabled })
        let clip = CGRect(x: 0, y: 0, width: 200, height: 200)
        let frames = ["offscreen": CGRect(x: 0, y: 1_000, width: 200, height: 48)]
        window.update(frames: frames, clip: clip, changed: true)
        XCTAssertEqual(window.placeholder("offscreen"), 48)
        setting.enabled = true
        // The menu has two session sections. Reactivating while one section
        // is completely above the viewport must restore its tab targets too.
        window.update(frames: frames, clip: .zero, changed: false)
        XCTAssertNil(window.placeholder("offscreen"))
        window.update(frames: frames, clip: clip, changed: false)
        XCTAssertNil(window.placeholder("offscreen"))
        window.update(frames: frames, clip: clip.offsetBy(dx: 0, dy: 400), changed: false)
        XCTAssertNil(window.placeholder("offscreen"))
        setting.enabled = false
        window.update(frames: frames, clip: clip, changed: false)
        XCTAssertEqual(window.placeholder("offscreen"), 48)
    }

    func testScrollWindowKeepsNearbyRowsAndInvalidatesGeometry() {
        let window = SessionRenderWindow(keyboardNavigation: { false })
        var frames: [String: CGRect] = [:]
        for index in 0..<200 {
            frames["row-\(index)"] = CGRect(x: 0, y: index * 40, width: 200, height: 40)
        }
        let clip = CGRect(x: 0, y: 0, width: 200, height: 400)
        window.update(frames: frames, clip: clip, changed: true)
        XCTAssertNil(window.placeholder("row-0"))
        XCTAssertNil(window.placeholder("row-19"))
        XCTAssertEqual(window.placeholder("row-20"), 40)
        nonisolated(unsafe) var invalidations = 0
        withObservationTracking { _ = window.placeholder("row-20") } onChange: { invalidations += 1 }
        window.update(frames: frames, clip: clip.offsetBy(dx: 0, dy: 12), changed: false)
        XCTAssertEqual(invalidations, 0)
        window.update(frames: frames, clip: clip.offsetBy(dx: 0, dy: 800), changed: false)
        XCTAssertEqual(invalidations, 1)
        XCTAssertNil(window.placeholder("row-20"))
        XCTAssertEqual(window.placeholder("row-0"), 40)
        let bottom = clip.offsetBy(dx: 0, dy: 7_600)
        window.update(frames: frames, clip: bottom, changed: false)
        XCTAssertNil(window.placeholder("row-199"))
        frames["row-0"] = frames["row-199"]
        frames["row-199"] = CGRect(x: 0, y: 0, width: 200, height: 54)
        window.update(frames: frames, clip: bottom, changed: true)
        XCTAssertNil(window.placeholder("row-0"))
        XCTAssertEqual(window.placeholder("row-199"), 54)
        window.update(frames: [:], clip: clip, changed: true)
        XCTAssertNil(window.placeholder("row-199"))
    }

    // spec[verify session.grid.activity] spec[verify summary.pending.original]
    func testSummaryPublicationAndWithdrawalRefreshOnlyTheirRow() throws {
        let now: UInt64 = 1_799_222_400
        let tasks = SnapshotRenderer.gridTasks(count: 6, nowSecs: now)
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: tasks)
        SnapshotRenderer.installChapterExamples(in: store)
        let stable = tasks[0], changed = tasks[5]
        let rows = tasks.compactMap { store.summaries.summary($0) }
        XCTAssertTrue(store.display(changed).showingPreview)
        nonisolated(unsafe) var unaffected = 0
        nonisolated(unsafe) var changes = 0
        withObservationTracking { _ = store.display(stable) } onChange: { unaffected += 1 }
        withObservationTracking { _ = store.display(changed) } onChange: { changes += 1 }
        store.summaries.installFixture(rows.filter { $0.taskID != changed.id }, store: store)
        XCTAssertFalse(store.display(changed).showingPreview)
        XCTAssertEqual(changes, 1)
        withObservationTracking { _ = store.display(changed) } onChange: { changes += 1 }
        store.summaries.installFixture(rows, store: store)
        XCTAssertTrue(store.display(changed).showingPreview)
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(unaffected, 0)
    }

    // spec[verify ui.grid.assistive]
    func testRootMenuAnchor() throws { try exerciseMenu(scrolled: false) }

    // spec[verify ui.grid.assistive]
    func testScrolledMenuAnchor() throws { try exerciseMenu(scrolled: true) }

    private func exerciseMenu(scrolled: Bool) throws {
        _ = NSApplication.shared
        let menus = VaporOverlayCoordinator()
        let row = Color.clear.frame(width: 190, height: 42)
            .vaporContextMenu(id: "session", coordinator: menus) {
                [VaporMenuItem(id: "open", title: "Open", action: {})]
            }
        let content = ZStack(alignment: .topLeading) {
            if scrolled {
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Color.clear.frame(height: 300)
                        row
                        Color.clear.frame(height: 500)
                    }
                }
                .padding(.leading, 20).padding(.top, 32)
            } else {
                row.padding(.leading, 20).padding(.top, 32)
            }
            VaporMenuOverlayHost(coordinator: menus)
        }
        .coordinateSpace(name: "vaporPanel")
        .padding(.top, 13)
        .padding(.leading, 7)
        let host = NSHostingView(rootView: content)
        let frame = CGRect(x: 0, y: 0, width: 480, height: 320)
        host.frame = frame
        host.sizingOptions = []
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            host.layoutSubtreeIfNeeded()
        }
        func find(_ view: NSView, where matches: (NSView) -> Bool) -> NSView? {
            if matches(view) { return view }
            for child in view.subviews {
                if let found = find(child, where: matches) { return found }
            }
            return nil
        }
        settle()
        if scrolled {
            let scroll = try XCTUnwrap(find(host) { $0 is NSScrollView } as? NSScrollView)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 220))
            scroll.reflectScrolledClipView(scroll.contentView)
            settle()
        }
        let expected = CGRect(x: 20, y: scrolled ? 112 : 32, width: 190, height: 42)
        menus.keyboardContextMenuID = "session"
        settle()
        XCTAssertEqual(menus.activeMenu?.anchorRect, expected)
        XCTAssertNil(menus.keyboardContextMenuID)
        menus.dismiss()
        settle()

        let target = try XCTUnwrap(find(host) { String(describing: type(of: $0)) == "RightClickCatcherView" })
        // A click can arrive before SwiftUI delivers another geometry preference.
        if scrolled {
            let scroll = try XCTUnwrap(target.enclosingScrollView)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 244))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        let position = CGPoint(x: expected.minX + 36, y: expected.minY + 18 - (scrolled ? 24 : 0))
        let location = host.convert(CGPoint(x: position.x + 7, y: position.y + 13), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: location,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 0))
        target.rightMouseDown(with: event)
        settle()
        XCTAssertEqual(menus.activeMenu?.anchorRect, CGRect(origin: position, size: CGSize(width: 1, height: 1)))
        menus.dismiss()
        let controlClick = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: location,
            modifierFlags: [.control], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 2, clickCount: 1, pressure: 0))
        target.mouseDown(with: controlClick)
        settle()
        XCTAssertEqual(menus.activeMenu?.anchorRect, CGRect(origin: position, size: CGSize(width: 1, height: 1)))
    }
}
