// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import Observation
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporApp
@testable import VaporUI

@MainActor
final class MissionBrowserSessionTests: XCTestCase {
    private let host = "studio"
    private let run = "mission-" + String(repeating: "a", count: 32)

    private func mission(_ pass: String? = nil, status: MissionStatus = .active) throws -> VaporMission {
        try XCTUnwrap(missionPage(host, ids: ["welcome"], running: true, status: status,
                                  runID: pass ?? run, title: "Review onboarding", project: "app").missions.first)
    }

    private func task(_ pass: String? = nil, host: String = "studio", wrapper: String? = nil,
                      owner: String? = "welcome", claim: String? = nil, state: TaskState = .working,
                      pid: UInt32 = 5, project: String = "app", started: UInt64 = 1,
                      origin: TaskOrigin = .dispatch) -> TaskRecord {
        let id = pass ?? run
        let facet: [String: JSONValue] = owner.map {
            ["vapor.mission": .object(["mission_id": .string($0), "run_id": .string(claim ?? id)])]
        } ?? [:]
        return TaskRecord(id: id, prompt: "Check onboarding", title: "Check onboarding", provider: .codex,
                          cwd: "/fixture", project: project, rexSession: "review", sessionId: wrapper ?? id,
                          pid: pid, state: state, headline: "Reading", createdAtSecs: started, updatedAtSecs: 4,
                          hostId: host, origin: origin, facets: facet)
    }

    private func page(_ id: String = "tab_1", link: BrowserSessionLink? = nil) -> SessionBrowserTab {
        SessionBrowserTab(tabId: id, link: link ?? BrowserSessionLink(sessionId: run, taskId: run),
                          documentId: UUID().uuidString, origin: "https://private.example", profile: "workspace",
                          canPick: true, canPreview: true)
    }

    // spec[verify view.browser.pin]
    func testThePinNeedsOneCurrentPassAndOneExactTab() throws {
        let mission = try mission()
        let active = task()
        let tab = page()
        func resolve(_ tasks: [TaskRecord], _ tabs: [SessionBrowserTab], owner: VaporMission? = nil,
                     target: String = "tab_1", host: String = "studio") -> MissionBrowserSession? {
            MissionBrowserSession(mission: owner ?? mission, target: target, host: host,
                                  rows: tasks, browser: SessionBrowserStore(preview: tabs))
        }
        let current = try XCTUnwrap(resolve([active], [page("tab_2"), tab]))
        XCTAssertEqual(current.task.id, run)
        XCTAssertEqual(current.tab, tab)
        for bad in [task(owner: nil), task(owner: "other"), task(owner: "Welcome"), task(claim: "older"),
                    task(wrapper: "older"), task(host: "remote"), task(project: "App"),
                    task(state: .exited), task(pid: 0), task(origin: .terminal)] {
            XCTAssertNil(resolve([bad], [tab]))
        }
        for bad in [[], [page("tab_2")], [tab, tab], [page(link: .init(sessionId: run))],
                    [page(link: .init(taskId: run))], [page(link: .init(sessionId: "older", taskId: run))]] {
            XCTAssertNil(resolve([active], bad))
        }
        XCTAssertNil(resolve([active], [tab], host: "remote"))
        XCTAssertNil(resolve([active, active], [tab]))
        XCTAssertNil(resolve([active, task("other", wrapper: run)], [tab]))
        XCTAssertNil(resolve([active], [tab], owner: try self.mission("next")))
        XCTAssertNil(resolve([active], [tab], owner: try self.mission(status: .paused)))
        XCTAssertNil(resolve([active], [tab], owner: try self.mission(status: .ended)))
        for bad in ["tab_", "tab_１", "tab_1 ", "https://private.example"] {
            XCTAssertNil(resolve([active], [page(bad)], target: bad))
        }
        for stale in [resolve([task(started: 2)], [tab]), resolve([task(pid: 6)], [tab]), resolve([active], [page()])] {
            XCTAssertFalse(current.matches(try XCTUnwrap(stale)))
        }
    }

    @MainActor @Observable
    fileprivate final class Visit {
        var rows: [TaskRecord] = []
        var tabs: [SessionBrowserTab] = []
        var closed = false
        var refreshed = 0
        var opened: [String] = []
    }

    // spec[verify field.agent.visibility+2] spec[verify view.browser.pin]
    func testReviewTheCurrentSessionAndWithdrawAStalePin() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        XCTAssertEqual(NSApplication.shared.activationPolicy(), .prohibited)
        VaporFonts.register()
        let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let transport = URLSession(configuration: config)
        defer { transport.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: transport, useNativeTransport: false)
        let replacement = try mission("next")
        let mission = try mission()
        let project = ProjectInfo(name: "app", path: "/fixture", activeRexSession: false, hostId: host)
        let row = task()
        for width in [320, 688] {
            let model = MissionWorkspaceModel(client: client, host: host)
            model.current = mission
            model.screen = .detail
            let window = MainWindowModel(defaults: nil)
            window.selectMission(MissionGridKey(mission))
            let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [row])
            let visit = Visit()
            visit.rows = [row]
            visit.tabs = [self.page()]
            let panel = ConversationPanelSource(host: host, generation: 1) { subject, edit in
                XCTAssertEqual(subject, FieldSubject(mission))
                XCTAssertNil(edit)
                let data = visit.closed
                    ? #"{"host_id":"studio","kind":"mission","id":"welcome","revision":2,"tabs":[]}"#
                    : #"{"host_id":"studio","kind":"mission","id":"welcome","revision":1,"focus":"browser-tab_1","tabs":[{"id":"browser-tab_1","app":"browser","title":"Browser","target":"tab_1","pinned":true}]}"#
                return try ConversationPanel.read(Data(data.utf8), for: subject)
            }
            let source = MissionBrowserSource { mission, target in
                MissionBrowserSession.review({
                    MissionBrowserSession(mission: mission, target: target, host: self.host, rows: visit.rows,
                                          browser: SessionBrowserStore(preview: visit.tabs))
                }) { task in
                    MissionBrowserSession.open(task, in: window, store: store)
                    visit.opened.append(task.id)
                }
            } refresh: { _ in
                visit.refreshed += 1
                if visit.refreshed == 2 { visit.tabs = [self.page()] }
                if visit.refreshed == 3 { model.current = replacement }
                if visit.refreshed == 4 { visit.tabs = [self.page("tab_2")] }
                return true
            }
            let size = CGSize(width: width, height: 720)
            let view = MissionPageView(journey: model, fromGrid: true, projects: [project], fieldClient: client)
                .environment(\.conversationPanelSource, panel)
                .environment(\.missionBrowserSource, source)
                .environment(\.panelSizes, PanelSizes())
                .environment(\.scenePhase, .active)
                .environment(\.accessibilityEnabled, true)
                .environment(VaporOverlayCoordinator())
                .frame(width: size.width, height: size.height)
                .background(VaporTheme.panelBg).preferredColorScheme(.dark)
                .transaction { $0.disablesAnimations = true }
            func image(_ key: String) -> URL { folder?.appendingPathComponent("mission-browser-\(width)-\(key).png") ?? scratch }
            try SnapshotRenderer.renderPNG(view: view, to: image("removed"), size: size) { host in
                XCTAssertEqual(host.window?.isVisible, false)
                @MainActor func capture(_ key: String) throws {
                    try SnapshotRenderer.rejectChapterText(["private.example", "workspace", self.run], in: host)
                    try SnapshotRenderer.writePNG(host, to: image(key), size: size)
                }
                @MainActor func review() throws {
                    let button = try SnapshotRenderer.element(in: host, id: "vapor.mission.browser.review", enabled: true)
                    XCTAssertEqual(button.accessibilityPerformPress?(), true)
                }
                _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.browser.review", enabled: true)
                XCTAssertTrue(visit.opened.isEmpty)
                try capture("current")
                try review()
                let deadline = ContinuousClock.now + .seconds(3)
                while visit.opened.isEmpty && ContinuousClock.now < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
                XCTAssertEqual(visit.opened, [self.run])
                XCTAssertEqual(window.pane, .sessions)
                XCTAssertEqual(window.panelTask(store)?.hostIdentity, row.hostIdentity)
                window.selectMission(MissionGridKey(mission))
                try review()
                _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.browser.changed")
                XCTAssertEqual(visit.opened, [self.run])
                try review()
                _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.browser.unavailable")
                XCTAssertEqual(visit.opened, [self.run])
                model.current = mission
                _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.browser.review", enabled: true)
                try review()
                _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.browser.unavailable")
                XCTAssertEqual(visit.opened, [self.run])
                try capture("unavailable")
                visit.tabs = [self.page()]
                _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.browser.review", enabled: true)
                visit.rows = []
                _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.browser.unavailable")
                visit.rows = [row]
                visit.closed = true
                try review()
                _ = try SnapshotRenderer.element(in: host, id: "vapor.panel.app.notes")
                XCTAssertEqual(visit.opened, [self.run])
                XCTAssertEqual(visit.refreshed, 5)
                XCTAssertEqual(window.pane, .mission(MissionGridKey(mission)))
            }
        }
    }
}
#endif
