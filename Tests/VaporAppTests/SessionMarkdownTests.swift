// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporApp
@testable import VaporUI

@MainActor
final class SessionMarkdownTests: XCTestCase {
    private struct Rows: View {
        @Namespace private var space
        let store: PoolStore
        let model: MainWindowModel
        let menus: VaporOverlayCoordinator
        let density: GridDensity

        var body: some View {
            let task = store.state.tasks[0]
            ZStack(alignment: .topLeading) {
                VStack(spacing: 14) {
                    SessionCell(input: .init(task: task), identity: task.hostIdentity, store: store, model: model,
                                overlayCoordinator: menus, section: .sessions, edges: nil, density: density,
                                cellSpace: space, accounts: [], leases: [],
                                relay: false, hostName: nil, pooled: true,
                                isSelected: model.pane == .sessions && model.selection == task.hostIdentity)
                        .frame(height: density.cellHeight)
                    TaskRowView(task: task, store: store, showHostBadge: false, overlayCoordinator: menus)
                    Spacer()
                }
                .padding(8)
                VaporMenuOverlayHost(coordinator: menus)
            }
            .coordinateSpace(name: "vaporPanel")
            .environment(menus)
            .environment(\.accessibilityEnabled, true)
            .foregroundStyle(VaporTheme.ink)
            .background(VaporTheme.panelBg)
        }
    }

    private func linkedRows(_ view: NSView) -> [MarkdownLinkView] {
        if let row = view as? MarkdownLinkView { return [row] }
        return view.subviews.flatMap { linkedRows($0) }
    }

    // spec[verify app.panel.custom] spec[verify app.native.local+3]
    // spec[verify markdown.rich.shared] spec[verify markdown.link.target-shown]
    func testLocalItemAndPinnedTabUseTheSameExactDestinations() async throws {
        _ = NSApplication.shared
        MarkdownLinkTests.registerCaptureFonts()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let client = NativeAppsClient(directory: folder)
        let model = NativeAppsModel(client: client)
        await model.load()
        await model.apply(.create(name: "Reading"))
        let id = try XCTUnwrap(model.activeID)
        model.editDesign()
        model.draft?.fields = [.note, .url, .tag]
        await model.saveDesign()
        let title = "https://github.com/team/demo/pull/45"
        let note = "https://example.invalid/notes"
        let address = "https://example.invalid/guide?path=one#end."
        var values = NativeAppValues()
        values.title = "Review \(title)"
        values.note = "Read [notes](\(note)) and `https://example.invalid/code`."
        values.url = address
        values.tag = "https://example.invalid/tag"
        await model.apply(.save(app: id, id: nil, values: values))
        XCTAssertNil(model.error)
        XCTAssertEqual(model.app?.items.first?.values, values)

        let itemID = try XCTUnwrap(model.app?.items.first?.id)
        let expected: Set<String> = [title, note, address]
        func verify(_ content: some View, width: CGFloat, pinned: Bool) async throws {
            let frame = NSRect(x: 0, y: 0, width: width, height: 520)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: content.environment(\.accessibilityEnabled, true))
            host.sizingOptions = []
            window.contentView = host
            host.frame = frame
            func destinations() -> Set<String> {
                host.layoutSubtreeIfNeeded()
                return Set(linkedRows(host).flatMap { $0.chips.map(\.link.url.absoluteString) })
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while destinations().count < expected.count && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(destinations(), expected, "Pinned: \(pinned), width: \(width)")
            if !pinned {
                let button = try SnapshotRenderer.element(in: host, id: "vapor.apps.item." + itemID)
                while (button.accessibilityCustomActions?() ?? []).isEmpty && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(Set(button.accessibilityCustomActions?()?.map(\.name) ?? []), Set(expected.map { "Open " + $0 }))
            }
        }
        for width in [CGFloat(296), 558] {
            try await verify(NativeAppsPage(model: model), width: width, pinned: false)
            try await verify(PinnedNativeApp(target: id, client: client), width: width, pinned: true)
        }
    }

    // spec[verify summary.reader.disclosure] spec[verify markdown.rich.shared]
    func testMissingSummaryKeepsOriginalDisclosureAndItsLinks() throws {
        _ = NSApplication.shared
        MarkdownLinkTests.registerCaptureFonts()
        let request = try JSONDecoder().decode(OriginalTurnRequest.self, from: Data("""
        {"host_id":"demo","task_id":"a","session_id":"s","trail_session_id":"t","turn":1,"exchange_id":"e"}
        """.utf8))
        let address = "https://github.com/team/demo/actions/runs/42"
        let reader = OriginalReplyView(request: request, label: "Turn 1",
            summary: "Summary unavailable. Open the original reply.") { query, _ in
                try query.read(Data("""
                {"host_id":"demo","task_id":"a","session_id":"s","trail_session_id":"t","turn":1,"exchange_id":"e",
                 "state":"ready","source_revision":"\(String(repeating: "a", count: 64))",
                 "response":"Read **results** at \(address)","attachments":[]}
                """.utf8))
            }
            .environment(\.accessibilityEnabled, true)
        let frame = NSRect(x: 0, y: 0, width: 296, height: 260)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: reader)
        host.sizingOptions = []
        window.contentView = host
        host.frame = frame
        let toggle = try SnapshotRenderer.element(in: host, id: "vapor.session.original", enabled: true)
        XCTAssertTrue(linkedRows(host).isEmpty)
        XCTAssertEqual(toggle.accessibilityPerformPress?(), true)
        let deadline = ContinuousClock.now + .seconds(2)
        while linkedRows(host).flatMap(\.chips).isEmpty && ContinuousClock.now < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(linkedRows(host).flatMap { $0.chips.map(\.link.url.absoluteString) }, [address])
    }

    // spec[verify library.reader.markdown] spec[verify markdown.link.target-shown]
    func testSearchRowOffersOnlyAnIntactLinkInBothTheViewAndItsAccessibilityActions() throws {
        _ = NSApplication.shared
        MarkdownLinkTests.registerCaptureFonts()
        let subject = FieldSubject(kind: .session, id: "reading", host: "demo", project: "docs")
        let id = String(repeating: "a", count: 32)
        let full = "https://example.invalid/guide"
        let source = PanelLibrary(links: true) { _, action, _, _ in
            if action == .status { return Data(#"{"enabled":false}"#.utf8) }
            XCTAssertEqual(action, .list)
            return Data("""
            {"mode":"lexical","hits":[{"item":{"id":"\(id)","revision":1,
            "url":"https://example.invalid/article","title":"Article","format":"article","markdown":"",
            "summary":"","kept":true},"headings":["https://example.invalid/only-a-caption"],
            "excerpt":"\(full) and https://github.com/team/demo/pull/1"}]}
            """.utf8)
        }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 425, height: 438),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: LinksPanel(source: source, subject: subject, target: nil)
            .environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        window.contentView = host
        let name = "vapor.links.item." + id
        let row = try SnapshotRenderer.element(in: host, id: name)
        let deadline = ContinuousClock.now + .seconds(2)
        while (row.accessibilityCustomActions?() ?? []).isEmpty, ContinuousClock.now < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(row.accessibilityCustomActions?()?.map(\.name), ["Open " + full])
        XCTAssertEqual(linkedRows(host).flatMap { $0.chips.map(\.link.url.absoluteString) }, [full])
    }

    // spec[verify library.reader.markdown] spec[verify library.reader.chip]
    func testSavedArticleUsesChipsOnlyInReadingMode() throws {
        _ = NSApplication.shared
        MarkdownLinkTests.registerCaptureFonts()
        let subject = FieldSubject(kind: .session, id: "reading", host: "demo", project: "docs")
        let id = String(repeating: "a", count: 32)
        let address = "https://example.invalid/guide?line=12#end."
        let run = "https://github.com/team/demo/actions/runs/41"
        let notes = "https://example.invalid/more"
        let item = PanelLibrary.Item(id: id, revision: 1, title: "Guide", url: address, format: "article",
                                     markdown: "See [notes](\(notes)).", summary: "Excerpt · Build \(run)\nwith Swift",
                                     kept: true, proposal_for: nil, proposal_revision: nil)
        let source = PanelLibrary(links: true) { _, action, _, _ in
            XCTAssertEqual(action, .read)
            return try JSONEncoder().encode(item)
        }
        for width in [CGFloat(296), 558] {
            let frame = NSRect(x: 0, y: 0, width: width, height: 392)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let reader = LinksPanel(source: source, subject: subject, target: id)
                .environment(\.accessibilityEnabled, true)
                .environment(\.openURL, OpenURLAction { _ in XCTFail("Unexpected navigation"); return .discarded })
            let host = NSHostingView(rootView: reader)
            host.sizingOptions = []
            window.contentView = host
            host.frame = frame
            for raw in [false, true, false] {
                let toggle = try SnapshotRenderer.element(in: host, id: "vapor.links.source", enabled: true)
                let expected: Set<String> = raw ? [] : [address, run, notes]
                func destinations() -> Set<String> {
                    host.layoutSubtreeIfNeeded()
                    return Set(linkedRows(host).flatMap { $0.chips.map(\.link.url.absoluteString) })
                }
                let deadline = ContinuousClock.now + .seconds(2)
                while destinations() != expected && ContinuousClock.now < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
                XCTAssertEqual(destinations(), expected)
                if !raw {
                    let expand = try SnapshotRenderer.element(in: host, id: "vapor.links.expand", text: "Full excerpt")
                    XCTAssertEqual(expand.accessibilityPerformPress?(), true)
                    let collapse = try SnapshotRenderer.element(in: host, id: "vapor.links.expand", text: "Collapse excerpt")
                    XCTAssertEqual(destinations(), expected)
                    XCTAssertEqual(collapse.accessibilityPerformPress?(), true)
                }
                XCTAssertEqual(toggle.accessibilityPerformPress?(), true)
            }
        }
    }

    // spec[verify markdown.link.target-shown] spec[verify markdown.link.person-opens]
    // spec[verify markdown.rich.shared] spec[verify session.grid.activity]
    func testMenuAndGridUseTheSameChipWithoutOpeningTheSession() throws {
        _ = NSApplication.shared
        MarkdownLinkTests.registerCaptureFonts()
        VaporFonts.register()
        let environment = ProcessInfo.processInfo.environment
        let folder = environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        if folder != nil {
            _ = NSApplication.shared.setActivationPolicy(.prohibited)
            XCTAssertEqual(NSApp.activationPolicy(), .prohibited)
        }
        let visible = folder == nil && environment["GITHUB_ACTIONS"] == "true" && environment["VAPOR_SCROLL_RECEIPT"] != nil
        let url = "https://github.com/team/demo/pull/453"
        let hidden = "https://vapor.town/docs/guide?q=2#link"
        let summary = "Read \(url) for **details**. " + String(repeating: "More text. ", count: 24) + hidden
        for (width, density) in [(CGFloat(296), GridDensity.list), (492, .standard)] {
            let task = TaskRecord(id: "review", prompt: "Check the build", title: "Check the build",
                                  provider: .codex, cwd: "/example", project: "demo", rexSession: "shell", sessionId: "pane",
                                  state: .idle, headline: "Ready", createdAtSecs: 1, updatedAtSecs: 2, facets: [
                                    "vapor.native_session": .object(["provider": .string("codex"),
                                                                    "id": .string("11111111-1111-1111-1111-111111111111")])
                                  ])
            let store = SnapshotRenderer.makeStore(nowSecs: 60, tasks: [task])
            var menuOpens: [String?] = []
            store.onOpenMainWindow = { _, session in menuOpens.append(session) }
            let features = DaemonFeatures(version: nil, features: ["history-session-summaries-v2"], host: "demo")
            let request = try XCTUnwrap(SessionSummaryRequest(tasks: [task], features: features, local: true))
            func setSummary(_ text: String) throws {
                var row: [String: Any] = [
                    "task_id": task.id, "session_id": "pane", "source": "supplied_digests",
                    "chapter": ["first_turn": 1, "last_turn": 1, "summary": "Review"],
                    "latest_turn": ["turn": 1, "exchange_id": "e1", "summary": text],
                ]
                row["trail_session_id"] = request.tasks.first?.trailID
                let data = try JSONSerialization.data(withJSONObject: ["host_id": "demo", "sessions": [row]])
                store.summaries.installFixture(try request.read(data), store: store)
                XCTAssertEqual(store.display(task).latestTurn, text)
            }
            try setSummary(summary)
            let model = MainWindowModel(defaults: nil)
            let menus = VaporOverlayCoordinator()
            let frame = CGRect(x: 0, y: 0, width: width, height: 428)
            let window = FloatingPanel(contentRect: frame)
            window.appearance = NSAppearance(named: .darkAqua)
            defer { window.close() }
            var opened = [URL]()
            let rows = Rows(store: store, model: model, menus: menus, density: density)
                .environment(\.openURL, OpenURLAction { opened.append($0); return .handled })
            let host = NSHostingView(rootView: rows)
            host.sizingOptions = []
            window.contentView = host
            host.frame = frame
            func settle(until ready: () -> Bool = { true }) {
                let deadline = Date().addingTimeInterval(2)
                repeat {
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                    host.layoutSubtreeIfNeeded()
                } while !ready() && Date() < deadline
            }
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(linkedRows(host).count, 2, "The first layout must not flash raw links.")
            settle { self.linkedRows(host).count == 2 }
            if !visible {
                for id in ["vapor.grid.cell.\(task.hostIdentity)", "vapor.task.\(task.id)"] {
                    let element = try SnapshotRenderer.element(in: host, id: id)
                    let names = element.accessibilityCustomActions?()?.map(\.name) ?? []
                    XCTAssertTrue(names.contains("Open " + url), "\(id) offers \(names)")
                }
                // An unordered window skips the enclosing SwiftUI button's
                // recognizer. Exercise window dispatch without showing a panel.
                window.alphaValue = 0
                window.setFrameOrigin(CGPoint(x: -12_000, y: -12_000))
                window.orderBack(nil)
            } else {
                window.center()
                window.orderFrontRegardless()
            }
            if visible { window.makeKey() }
            settle { window.isVisible && (!visible || window.isKeyWindow) }
            XCTAssertTrue(window.isVisible)
            let links = linkedRows(host)
            XCTAssertEqual(links.count, 2, "Both the grid and menu must preserve the link at \(width) points.")
            if let folder = ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] {
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("rows-\(Int(width)).png"))
            }
            func event(_ type: NSEvent.EventType, at location: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 1, clickCount: 1, pressure: 1))
            }
            @MainActor func capture(_ state: String) throws {
                guard let folder else { return }
                // Let both sides of the 80 ms hover card transition finish
                // before taking the checkpoint. Keep event assertions live.
                let rendered = ContinuousClock.now + .milliseconds(150)
                settle { ContinuousClock.now >= rendered }
                let path = folder.appendingPathComponent("menu-link-\(Int(width))-\(state).png")
                try SnapshotRenderer.writePNG(host, to: path, size: frame.size)
            }
            // The panel is ordered for event dispatch, so look only in this
            // fixture's accessibility tree, even on the visible CI runner.
            @MainActor func dismissButton() -> AnyObject? {
                var seen = Set<ObjectIdentifier>()
                @MainActor func find(_ item: NSObject) -> AnyObject? {
                    guard seen.insert(ObjectIdentifier(item)).inserted else { return nil }
                    let node = item as AnyObject
                    if node.accessibilityIdentifier?() == "vapor.markdown.dismiss",
                       node.isAccessibilityEnabled?() == true { return node }
                    for child in SnapshotRenderer.accessibilityChildren(of: item) {
                        if let button = find(child) { return button }
                    }
                    return nil
                }
                return find(host)
            }
            XCTAssertNil(model.selection, "Before any click")
            try capture("rows")
            for view in links {
                XCTAssertEqual(view.chips.map(\.link.url.absoluteString), [url, hidden])
                XCTAssertTrue(view.rects(for: 1).isEmpty)
                let rect = try XCTUnwrap(view.rects(for: 0).first)
                let point = CGPoint(x: rect.midX, y: rect.midY)
                let target = try XCTUnwrap(host.hitTest(view.convert(point, to: host.superview)))
                guard target === view else { return XCTFail("The row intercepted its chip") }
                XCTAssertFalse(host.hitTest(view.convert(CGPoint(x: 6, y: point.y), to: host.superview)) === view)
                let location = view.convert(point, to: nil)
                let beside = view.convert(CGPoint(x: 6, y: point.y), to: nil)
                XCTAssertTrue(view.acceptsFirstMouse(for: try event(.leftMouseDown, at: location)))
                XCTAssertFalse(view.acceptsFirstMouse(for: try event(.leftMouseDown, at: beside)))
                XCTAssertFalse(view.acceptsFirstMouse(for: nil))
                // With no hover, the first click must offer the destination for review.
                window.sendEvent(try event(.leftMouseDown, at: location))
                window.sendEvent(try event(.leftMouseUp, at: location))
                settle()
                XCTAssertEqual(menus.hoverCard?.interactive, true)
                XCTAssertTrue(opened.isEmpty)
                XCTAssertNil(model.selection)
                XCTAssertTrue(menuOpens.isEmpty)
                settle { dismissButton() != nil }
                let dismiss = try XCTUnwrap(dismissButton())
                if view === links.last { try capture("review") }
                XCTAssertEqual(dismiss.accessibilityPerformPress?(), true)
                // Wait for the interactive card's click catcher to leave the window.
                settle { host.hitTest(view.convert(point, to: host.superview)) === view }
                XCTAssertTrue(host.hitTest(view.convert(point, to: host.superview)) === view)
                XCTAssertNil(menus.hoverCard)
                target.mouseMoved(with: try event(.mouseMoved, at: location))
                settle()
                XCTAssertEqual(menus.hoverCard?.interactive, false)
                XCTAssertTrue(opened.isEmpty)
                XCTAssertNil(model.selection, "After hover")
                if view === links.last { try capture("hover") }
                window.sendEvent(try event(.leftMouseDown, at: location))
                XCTAssertNil(model.selection, "After down")
                window.sendEvent(try event(.leftMouseUp, at: location))
                settle()
                XCTAssertEqual(opened.map(\.absoluteString), [url])
                opened.removeAll()
                XCTAssertNil(model.selection)
                XCTAssertTrue(menuOpens.isEmpty)
                XCTAssertNil(menus.hoverCard)

                window.sendEvent(try event(.leftMouseDown, at: location))
                window.sendEvent(try event(.leftMouseDragged, at: beside))
                window.sendEvent(try event(.leftMouseUp, at: beside))
                settle()
                XCTAssertTrue(opened.isEmpty)
                XCTAssertNil(model.selection)
                XCTAssertTrue(menuOpens.isEmpty)
                XCTAssertNil(menus.hoverCard)
            }
            // An update between press and release can replace a link in place.
            let previous = try XCTUnwrap(links.first)
            let rect = try XCTUnwrap(previous.rects(for: 0).first)
            let location = previous.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
            previous.mouseMoved(with: try event(.mouseMoved, at: location))
            settle()
            XCTAssertNotNil(menus.hoverCard)
            window.sendEvent(try event(.leftMouseDown, at: location))
            try setSummary("Read \(hidden) for **details**.")
            settle {
                let updated = self.linkedRows(host)
                return updated.count == 2 && updated.allSatisfy { $0.chips.map(\.link.url.absoluteString) == [hidden] }
            }
            XCTAssertEqual(linkedRows(host).map { $0.chips.map(\.link.url.absoluteString) }, [[hidden], [hidden]])
            window.sendEvent(try event(.leftMouseUp, at: location))
            XCTAssertTrue(opened.isEmpty)
            XCTAssertNil(menus.hoverCard)
            XCTAssertNil(model.selection)
            XCTAssertTrue(menuOpens.isEmpty)
            try capture("changed")
            // The word beside the link belongs to the enclosing button.
            for view in linkedRows(host) {
                let rect = try XCTUnwrap(view.rects(for: 0).first)
                let beside = view.convert(CGPoint(x: 6, y: rect.midY), to: nil)
                window.sendEvent(try event(.leftMouseDown, at: beside))
                window.sendEvent(try event(.leftMouseUp, at: beside))
                settle()
            }
            XCTAssertEqual(menuOpens, [task.hostIdentity])
            XCTAssertEqual(model.selection, task.hostIdentity)
            XCTAssertTrue(opened.isEmpty)
            try setSummary("The packages passed.")
            settle { self.linkedRows(host).isEmpty }
            XCTAssertTrue(linkedRows(host).isEmpty)
            XCTAssertTrue(window.isVisible)
        }
    }
}
#endif
