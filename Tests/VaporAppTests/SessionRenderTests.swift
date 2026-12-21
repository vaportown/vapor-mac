// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers
import XCTest
import VaporMacCore
@testable import VaporUI
@testable import VaporApp

// A hidden test window supplies the same viewport signal as the display
// runner. It never needs focus, a daemon connection, or a high-refresh panel.
@MainActor
private final class SessionMeasurementWindow: NSWindow {
    override var occlusionState: NSWindow.OcclusionState { [.visible] }
}

@MainActor
private final class GridDragFixture: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingDestinationWindow: NSWindow?
    var draggingLocation: NSPoint
    let draggingSourceOperationMask = NSDragOperation.every
    let draggingSequenceNumber: Int
    var draggedImageLocation: NSPoint { draggingLocation }
    nonisolated var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override nonisolated func namesOfPromisedFilesDropped(atDestination url: URL) -> [String]? { nil }

    private init(_ window: NSWindow, at location: NSPoint, serial: Int) {
        draggingDestinationWindow = window
        draggingLocation = location
        draggingSequenceNumber = serial
        super.init()
    }

    convenience init(_ window: NSWindow, at location: NSPoint, source: MissionGridDrag, serial: Int) throws {
        self.init(window, at: location, serial: serial)
        let type = NSPasteboard.PasteboardType(MissionGridDrag.contentType.identifier)
        let data = try JSONEncoder().encode(source)
        XCTAssertTrue(draggingPasteboard.setData(data, forType: type))
    }

    convenience init(_ window: NSWindow, at location: NSPoint, source: String, serial: Int) {
        self.init(window, at: location, serial: serial)
        XCTAssertTrue(draggingPasteboard.setString(source, forType: .string))
    }

    func receiver(in view: NSView) -> NSView? {
        guard view.bounds.contains(view.convert(draggingLocation, from: nil)) else { return nil }
        for child in view.subviews {
            if let target = receiver(in: child) { return target }
        }
        return view.registeredDraggedTypes.isEmpty ? nil : view
    }

    func release(on target: NSView) -> Bool {
        _ = target.draggingUpdated(self)
        guard target.prepareForDragOperation(self), target.performDragOperation(self) else { return false }
        target.concludeDragOperation(self)
        return true
    }

    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        var stop = ObjCBool(false)
        for (index, item) in (draggingPasteboard.pasteboardItems ?? []).enumerated() {
            block(NSDraggingItem(pasteboardWriter: item), index, &stop)
            if stop.boolValue { break }
        }
    }
}

@MainActor
final class SessionRenderTests: XCTestCase {
#if DEBUG
    // spec[verify session.grid.layout]
    func testSessionHeadlinesLeaveThePromptAlone() async throws {
        await checkHeadlineUpdates(size: MainWindowMetrics.compactPreviewSize, showsStatus: false)
    }

    // spec[verify session.grid.layout]
    func testSessionHeadlinesLeaveHarnessStatusAlone() async throws {
        await checkHeadlineUpdates(size: CGSize(width: 1200, height: 780), showsStatus: true)
    }

    private func checkHeadlineUpdates(size: CGSize, showsStatus: Bool) async {
        _ = NSApplication.shared
        let now: UInt64 = 1_799_222_400
        func row(_ headline: String) -> TaskRecord {
            TaskRecord(id: "fixture", prompt: "Build", title: "Build", provider: .codex, cwd: "/w", project: "p",
                       rexSession: "fixture", state: .working, headline: headline, createdAtSecs: now, updatedAtSecs: now)
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [row("Starting")])
        let host = NSHostingView(rootView: SnapshotRenderer.makeMainWindow(store: store))
        host.sizingOptions = []
        let frame = CGRect(origin: .zero, size: size)
        let window = SessionMeasurementWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func settle() async {
            for _ in 0..<12 {
                host.layoutSubtreeIfNeeded()
                await Task.yield()
            }
        }
        await settle()
        let measurement = SessionGridMeasurement()
        let previous = SessionGridMeasurement.active
        SessionGridMeasurement.active = measurement
        defer { SessionGridMeasurement.active = previous }
        measurement.lastEdited = store.state.tasks[0].hostIdentity
        for word in ["Reading", "Editing", "Compiling"] {
            store.state.tasks[0] = row(word)
            await settle()
        }
        XCTAssertGreaterThanOrEqual(measurement.lastEditedBodies, 3)
        XCTAssertEqual(measurement.composerBodies, 0)
        XCTAssertEqual(measurement.harnessStatusBodies, 0)
        if showsStatus {
            guard store.state.accounts.count > 1 else { return XCTFail("Keep the setup state unchanged") }
            store.state.accounts.removeLast()
            await settle()
            XCTAssertGreaterThan(measurement.harnessStatusBodies, 0)
        }
        store.dispatchPrompt = "Keep this draft"
        await settle()
        XCTAssertGreaterThan(measurement.composerBodies, 0)
        let count = measurement.composerBodies
        store.state.connection = .connecting
        await settle()
        XCTAssertGreaterThan(measurement.composerBodies, count)
        XCTAssertFalse(DispatchBar.canDispatch(store))
        XCTAssertEqual(store.dispatchPrompt, "Keep this draft")
    }

    // spec[verify session.grid.layout]
    func testRecycledAvatarRepaintsTheNewIdentityAndStatusWithoutRemounting() async throws {
        _ = NSApplication.shared
        let now: UInt64 = 1_799_222_400
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        let model = MainWindowModel(defaults: nil)
        let overlay = VaporOverlayCoordinator()
        let measurement = SessionGridMeasurement()
        let previous = SessionGridMeasurement.active
        SessionGridMeasurement.active = measurement
        defer { SessionGridMeasurement.active = previous }
        func task(_ id: String, _ state: TaskState) -> TaskRecord {
            TaskRecord(id: id, prompt: "Build", title: "Build", provider: .codex, cwd: "/w", project: "p",
                       rexSession: "fixture", state: state, headline: "", createdAtSecs: now, updatedAtSecs: now)
        }
        func row(_ id: String, _ state: TaskState, slots: VaporSessionSlotProjection = .init()) -> some View {
            RecycledCell(store: store, model: model, overlay: overlay, input: .init(task: task(id, state)))
                .environment(\.vaporSessionSlotProjection, slots)
        }
        let host = NSHostingView(rootView: row("café", .working))
        host.sizingOptions = []
        let frame = CGRect(x: 0, y: 0, width: 320, height: 54)
        let window = SessionMeasurementWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func icon() async throws -> Data {
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            }
            // Crop to the leading icon so title and detail changes cannot satisfy the check.
            let bounds = CGRect(x: 8, y: 0, width: 23, height: 54)
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: bounds))
            host.cacheDisplay(in: bounds, to: image)
            return try XCTUnwrap(image.representation(using: .png, properties: [:]))
        }
        let first = try await icon()
        let repeated = try await icon()
        XCTAssertEqual(first, repeated)
        host.rootView = row("cafe\u{301}", .working)
        let second = try await icon()
        XCTAssertNotEqual(first, second, "Two distinct UTF-8 IDs can compare equal in Swift")
        host.rootView = row("cafe\u{301}", .idle)
        let ready = try await icon()
        XCTAssertNotEqual(second, ready)
        XCTAssertEqual(measurement.avatarMounts, 1)

        let custom = task("custom", .idle)
        let projection = await VaporSessionSlotProjection.resolve(
            tasks: [custom], hostId: nil, remote: false, runtime: VaporAppCoreBridge()
        ) { _, _, _ in
            ["custom": [VaporSlotId.sessionRowLeadingVisual.rawValue: .object([
                "kind": .string("icon_tile"), "fallback_glyph": .string("*"), "accent_hex": .string("#ff1133")
            ])]]
        }
        guard case .iconTile = projection.node(.sessionRowLeadingVisual, task: custom) else {
            return XCTFail("Expected a custom tile")
        }
        host.rootView = row("custom", .idle, slots: projection)
        let tile = try await icon()
        XCTAssertNotEqual(ready, tile)
        XCTAssertEqual(measurement.avatarMounts, 1)
        host.rootView = row("other", .idle, slots: projection)
        let replacement = try await icon()
        XCTAssertNotEqual(tile, replacement)
        XCTAssertEqual(measurement.avatarMounts, 2)
    }

    private struct RecycledCell: View {
        @Namespace private var space
        let store: PoolStore
        let model: MainWindowModel
        let overlay: VaporOverlayCoordinator
        // Use the grid's byte-exact input before SwiftUI compares the parent and can skip its body.
        let input: SessionCell.Input
        var body: some View {
            SessionCell(input: input, identity: input.task.hostIdentity, store: store, model: model,
                        overlayCoordinator: overlay, section: .sessions, edges: nil, density: .list,
                        cellSpace: space, accounts: [], leases: [], relay: false, hostName: nil, pooled: true,
                        isSelected: model.pane == .sessions && model.selection == input.task.hostIdentity)
        }
    }
#endif

    private func gridButtons(in host: NSView) -> [String: NSObject] {
        var result: [String: NSObject] = [:]
        let children = NSSelectorFromString("accessibilityChildren")
        func visit(_ node: NSObject, depth: Int) {
            guard depth < 32 else { return }
            if let id = (node as AnyObject).accessibilityIdentifier?(),
               id.hasPrefix("vapor.grid.cell.") || id.hasPrefix("vapor.grid.mission.") {
                result[id] = node
                return
            }
            guard node.responds(to: children),
                  let items = node.perform(children)?.takeUnretainedValue() as? NSArray else { return }
            for case let child as NSObject in items { visit(child, depth: depth + 1) }
        }
        visit(host, depth: 0)
        return result
    }

    // spec[verify mission.grid.section] spec[verify session.grid.layout] spec[verify ui.grid.assistive]
    func testMixedGridAlignsBothSectionsAndRevealsTheSelectedSession() async throws {
        let app = NSApplication.shared
        _ = app.setActivationPolicy(.prohibited)
        XCTAssertEqual(app.activationPolicy(), .prohibited)
        let now: UInt64 = 1_799_222_400
        // Seven managers appear in the Mission cards. Exercise recycling
        // with more than a full page of independent sessions below them.
        let tasks = SnapshotRenderer.gridTasks(count: 40, nowSecs: now).filter { $0.state != .exited }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        store.state.hosts = [HostSummary(hostId: "desk", name: "Desk", online: true, lastSeenSecs: now,
                                         projectCount: 1, activeTasks: tasks.count)]
        let model = MainWindowModel(defaults: nil)
        // The standard zoom uses equal Mission and session columns. The
        // automatic map can fit more sessions in a row than Missions.
        model.density = .standard
        let page = try missionPage("desk", ids: tasks.prefix(7).map(\.id), running: true)
        await model.missionGrid.load(MissionGridScope(store)) { _, _ in page }
        let missions = model.missionGrid.rows
        let sessions = model.layout(store).sessions
        guard missions.count == 7, sessions.count > SessionGrid.recentPage else {
            return XCTFail("Expected two sections with a partial Mission row and recycled sessions.")
        }
        let managing = Set(missions.compactMap(\.activeRunId))
        XCTAssertEqual(managing.count, missions.count)
        XCTAssertTrue(managing.isDisjoint(with: sessions.map(\.id)))
        let last = try XCTUnwrap(sessions.last)
        let grid = SessionGridView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator())
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: grid)
        host.sizingOptions = []
        let frame = CGRect(x: 0, y: 0, width: 390, height: 440)
        let window = SessionMeasurementWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func viewport(_ view: NSView) -> VaporOverlayScrollView? {
            if let scroll = view as? VaporOverlayScrollView { return scroll }
            for child in view.subviews {
                if let scroll = viewport(child) { return scroll }
            }
            return nil
        }
        func layout() async {
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
        }
        func dropTargets(_ view: NSView) -> Int {
            view.subviews.reduce(view.registeredDraggedTypes.isEmpty ? 0 : 1) { $0 + dropTargets($1) }
        }
        func capture(_ step: String) throws {
            guard let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"] else { return }
            XCTAssertFalse(window.isVisible)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let file = URL(fileURLWithPath: folder).appendingPathComponent("mission-drop-\(step).png")
            try SnapshotRenderer.writePNG(host, to: file, size: host.bounds.size)
        }
        let missionIDs = missions.map { "vapor.grid.mission." + $0.host + "." + $0.id }
        let sessionIDs = sessions.map { "vapor.grid.cell." + $0.hostIdentity }
        let targetID = try XCTUnwrap(sessionIDs.last)
        for (width, columns) in [(CGFloat(390), 1), (CGFloat(880), 3)] {
            model.compactLayout = columns == 1
            window.setContentSize(CGSize(width: width, height: frame.height))
            await layout()
            XCTAssertEqual(model.gridColumns, columns)
            let scroll = try XCTUnwrap(viewport(host))
            let clip = scroll.contentView
            let document = try XCTUnwrap(scroll.documentView)
            XCTAssertEqual(dropTargets(document), 3, "One destination for Missions, one for sessions, and one for the session header")
            let height = document.frame.height
            let bar = try XCTUnwrap(scroll.verticalScroller as? VaporOverlayScroller)
            XCTAssertEqual(bar.convert(bar.rect(for: .knob), to: host).maxX, host.bounds.maxX, accuracy: 0.5)
            let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
            let gap = CGFloat(GridDensity.gap)
            func checkRows(_ ids: [String], in buttons: [String: NSObject]) throws {
                func cell(_ index: Int) throws -> CGRect {
                    let node = try XCTUnwrap(buttons[ids[index]], "\(ids[index]) at \(width) in \(buttons.count) controls")
                    return try XCTUnwrap((node as AnyObject).accessibilityFrame?())
                }
                let start = try cell(0), end = try cell(columns - 1), next = try cell(columns)
                XCTAssertEqual(start.minX - bounds.minX, 12, accuracy: 1)
                XCTAssertEqual(bounds.maxX - end.maxX, 12, accuracy: 1)
                XCTAssertEqual(start.height, CGFloat((model.compactLayout ? GridDensity.list : model.density).cellHeight), accuracy: 1)
                XCTAssertEqual(start.minY - next.maxY, gap, accuracy: 1, ids[0])
                if columns > 1 { XCTAssertEqual(try cell(1).minX - start.maxX, gap, accuracy: 1, ids[0]) }
            }
            let top = gridButtons(in: host)
            try checkRows(missionIDs, in: top)
            try capture(columns == 1 ? "narrow" : "wide")
            let target = try XCTUnwrap(top[targetID])
            XCTAssertEqual((target as AnyObject).accessibilityPerformPress?(), true)
            await layout()
            XCTAssertEqual(model.selection, last.hostIdentity)
            XCTAssertGreaterThan(clip.bounds.minY, 0)
            let bottom = gridButtons(in: host)
            // Start two rows before the final, possibly incomplete row.
            let index = (sessionIDs.count - 1) / columns * columns - 2 * columns
            try checkRows(Array(sessionIDs[index...]), in: bottom)
            let selected = try XCTUnwrap(bottom[targetID])
            let rect = try XCTUnwrap((selected as AnyObject).accessibilityFrame?())
            XCTAssertTrue(bounds.insetBy(dx: -1, dy: -1).contains(rect))
            XCTAssertEqual(document.frame.height, height, accuracy: 1)
            clip.scroll(to: .zero)
            scroll.reflectScrolledClipView(clip)
            await layout()
            XCTAssertEqual(clip.bounds.minY, 0, accuracy: 1)
            let button = try XCTUnwrap(gridButtons(in: host)[missionIDs[0]])
            XCTAssertEqual((button as AnyObject).accessibilityPerformPress?(), true)
            XCTAssertEqual(model.pane, .mission(missions[0].gridKey))
            XCTAssertNil(model.selection)
            XCTAssertTrue(model.handleEscape(store: store))
        }
        let index = try XCTUnwrap(tasks.firstIndex(where: \.needsYou))
        let linked = try XCTUnwrap(missions.firstIndex { $0.activeRunId == tasks[index].id })
        func needsYou() throws -> Bool {
            let cell = try XCTUnwrap(gridButtons(in: host)[missionIDs[linked]])
            let label = try XCTUnwrap((cell as AnyObject).accessibilityLabel?())
            return label.contains("Needs you")
        }
        // A matching run ID from a different Mac must not supply this Mission's status.
        XCTAssertTrue(try needsYou())
        store.state.tasks[index].hostId = "other"
        await layout()
        XCTAssertFalse(try needsYou())
        store.state.tasks[index] = tasks[index]
        await layout()
        XCTAssertTrue(try needsYou())

        // Removing the hovered Mission cannot move the source onto the card that takes its place.
        // A fresh drag to the same point can target that card.
        let section = model.missionGrid
        let replacement = try missionPage("desk", ids: missions.dropFirst().map(\.id), running: true)
        let node = try XCTUnwrap(gridButtons(in: host)[missionIDs[0]])
        let rect = window.convertFromScreen(try XCTUnwrap((node as AnyObject).accessibilityFrame?()))
        let point = CGPoint(x: rect.midX, y: rect.midY)
        for attempt in 1...2 {
            let source = MissionGridDrag(window: section.dragScope, subject: missions[attempt == 1 ? 3 : 2].gridKey.subject)
            let drag = try GridDragFixture(window, at: point, source: source, serial: attempt)
            defer { drag.draggingPasteboard.releaseGlobally() }
            let target = try XCTUnwrap(drag.receiver(in: host))
            XCTAssertFalse(target.draggingEntered(drag).isEmpty)
            await layout()
            if attempt == 1 {
                await section.load(MissionGridScope(store)) { _, _ in replacement }
                await layout()
                XCTAssertEqual(section.rows.first?.id, missions[1].id)
            }
            XCTAssertEqual(drag.release(on: target), attempt == 2)
            // Layout passes do not wait for AppKit to decode the transfer.
            if attempt == 2 {
                let deadline = ContinuousClock.now + .seconds(5)
                while section.rows.first?.id == missions[1].id, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            XCTAssertEqual(section.rows.first?.id, missions[attempt].id)
            await layout()
            try capture(attempt == 1 ? "removed" : "moved")
        }
        XCTAssertEqual(section.rows.map(\.id), [missions[2].id, missions[1].id] + missions.dropFirst(3).map(\.id))

        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(store.allowConnections)
    }

    // spec[verify session.grid.layout]
    func testGridFillsEachRowAcrossDensityAndWidthChanges() async throws {
        _ = NSApplication.shared
        let now: UInt64 = 1_799_222_400
        let tasks = (0..<32).map { index in
            TaskRecord(id: "row-\(index)", prompt: "Sample", title: "Verify \(index)", provider: .codex, cwd: "/w",
                       project: "p", rexSession: "", state: .working, headline: "", createdAtSecs: now - 100,
                       updatedAtSecs: now - UInt64(index))
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        let pending = PendingDispatch(id: "queued", prompt: "Review", composerText: "Review", project: nil,
                                      provider: nil, hostId: nil, connection: store.connectionMode.connectionKey,
                                      createdAtSecs: now, phase: .failed("The Mac was busy.", .refused))
        store.pendingDispatches.enqueue(pending)
        let model = MainWindowModel(defaults: nil)
        let grid = SessionGridView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator())
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: grid)
        host.sizingOptions = []
        let frame = CGRect(x: 0, y: 0, width: 1280, height: 480)
        let window = SessionMeasurementWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        let rows = model.layout(store).sessions
#if DEBUG
        let measurement = SessionGridMeasurement()
        let previous = SessionGridMeasurement.active
        SessionGridMeasurement.active = measurement
        defer { SessionGridMeasurement.active = previous }
#endif
        let samples: [(CGFloat, GridDensity, Int)] = [
            (1280, .standard, 4), (1280, .compact, 5), (1280, .large, 3),
            (641, .standard, 2), (592, .standard, 2), (591, .standard, 1), (303, .standard, 1),
            (376, .large, 1), (296, .large, 1), (390, .large, 1), (390, .list, 1)
        ]
        for (width, density, columns) in samples {
            model.density = density
            window.setContentSize(CGSize(width: width, height: frame.height))
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            let buttons = gridButtons(in: host)
            func cell(_ index: Int) throws -> CGRect {
                let node = try XCTUnwrap(buttons["vapor.grid.cell." + rows[index].hostIdentity])
                return try XCTUnwrap((node as AnyObject).accessibilityFrame?())
            }
            let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
            // A queued prompt starts the fixed row. The next row reuses cells.
            let start = try cell(columns - 1)
            let end = try cell(2 * columns - 2)
#if DEBUG
            let frames = measurement.summaryFrames
            XCTAssertEqual(Set(frames.keys), Set(rows.map(\.hostIdentity)))
            let first = try XCTUnwrap(frames[rows[0].hostIdentity])
            let nextRow = try XCTUnwrap(frames[rows[columns - 1].hostIdentity])
            XCTAssertEqual(first.minX - nextRow.minX, try cell(0).minX - start.minX, accuracy: 1)
            XCTAssertEqual(nextRow.minY - first.minY, try cell(0).maxY - start.maxY, accuracy: 1)
#endif
            XCTAssertEqual(model.gridColumns, columns)
            XCTAssertEqual(start.minX - bounds.minX, 12, accuracy: 1)
            XCTAssertEqual(bounds.maxX - end.maxX, 12, accuracy: 1, "\(density) at \(width) pt")
            XCTAssertEqual(end.width, start.width, accuracy: 1)
            let expected = density == .large && width == 376 ? GridDensity.standard : density.effective(width: width - 24)
            XCTAssertEqual(start.height, CGFloat(expected.cellHeight), accuracy: 1)
            XCTAssertEqual(model.zoomDensity, expected)
            if width == 376 || width == 296 {
                model.zoom(1)
                XCTAssertEqual(model.chosenDensity, .large)
            }
            if columns > 1 {
                XCTAssertEqual(try cell(columns - 2).maxX, end.maxX, accuracy: 1)
                XCTAssertEqual(try cell(columns).minX - start.maxX, CGFloat(GridDensity.gap), accuracy: 1)
            }
        }
    }

#if DEBUG
    // spec[verify session.grid.layout] spec[verify session.archive.list]
    func testFirstPageKeepsVisibleCardsWhenClosedSessionsAppend() async throws {
        _ = NSApplication.shared
        let now: UInt64 = 1_799_222_400
        let page = SessionGrid.recentPage
        let tasks = (0..<(2 * page)).map { index in
            TaskRecord(id: "done-\(index)", prompt: "Review", title: "Review \(index)", provider: .codex, cwd: "/w",
                       project: "p", rexSession: "", state: .exited, headline: "", createdAtSecs: now - 100,
                       updatedAtSecs: now - UInt64(index))
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        for archived in [false, true] {
            if archived { for task in tasks { store.marks.archive(task) } }
            let model = MainWindowModel(defaults: nil)
            model.showsArchive = archived
            model.chooseDensity(.list)
            let measurement = SessionGridMeasurement()
            let previous = SessionGridMeasurement.active
            SessionGridMeasurement.active = measurement
            defer { SessionGridMeasurement.active = previous }
            let view = SessionGridView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator())
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            let frame = CGRect(x: 0, y: 0, width: 390, height: 562)
            let window = SessionMeasurementWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            func settle() async {
                for _ in 0..<8 {
                    host.layoutSubtreeIfNeeded()
                    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
                }
            }
            await settle()
            let first = try XCTUnwrap(model.walkOrder(store).first)
            let original = try XCTUnwrap(measurement.summaryFrames[first])
            XCTAssertEqual(measurement.summaryFrames.count, page)
            XCTAssertGreaterThan(measurement.placements, 0, "Start in the same grid that will hold the next page")
            let mounts = measurement.avatarMounts
            XCTAssertGreaterThan(mounts, 0)
            if archived {
                model.archiveShown += page
            } else {
                model.recentShown += page
            }
            await settle()
            XCTAssertEqual(measurement.summaryFrames.count, tasks.count)
            XCTAssertEqual(measurement.summaryFrames[first], original)
            XCTAssertEqual(measurement.avatarMounts, mounts, "Appending below the clip must preserve the mounted cells")
            XCTAssertFalse(window.isVisible)
        }
    }
#endif

    // spec[verify ui.grid.assistive]
    func testExplicitRepeatRevealFindsTheSameRowAfterScrollingAway() async throws {
        try await checkReveal(active: 100, recent: 0)
    }

    // spec[verify session.grid.layout] spec[verify ui.grid.assistive]
    func testScrollingPastFixedSessionsKeepsTheVisibleSummaryFrames() async throws {
        try await checkReveal(active: 10, recent: SessionGrid.recentPage)
    }

    private func checkReveal(active: Int, recent: Int) async throws {
        _ = NSApplication.shared
        let now: UInt64 = 1_799_222_400
        func task(_ index: Int, headline: String = "") -> TaskRecord {
            TaskRecord(id: "row-\(index)", prompt: "Sample", title: "Verify \(index)", provider: .codex, cwd: "/w",
                       project: "p", rexSession: "", state: index < active ? .working : .exited, headline: headline,
                       createdAtSecs: now - 100, updatedAtSecs: now - UInt64(index))
        }
        let tasks = (0..<(active + recent)).map { task($0) }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        let model = MainWindowModel(defaults: nil)
        model.compactLayout = true
        model.chooseDensity(.list)
#if DEBUG
        let measurement = SessionGridMeasurement()
        let previous = SessionGridMeasurement.active
        SessionGridMeasurement.active = measurement
        defer { SessionGridMeasurement.active = previous }
#endif
        let content = SessionGridView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator())
        let host = NSHostingView(rootView: content)
        let frame = CGRect(x: 0, y: 0, width: 390, height: 642)
        host.sizingOptions = []
        host.frame = frame
        let window = SessionMeasurementWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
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
        let list = model.layout(store)
        let id = try XCTUnwrap(recent == 0 ? list.sessions.dropFirst(68).first : list.recent.last).hostIdentity
        let scroll = try XCTUnwrap(scrollView(host))
        let clip = scroll.contentView
#if DEBUG
        let placements = measurement.placements
        if recent == 0 { XCTAssertGreaterThan(placements, 0) }
        let frames = measurement.summaryFrames
        XCTAssertEqual(Set(frames.keys), Set(tasks.map(\.hostIdentity)))
        let original = measurement.mappedFrames
        measurement.lastEdited = tasks[0].hostIdentity
        store.state.tasks[0] = task(0, headline: "An update while reading the grid")
        await layout()
        XCTAssertGreaterThan(measurement.lastEditedBodies, 0)
        XCTAssertEqual(measurement.placements, placements, "A headline edit must leave the mounted cells in place")
        XCTAssertEqual(measurement.mappedFrames, original)
#endif
        model.select(id, store: store, reveal: true)
        await layout()
        let initial = clip.bounds.minY
        XCTAssertGreaterThan(initial, 0)
#if DEBUG
        let measured = measurement.mappedFrames
        XCTAssertGreaterThanOrEqual(measured, tasks.count)
        XCTAssertEqual(measurement.summaryFrames, frames)
        let target = try XCTUnwrap(frames[id])
        XCTAssertGreaterThanOrEqual(target.minY, initial - 1)
        XCTAssertLessThanOrEqual(target.maxY, clip.bounds.maxY + 1)
#endif
        clip.scroll(to: .zero)
        scroll.reflectScrolledClipView(clip)
        await layout()
        XCTAssertEqual(clip.bounds.minY, 0)
#if DEBUG
        XCTAssertEqual(measurement.mappedFrames, measured, "A clip move must not rebuild the document")
#endif
        XCTAssertEqual(model.selection, id)
        model.select(id, store: store, reveal: true)
        await layout()
        XCTAssertEqual(clip.bounds.minY, initial, accuracy: 1)
#if DEBUG
        window.setContentSize(CGSize(width: frame.width + 60, height: frame.height))
        await layout()
        XCTAssertGreaterThanOrEqual(measurement.mappedFrames, measured + tasks.count, "Resizing changes every frame")
#endif
        XCTAssertFalse(window.isVisible)
    }

    // spec[verify session.grid.zoom] spec[verify session.grid.identity]
    func testOverviewReachesTheLastOfTwoThousandSessionsAndKeepsItThroughZoom() async throws {
        _ = NSApplication.shared
        let tasks = (0..<2_000).map { i in
            TaskRecord(id: "tile-\(i)", prompt: "Check", title: "Check \(i)", provider: .codex, cwd: "/work/test",
                       project: "test", rexSession: "", state: .idle, headline: "Ready", createdAtSecs: UInt64(i),
                       updatedAtSecs: UInt64(i))
        }
        let store = SnapshotRenderer.makeStore(nowSecs: 2_100, tasks: tasks)
        let model = MainWindowModel(defaults: nil)
        let host = NSHostingView(rootView: SessionGridView(store: store, model: model,
                                                         overlayCoordinator: VaporOverlayCoordinator()))
        host.sizingOptions = []
        host.frame = CGRect(x: 0, y: 0, width: 1_180, height: 570)
        let window = SessionMeasurementWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func settle() async {
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                await Task.yield()
            }
        }
        func scrollView(_ node: NSView) -> NSScrollView? {
            if let view = node as? NSScrollView { return view }
            return node.subviews.lazy.compactMap(scrollView).first
        }
        await settle()
        let order = model.walkOrder(store)
        let last = try XCTUnwrap(order.last)
        XCTAssertEqual(order.count, 2_000)
        XCTAssertEqual(model.zoomDensity, .overview)
        let scroll = try XCTUnwrap(scrollView(host))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.frame.height, 10_000)
        model.select(last, store: store, reveal: true)
        for step in [0, 1, -1] {
            model.zoom(step)
            await settle()
            XCTAssertEqual(model.selection, last)
            XCTAssertEqual(model.zoomDensity, step == 1 ? .tile : .overview)
            XCTAssertGreaterThan(scroll.contentView.bounds.minY, 9_000)
            XCTAssertLessThan(document.frame.height - scroll.contentView.bounds.maxY, 24)
        }
        model.select(order[0], store: store, reveal: true)
        await settle()
        XCTAssertLessThan(scroll.contentView.bounds.minY, 52)
        XCTAssertFalse(window.isVisible)
    }

    func testASelectionMadeByHandDoesNotInheritAPendingReveal() {
        let model = MainWindowModel(defaults: nil)
        model.select("first", reveal: true)
        model.select("second")
        XCTAssertFalse(model.revealsSelection)
        model.select("first", reveal: true)
        model.selectPending("queued")
        XCTAssertFalse(model.revealsSelection)
    }

    func testSyntheticDisplayUsesTheSameRenderWindowWithoutLoadingSummaries() async throws {
        _ = NSApplication.shared
        let now: UInt64 = 1_799_222_400
        let tasks = SnapshotRenderer.gridTasks(count: 100, nowSecs: now)
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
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

    // spec[verify session.grid.layout]
    func testFailedPromptsKeepTheirRowWithoutDisablingReuseForTheFollowingSessions() {
        for columns in 1...8 {
            for count in 0...10 {
                let leading = SessionGridView.fixedPrefix(count: count + 100, lastPrompt: count == 0 ? nil : count - 1,
                                                         columns: columns)
                XCTAssertGreaterThanOrEqual(leading, count)
                XCTAssertLessThan(leading, count + columns)
                XCTAssertEqual(leading % columns, 0)
            }
        }
        XCTAssertEqual(SessionGridView.fixedPrefix(count: 27, lastPrompt: 0, columns: 3), 27)
        XCTAssertEqual(SessionGridView.fixedPrefix(count: 28, lastPrompt: 0, columns: 3), 3)
    }

    // spec[verify session.grid.layout]
    func testDropLocationsUseTheGridFramesAndExcludeEmptySpace() {
        let ids = (0..<29).map { "row-\($0)" }
        for columns in 1...6 {
            let size = CGSize(width: 889 / CGFloat(columns), height: 52)
            let grid = SessionGridBand.Document(ids: ids, columns: columns, size: size, gap: 8, keep: [])
            for direction in [LayoutDirection.leftToRight, .rightToLeft] {
                for index in ids.indices {
                    var rect = grid.rect(index, origin: .zero)
                    if direction == .rightToLeft { rect.origin.x = grid.extent.width - rect.maxX }
                    XCTAssertEqual(grid.key(at: CGPoint(x: rect.midX, y: rect.midY), direction: direction), ids[index])
                    XCTAssertNil(grid.key(at: CGPoint(x: rect.maxX + 1, y: rect.midY), direction: direction))
                    XCTAssertNil(grid.key(at: CGPoint(x: rect.midX, y: rect.maxY + 1), direction: direction))
                }
            }
            let empty = grid.rect(ids.count, origin: .zero)
            XCTAssertNil(grid.key(at: CGPoint(x: empty.midX, y: empty.midY), direction: .leftToRight))
        }
    }

    // spec[verify session.grid.reorder] spec[verify session.grid.layout]
    func testSessionDropKeepsItsTargetWhenTheGridRefreshes() async throws {
        let app = NSApplication.shared
        _ = app.setActivationPolicy(.prohibited)
        precondition(app.activationPolicy() == .prohibited)
        let now: UInt64 = 1_799_222_400
        func task(_ index: Int, activity: String = "Reading files") -> TaskRecord {
            TaskRecord(id: "row-\(index)", prompt: "Review changes", title: "Review session \(index)",
                       provider: .codex, cwd: "/work", project: "Sample", rexSession: "", state: .working,
                       headline: activity, createdAtSecs: now - 100, updatedAtSecs: now - UInt64(index))
        }
        let tasks = (0..<64).map { task($0) }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        precondition(!store.allowConnections)
        let model = MainWindowModel(defaults: nil)
        model.chooseDensity(.standard)
        model.chooseOrder(.latest)
        let grid = SessionGridView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator())
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: grid)
        host.sizingOptions = []
        let frame = CGRect(x: 0, y: 0, width: 390, height: 440)
        let window = SessionMeasurementWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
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
            XCTAssertFalse(window.isVisible)
        }
        func capture(_ step: String) throws {
            guard let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"] else { return }
            host.displayIfNeeded()
            let file = URL(fileURLWithPath: folder).appendingPathComponent("session-drop-\(step).png")
            try SnapshotRenderer.writePNG(host, to: file, size: host.bounds.size)
        }
        func order() -> [String] { model.layout(store).sessions.map(\.hostIdentity) }
        func center(_ index: Int) throws -> CGPoint {
            let key = "vapor.grid.cell." + tasks[index].hostIdentity
            let node = try XCTUnwrap(gridButtons(in: host)[key])
            let box = window.convertFromScreen(try XCTUnwrap((node as AnyObject).accessibilityFrame?()))
            let point = CGPoint(x: box.midX, y: box.midY)
            XCTAssertTrue(host.bounds.contains(host.convert(point, from: nil)))
            return point
        }
        // The model changes before the spring finishes moving the cards.
        // Start the next action at the settled location.
        func waitForCell(_ index: Int, at point: CGPoint) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while try center(index) != point, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(16))
                await layout()
            }
            XCTAssertEqual(try center(index), point)
        }
        func viewport(_ view: NSView) -> VaporOverlayScrollView? {
            if let scroll = view as? VaporOverlayScrollView { return scroll }
            for child in view.subviews {
                if let scroll = viewport(child) { return scroll }
            }
            return nil
        }
        model.compactLayout = true
        await layout()
        XCTAssertEqual(order(), tasks.map(\.hostIdentity))
        XCTAssertEqual(model.gridColumns, 1)
        try capture("narrow")
        model.compactLayout = false
        window.setContentSize(CGSize(width: 1240, height: 609))
        await layout()
        XCTAssertEqual(model.gridColumns, 4)
        let scroll = try XCTUnwrap(viewport(host))
        let pitch = CGFloat(GridDensity.standard.cellHeight + GridDensity.gap)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 8 * pitch))
        scroll.reflectScrolledClipView(scroll.contentView)
        await layout()
        let point = try center(37)
        let source = tasks[41].hostIdentity
        try capture("wide")
        for attempt in 1...3 {
            let drag = GridDragFixture(window, at: point, source: source, serial: attempt)
            defer { drag.draggingPasteboard.releaseGlobally() }
            let receiver = try XCTUnwrap(drag.receiver(in: host))
            XCTAssertFalse(receiver.draggingEntered(drag).isEmpty)
            await layout()
            switch attempt {
            case 1:
                store.state.tasks[37].facets["vapor.native_session"] = .object(["id": .string("replacement")])
            case 2:
                store.state.tasks.remove(at: 37)
            default:
                // A fresh drag can move to another cell. Changing its
                // headline while the drag is there keeps the binding.
                drag.draggingLocation = try center(39)
                XCTAssertFalse(receiver.draggingUpdated(drag).isEmpty)
                store.state.tasks[38] = task(39, activity: "Editing files")
            }
            await layout()
            var expected = order()
            guard drag.release(on: receiver) == (attempt == 3) else {
                return XCTFail("Unexpected drop result on attempt \(attempt)")
            }
            if attempt == 3 {
                expected.removeAll { $0 == source }
                expected.insert(source, at: try XCTUnwrap(expected.firstIndex(of: tasks[39].hostIdentity)))
                let deadline = ContinuousClock.now + .seconds(5)
                while order() != expected, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            await layout()
            XCTAssertEqual(order(), expected)
            if attempt == 2 {
                try await waitForCell(38, at: point)
                try capture("removed")
            }
            if attempt == 3 { try await waitForCell(41, at: drag.draggingLocation) }
        }
        try capture("moved")
    }

    // spec[verify session.grid.reorder]
    func testDragFollowsACardToItsNewCellButNotItsReplacement() {
        let now: UInt64 = 1_799_222_400
        let tasks = (0..<4).map { index in
            TaskRecord(id: "row-\(index)", prompt: "Review", title: "Review \(index)", provider: .codex, cwd: "/w",
                       project: "Sample", rexSession: "", state: .working, headline: "", createdAtSecs: now, updatedAtSecs: now)
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        let model = MainWindowModel(defaults: nil)
        let ids = tasks.map(\.hostIdentity)
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            let hover = SessionBandDrop.Hover()
            func target(after removing: Int, column: Int) -> String? {
                let grid = SessionGridBand.Document(ids: Array(ids.dropFirst(removing)), columns: 2,
                                                    size: CGSize(width: 120, height: 52), gap: 8, keep: [])
                let drop = SessionBandDrop(grid: grid, direction: direction, store: store, model: model, hover: hover) { key in
                    tasks.first { $0.hostIdentity == key }
                }
                let x = CGFloat(direction == .leftToRight ? column : 1 - column) * 128 + 60
                return drop.target(at: CGPoint(x: x, y: 26))?.hostIdentity
            }
            XCTAssertEqual(target(after: 0, column: 1), ids[1])
            XCTAssertEqual(target(after: 1, column: 0), ids[1])
            XCTAssertNil(target(after: 2, column: 0))
            XCTAssertEqual(target(after: 2, column: 1), ids[3])
        }
    }

    // spec[verify session.grid.layout]
    func testGridDropCannotFollowAReplacementAtTheSameLocation() throws {
        let now: UInt64 = 1_799_222_400
        let tasks = ["café", "cafe\u{301}", "third"].enumerated().map { index, host in
            TaskRecord(id: "same", prompt: "Sample", title: "Session", provider: .codex, cwd: "/w",
                       project: "p", rexSession: "", state: .working, headline: "",
                       createdAtSecs: now - UInt64(index), updatedAtSecs: now, hostId: host)
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        let model = MainWindowModel(defaults: nil)
        let ids = tasks.map(\.hostIdentity)
        let grid = SessionGridBand.Document(ids: ids, columns: 2, size: CGSize(width: 120, height: 52), gap: 8, keep: [])
        let drop = SessionBandDrop(grid: grid, direction: .leftToRight, store: store, model: model, hover: .init()) {
            model.arrangement(store)[$0]
        }
        let point = CGPoint(x: 12, y: 18)
        XCTAssertEqual(drop.target(at: point)?.hostIdentity, ids[0])
        store.state.tasks[0].facets["vapor.native_session"] = .object(["id": .string("replacement")])
        let original = try XCTUnwrap(drop.target(at: point))
        XCTAssertFalse(GridMenu.drop([ids[2]], on: original, store: store, model: model))
        XCTAssertEqual(model.drawn(store).map(\.hostIdentity), ids)
        XCTAssertNil(drop.target(at: CGPoint(x: 124, y: 18)))
        let next = try XCTUnwrap(drop.target(at: CGPoint(x: 140, y: 18)))
        XCTAssertEqual(next.hostIdentity, ids[1])
        XCTAssertTrue(GridMenu.drop([ids[2]], on: next, store: store, model: model))
        XCTAssertEqual(model.drawn(store).map(\.hostIdentity), [ids[0], ids[2], ids[1]])
    }

    // spec[verify session.grid.layout]
    func testADragAfterACancelledDragKeepsTheSecondSourceWithoutAnotherScrollReport() throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 280, height: 640)
        let render = SessionRenderWindow(keyboardNavigation: { false })
        let store = SnapshotRenderer.makeStore(nowSecs: 1_799_222_400, tasks: [])
        let host = NSHostingView(rootView: Color.clear.summaryDocument(store,
            grid: .init(archived: false, filtering: false), renderWindow: render))
        let window = SessionMeasurementWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        let band = SessionGridBand()
        let ids = (0..<64).map { "drag-\($0)" }
        render.attach(band, document: .init(ids: ids, columns: 1, size: CGSize(width: 280, height: 120), gap: 8, keep: []))
        band.update(clip: bounds, keyboard: false, pressed: false)
        let bottom = bounds.offsetBy(dx: 0, dy: 64 * 128 - 648)
        band.update(clip: bottom, keyboard: false, pressed: true)
        XCTAssertTrue(band.positions.contains { $0.key == ids[0] })
        let source = try XCTUnwrap(band.positions.first { $0.key == ids[63] })
        // AppKit's drag tracking loop can consume mouse-up. No resize or wheel event follows.
        func deliver(_ type: NSEvent.EventType) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
            NSApplication.shared.sendEvent(event)
        }
        try deliver(.leftMouseDown)
        band.update(clip: bounds, keyboard: false, pressed: true)
        XCTAssertTrue(band.positions.contains { $0 === source && $0.key == ids[63] })
        try deliver(.leftMouseUp)
        XCTAssertFalse(band.positions.contains { $0.key == ids[63] })
        XCTAssertEqual(band.positions.count, 10)
    }

    // spec[verify session.grid.layout] spec[verify session.grid.identity]
    func testListJumpPreservesSpareCardsAndFillsBothVisibleEdges() {
        let band = SessionGridBand()
        let ids = (0..<100).map(String.init)
        let grid = SessionGridBand.Document(ids: ids, columns: 1, size: CGSize(width: 360, height: 52),
                                            gap: 8, keep: [])
        band.set(grid)
        func move(_ y: CGFloat, edited: Bool = false) -> Set<String> {
            let clip = CGRect(x: 0, y: y, width: 360, height: 585)
            band.update(clip: clip, keyboard: false, pressed: false, edited: edited)
            let keys = Set(band.positions.map(\.key))
            let buffered = clip.insetBy(dx: 0, dy: -grid.step / 2)
            for i in ids.indices where grid.rect(i, origin: .zero).intersects(buffered) {
                XCTAssertTrue(keys.contains(ids[i]), "Missing row \(i) at \(y)")
            }
            XCTAssertEqual(keys.count, 15)
            XCTAssertEqual(band.positions.count, keys.count)
            return keys
        }
        let visible = move(0)
        let positions = band.positions.map(ObjectIdentifier.init)
        let middle = move(1_920)
        XCTAssertEqual(middle.subtracting(visible).count, 12)
        XCTAssertEqual(move(1_920), middle)
        let far = move(3_840.25)
        XCTAssertEqual(far.subtracting(middle).count, 12)
        XCTAssertEqual(band.positions.map(ObjectIdentifier.init), positions)
        for y in stride(from: CGFloat(3_840.25), through: 1_750, by: -17) {
            _ = move(y, edited: true)
        }
        XCTAssertEqual(move(0), visible)
    }

    // spec[verify session.grid.layout] spec[verify session.grid.identity]
    func testShorterListReleasesSpareCardsEvenWhenTheBufferedRowsMatch() {
        let ids = (0..<100).map(String.init)
        for initial: CGFloat in [585, 825] {
            let band = SessionGridBand()
            band.set(.init(ids: ids, columns: 1, size: CGSize(width: 360, height: 52), gap: 8, keep: []))
            func move(_ y: CGFloat, height: CGFloat) -> [String] {
                let clip = CGRect(x: 0, y: y, width: 360, height: height)
                band.update(clip: clip, keyboard: false, pressed: false)
                return band.positions.map(\.key)
            }
            let budget = Int(ceil(initial / 60)) + 5
            XCTAssertEqual(move(0, height: initial).count, budget)
            XCTAssertEqual(move(1_920, height: initial).count, budget)
            // The new budget fits the jump's contiguous rows exactly.
            let expected = Set(ids[31..<(31 + budget - 3)])
            for _ in 0..<2 {
                let keys = move(1_920, height: initial - 165)
                XCTAssertEqual(keys.count, expected.count)
                XCTAssertEqual(Set(keys), expected)
            }
            XCTAssertEqual(move(1_920, height: initial).count, budget)
        }
    }

    // spec[verify session.grid.layout] spec[verify session.grid.identity]
    func testListJumpUsesSparePositionsForTheSelectionAndMenuUntilTheRowsChange() throws {
        let band = SessionGridBand()
        let ids = (0..<100).map(String.init)
        let keep: Set = [ids[10], ids[14]]
        let grid = SessionGridBand.Document(ids: ids, columns: 1, size: CGSize(width: 360, height: 52),
                                            gap: 8, keep: keep)
        band.set(grid)
        func move(_ y: CGFloat, pressed: Bool = false) -> Set<String> {
            let clip = CGRect(x: 0, y: y, width: 360, height: 585)
            band.update(clip: clip, keyboard: false, pressed: pressed)
            return Set(band.positions.map(\.key))
        }
        XCTAssertEqual(move(0), Set(ids.prefix(15)))
        let positions = band.positions.map(ObjectIdentifier.init)
        let selected = try XCTUnwrap(band.positions.first { $0.key == ids[10] })
        let menu = try XCTUnwrap(band.positions.first { $0.key == ids[14] })
        let middle = move(1_920)
        XCTAssertTrue(keep.isSubset(of: middle))
        XCTAssertEqual(band.positions.map(ObjectIdentifier.init), positions)
        XCTAssertEqual(selected.key, ids[10])
        XCTAssertEqual(menu.key, ids[14])
        XCTAssertTrue(middle.isSubset(of: move(3_840, pressed: true)))
        band.finishDrag()
        XCTAssertFalse(move(3_840).contains(ids[34]))
        band.set(.init(ids: ["other"], columns: 1, size: grid.size, gap: grid.gap, keep: keep))
        XCTAssertEqual(band.positions.map(\.key), ["other"])
        band.set(.init(ids: [], columns: 1, size: grid.size, gap: grid.gap, keep: keep))
        XCTAssertTrue(band.positions.isEmpty)
        XCTAssertTrue(band.groups.isEmpty)
    }

    // spec[verify session.grid.layout]
    func testNarrowingTheFirstPageLaysOutExactlyTheSurvivingPositions() throws {
        let ids = (0..<100).map(String.init)
        let table: [(Int, Int, CGFloat, CGFloat)] = [
            (4, 2, 120, 0), (4, 2, 120, 384), (3, 1, 120, 384.25),
            (6, 2, 72, 319.75), (10, 5, 59, 601), (12, 4, 59, 620)
        ]
        for (wide, narrow, height, viewport) in table {
            func page(_ columns: Int, width: CGFloat, keep: Set<String> = []) -> SessionGridBand.Document {
                .init(ids: ids, columns: columns, size: CGSize(width: width, height: height), gap: 8, keep: keep)
            }
            let band = SessionGridBand()
            let source = page(wide, width: 308)
            let destination = page(narrow, width: 304, keep: ["0"])
            band.set(source)
            let top = CGRect(x: 0, y: 0, width: source.extent.width, height: viewport)
            band.update(clip: top, keyboard: false, pressed: false)
            let before = band.positions.map(\.id)
            let preview = try XCTUnwrap(band.narrowing(to: destination, viewportHeight: viewport) { $0.contains("0") })
            let incoming = preview.groups
            let kept = incoming.flatMap(\.positions)
            XCTAssertEqual(band.positions.map(\.id), before, "Planning a layout must leave the document alone")
            XCTAssertLessThan(kept.count, before.count)
            XCTAssertEqual(kept.map(\.key), Array(ids.prefix(kept.count)))
            XCTAssertTrue(band.mounted("0", during: preview))
            let outgoing = ids[kept.count]
            XCTAssertTrue(band.mounted(outgoing, during: nil))
            XCTAssertFalse(band.mounted(outgoing, during: preview))
            band.set(destination)
            XCTAssertFalse(band.mounted(outgoing, during: nil))
            XCTAssertEqual(band.positions.map(\.id), kept.map(\.id))
            XCTAssertEqual(band.groups.map(\.id), incoming.map(\.id))
            XCTAssertEqual(band.groups.map { $0.positions.map(\.id) }, incoming.map { $0.positions.map(\.id) })
            band.set(source)
            XCTAssertEqual(Set(band.positions.map(\.key)), Set(ids.prefix(before.count)))
            XCTAssertTrue(Set(kept.map(\.id)).isSubset(of: Set(band.positions.map(\.id))))
        }
    }

    // spec[verify session.grid.layout] spec[verify ui.grid.assistive]
    func testNarrowingTheMountedGridKeepsWrappedTitlesAndCurrentSelection() async throws {
        _ = NSApplication.shared
        let now: UInt64 = 1_799_222_400
        let title = "Review build 594 日本語 👩‍💻 " + String(repeating: "WrapWidth", count: 20)
        func task(_ index: Int, _ headline: String = "Reading files") -> TaskRecord {
            TaskRecord(id: "work-\(index)", prompt: "Review status", title: index == 0 ? title : "Check \(index)",
                       provider: .codex, cwd: "/fixture", project: "studio", rexSession: "test-\(index)",
                       sessionId: "pane-\(index)", state: .working, headline: headline,
                       createdAtSecs: now - 600 - UInt64(index), updatedAtSecs: now - UInt64(index), hostId: "studio")
        }
        let tasks = (0..<60).map { task($0) }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        let model = MainWindowModel(defaults: nil)
        model.chooseOrder(.latest)
        model.density = .standard
        let grid = SessionGridView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator())
            .transaction { $0.disablesAnimations = true }
        let host = NSHostingView(rootView: grid)
        host.sizingOptions = []
        let frame = CGRect(x: 0, y: 0, width: 1280, height: 520)
        let window = SessionMeasurementWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func settle() async {
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
        }
        let id = tasks[0].hostIdentity
        await settle()
        model.select(id, store: store)
        await settle()
        XCTAssertEqual(model.gridColumns, 4)
#if DEBUG
        let measurement = SessionGridMeasurement()
        let previous = SessionGridMeasurement.active
        SessionGridMeasurement.active = measurement
        defer { SessionGridMeasurement.active = previous }
        var edits = [String]()
        measurement.observeCard = { key, selected in edits.append((selected ? "+" : "-") + key) }
#endif
        let samples: [(CGFloat, CGFloat, Int)] = [
            (640, 520, 2), (591, 520, 1), (592, 520, 2), (296, 520, 1), (1280, 520, 4), (640, 1100, 2)
        ]
        for (index, sample) in samples.enumerated() {
            let (width, height, columns) = sample
            window.setContentSize(CGSize(width: width, height: height))
            await settle()
            if index == 0 {
#if DEBUG
                // The first clip holds five rows and prefetches another five.
                // Do not place outgoing rows or evaluate the surviving bodies.
                if !NSApp.isFullKeyboardAccessEnabled {
                    XCTAssertEqual(measurement.placements, 20)
                    XCTAssertEqual(edits, [])
                }
#endif
                store.state.tasks[0] = task(0, "Editing files")
                await settle()
#if DEBUG
                XCTAssertEqual(edits, ["+" + id])
#endif
            }
            let nodes = gridButtons(in: host)
            let node = try XCTUnwrap(nodes["vapor.grid.cell." + id])
            let label = try XCTUnwrap((node as AnyObject).accessibilityLabel?())
            XCTAssertEqual(label, title + ", project studio, Editing files, Standard")
            XCTAssertEqual(model.selection, id)
            XCTAssertEqual(model.gridColumns, columns)
            let first = try XCTUnwrap((node as AnyObject).accessibilityFrame?())
            XCTAssertEqual(first.width, (width - 24 - CGFloat(columns - 1) * 8) / CGFloat(columns), accuracy: 1)
            XCTAssertEqual(first.height, width == 296 ? 52 : 120, accuracy: 1)
            let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
            let visible = Int(ceil((first.maxY - bounds.minY) / (first.height + 8))) * columns
            XCTAssertGreaterThan(visible, 0)
            for row in tasks.prefix(visible) {
                XCTAssertNotNil(nodes["vapor.grid.cell." + row.hostIdentity])
            }
        }
        let last = try XCTUnwrap(tasks.last).hostIdentity
        model.select(last, store: store, reveal: true)
        await settle()
        XCTAssertNotNil(gridButtons(in: host)["vapor.grid.cell." + last])
        store.state.tasks.removeLast()
        await settle()
        XCTAssertNil(gridButtons(in: host)["vapor.grid.cell." + last])
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(store.allowConnections)
    }

    // spec[verify session.grid.layout] spec[verify ui.grid.assistive]
    func testNarrowingKeepsInteractionsAndUnsettledRowsMounted() {
        let ids = (0..<100).map(String.init)
        let band = SessionGridBand()
        func grid(_ columns: Int, order: [String]? = nil, height: CGFloat = 120,
                  keep: Set<String> = []) -> SessionGridBand.Document {
            .init(ids: order ?? ids, columns: columns, size: CGSize(width: 300, height: height), gap: 8, keep: keep)
        }
        let wide = grid(4)
        let narrow = grid(2)
        let top = CGRect(x: 0, y: 0, width: wide.extent.width, height: 384)
        func unchanged(_ next: SessionGridBand.Document, permit: Bool = true, viewportHeight: CGFloat = 384,
                       file: StaticString = #filePath, line: UInt = #line) {
            let outgoing = band.groups.map { $0.positions.map(\.id) }
            XCTAssertFalse(outgoing.isEmpty, file: file, line: line)
            XCTAssertNil(band.narrowing(to: next, viewportHeight: viewportHeight) { _ in permit }, file: file, line: line)
            XCTAssertEqual(band.groups.map { $0.positions.map(\.id) }, outgoing, file: file, line: line)
        }
        band.set(wide)
        band.update(clip: top, keyboard: false, pressed: false)
        unchanged(narrow, permit: false)
        unchanged(narrow, viewportHeight: 385)
        unchanged(narrow, viewportHeight: 1440)
        unchanged(grid(2, keep: ["99"]))
        unchanged(grid(2, order: Array(ids.reversed())))
        unchanged(grid(2, order: Array(ids.dropLast())))
        unchanged(grid(2, height: 72))
        unchanged(wide)
        band.set(grid(4, keep: ["99"]))
        unchanged(narrow)
        band.set(wide)
        band.update(clip: top, keyboard: false, pressed: true)
        unchanged(narrow)
        band.finishDrag()
        band.update(clip: top, keyboard: true, pressed: false)
        unchanged(narrow)
        for y in [CGFloat(1), 384, 768, 760, 384] {
            band.update(clip: top.offsetBy(dx: 0, dy: y), keyboard: false, pressed: false, edited: true)
            unchanged(narrow)
        }
    }

    func testCompactGridKeepsItsPrefetchThroughAReversalAndHeightChanges() {
        let band = SessionGridBand()
        let ids = (0..<100).map(String.init)
        band.set(.init(ids: ids, columns: 1, size: CGSize(width: 366, height: 52), gap: 8, keep: []))
        func move(_ y: CGFloat, _ height: CGFloat) -> Set<String> {
            let clip = CGRect(x: 0, y: y, width: 390, height: height)
            band.update(clip: clip, keyboard: false, pressed: false)
            return Set(band.positions.map(\.key))
        }
        let rows = move(1_200, 642)
        XCTAssertEqual(rows, Set(ids[17..<33]))
        XCTAssertEqual(move(1_140, 601), rows)
        XCTAssertEqual(move(1_080, 601), rows)
        XCTAssertEqual(move(1_200, 660), rows)
        XCTAssertEqual(move(1_260, 642), Set(ids[18..<34]))
    }

    // spec[verify session.grid.layout]
    func testGridPrefetchCoversHalfARowPastBothEdgesAtFractionalOffsets() {
        let ids = (0..<100).map(String.init)
        for columns in [1, 2, 3, 4, 5, 8] {
            let band = SessionGridBand()
            let grid = SessionGridBand.Document(ids: ids, columns: columns,
                                                size: CGSize(width: 84, height: 59), gap: 8, keep: [])
            band.set(grid)
            let step = grid.step
            let height = step * 4
            let bottom = grid.extent.height - height
            let offsets = (0...columns).flatMap { i in
                let edge = (5 + CGFloat(i) / CGFloat(columns)) * step
                return [edge - 0.25, edge, edge + 0.25]
            }
            for editing in [false, true] {
                for y in [0] + offsets + [bottom] + offsets.reversed() {
                    let clip = CGRect(x: 0, y: y, width: grid.extent.width, height: height)
                    band.update(clip: clip, keyboard: false, pressed: false, edited: editing)
                    let keys = Set(band.positions.map(\.key))
                    let buffered = clip.insetBy(dx: 0, dy: -step / 2)
                    let needed = ids.indices.filter { grid.rect($0, origin: .zero).intersects(buffered) }
                    XCTAssertTrue(needed.allSatisfy { keys.contains(ids[$0]) }, "columns \(columns), offset \(y)")
                    XCTAssertEqual(band.positions.count, 9 * columns)
                }
            }
        }
    }

    // spec[verify session.grid.layout] spec[verify session.grid.activity]
    func testContinuousEditsDoNotBatchSpareCardReplacements() {
        let ids = (0..<100).map(String.init)
        let band = SessionGridBand()
        let grid = SessionGridBand.Document(ids: ids, columns: 3, size: CGSize(width: 240, height: 72),
                                            gap: 8, keep: [])
        band.set(grid)
        let top = CGRect(x: 0, y: 0, width: grid.extent.width, height: 320)
        band.update(clip: top, keyboard: false, pressed: false)
        let positions = band.positions.map(\.id)
        var previous = Set(band.positions.map(\.key))
        var peak = 0
        var replacements = 0
        // Move less than half a card per update. Each direction has
        // enough spare positions for the next edit to arrive on time.
        for i in Array(1...72) + Array((0..<72).reversed()) {
            let clip = top.offsetBy(dx: 0, dy: CGFloat(i * 12))
            band.update(clip: clip, keyboard: false, pressed: false, edited: true)
            let current = Set(band.positions.map(\.key))
            let entered = current.subtracting(previous).count
            peak = max(peak, entered)
            replacements += entered
            XCTAssertEqual(band.positions.map(\.id), positions)
            let buffered = clip.insetBy(dx: 0, dy: -grid.step / 2)
            for index in ids.indices where grid.rect(index, origin: .zero).intersects(buffered) {
                XCTAssertTrue(current.contains(ids[index]), "Missing \(index) at \(clip.minY)")
            }
            previous = current
        }
        XCTAssertGreaterThan(replacements, 0)
        XCTAssertEqual(peak, 1)
    }


    // spec[verify session.grid.layout] spec[verify session.grid.activity]
    func testLiveEditDefersOnlyASpareCardWithRoomBeyondBothEdges() {
        let ids = (0..<100).map(String.init)
        let band = SessionGridBand()
        let document = SessionGridBand.Document(ids: ids, columns: 1, size: CGSize(width: 360, height: 52),
                                                gap: 8, keep: [])
        band.set(document)
        func move(_ y: CGFloat, edit: Bool = true, pressed: Bool = false) -> Set<String> {
            let clip = CGRect(x: 0, y: y, width: 360, height: 240)
            band.update(clip: clip, keyboard: false, pressed: pressed, edited: edit)
            let keys = Set(band.positions.map(\.key))
            let buffered = clip.insetBy(dx: 0, dy: -document.step / 2)
            for i in ids.indices where document.rect(i, origin: .zero).intersects(buffered) {
                XCTAssertTrue(keys.contains(ids[i]), "Missing row \(i) at \(y)")
            }
            return keys
        }
        let start = Set(ids[0..<9]), next = Set(ids[1..<10])
        XCTAssertEqual(move(224, edit: false), start)
        XCTAssertEqual(move(240), start)
        XCTAssertEqual(move(256, edit: false), next)
        XCTAssertEqual(move(124, edit: false), next)
        XCTAssertEqual(move(108), next)
        XCTAssertEqual(move(92, edit: false), start)

        // A stream of edits cannot run down the half-row margin.
        XCTAssertEqual(move(224, edit: false), start)
        XCTAssertEqual(move(240), start)
        XCTAssertEqual(move(256), start)
        XCTAssertEqual(move(272), next)
        // Scroll jumps and a drag use the normal update even on a busy frame.
        XCTAssertEqual(move(900), Set(ids[12..<21]))
        XCTAssertEqual(move(0, edit: false), start)
        XCTAssertEqual(move(224, edit: false), start)
        XCTAssertTrue(move(240, pressed: true).contains(ids[9]))
        band.finishDrag()
        XCTAssertEqual(Set(band.positions.map(\.key)), next)
    }

    // spec[verify session.grid.layout] spec[verify session.grid.identity]
    func testGridKeepsTheLastFewCardsInPlaceThroughReversalsAndLiveEdits() {
        for (count, columns, height) in [(48, 4, 120), (100, 6, 59)] {
            let band = SessionGridBand()
            let ids = (0..<count).map(String.init)
            let grid = SessionGridBand.Document(ids: ids, columns: columns, size: CGSize(width: 288, height: height),
                                                gap: 8, keep: [])
            band.set(grid)
            let top = CGRect(x: 0, y: 0, width: grid.extent.width, height: 609)
            band.update(clip: top, keyboard: false, pressed: false)
            let positions = Dictionary(uniqueKeysWithValues: band.positions.map { ($0.key, $0.id) })
            XCTAssertEqual(Set(positions.keys), Set(ids))
            let bottom = grid.extent.height - top.height
            for y in [bottom / 2, bottom, bottom - 16.5, bottom, 0] {
                band.update(clip: top.offsetBy(dx: 0, dy: y), keyboard: false, pressed: false, edited: true)
                XCTAssertEqual(Dictionary(uniqueKeysWithValues: band.positions.map { ($0.key, $0.id) }), positions)
            }
        }
    }

    // spec[verify session.grid.layout] spec[verify session.grid.activity]
    func testJumpAcrossAnOffscreenSectionAfterAShortFirstPage() {
        let ids = (0..<24).map(String.init)
        for towardStart in [true, false] {
            let band = SessionGridBand()
            func grid(_ count: Int, keeping: Set<String> = []) -> SessionGridBand.Document {
                .init(ids: Array(ids.prefix(count)), columns: 4, size: CGSize(width: 280, height: 120),
                      gap: 8, keep: keeping)
            }
            let height: CGFloat = towardStart ? 609 : 94
            func move(_ y: CGFloat) {
                band.update(clip: CGRect(x: 0, y: y, width: 1180, height: height), keyboard: false, pressed: false)
            }
            band.set(grid(4))
            move(towardStart ? 900 : -900)
            let target = towardStart ? ids[0] : ids[23]
            let page = grid(ids.count, keeping: [target])
            band.set(page)
            move(towardStart ? -900 : 2_200)
            let keys = band.positions.map(\.key)
            XCTAssertEqual(Set(keys).count, keys.count)
            XCTAssertTrue(Set(keys).isSubset(of: Set(ids)))
            XCTAssertTrue(keys.contains(target))
            move(towardStart ? 0 : page.extent.height - height)
            XCTAssertTrue(Set(towardStart ? ids.prefix(4) : ids.suffix(4)).isSubset(of: Set(band.positions.map(\.key))))
        }
    }

    // spec[verify session.grid.layout] spec[verify session.grid.activity]
    func testWiderGridAppendsOnlyTheCardsApproachingTheClip() {
        let band = SessionGridBand()
        let ids = (0..<70).map(String.init)
        func document(_ count: Int, keep: Set<String> = []) -> SessionGridBand.Document {
            .init(ids: Array(ids.prefix(count)), columns: 4, size: CGSize(width: 280, height: 120), gap: 8, keep: keep)
        }
        let page = SessionGrid.recentPage
        var grid = document(page)
        let clip = CGRect(x: 0, y: 0, width: grid.extent.width, height: 609)
        func check(_ y: CGFloat, edit: Bool = false) {
            let view = clip.offsetBy(dx: 0, dy: y)
            band.update(clip: view, keyboard: false, pressed: false, edited: edit)
            let buffered = view.insetBy(dx: 0, dy: -grid.step / 2)
            let keys = Set(band.positions.map(\.key))
            XCTAssertEqual(keys.count, band.positions.count)
            XCTAssertTrue(grid.keep.isSubset(of: keys))
            for i in grid.ids.indices where grid.rect(i, origin: .zero).intersects(buffered) {
                XCTAssertTrue(keys.contains(grid.ids[i]), "Missing card \(i) at \(y)")
            }
        }
        band.set(grid)
        check(0)
        let original = band.positions.map(\.id)
        XCTAssertEqual(original.count, page)
        grid = document(2 * page)
        band.set(grid)
        check(0, edit: true)
        XCTAssertEqual(band.positions.map(\.id), original, "Keep the first page intact until the new cards approach")
        for y in stride(from: CGFloat(32), through: 640, by: 32) {
            let count = band.positions.count
            check(y, edit: y == 64)
            XCTAssertLessThanOrEqual(band.positions.count, count + 2, "Spread new positions over the scroll")
        }
        let rows = Int(ceil(clip.height / grid.step))
        // A partial row and half a row on either side cover the next clip.
        let capacity = (rows + 2) * grid.columns
        XCTAssertLessThanOrEqual(band.positions.count, capacity, "Reuse the first rows that scrolled away")
        let slots = Set(band.positions.map(\.id))
        check(800)
        check(128)
        XCTAssertEqual(Set(band.positions.map(\.id)), slots)
        grid = document(ids.count, keep: [ids[0], ids[69]])
        band.set(grid)
        for y in [640, 1_600, 145.5, 0] { check(y) }
        band.update(clip: clip, keyboard: true, pressed: false)
        XCTAssertTrue(band.keyboard)
        grid = document(page)
        band.set(grid)
        check(0)
        XCTAssertEqual(Set(band.positions.map(\.key)), Set(grid.ids))
    }

    // spec[verify session.grid.layout]
    func testGridLimitsExtraCardsAndRecyclesAgainWhenTheWindowShrinks() {
        func check(columns: Int, height: CGFloat, clip: CGFloat, budget: Int, limit: Int) {
            let band = SessionGridBand()
            let size = CGSize(width: 288, height: height)
            let top = CGRect(x: 0, y: 0, width: 2_072, height: clip)
            let ids = (0..<limit).map(String.init)
            band.set(.init(ids: ids, columns: columns, size: size, gap: 8, keep: []))
            band.update(clip: top, keyboard: false, pressed: false)
            XCTAssertEqual(band.positions.count, limit)
            let shorter = CGRect(x: 0, y: 0, width: top.width, height: clip - height - 8)
            band.update(clip: shorter, keyboard: false, pressed: false)
            XCTAssertEqual(band.positions.count, budget - columns)
            band.update(clip: top, keyboard: false, pressed: false)
            XCTAssertEqual(band.positions.count, limit)
            band.set(.init(ids: ids + ["extra"], columns: columns, size: size, gap: 8, keep: []))
            XCTAssertEqual(band.positions.count, budget)
        }
        check(columns: 4, height: 120, clip: 400, budget: 36, limit: 43) // One fifth of the usual positions.
        check(columns: 4, height: 120, clip: 900, budget: 52, limit: 60) // Two rows.
        check(columns: 7, height: 59, clip: 421, budget: 84, limit: 96) // Twelve cards.
        check(columns: 6, height: 59, clip: 609, budget: 90, limit: 100) // Section size.
    }

    // spec[verify session.grid.layout]
    func testGridStartsRecyclingEarlierWhenTheFirstAndLastSetsOverlap() {
        for count in [79, 80] {
            let band = SessionGridBand()
            let ids = (0..<count).map(String.init)
            band.set(.init(ids: ids, columns: 4, size: CGSize(width: 288, height: 120), gap: 8, keep: []))
            let clip = CGRect(x: 0, y: 1_024, width: 1_184, height: 640)
            band.update(clip: clip, keyboard: false, pressed: false)
            let start = count == 79 ? 23 : 19
            XCTAssertEqual(Set(band.positions.map(\.key)), Set(ids[start..<(start + 40)]))
            band.update(clip: clip.offsetBy(dx: 0, dy: -256), keyboard: false, pressed: false)
            XCTAssertEqual(Set(band.positions.map(\.key)), Set(ids[19..<59]))
        }
    }

    // spec[verify session.grid.layout] spec[verify session.grid.identity]
    func testCardGroupsKeepTheSelectionAndReuseHolesAfterADrag() throws {
        let band = SessionGridBand()
        let ids = (0..<100).map(String.init)
        let selected = ids[7]
        band.set(.init(ids: ids, columns: 4, size: CGSize(width: 288, height: 120), gap: 8, keep: [selected]))
        let top = CGRect(x: 0, y: 0, width: 1_184, height: 640)
        let lower = top.offsetBy(dx: 0, dy: 1_920)
        let anchor = try XCTUnwrap(band.positions.first { $0.key == selected })

        func membership() -> [ObjectIdentifier: Int] {
            var result: [ObjectIdentifier: Int] = [:]
            for group in band.groups {
                XCTAssertTrue((1...4).contains(group.positions.count))
                for position in group.positions {
                    XCTAssertNil(result.updateValue(group.id, forKey: position.id))
                }
            }
            XCTAssertEqual(Set(result.keys), Set(band.positions.map(\.id)))
            return result
        }

        // Keep the original positions until the drag ends. One of them
        // still holds the selection after the other three in its group leave.
        band.update(clip: lower, keyboard: false, pressed: true)
        let held = membership()
        XCTAssertEqual(held.count, 80)
        band.finishDrag()
        let remaining = membership()
        XCTAssertEqual(remaining.count, 41)
        XCTAssertEqual(remaining[anchor.id], held[anchor.id])
        XCTAssertEqual(anchor.key, selected)
        for (id, group) in remaining { XCTAssertEqual(held[id], group) }

        band.update(clip: top, keyboard: false, pressed: true)
        let returning = membership()
        XCTAssertEqual(Set(returning.values), Set(held.values))
        for (id, group) in remaining { XCTAssertEqual(returning[id], group) }
        band.finishDrag()
        XCTAssertEqual(membership().count, 40)
        XCTAssertTrue(band.positions.contains { $0 === anchor && $0.key == selected })
    }

    // spec[verify session.grid.layout] spec[verify session.grid.identity]
    func testReversingThenSelectingKeepsTheSameCardsThroughMenuAndDragChanges() {
        let band = SessionGridBand()
        let ids = (0..<100).map(String.init)
        func document(_ order: [String], keeping: Set<String> = []) -> SessionGridBand.Document {
            .init(ids: order, columns: 4, size: CGSize(width: 288, height: 120), gap: 8, keep: keeping)
        }
        band.set(document(ids))
        let clip = CGRect(x: 0, y: 1_280, width: 1_184, height: 640)
        band.update(clip: clip, keyboard: false, pressed: false)
        let keys = band.positions.map(\.key)
        let selected = ids[42]
        XCTAssertTrue(keys.contains(selected))
        band.update(clip: clip.offsetBy(dx: 0, dy: -256), keyboard: false, pressed: false)
        XCTAssertEqual(band.positions.map(\.key), keys)
        band.set(document(ids, keeping: [selected]))
        XCTAssertEqual(band.positions.map(\.key), keys)
        band.set(document(ids, keeping: [selected, ids[1]]))
        XCTAssertEqual(Set(band.positions.map(\.key)), Set(keys + [ids[1]]))
        band.set(document(ids, keeping: [selected]))
        XCTAssertEqual(band.positions.map(\.key), keys)
        band.update(clip: clip, keyboard: false, pressed: true)
        band.finishDrag()
        XCTAssertEqual(band.positions.map(\.key), keys)

        // A replacement at the same coordinates still needs its new action.
        var changed = ids
        changed[44] = "new"
        band.set(document(changed))
        XCTAssertTrue(band.positions.contains { $0.key == "new" })
        XCTAssertFalse(band.positions.contains { $0.key == ids[44] })
    }

    // spec[verify session.grid.layout] spec[verify session.grid.identity]
    func testGridRestoresPrefetchWhenScrollingAwayFromEitherEndWithASelection() {
        for count in [60, 100] {
            let band = SessionGridBand()
            let ids = (0..<count).map(String.init)
            func document(_ index: Int) -> SessionGridBand.Document {
                .init(ids: ids, columns: 4, size: CGSize(width: 288, height: 120), gap: 8, keep: [ids[index]])
            }
            let grid = document(0)
            let top = CGRect(x: 0, y: 0, width: grid.extent.width, height: 609)
            let bottom = grid.extent.height - top.height
            func move(_ y: CGFloat) {
                let clip = top.offsetBy(dx: 0, dy: y)
                band.update(clip: clip, keyboard: false, pressed: false)
                let keys = Set(band.positions.map(\.key))
                let area = y == 0 || y == bottom ? clip : clip.insetBy(dx: 0, dy: -grid.step / 2)
                let needed = ids.indices.filter { grid.rect($0, origin: .zero).intersects(area) }
                XCTAssertTrue(needed.allSatisfy { keys.contains(ids[$0]) }, "count \(count), y \(y)")
                XCTAssertLessThanOrEqual(keys.count, 41)
            }
            band.set(grid)
            move(0)
            band.set(document(count - 1))
            move(bottom)
            for distance in [16, 42, 92, 146, 336, 493] as [CGFloat] { move(bottom - distance) }
            move(bottom)
            band.set(grid)
            move(0)
            for distance in [16, 42, 92, 146, 336, 493] as [CGFloat] { move(distance) }

            // Returning from the bottom with the first card still selected
            // used to drop card 20 just 50 points above the visible area.
            move(bottom)
            move(810)
            XCTAssertTrue(band.positions.contains { $0.key == ids[0] })
            XCTAssertTrue(band.positions.contains { $0.key == ids[20] })
        }
    }

    // spec[verify session.grid.layout] spec[verify session.grid.identity]
    func testBoundaryJumpsReuseTheOtherEndWithinTheRowBudget() throws {
        let ids = (0..<101).map { "jump-\($0)" }
        for columns in [1, 2, 3, 4, 5] {
            let band = SessionGridBand()
            func document(_ selected: String) -> SessionGridBand.Document {
                .init(ids: ids, columns: columns, size: CGSize(width: 280, height: 120), gap: 8, keep: [selected])
            }
            let layout = document(ids[0])
            let height: CGFloat = 630
            let top = CGRect(x: 0, y: -6, width: layout.extent.width, height: height)
            let bottom = top.offsetBy(dx: 0, dy: layout.extent.height - height + 12)
            func move(_ clip: CGRect) {
                band.update(clip: clip, keyboard: false, pressed: false)
                let keys = Set(band.positions.map(\.key))
                for i in ids.indices where layout.rect(i, origin: .zero).intersects(clip) {
                    XCTAssertTrue(keys.contains(ids[i]), "Missing row \(i) in \(clip)")
                }
                XCTAssertEqual(keys.count, band.positions.count)
                XCTAssertLessThanOrEqual(keys.count, columns * 10 + 1)
            }
            band.set(layout)
            move(top)
            let head = try XCTUnwrap(band.positions.first { $0.key == ids[0] })
            band.set(document(ids[100]))
            move(bottom)
            XCTAssertTrue(band.positions.contains { $0 === head && $0.key == ids[0] })
            let tail = try XCTUnwrap(band.positions.first { $0.key == ids[100] })
            band.set(layout)
            move(top)
            XCTAssertTrue(band.positions.contains { $0 === tail && $0.key == ids[100] })
            for y in stride(from: CGFloat(0), through: bottom.minY, by: 47) {
                move(CGRect(x: 0, y: y, width: top.width, height: height))
            }
            band.set(document(ids[100]))
            move(bottom)
            XCTAssertFalse(band.positions.contains { $0.key == ids[0] })
        }
    }

    // spec[verify session.grid.layout] spec[verify ui.grid.assistive]
    func testJumpInterruptedByADragResizeOrListReplacementKeepsTheVisibleRows() throws {
        let ids = (0..<99).map { "jump-\($0)" }
        let band = SessionGridBand()
        func document(_ rows: [String], columns: Int, keep: Set<String>) -> SessionGridBand.Document {
            .init(ids: rows, columns: columns, size: CGSize(width: 240, height: 119.5), gap: 8, keep: keep)
        }
        var layout = document(ids, columns: 4, keep: [ids[98]])
        band.set(layout)
        func move(_ y: CGFloat, height: CGFloat = 621, pressed: Bool = false) {
            let clip = CGRect(x: 0, y: y, width: layout.extent.width, height: height)
            band.update(clip: clip, keyboard: false, pressed: pressed)
            let mounted = Set(band.positions.map(\.key))
            XCTAssertEqual(mounted.count, band.positions.count)
            XCTAssertTrue(mounted.isSubset(of: Set(layout.ids)))
            for i in layout.ids.indices where layout.rect(i, origin: .zero).intersects(clip) {
                XCTAssertTrue(mounted.contains(layout.ids[i]))
            }
        }
        move(0)
        let end = layout.extent.height - 621
        move(end)
        let source = try XCTUnwrap(band.positions.first { $0.key == ids[98] })
        move(0, pressed: true)
        XCTAssertTrue(band.positions.contains { $0 === source && $0.key == ids[98] })
        band.finishDrag()
        move(end)
        move(end - 100, height: 721)
        XCTAssertFalse(band.positions.contains { $0.key == ids[0] })
        band.update(clip: .zero, keyboard: true, pressed: false)
        XCTAssertTrue(band.keyboard)
        layout = document(Array(ids[15..<87].reversed()), columns: 2, keep: [ids[15], ids[50]])
        band.set(layout)
        move(0, height: 360)
        XCTAssertFalse(band.keyboard)
        XCTAssertTrue(layout.keep.isSubset(of: Set(band.positions.map(\.key))))
        move(layout.extent.height - 360, height: 360)
        layout = document([], columns: 1, keep: [])
        band.set(layout)
        XCTAssertTrue(band.positions.isEmpty)
    }

    func testGridReusesPositionsAndKeepsSelectionMenusAndDragSource() throws {
        let band = SessionGridBand()
        let ids = (0..<113).map { "row-\($0)" }
        func document(_ order: [String], keep: Set<String> = []) -> SessionGridBand.Document {
            .init(ids: order, columns: 3, size: CGSize(width: 280, height: 120), gap: 8, keep: keep)
        }
        let layout = document(ids)
        let origin = CGPoint(x: 12, y: 41)
        let frames = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, layout.rect($0, origin: origin)) })
        XCTAssertEqual(layout.extent, CGSize(width: 856, height: 4856))
        XCTAssertEqual(frames[ids[112]], CGRect(x: 300, y: 4777, width: 280, height: 120))
        band.set(layout)
        func move(_ y: CGFloat, keyboard: Bool = false, pressed: Bool = false) {
            let clip = CGRect(x: 0, y: y + origin.y, width: 936, height: 640)
            band.report(frames: frames, clip: clip, keyboard: keyboard, pressed: pressed)
            if keyboard { return }
            let visible = Set(frames.compactMap { $1.intersects(clip) ? $0 : nil })
            let keys = Set(band.positions.map(\.key))
            XCTAssertTrue(visible.isSubset(of: keys))
            XCTAssertEqual(band.positions.count, keys.count)
        }
        move(0)
        let positions = Set(band.positions.map(ObjectIdentifier.init))
        XCTAssertEqual(positions.count, 30)
        for y in stride(from: 0, through: 4200, by: 37) {
            move(CGFloat(y))
            XCTAssertEqual(Set(band.positions.map(ObjectIdentifier.init)), positions)
        }
        move(2_000)
        let retained = band.positions.map(\.key)
        // Reversing by one row is inside the buffer on this side of the grid.
        for y in [2_064, 2_128, 2_064, 2_000] {
            move(CGFloat(y))
            XCTAssertEqual(band.positions.map(\.key), retained)
        }
        move(0)
        let source = try XCTUnwrap(band.positions.first { $0.key == ids[0] })
        let keep: Set<String> = [ids[43], ids[44]]
        band.set(document(ids, keep: keep))
        move(4216, pressed: true)
        move(3890, pressed: true)
        XCTAssertTrue(band.positions.contains { $0 === source && $0.key == ids[0] })
        XCTAssertTrue(keep.isSubset(of: Set(band.positions.map(\.key))))
        XCTAssertLessThanOrEqual(band.positions.count, 62)
        move(3890)
        XCTAssertFalse(band.positions.contains { $0.key == ids[0] })
        XCTAssertLessThanOrEqual(band.positions.count, 32)
        move(3890, keyboard: true)
        XCTAssertTrue(band.keyboard)
        move(0)
        XCTAssertFalse(band.keyboard)
        band.set(document(Array(ids.reversed().dropLast()), keep: [ids[0]]), pressed: true)
        XCTAssertFalse(band.positions.contains { $0.key == ids[0] })
        XCTAssertTrue(band.positions.contains { $0.key == ids.last })
    }

    // spec[verify ui.grid.assistive]
    func testStopAndCloseReplacementReachesTheClickGuard() async {
        _ = NSApplication.shared
        let now: UInt64 = 1_799_222_400
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        let model = MainWindowModel(defaults: nil)
        var changes: [TaskRowControl?] = []
        func row(_ state: TaskState) -> some View {
            let task = TaskRecord(id: "session", prompt: "Build", title: "Build", provider: .codex, cwd: "/w", project: "p",
                                  rexSession: "fixture", rexBlock: "pane", state: state, headline: "", createdAtSecs: now, updatedAtSecs: now)
            return Color.clear.frame(width: 240, height: 60)
                .modifier(SessionCellActions(task: task, store: store, model: model, section: .sessions, edges: .init([task]),
                                             onTargetChange: { _, next in changes.append(next.control) }))
        }
        let host = NSHostingView(rootView: row(.working))
        let frame = CGRect(x: 0, y: 0, width: 240, height: 60)
        let window = SessionMeasurementWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for state in [TaskState.working, .idle, .waiting, .working] {
            host.rootView = row(state)
            host.layoutSubtreeIfNeeded()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        XCTAssertEqual(changes, [.close, .stop])
    }

    // spec[verify ui.grid.assistive]
    func testDelayedGridCommandsDoNotFollowAHiddenOrReboundSession() throws {
        let now: UInt64 = 1_799_222_400
        var rows = ["café", "cafe\u{301}"].map { host in
            TaskRecord(id: "shared", prompt: "Sample", title: "Launch", provider: .codex, cwd: "/w", project: "p",
                       rexSession: "", state: .working, headline: "", createdAtSecs: now, updatedAtSecs: now, hostId: host)
        }
        rows[0].facets["vapor.native_session"] = .object(["id": .string("café")])
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: rows)
        let model = MainWindowModel(defaults: nil)
        let actions = GridMenu.assistiveItems(task: rows[0], store: store, model: model, section: .sessions, edges: .init(rows))
        let open = try XCTUnwrap(actions.first { $0.title == "Open" })
        let pin = try XCTUnwrap(actions.first { $0.title == "Pin" })
        func attemptStaleCommands() {
            open.action()
            pin.action()
            XCTAssertNil(model.selection)
            XCTAssertFalse(store.marks.isPinned(rows[0]))
            XCTAssertFalse(store.marks.isPinned(rows[1]))
        }
        model.filter = "no-matching-session"
        attemptStaleCommands()
        model.filter = ""
        store.state.tasks[0].facets["vapor.native_session"] = .object(["id": .string("cafe\u{301}")])
        attemptStaleCommands()
        store.state.tasks[0].facets["vapor.native_session"] = .string("another-conversation")
        attemptStaleCommands()
        store.state.tasks.removeFirst()
        attemptStaleCommands()
        store.state.tasks = rows
        open.action()
        pin.action()
        XCTAssertEqual(model.selection, rows[0].hostIdentity)
        XCTAssertTrue(store.marks.isPinned(rows[0]))
        XCTAssertFalse(store.marks.isPinned(rows[1]))
        pin.action()
        XCTAssertTrue(store.marks.isPinned(rows[0]))
    }

    // spec[verify ui.grid.assistive]
    func testOffscreenGridPressRevealsItsRowAndDropsAnObsoleteMenu() async throws {
        _ = NSApplication.shared
        let now: UInt64 = 1_799_222_400
        let tasks = (0..<40).map { index in
            TaskRecord(id: "row-\(index)", prompt: "Sample", title: "Verify \(index)", provider: .codex, cwd: "/w",
                       project: "p", rexSession: "", state: .working, headline: "", createdAtSecs: now - 100,
                       updatedAtSecs: now - UInt64(index))
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        let failed = PendingDispatch(id: "dispatch-failed", prompt: "Review", composerText: "Review", project: nil,
                                     provider: nil, hostId: nil, connection: store.connectionMode.connectionKey,
                                     createdAtSecs: now, phase: .failed("The Mac was busy.", .refused))
        store.pendingDispatches.enqueue(failed)
        let model = MainWindowModel(defaults: nil)
        let menus = VaporOverlayCoordinator()
        model.compactLayout = true
        // The adjacent prompt is above the first session in the list. In
        // the tile grid it is to the left (SessionMapNavigationTests).
        model.chooseDensity(.list)
        let content = ZStack(alignment: .topLeading) {
            SessionGridView(store: store, model: model, overlayCoordinator: menus)
            VaporMenuOverlayHost(coordinator: menus)
        }
        .coordinateSpace(name: "vaporPanel")
        .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: content)
        let frame = CGRect(x: 0, y: 0, width: 390, height: 440)
        host.sizingOptions = []
        host.frame = frame
        let window = SessionMeasurementWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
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
        let target = try XCTUnwrap(model.layout(store).sessions.last)
        let id = "vapor.grid.cell." + target.hostIdentity
        func button(_ item: NSObject, depth: Int = 0) -> AnyObject? {
            guard depth < 32 else { return nil }
            if (item as AnyObject).accessibilityIdentifier?() == id { return item }
            guard let children = (item as AnyObject).accessibilityChildren?() as? [NSObject] else { return nil }
            for child in children {
                if let match = button(child, depth: depth + 1) { return match }
            }
            return nil
        }
        func scrollView(_ node: NSView) -> NSScrollView? {
            if let scroll = node as? NSScrollView { return scroll }
            for child in node.subviews {
                if let scroll = scrollView(child) { return scroll }
            }
            return nil
        }
        await layout()
        let scroll = try XCTUnwrap(scrollView(host))
        let targetButton = try XCTUnwrap(button(host))
        XCTAssertEqual(targetButton.accessibilityPerformPress?(), true)
        await layout()
        XCTAssertEqual(model.selection, target.hostIdentity)
        XCTAssertTrue(model.compactShowsDetail)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        let menuID = "main.session." + target.hostIdentity
        menus.keyboardContextMenuID = menuID
        await layout()
        XCTAssertTrue(menus.isOpen(id: menuID))
        let index = try XCTUnwrap(store.state.tasks.firstIndex { $0.hostIdentity == target.hostIdentity })
        let top = scroll.contentView.bounds.minY
        store.state.tasks[index] = TaskRecord(id: target.id, prompt: target.prompt, title: target.title,
            provider: target.provider, cwd: target.cwd, project: target.project, rexSession: target.rexSession,
            state: target.state, headline: "Editing files", createdAtSecs: target.createdAtSecs, updatedAtSecs: now)
        await layout()
        XCTAssertTrue(menus.isOpen(id: menuID))
        XCTAssertEqual(scroll.contentView.bounds.minY, top, accuracy: 1)
        let refreshed = try XCTUnwrap(button(host))
        XCTAssertTrue(refreshed.accessibilityLabel?()?.contains("Editing files") == true)
        store.state.tasks[index].facets["vapor.native_session"] = .object(["id": .string("café")])
        await layout()
        XCTAssertNil(menus.activeMenu)
        menus.keyboardContextMenuID = menuID
        await layout()
        XCTAssertTrue(menus.isOpen(id: menuID))
        store.state.tasks[index].facets["vapor.native_session"] = .object(["id": .string("cafe\u{301}")])
        await layout()
        XCTAssertNil(menus.activeMenu)
        menus.keyboardContextMenuID = menuID
        await layout()
        XCTAssertTrue(menus.isOpen(id: menuID))
        model.filter = "no-matching-session"
        await layout()
        XCTAssertNil(menus.activeMenu)
        model.filter = ""
        await layout()
        let first = try XCTUnwrap(model.layout(store).sessions.first)
        model.select(first.hostIdentity, store: store)
        model.moveSelection(by: -1, store: store)
        await layout()
        XCTAssertEqual(model.pendingSelection, failed.id)
        model.moveSelection(by: 1, store: store)
        await layout()
        XCTAssertEqual(model.selection, first.hostIdentity)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(store.allowConnections)
    }

    // spec[verify session.grid.activity] spec[verify session.grid.identity]
    func testActivityBurstKeepsEveryReadCurrentAndPublishesTheLastLabel() {
        let now: UInt64 = 1_799_222_400
        func row(_ label: String, question: Bool = false) -> TaskRecord {
            TaskRecord(id: "one", prompt: "Build", title: "Build", provider: .codex, cwd: "/w", project: "p",
                       rexSession: "one", state: question ? .waiting : .working, headline: label,
                       createdAtSecs: now, updatedAtSecs: now,
                       attention: question ? .init(kind: .question, message: label, sinceSecs: now) : nil)
        }
        let first = row("Thinking")
        let id = first.hostIdentity
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [first])
        let grid = MainWindowModel(defaults: nil).arrangement(store)
        let start = ContinuousClock.now
        nonisolated(unsafe) var paints = 0
        func observe() {
            withObservationTracking { _ = grid[id] } onChange: { paints += 1 }
        }
        func publish(_ task: TaskRecord, after ms: Int) {
            grid.refresh(inputs: grid.inputs, layout: .init(sessions: [task]), at: start + .milliseconds(ms))
            XCTAssertEqual(grid[id], task)
            XCTAssertEqual(grid.layout.sessions, [task])
        }
        observe()
        publish(row("Reading files"), after: 0)
        XCTAssertEqual(paints, 1)
        observe()
        publish(row("Editing files"), after: 1)
        publish(row("Searching"), after: 2)
        XCTAssertEqual(paints, 1)
        grid.flushActivity(at: start + .milliseconds(40))
        XCTAssertEqual(paints, 2)
        XCTAssertEqual(grid[id]?.headline, "Searching")
        observe()
        publish(row("Thinking"), after: 41)
        XCTAssertEqual(paints, 2)
        publish(row("Which build?", question: true), after: 42)
        XCTAssertEqual(paints, 3)
        XCTAssertTrue(grid.requests.contains(id))
        observe()
        grid.flushActivity(at: start + .milliseconds(80))
        XCTAssertEqual(paints, 3, "The question withdrew the queued label")
        publish(row("Reading files"), after: 81)
        XCTAssertEqual(paints, 4)
        observe()
        publish(row("Editing files"), after: 82)
        var rebound = row("Thinking")
        rebound.facets["vapor.native_session"] = .object(["id": .string("new")])
        publish(rebound, after: 83)
        XCTAssertEqual(paints, 5)
        observe()
        grid.flushActivity(at: start + .milliseconds(120))
        XCTAssertEqual(paints, 5)
    }

    // spec[verify session.grid.activity]
    func testFirstGridLayoutDoesNotSubscribeToEverySubsequentEdit() {
        let now: UInt64 = 1_799_222_400
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: SnapshotRenderer.gridTasks(count: 6, nowSecs: now))
        let model = MainWindowModel(defaults: nil)
        nonisolated(unsafe) var changed = false
        withObservationTracking {
            _ = model.gridDocument(store)
        } onChange: { changed = true }
        store.state.metadata["status"] = "available"
        XCTAssertFalse(changed)
        store.state.tasks.removeLast()
        XCTAssertTrue(changed)
    }

    // spec[verify session.grid.activity]
    func testConnectionMetadataLeavesTheGridAlone() throws {
        let now: UInt64 = 1_799_222_400
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: SnapshotRenderer.gridTasks(count: 6, nowSecs: now))
        let model = MainWindowModel(defaults: nil)
        func receive(_ json: String) throws -> Int {
            let frame = try JSONDecoder().decode(SurfaceFrame.self, from: Data(json.utf8))
            nonisolated(unsafe) var changes = 0
            withObservationTracking { _ = model.layout(store) } onChange: { changes += 1 }
            store.receive(frame)
            return changes
        }
        XCTAssertEqual(try receive(#"{"kind":"http","sequence":1,"resource":"tasks","status":0}"#), 0)
        XCTAssertEqual(try receive(#"{"kind":"event","sequence":2,"body":{"type":"sync_delta","serverSeq":5}}"#), 0)
        XCTAssertEqual(try receive(#"{"kind":"http","sequence":3,"resource":"health","status":200,"body":{"status":"ok","version":"1.2.3"}}"#), 0)
        XCTAssertEqual(store.daemonVersion, "1.2.3")
        XCTAssertEqual(try receive(#"{"kind":"http","sequence":4,"resource":"tasks","status":200,"body":[]}"#), 1)
        XCTAssertTrue(model.layout(store).isEmpty)
    }

    // spec[verify session.grid.activity] spec[verify session.archive.list]
    func testCachedGridRechecksTitlesMarksArchiveAndTasks() throws {
        let now: UInt64 = 1_799_222_400
        let tasks = SnapshotRenderer.gridTasks(count: 6, nowSecs: now)
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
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
        model.request(.archive, store: store)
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
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: rows)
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
        let store = SnapshotRenderer.makeStore(nowSecs: UInt64(noon.timeIntervalSince1970), tasks: [])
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

    // spec[verify session.grid.layout]
    func testFixedGridCardsStayMountedBesideALongRecycledSection() {
        let window = SessionRenderWindow(keyboardNavigation: { false })
        let page = SessionGrid.recentPage
        XCTAssertEqual(SessionGridView.fixedPrefix(count: page, lastPrompt: nil, columns: 2), page)
        XCTAssertEqual(SessionGridView.fixedPrefix(count: page + 1, lastPrompt: nil, columns: 2), 0)
        let ids = (0..<(3 * page)).map { "active-\($0)" }
        let band = SessionGridBand()
        let grid = SessionGridBand.Document(ids: ids, columns: 2, size: CGSize(width: 290, height: 120), gap: 10, keep: [])
        window.attach(band, document: grid)
        var frames = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, grid.rect($0, origin: .zero)) })
        let fixed = (0..<page).map { "recent-\($0)" }
        for (index, id) in fixed.enumerated() {
            frames[id] = grid.rect(index + ids.count, origin: .zero)
        }
        let top = CGRect(x: 0, y: 0, width: 600, height: 560)
        let bottom = top.offsetBy(dx: 0, dy: CGFloat((ids.count + page) / 2 * 130) - top.height)
        for clip in [top, bottom, top] {
            window.updateGrid(frames: frames, clip: clip)
            XCTAssertLessThan(band.positions.count, ids.count)
            XCTAssertTrue(fixed.allSatisfy { window.placeholder($0) == nil })
            if clip == top { XCTAssertTrue(band.positions.contains { $0.key == ids[0] }) }
        }
        // Variable-height menu rows still use their measured placeholders.
        let menu = SessionRenderWindow(keyboardNavigation: { false })
        menu.update(frames: frames, clip: top, changed: true)
        XCTAssertEqual(menu.placeholder(fixed[page - 1]), 120)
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

    // spec[verify ui.grid.assistive]
    func testKeyboardNavigationReachesTheGridBeforeOrBetweenFrameReports() {
        final class Setting { var enabled = true }
        let setting = Setting()
        let window = SessionRenderWindow(keyboardNavigation: { setting.enabled })
        let band = SessionGridBand()
        let ids = (0..<100).map { "row-\($0)" }
        let grid = SessionGridBand.Document(ids: ids, columns: 1, size: CGSize(width: 200, height: 48),
                                            gap: 2, keep: [])
        window.attach(band, document: grid)
        XCTAssertTrue(band.keyboard)
        let clip = CGRect(x: 0, y: 3_600, width: 200, height: 200)
        let frames = [ids[0]: grid.rect(0, origin: .zero)]
        setting.enabled = false
        window.updateGrid(frames: frames, clip: clip)
        XCTAssertFalse(band.keyboard)
        XCTAssertTrue(band.positions.contains { $0.key == ids[72] })
        for incomplete in [CGRect.zero, clip] {
            setting.enabled = true
            window.updateGrid(frames: [:], clip: incomplete)
            XCTAssertTrue(band.keyboard)
            setting.enabled = false
            window.updateGrid(frames: [:], clip: incomplete)
            XCTAssertFalse(band.keyboard)
            XCTAssertTrue(band.positions.contains { $0.key == ids[72] })
        }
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
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: SnapshotRenderer.gridTasks(count: 6, nowSecs: now))
        SnapshotRenderer.installChapterExamples(in: store)
        let tasks = store.state.tasks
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
