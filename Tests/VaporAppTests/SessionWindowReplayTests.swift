// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

/// scripts/replay-session-windows.sh supplies the same observations for every design.
/// There is no fixture reader or replay switch in the installed app.
@MainActor
final class SessionWindowReplayTests: XCTestCase {
    struct Observation: Decodable {
        struct Chapter: Decodable {
            let title: String
            let chapter: String
            let latest: String
        }
        let version: Int
        let now_secs: UInt64
        let tasks: [TaskRecord]
        let summaries: [String: Chapter]

        static func read(_ data: Data) throws -> Self {
            let frame = try JSONDecoder().decode(Self.self, from: data)
            guard frame.version == 1, frame.now_secs >= 8, frame.tasks.count <= 2_000,
                  Set(frame.tasks.map(\.hostIdentity)).count == frame.tasks.count,
                  frame.summaries.count <= SessionSummaryRequest.limit,
                  Set(frame.summaries.keys).isSubset(of: frame.tasks.map(\.id)),
                  frame.tasks.allSatisfy({ $0.id.hasPrefix("window-") && $0.createdAtSecs <= $0.updatedAtSecs
                      && $0.updatedAtSecs <= frame.now_secs }) else { throw CocoaError(.fileReadCorruptFile) }
            return frame
        }

        @MainActor func install(in store: PoolStore) {
            store.nowSecs = now_secs
            store.state.tasks = tasks
            SnapshotRenderer.installChapterExamples(in: store, examples: summaries.mapValues {
                ($0.title, $0.chapter, $0.latest)
            })
        }
    }

    func testRejectsOtherVersionsAndInconsistentClocks() throws {
        for raw in [#"{"version":2,"now_secs":50,"tasks":[],"summaries":{}}"#,
                    #"{"version":1,"now_secs":0,"tasks":[],"summaries":{}}"#] {
            XCTAssertThrowsError(try Observation.read(Data(raw.utf8)))
        }
    }

    private struct Measurement: Encodable {
        var open: Int
        var finished: Int
        var columns: Int
        var visibleOpen: Int?
        var visibleFinished: Int?
        var sameProjectNeighbor: Int
        var withPeer: Int
    }

    /// Return only complete controls, in points from the top left of the PNG.
    /// Both reports use the cells the Mac drew, including its scroll clipping.
    static func visibleCells(_ host: NSView) throws -> [String: CGRect] {
        let window = try XCTUnwrap(host.window)
        XCTAssertFalse(window.isVisible)
        let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
        var clips = [CGRect]()
        var complete = [ObjectIdentifier: CGRect]()
        @MainActor func inspect(_ view: NSView) {
            if let scene = view as? VaporSceneView, !scene.isHiddenOrHasHiddenAncestor {
                for slot in scene.slots.values {
                    guard let control = slot.element, case .select? = slot.node.target?.intent,
                          slot.clip.frame == slot.node.rect, scene.visibleRect.contains(slot.node.rect) else { continue }
                    complete[ObjectIdentifier(control)] = window.convertToScreen(scene.convert(slot.node.rect, to: nil))
                }
            }
            if let clip = (view as? NSScrollView)?.contentView {
                clips.append(window.convertToScreen(clip.convert(clip.visibleRect, to: nil)))
            }
            for child in view.subviews { inspect(child) }
        }
        inspect(host)
        var visible: [String: CGRect] = [:]
        var visited = Set<ObjectIdentifier>()
        @MainActor func visit(_ node: NSObject) {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return }
            let prefix = "vapor.grid.cell."
            if let id = (node as AnyObject).accessibilityIdentifier?(), id.hasPrefix(prefix),
               let frame = (node as AnyObject).accessibilityFrame?(), !frame.isEmpty {
                // A scene clips the accessibility frame itself. Count only a
                // complete card, even when an unrelated editor has a scroll view.
                let full = node is VaporSceneElement ? complete[ObjectIdentifier(node)] == frame
                    : clips.contains { $0.insetBy(dx: -1, dy: -1).contains(frame) }
                if full {
                    visible[String(id.dropFirst(prefix.count))] = CGRect(
                        x: frame.minX - bounds.minX, y: bounds.maxY - frame.maxY,
                        width: frame.width, height: frame.height)
                }
                return
            }
            for child in SnapshotRenderer.accessibilityChildren(of: node) { visit(child) }
        }
        visit(host)
        return visible
    }

    func testNativeReplayCountsOnlyCompleteVisibleCardsAtTheirPaintedCoordinates() throws {
        let app = NSApplication.shared
        let original = app.activationPolicy()
        if original != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if original != .prohibited { _ = app.setActivationPolicy(original) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("The replay must stay hidden") }
        let frame = NSRect(x: 0, y: 0, width: 340, height: 200)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = VaporSceneView(frame: frame)
        window.contentView = view
        let first = NSRect(x: 20, y: 26, width: 186, height: 90)
        let last = NSRect(x: 20, y: 143, width: 186, height: 90)
        let nodes = [("first", first), ("last", last)].map { id, rect in
            VaporScene.Node(id: id, rect: rect, clip: frame, style: .card, role: .button, label: id,
                            identifier: "vapor.grid.cell." + id, target: .init(id: id, epoch: 1, intent: .select(id)))
        }
        view.apply(.init(revision: 1, size: frame.size, nodes: nodes, changed: [], removed: [],
                         focus: nil, selection: nil, caret: nil))
        XCTAssertEqual(view.slots.count, 2)
        XCTAssertEqual(try Self.visibleCells(view), ["first": first])
        XCTAssertFalse(window.isVisible)
    }

    private func measure(_ host: NSView, store: PoolStore, model: MainWindowModel) throws -> Measurement {
        XCTAssertFalse(host.window?.isVisible ?? true)
        let inspectControls = store.state.tasks.count <= 160
        let visible = inspectControls ? Set(try Self.visibleCells(host).keys) : []
        let layout = model.layout(store)
        let rows = layout.sessions
        let width = max(1, model.gridColumns)
        let projects = Dictionary(grouping: rows, by: \.project).mapValues(\.count)
        var neighboring = 0, eligible = 0
        for (i, task) in rows.enumerated() where !task.project.isEmpty && projects[task.project, default: 0] > 1 {
            eligible += 1
            let neighbors = [i - width, i + width, i % width > 0 ? i - 1 : -1, i % width + 1 < width ? i + 1 : -1]
            if neighbors.contains(where: { rows.indices.contains($0) && rows[$0].project == task.project }) {
                neighboring += 1
            }
        }
        let open = rows.lazy.filter { visible.contains($0.hostIdentity) }.count
        let finished = layout.recent.lazy.filter { visible.contains($0.hostIdentity) }.count
        if inspectControls && !rows.isEmpty { XCTAssertGreaterThan(open, 0) }
        return Measurement(open: rows.count, finished: layout.recent.count, columns: width,
                           visibleOpen: inspectControls ? open : nil, visibleFinished: inspectControls ? finished : nil,
                           sameProjectNeighbor: neighboring, withPeer: eligible)
    }

    // spec[verify session.grid.compare]
    func testReplayWindowSizes() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let input = environment["VAPOR_WINDOW_FIXTURES"], let out = environment["VLINT_WALK_DIR"] else {
            throw XCTSkip("Run bash scripts/replay-session-windows.sh to supply session windows.")
        }
        let folder = URL(fileURLWithPath: input, isDirectory: true)
        let output = URL(fileURLWithPath: out, isDirectory: true)
        func read(_ key: String) throws -> Observation {
            try Observation.read(Data(contentsOf: folder.appendingPathComponent(key + ".json")))
        }
        _ = NSApplication.shared
        VaporFonts.register()
        var measurements: [String: Measurement] = [:]
        let wide = CGSize(width: 1_180, height: 780)
        let narrow = CGSize(width: 390, height: 780)
        let sample = FileManager.default.fileExists(atPath: folder.appendingPathComponent("sample.json").path)
        var learned: SessionWindowModelTests.Scene?
        if sample && environment["VAPOR_REPLAY_EMBEDDINGS"] == "1" {
            let frame = try read("sample")
            let scene = try SessionWindowModelTests.scene(frame)
            let map = try await SessionWindowModelTests.learn(frame, in: scene, lowPower: false)
            let key = try XCTUnwrap(scene.model.sessionMap.key(store: scene.store, model: scene.model))
            XCTAssertEqual(key.entries.reduce(0) { $0 + $1.count }, map.embeddingCount)
            learned = scene
        }
        func draw(_ key: String, frame: Observation, size: CGSize, order: SessionMap.Order = .map,
                  density: GridDensity? = nil) throws {
            let scene = order == .map ? learned : nil
            let store = scene?.store ?? SnapshotRenderer.makeStore(nowSecs: frame.now_secs, tasks: [])
            if scene == nil { frame.install(in: store) }
            var model: MainWindowModel! = scene?.model
            let view = scene?.view ?? SnapshotRenderer.makeMainWindow(store: store) { current, _ in
                model = current
                model.chooseOrder(order)
            }
            model.chooseDensity(density)
            // Enumerating all accessibility nodes explicitly mounts every offscreen row.
            // Exercise the normal recycled viewport on the scale case.
            try SnapshotRenderer.renderPNG(view: view.environment(\.accessibilityEnabled, frame.tasks.count <= 160),
                to: output.appendingPathComponent(key + ".png"), size: size) { host in
                measurements[key] = try self.measure(host, store: store, model: model)
                XCTAssertEqual(model.layout(store).sessions.count + model.layout(store).recent.count, frame.tasks.count)
                XCTAssertEqual(model.sessionMap.key(store: store, model: model) != nil, scene != nil)
            }
        }
        for name in sample ? ["sample"] : ["0", "1", "4", "12", "17", "32", "75", "158", "2000", "history"] {
            try autoreleasepool {
                let frame = try read(name)
                try draw("sessions-" + name, frame: frame, size: wide)
                if ["12", "17", "32", "75", "158", "history", "sample"].contains(name) {
                    try draw("sessions-\(name)-latest", frame: frame, size: wide, order: .latest)
                    try draw("sessions-\(name)-cards", frame: frame, size: wide, density: .standard)
                }
                if ["4", "75", "sample"].contains(name) {
                    try draw("sessions-\(name)-narrow", frame: frame, size: narrow)
                }
            }
        }
        if !sample {
            let compact = try XCTUnwrap(measurements["sessions-17"])
            XCTAssertEqual(compact.columns, 5)
            XCTAssertEqual(compact.visibleOpen, 17)
            XCTAssertEqual(measurements["sessions-17-latest"]?.visibleOpen, 17)
            XCTAssertEqual(measurements["sessions-17-cards"]?.visibleOpen, 16)
            let automatic = try XCTUnwrap(measurements["sessions-75"])
            let cards = try XCTUnwrap(measurements["sessions-75-cards"])
            let latest = try XCTUnwrap(measurements["sessions-75-latest"])
            let narrow = try XCTUnwrap(measurements["sessions-75-narrow"])
            XCTAssertEqual(automatic.visibleOpen, 75)
            XCTAssertEqual(automatic.columns, 10)
            XCTAssertEqual(measurements["sessions-158"]?.columns, 12)
            XCTAssertEqual(measurements["sessions-158"]?.visibleOpen, 96)
            XCTAssertEqual(narrow.columns, 4)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(narrow.visibleOpen), 28)
            XCTAssertGreaterThan(try XCTUnwrap(automatic.visibleOpen), 2 * (try XCTUnwrap(cards.visibleOpen)))
            XCTAssertGreaterThan(automatic.sameProjectNeighbor, latest.sameProjectNeighbor)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(measurements).write(to: output.appendingPathComponent("comparison.json"), options: .atomic)
    }

    // spec[verify session.grid.zoom] spec[verify session.grid.identity]
    func testFollowOneSessionInBothOrders() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let input = environment["VAPOR_WINDOW_FIXTURES"], let out = environment["VLINT_WALK_DIR"],
              FileManager.default.fileExists(atPath: input + "/updated.json") else {
            throw XCTSkip("Run bash scripts/replay-session-windows.sh for the interruption sequence.")
        }
        _ = NSApplication.shared
        VaporFonts.register()
        let frames = try ["75", "interrupted", "updated"].map {
            try Observation.read(Data(contentsOf: URL(fileURLWithPath: input + "/" + $0 + ".json")))
        }
        for order in SessionMap.Order.allCases {
            try follow(frames, order: order, size: CGSize(width: 1180, height: 780), output: URL(fileURLWithPath: out))
        }
    }

    // spec[verify session.grid.recent] spec[verify session.grid.keep-finished] spec[verify session.grid.identity]
    private func follow(_ frames: [Observation], order: SessionMap.Order, size: CGSize, output: URL) throws {
        let draft = "Compare the other route."
        let store = SnapshotRenderer.makeStore(nowSecs: frames[0].now_secs, tasks: [], dispatchPrompt: draft)
        frames[0].install(in: store)
        let target = "window-0001"
        var model: MainWindowModel!
        let view = SnapshotRenderer.makeMainWindow(store: store) { current, _ in
            model = current
            model.chooseOrder(order)
        }
        let prefix = "follow-\(order.rawValue)-"
        func file(_ state: String) -> URL { output.appendingPathComponent(prefix + state + ".png") }
        // Compare the resting layouts. A fixed delay can capture the panel
        // mid-slide or two overlapping rows on a busy Mac.
        let resting = view.environment(\.accessibilityEnabled, true)
            .transaction { $0.disablesAnimations = true }
        try SnapshotRenderer.renderPNG(view: resting, to: file("finished"), size: size) { host in
            @MainActor func press(_ id: String) throws {
                let control = try SnapshotRenderer.element(in: host, id: id)
                XCTAssertEqual(control.accessibilityPerformPress?(), true, id)
                host.layoutSubtreeIfNeeded()
            }
            @MainActor func checkPanel(_ frame: Observation) throws {
                XCTAssertEqual(model.sessionMap.order, order)
                _ = try SnapshotRenderer.element(in: host, id: "vapor.panel")
                _ = try SnapshotRenderer.element(in: host, id: "vapor.panel.close")
                _ = try SnapshotRenderer.element(in: host, id: "vapor.grid.cell." + target, inScroll: true)
                let latest = try XCTUnwrap(frame.summaries[target]?.latest)
                _ = try SnapshotRenderer.element(in: host, text: latest, inScroll: true)
            }
            let ids = model.walkOrder(store)
            try press("vapor.grid.cell." + target)
            XCTAssertEqual(model.panelTask(store)?.id, target)
            frames[1].install(in: store)
            try checkPanel(frames[1])
            _ = try SnapshotRenderer.element(in: host, id: "vapor.main.detail.attention", inScroll: true)
            XCTAssertEqual(model.panelTask(store)?.needsYou, true)
            XCTAssertEqual(model.panelTask(store)?.id, target)
            if order == .map { XCTAssertEqual(ids, model.walkOrder(store)) }
            try SnapshotRenderer.writePNG(host, to: file("question"), size: size)
            let startColumns = model.gridColumns
            let activeOrder = model.walkOrder(store)
            try press("vapor.grid.zoom.in")
            XCTAssertEqual(model.chosenDensity, .tile)
            XCTAssertLessThan(model.gridColumns, startColumns)
            try checkPanel(frames[1])
            XCTAssertEqual(model.panelTask(store)?.id, target)
            XCTAssertEqual(store.dispatchPrompt, draft)
            XCTAssertEqual(model.walkOrder(store), activeOrder)
            try SnapshotRenderer.writePNG(host, to: file("zoom"), size: size)
            try press("vapor.grid.zoom.out")
            XCTAssertEqual(model.chosenDensity, .overview)
            try press("vapor.grid.size")
            try press("vapor.grid.size.fit")
            XCTAssertNil(model.chosenDensity)
            XCTAssertEqual(model.gridColumns, startColumns)
            try checkPanel(frames[1])
            let other: SessionMap.Order = order == .map ? .latest : .map
            try press("vapor.grid.order." + other.rawValue)
            XCTAssertEqual(model.sessionMap.order, other)
            XCTAssertEqual(model.panelTask(store)?.id, target)
            try press("vapor.grid.order." + order.rawValue)
            frames[2].install(in: store)
            try checkPanel(frames[2])
            let selected = try XCTUnwrap(model.panelTask(store))
            XCTAssertEqual(selected.id, target)
            XCTAssertEqual(selected.state, .idle)
            XCTAssertTrue(model.layout(store).sessions.contains { $0.id == target })
            XCTAssertEqual(store.display(selected).latestTurn, try XCTUnwrap(frames[2].summaries[target]?.latest))
            XCTAssertEqual(store.dispatchPrompt, draft)
            XCTAssertFalse(host.window?.isVisible ?? true)
        }
    }
}
#endif
