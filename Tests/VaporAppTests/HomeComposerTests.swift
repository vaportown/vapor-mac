// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

@MainActor
final class HomeComposerTests: XCTestCase {
    // spec[verify compose.editor.round-trip]
    func testWritingAboveLiveWorkCanExpandAndReadWithoutLosingSelection() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let now: UInt64 = 1_765_000_000
        let store = SnapshotRenderer.makeStore(nowSecs: now,
                                               tasks: SnapshotRenderer.gridTasks(count: 8, nowSecs: now))
        store.dispatchPrompt = "Review the invitation"
        store.dispatchPrompt = ""
        store.dispatchPrompt = "Today 👋\nDo the receipts add up?"
        let writing = store.currentDraft.body
        var mounted: MainWindowModel?
        let root = SnapshotRenderer.makeMainWindow(store: store) { model, _ in mounted = model }
        let model = try XCTUnwrap(mounted)
        let size = MainWindowMetrics.defaultSize
        let frame = NSRect(origin: .zero, size: size)
        let hosting = NSHostingView(rootView: root.environment(\.accessibilityEnabled, true))
        hosting.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = hosting
        func settle() {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            hosting.layoutSubtreeIfNeeded()
        }
        func element(_ host: NSView, _ id: String) -> AnyObject? {
            var seen = Set<ObjectIdentifier>()
            @MainActor func visit(_ node: NSObject) -> NSObject? {
                guard seen.count < 512, seen.insert(ObjectIdentifier(node)).inserted else { return nil }
                if (node as AnyObject).accessibilityIdentifier?() == id { return node }
                for name in ["accessibilityChildrenInNavigationOrder", "accessibilityChildren"] {
                    let selector = NSSelectorFromString(name)
                    guard node.responds(to: selector),
                          let children = node.perform(selector)?.takeUnretainedValue() as? NSArray else { continue }
                    for case let child as NSObject in children {
                        if let found = visit(child) { return found }
                    }
                }
                return nil
            }
            host.layoutSubtreeIfNeeded()
            return visit(host)
        }

        func search(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            for child in view.subviews {
                if let field = search(in: child) { return field }
            }
            return nil
        }
        func press(_ id: String) throws {
            let target = try XCTUnwrap(element(hosting, id), id)
            XCTAssertEqual(target.accessibilityPerformPress?(), true, id)
            settle()
        }
        func capture(_ name: String) throws {
            guard let folder = ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] else { return }
            let url = URL(fileURLWithPath: folder).appendingPathComponent(name + ".png")
            let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        }

        func editors(_ v: NSView) -> [VaporComposerTextView] {
            if let editor = v as? VaporComposerTextView { return [editor] }
            return v.subviews.flatMap { editors($0) }
        }

        settle()
        try capture("writing-home")
        XCTAssertNil(element(hosting, "vapor.main.sessionTable"))
        XCTAssertNil(element(hosting, "vapor.composer.history.useDraft"))
        XCTAssertNotNil(element(hosting, "vapor.prompt.expand"))
        XCTAssertNotNil(element(hosting, "vapor.prompt.history"))
        XCTAssertEqual(editors(hosting).count, 1)
        let editor = try XCTUnwrap(editors(hosting).first)
        let selection = (writing.text as NSString).range(of: "receipts")
        editor.setSelectedRange(selection)
        let originalHeight = try XCTUnwrap(editor.enclosingScrollView).bounds.height
        try press("vapor.prompt.expand")
        XCTAssertTrue(editors(hosting).first === editor)
        XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertGreaterThan(try XCTUnwrap(editor.enclosingScrollView).bounds.height, originalHeight + 64)
        try capture("writing-expanded")
        try press("vapor.prompt.history")
        try press("vapor.composer.history.draft")
        XCTAssertEqual(store.currentDraft.body, writing)
        XCTAssertEqual(editor.selectedRange(), selection)
        let historySearch = try XCTUnwrap(search(in: hosting))
        XCTAssertTrue(window.makeFirstResponder(historySearch))
        XCTAssertNotNil(historySearch.currentEditor())
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertEqual(editor.selectedRange(), selection)
        try capture("writing-history")
        for width: CGFloat in [1440, 620, 619, 390, MainWindowMetrics.minimumSize.width, size.width] {
            let height: CGFloat = width < 620 ? MainWindowMetrics.minimumSize.height : size.height
            window.setContentSize(NSSize(width: width, height: height))
            settle()
            XCTAssertEqual(editors(hosting).count, 1, "width \(width)")
            XCTAssertTrue(editors(hosting).first === editor, "width \(width)")
            XCTAssertEqual(editor.selectedRange(), selection, "width \(width)")
            let box = try XCTUnwrap(editor.enclosingScrollView)
            let rect = box.convert(box.bounds, to: hosting)
            XCTAssertTrue(hosting.bounds.insetBy(dx: -1, dy: -1).contains(rect), "width \(width), \(rect)")
            XCTAssertGreaterThan(rect.height, 40)
            for id in ["vapor.prompt.history", "vapor.prompt.expand", "vapor.dispatch.attach", "vapor.dispatch.dictate"] {
                let item = try XCTUnwrap(element(hosting, id), id)
                let frame = try XCTUnwrap(item.accessibilityFrame?(), id)
                XCTAssertGreaterThanOrEqual(frame.width, 28, id)
                XCTAssertGreaterThanOrEqual(frame.height, 28, id)
                XCTAssertTrue(window.frame.insetBy(dx: -1, dy: -1).contains(frame), "\(id) width \(width), \(frame)")
            }
            try capture("writing-history-\(Int(width))")
        }
        try press("vapor.composer.history.useDraft")
        XCTAssertEqual(store.dispatchPrompt, "Review the invitation")
        XCTAssertEqual(store.currentDraft.previous(.unsent)?.body, writing)
        XCTAssertNil(store.lastDispatch)
        XCTAssertTrue(store.visiblePendingDispatches.isEmpty)
        try press("vapor.prompt.expand")
        XCTAssertTrue(editors(hosting).first === editor)
        XCTAssertEqual(store.dispatchPrompt, "Review the invitation")
        for width: CGFloat in [MainWindowMetrics.minimumSize.width, size.width] {
            window.setContentSize(NSSize(width: width, height: size.height))
            settle()
            for id in ["vapor.main.sessions", "vapor.grid.archive", "vapor.main.forum",
                       "vapor.main.settings", "vapor.main.newMission"] {
                XCTAssertNotNil(element(hosting, id), "\(id) at width \(width)")
            }
            model.request(.filter, store: store)
            settle()
            let field = try XCTUnwrap(search(in: hosting), "width \(width)")
            XCTAssertGreaterThan(field.bounds.width, 48)
            XCTAssertTrue(window.makeFirstResponder(field))
            let input = try XCTUnwrap(field.currentEditor() as? NSTextView)
            input.selectAll(nil)
            input.insertText("receipts", replacementRange: input.selectedRange())
            settle()
            XCTAssertEqual(model.filter, "receipts")
            XCTAssertTrue(model.drawn(store).isEmpty)
            XCTAssertTrue(window.makeFirstResponder(nil))
            model.filter = ""
            settle()
            XCTAssertEqual(store.dispatchPrompt, "Review the invitation")
            try capture("writing-filter-\(Int(width))")
        }
    }

    // spec[verify compose.editor.round-trip]
    func testNewSessionKeepsTheVisibleRecordAndItsUnsentFieldEdit() throws {
        let now: UInt64 = 1_765_000_000
        let store = SnapshotRenderer.makeStore(nowSecs: now,
                                               tasks: SnapshotRenderer.gridTasks(count: 4, nowSecs: now))
        store.dispatchPrompt = "Continue the review"
        let model = MainWindowModel(defaults: nil)
        let task = try XCTUnwrap(model.drawn(store).first)
        model.select(task.hostIdentity, store: store)
        model.fieldDrafts = [UUID()]
        let drafts = model.fieldDrafts
        let focus = store.promptFocusRequest
        model.request(.pane(.newSession), store: store)
        XCTAssertNil(model.pendingNavigation)
        XCTAssertEqual(store.promptFocusRequest, focus + 1)
        XCTAssertEqual(model.pane, .sessions)
        XCTAssertEqual(model.panelSelection, task.hostIdentity)
        model.request(.write(.expanded), store: store)
        model.request(.write(.reading(returnToExpanded: true)), store: store)
        XCTAssertTrue(model.handleEscape(store: store))
        XCTAssertEqual(model.promptLayout, .expanded)
        XCTAssertTrue(model.handleEscape(store: store))
        XCTAssertEqual(model.promptLayout, .grid)
        XCTAssertNil(model.pendingNavigation)
        XCTAssertEqual(model.fieldDrafts, drafts)
        XCTAssertEqual(model.panelSelection, task.hostIdentity)
        XCTAssertEqual(store.dispatchPrompt, "Continue the review")
        model.compactLayout = true
        model.compactShowsDetail = true
        model.request(.pane(.newSession), store: store)
        XCTAssertNotNil(model.pendingNavigation)
        XCTAssertEqual(model.fieldDrafts, drafts)
    }

    func testWritingFromAnotherPaneWaitsForFieldConfirmationAndRestoresThePreviousSize() throws {
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [])
        let model = MainWindowModel(defaults: nil)
        model.fieldDrafts = [UUID()]
        model.request(.write(.expanded), store: store)
        XCTAssertEqual(model.promptLayout, .grid)
        let request = try XCTUnwrap(model.pendingNavigation)
        model.fieldDrafts = [UUID()]
        model.leaveMission(request, store: store)
        XCTAssertEqual(model.promptLayout, .grid)
        model.request(.write(.expanded), store: store)
        model.leaveMission(try XCTUnwrap(model.pendingNavigation), store: store)
        model.fieldDrafts = []
        XCTAssertEqual(model.promptLayout, .expanded)
        model.request(.write(.reading(returnToExpanded: true)), store: store)
        XCTAssertTrue(model.handleEscape(store: store))
        XCTAssertEqual(model.promptLayout, .expanded)
        XCTAssertTrue(model.handleEscape(store: store))
        XCTAssertEqual(model.promptLayout, .grid)
        model.request(.write(.reading(returnToExpanded: false)), store: store)
        model.request(.filter, store: store)
        XCTAssertEqual(model.promptLayout, .grid)
    }

    // spec[verify ui.focus.prompt]
    func testClickingEmptySpaceBelowScrollDocumentFocusesPrompt() throws {
        _ = NSApplication.shared
        VaporFonts.register()

        func firstScrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let found = firstScrollView(in: child) { return found }
            }
            return nil
        }

        func click(_ scrollView: NSScrollView, contentY: CGFloat, in window: NSWindow) throws {
            let point = scrollView.contentView.convert(NSPoint(x: 20, y: contentY), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            let target = try XCTUnwrap(window.contentView?.hitTest(point))
            target.mouseDown(with: event)
        }

        // 1. VaporSmoothScrollView invokes onEmptyClick only for clicks strictly below documentView,
        // ignores inside-document clicks (including while scrolled), and respects .disabled(true).
        let emptyClicks = ClickCounter()
        @MainActor func makeScrollRoot(disabled: Bool) -> some View {
            VaporSmoothScrollView(onEmptyClick: { emptyClicks.count += 1 }) {
                Text("Row").frame(height: 30)
            }
            .disabled(disabled)
        }
        let scrollHost = NSHostingView(rootView: makeScrollRoot(disabled: false))
        let scrollWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 320),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        scrollWindow.isReleasedWhenClosed = false
        defer { scrollWindow.close() }
        scrollHost.frame = scrollWindow.contentLayoutRect
        scrollWindow.contentView = scrollHost
        scrollHost.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        scrollHost.layoutSubtreeIfNeeded()
        let scrollView = try XCTUnwrap(firstScrollView(in: scrollHost))
        let docHeight = try XCTUnwrap(scrollView.documentView?.frame.height)
        XCTAssertLessThan(docHeight, 100)
        try click(scrollView, contentY: 10, in: scrollWindow)
        XCTAssertEqual(emptyClicks.count, 0, "Clicking inside the document must not trigger onEmptyClick")
        try click(scrollView, contentY: docHeight + 40, in: scrollWindow)
        XCTAssertEqual(emptyClicks.count, 1, "Clicking below the document must trigger onEmptyClick")
        scrollHost.rootView = makeScrollRoot(disabled: true)
        scrollHost.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        try click(scrollView, contentY: docHeight + 40, in: scrollWindow)
        XCTAssertEqual(emptyClicks.count, 1, "Disabled scroll view must ignore empty clicks")

        // Scrolled tall document: clicking inside visible scrolled rows must not trigger onEmptyClick.
        let scrolledClicks = ClickCounter()
        let tallHost = NSHostingView(rootView: VaporSmoothScrollView(onEmptyClick: { scrolledClicks.count += 1 }) {
            VStack(spacing: 0) {
                ForEach(0..<30, id: \.self) { index in
                    Text("Row \(index)").frame(height: 24)
                }
            }
        })
        let tallWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        tallWindow.isReleasedWhenClosed = false
        defer { tallWindow.close() }
        tallHost.frame = tallWindow.contentLayoutRect
        tallWindow.contentView = tallHost
        tallHost.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        tallHost.layoutSubtreeIfNeeded()
        let tallScroll = try XCTUnwrap(firstScrollView(in: tallHost))
        tallScroll.contentView.scroll(to: NSPoint(x: 0, y: 120))
        tallScroll.reflectScrolledClipView(tallScroll.contentView)
        try click(tallScroll, contentY: 200, in: tallWindow)
        XCTAssertEqual(scrolledClicks.count, 0, "Clicking inside a scrolled document must not trigger onEmptyClick")

        // 2. Desktop window: clicking below a short session grid requests prompt focus;
        // pendingNavigation blocks empty clicks; filtering focuses filter only on .sessions.
        let now: UInt64 = 1_765_000_000
        let store = SnapshotRenderer.makeStore(
            nowSecs: now,
            tasks: SnapshotRenderer.gridTasks(count: 1, nowSecs: now)
        )
        var mounted: MainWindowModel?
        let root = SnapshotRenderer.makeMainWindow(store: store) { model, _ in mounted = model }
        let model = try XCTUnwrap(mounted)
        let frame = NSRect(origin: .zero, size: NSSize(width: 960, height: 760))
        let hosting = NSHostingView(rootView: root)
        hosting.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = hosting
        func settle(_ host: NSView) {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
        }
        settle(hosting)
        let gridScroll = try XCTUnwrap(
            scrollViews(in: hosting).first {
                guard let doc = $0.documentView else { return false }
                return $0.contentView.bounds.height > doc.frame.height + 40
            },
            "Expected a scroll view with empty space below its document"
        )
        let before = store.promptFocusRequest
        let gridDocHeight = try XCTUnwrap(gridScroll.documentView?.frame.height)
        try click(gridScroll, contentY: gridDocHeight + 30, in: window)
        XCTAssertEqual(store.promptFocusRequest, before + 1)

        // With an active filter on .sessions, clicking empty space focuses the filter.
        model.filter = "smoke"
        settle(hosting)
        let filterDocHeight = try XCTUnwrap(gridScroll.documentView?.frame.height)
        XCTAssertGreaterThan(gridScroll.contentView.bounds.height, filterDocHeight + 20)
        let filterBefore = model.filterFocusRequest
        let promptBeforeFilter = store.promptFocusRequest
        try click(gridScroll, contentY: filterDocHeight + 20, in: window)
        XCTAssertNotNil(model.filterFocusRequest)
        XCTAssertNotEqual(model.filterFocusRequest, filterBefore)
        XCTAssertEqual(store.promptFocusRequest, promptBeforeFilter)
        settle(hosting)

        // While another pane (Settings) is open in split view with a filter, clicking empty
        // space in the sidebar must not navigate away from Settings or open pendingNavigation.
        model.request(.settings(.general), store: store)
        settle(hosting)
        XCTAssertEqual(model.pane, .settings)
        let settingsDocHeight = try XCTUnwrap(gridScroll.documentView?.frame.height)
        XCTAssertGreaterThan(gridScroll.contentView.bounds.height, settingsDocHeight + 20)
        let filterOnSettings = model.filterFocusRequest
        try click(gridScroll, contentY: settingsDocHeight + 20, in: window)
        XCTAssertEqual(model.pane, .settings)
        XCTAssertEqual(model.filterFocusRequest, filterOnSettings)
        XCTAssertNil(model.pendingNavigation)

        // While pendingNavigation confirmation is visible, empty clicks must not focus the prompt.
        model.filter = ""
        model.request(.pane(.sessions), store: store)
        model.fieldDrafts = [UUID()]
        model.request(.settings(.general), store: store)
        settle(hosting)
        XCTAssertNotNil(model.pendingNavigation)
        let blockedDocHeight = try XCTUnwrap(gridScroll.documentView?.frame.height)
        XCTAssertGreaterThan(gridScroll.contentView.bounds.height, blockedDocHeight + 20)
        let promptWhileBlocked = store.promptFocusRequest
        try click(gridScroll, contentY: blockedDocHeight + 20, in: window)
        XCTAssertEqual(store.promptFocusRequest, promptWhileBlocked)

        // 3. Menu bar panel: clicking below a short MenuHome document requests prompt focus,
        // unless a root overlay menu or inline add-harness form is open.
        let menuStore = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        let menus = VaporOverlayCoordinator()
        let menuRoot = PoolView(
            store: menuStore,
            keepAwake: KeepAwakeController(defaults: nil),
            overlayCoordinator: menus
        ).environment(menus)
        let menuFrame = NSRect(origin: .zero, size: NSSize(width: 420, height: 860))
        let menuHost = NSHostingView(rootView: menuRoot)
        menuHost.frame = menuFrame
        let menuWindow = NSWindow(contentRect: menuFrame, styleMask: [.borderless], backing: .buffered, defer: false)
        menuWindow.isReleasedWhenClosed = false
        defer { menuWindow.close() }
        menuWindow.contentView = menuHost
        settle(menuHost)
        let menuScroll = try XCTUnwrap(
            scrollViews(in: menuHost).first {
                guard let doc = $0.documentView else { return false }
                return $0.contentView.bounds.height > doc.frame.height + 40
            },
            "Expected menu bar scroll view with empty space below its document"
        )
        let menuDocHeight = try XCTUnwrap(menuScroll.documentView?.frame.height)
        let menuBefore = menuStore.promptFocusRequest
        try click(menuScroll, contentY: menuDocHeight + 30, in: menuWindow)
        XCTAssertEqual(menuStore.promptFocusRequest, menuBefore + 1)

        // Open overlay menu blocks empty-space prompt focus.
        menus.open(
            id: "test-menu",
            anchorRect: CGRect(x: 20, y: 20, width: 80, height: 24),
            minWidth: 120,
            maxWidth: 200,
            alignment: .leading,
            items: [VaporMenuItem(id: "one", title: "One") {}]
        )
        settle(menuHost)
        XCTAssertTrue(menus.isMenuOpen)
        let menuWhileOpen = menuStore.promptFocusRequest
        try click(menuScroll, contentY: menuDocHeight + 30, in: menuWindow)
        XCTAssertEqual(menuStore.promptFocusRequest, menuWhileOpen)
        menus.dismiss()

        // Expanded inline add-harness form blocks empty-space prompt focus even below the expanded card.
        menuStore.isInlineAddExpanded = true
        settle(menuHost)
        let expandedDocHeight = try XCTUnwrap(menuScroll.documentView?.frame.height)
        XCTAssertGreaterThan(menuScroll.contentView.bounds.height, expandedDocHeight + 20)
        let menuWhileAdd = menuStore.promptFocusRequest
        try click(menuScroll, contentY: expandedDocHeight + 20, in: menuWindow)
        XCTAssertEqual(menuStore.promptFocusRequest, menuWhileAdd)
    }

    @MainActor
    private final class ClickCounter {
        var count = 0
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let scroll = view as? NSScrollView { found.append(scroll) }
        for child in view.subviews { found.append(contentsOf: scrollViews(in: child)) }
        return found
    }
}
