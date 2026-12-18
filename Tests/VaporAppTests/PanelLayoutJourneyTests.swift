// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import os
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

/// Local replies only. Even an unexpected request cannot reach a daemon.
final class PanelLayoutHost: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, request.httpMethod == "GET" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let reply: Data
        switch url.path {
        case "/v1/hosts":
            let studio = HostSummary(hostId: "studio", name: "Studio", online: true, lastSeenSecs: 1,
                                     projectCount: 1, activeTasks: 2)
            do { reply = try JSONEncoder().encode([studio]) }
            catch { client?.urlProtocol(self, didFailWithError: error); return }
        case "/v1/forum/snapshot":
            reply = Data("""
            {"threads":[{"id":"t7","project":"orchard","title":"July planting schedule","status":"open",
              "created_by":"person","created_at_secs":1764999900,"updated_at_secs":1765000000}],
             "posts":[],"tasks":[],"decisions":[],"questions":[]}
            """.utf8)
        default:
            XCTFail("Unexpected lookup \(url.path)")
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                              headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class PanelLayoutJourneyTests: XCTestCase {
    // spec[verify ui.panel.resizable] spec[verify field.panel.above-title]
    // spec[verify field.tab.forum-pinned+2] spec[verify field.agent.visibility+2]
    // spec[verify field.panel.height] spec[verify ui.navigation.field-shortcut+2]
    // spec[verify app.panel.vocabulary]
    func testResizeCollapseRestoreAndRemoveTheLastPin() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        XCTAssertEqual(NSApplication.shared.activationPolicy(), .prohibited)
        VaporFonts.register()
        let suite = "vapor-layout-journey-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PanelLayoutHost.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        let project = ProjectInfo(name: "orchard", path: "/demo/orchard", activeRexSession: false, hostId: "studio")
        let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        let scratch = temporarySnapshotURL()
        func url(_ key: String) -> URL { folder?.appendingPathComponent("panel-\(key).png") ?? scratch }
        let size = CGSize(width: 440, height: 760)
        for pass in 0...2 {
            let id = pass == 1 ? "weather" : "trees"
            let task = TaskRecord(id: id, prompt: pass == 1 ? "Check the forecast" : "Plan the next planting",
                                  title: pass == 1 ? "Weather" : "Orchard plan", provider: .codex, cwd: "/demo/orchard",
                                  project: project.name, rexSession: "", sessionId: id, state: .working,
                                  headline: pass == 1 ? "Checking the forecast" : "Comparing planting dates",
                                  createdAtSecs: 1_764_999_910, updatedAtSecs: 1_765_000_000, hostId: "studio")
            let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [task])
            let model = MainWindowModel(defaults: defaults)
            model.select(task.hostIdentity, store: store)
            let subject = FieldSubject(task, mode: client.mode, hosts: [])
            let key = PanelSizes.Key.height(subject)
            var edits = 0
            let source = ConversationPanelSource(host: "studio", generation: 1) { selection, edit in
                XCTAssertEqual(selection, subject)
                if let edit {
                    XCTAssertEqual(pass, 2)
                    XCTAssertTrue(edit.tabs.isEmpty)
                    edits += 1
                    if edits == 1 { throw URLError(.timedOut) }
                }
                let tabs = edits < 2 ? #"[{"id":"forum","app":"forum","title":"Forum"}]"# : "[]"
                let data = Data("""
                {"host_id":"studio","kind":"session","id":"\(id)","revision":\(edits + 1),"tabs":\(tabs)}
                """.utf8)
                return try ConversationPanel.read(data, for: selection)
            }
            let coordinator = VaporOverlayCoordinator()
            let placement = OSAllocatedUnfairLock(initialState: false)
            let view = VaporFieldDetail(subject: subject, client: client, projects: [project]) {
                SessionDetailView(task: task, store: store, model: model)
            }
            .recordHeader {
                SessionHeaderView(task: task, store: store, model: model, overlayCoordinator: coordinator)
                    .padding(.horizontal, 12).frame(height: 42)
                VaporHairline(subtle: true)
            }
            .onPreferenceChange(VaporFieldVisible.self) { above in placement.withLock { $0 = above } }
            .environment(coordinator)
            .environment(\.vaporFieldRecord, .session(task))
            .environment(\.conversationPanelSource, source)
            .environment(\.panelSizes, model.panelSizes)
            .environment(\.scenePhase, .active)
            .environment(\.accessibilityEnabled, true)
            .frame(width: size.width, height: size.height)
            .background(VaporTheme.panelBg).preferredColorScheme(.dark)
            .transaction { $0.disablesAnimations = true }
            let final = ["folded", "other", "empty"][pass]
            try SnapshotRenderer.renderPNG(view: view, to: url(final), size: size) { host in
                XCTAssertEqual(host.window?.isVisible, false)
                @MainActor func button(_ label: String) throws -> AnyObject {
                    try SnapshotRenderer.element(in: host, text: label, enabled: true, timeout: .seconds(5))
                }
                @MainActor func capture(_ key: String) throws {
                    try SnapshotRenderer.writePNG(host, to: url(key), size: size)
                }
                @MainActor func handle() throws -> AnyObject {
                    try SnapshotRenderer.element(in: host, id: "vapor.panel.height", timeout: .seconds(4))
                }
                _ = try button("Close Forum")
                _ = try SnapshotRenderer.element(in: host, id: "vapor.forum.workspace", timeout: .seconds(5))
                let toggle = try button("Collapse Forum")
                let top = try XCTUnwrap(host.window?.frame.maxY)
                let original = try XCTUnwrap(toggle.accessibilityFrame?())
                XCTAssertEqual(top - original.maxY, pass == 2 ? 368 : 304, accuracy: 3)
                let title = try SnapshotRenderer.element(in: host, id: "vapor.main.detail.title")
                XCTAssertGreaterThan(original.minY, try XCTUnwrap(title.accessibilityFrame?()).maxY)
                XCTAssertTrue(placement.withLock { $0 })
                if pass == 0 {
                    try capture("open")
                    for _ in 0..<2 {
                        XCTAssertEqual(try handle().accessibilityPerformIncrement?(), true)
                        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
                    }
                    XCTAssertEqual(model.panelSizes.points(for: key), 368)
                    // Let the layout and the shortcut registration reach the
                    // same generation before dispatching a single key event.
                    host.layoutSubtreeIfNeeded()
                    let larger = try SnapshotRenderer.element(in: host, id: "vapor.field.toggle",
                        text: "Collapse Forum", enabled: true, timeout: .seconds(5))
                    let resized = try XCTUnwrap(larger.accessibilityFrame?())
                    XCTAssertEqual(original.maxY - resized.maxY, 64, accuracy: 2)
                    _ = try handle()
                    // The resize control is still visible under its own label.
                    // The exclusion must detect it before we send Command-J.
                    XCTAssertThrowsError(try SnapshotRenderer.element(in: host, id: "vapor.field.toggle",
                        text: "Collapse Forum", enabled: true, excluding: "vapor.panel.height", timeout: .zero))
                    try capture("larger")
                    let window = try XCTUnwrap(host.window)
                    @MainActor func togglePanel() throws {
                        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, characters: "j", charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38))
                        XCTAssertTrue(window.performKeyEquivalent(with: event))
                    }
                    try togglePanel()
                    let folded: AnyObject
                    do {
                        folded = try SnapshotRenderer.element(in: host, id: "vapor.field.toggle", text: "Expand Forum",
                            enabled: true, excluding: "vapor.panel.height", timeout: .seconds(5))
                    } catch {
                        if folder != nil { try? capture("shortcut-failure") }
                        throw error
                    }
                    XCTAssertTrue(placement.withLock { $0 })
                    let header = try SnapshotRenderer.element(in: host, id: "vapor.main.detail.title")
                    XCTAssertGreaterThan(try XCTUnwrap(folded.accessibilityFrame?()).minY,
                                         try XCTUnwrap(header.accessibilityFrame?()).maxY)
                    try togglePanel()
                    _ = try button("Close Forum")
                    _ = try button("Collapse Forum")
                    _ = try handle()
                    try togglePanel()
                    _ = try SnapshotRenderer.element(in: host, id: "vapor.field.toggle", text: "Expand Forum",
                        enabled: true, excluding: "vapor.panel.height", timeout: .seconds(5))
                    XCTAssertEqual(model.panelSizes.points(for: key), 368)
                } else if pass == 1 {
                    XCTAssertNil(model.panelSizes.points(for: key))
                } else {
                    XCTAssertEqual(model.panelSizes.points(for: key), 368)
                    try capture("restored")
                    XCTAssertEqual(try button("Close Forum").accessibilityPerformPress?(), true)
                    _ = try SnapshotRenderer.element(in: host, text: "Couldn’t confirm the change. Check the tabs and try again.")
                    try capture("retry")
                    XCTAssertEqual(try button("Close Forum").accessibilityPerformPress?(), true)
                    let apps = try button("Collapse Apps")
                    try SnapshotRenderer.rejectChapterText(["Collapse Field", "Expand Field", "New field", "Field tabs"], in: host)
                    XCTAssertEqual(apps.accessibilityPerformPress?(), true)
                    let reopen = try button("Expand Apps")
                    XCTAssertEqual(reopen.accessibilityPerformPress?(), true)
                    _ = try button("Collapse Apps")
                    try SnapshotRenderer.rejectChapterText(["Collapse Field", "Expand Field", "New field", "Field tabs"], in: host)
                    XCTAssertEqual(edits, 2)
                }
            }
        }
    }
}
#endif
