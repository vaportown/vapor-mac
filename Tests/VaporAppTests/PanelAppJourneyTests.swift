// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class PanelAppJourneyTests: XCTestCase {
    // spec[verify app.panel.custom] spec[verify field.agent.visibility+2]
    func testReviewCreateRetryAndAddAnItemInThePinnedTab() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        XCTAssertEqual(NSApplication.shared.activationPolicy(), .prohibited)
        VaporFonts.register()
        let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PanelLayoutHost.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session, useNativeTransport: false)
        let subject = SuggestedLibrary.subject
        let project = ProjectInfo(name: subject.project, path: "/demo/books", activeRexSession: false, hostId: subject.host)
        let task = TaskRecord(id: subject.id, prompt: "Collect the sources for this week", title: "Coastal history",
                              provider: .codex, cwd: "/demo/books", project: project.name, rexSession: "",
                              sessionId: subject.id, state: .idle, headline: "Ready to read",
                              createdAtSecs: 1_764_999_910, updatedAtSecs: 1_765_000_000, hostId: subject.host)
        for width in [320, 560] {
            let size = CGSize(width: width, height: 745)
            func url(_ step: String) -> URL {
                (folder ?? directory).appendingPathComponent("app-tab-\(width)-\(step).png")
            }
            let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [task])
            let model = MainWindowModel(defaults: nil)
            model.select(task.hostIdentity, store: store)
            let library = SuggestedLibrary()
            var panel = try SuggestedLibrary.panel()
            var edits = [ConversationPanel]()
            let source = ConversationPanelSource(host: "studio", generation: 1, apps: library) { selection, change in
                XCTAssertEqual(selection, subject)
                if let change {
                    edits.append(change)
                    if edits.count == 1 { throw URLError(.timedOut) }
                    XCTAssertEqual(edits.first, change)
                    panel = try SuggestedLibrary.confirm(change)
                }
                return panel
            }
            let coordinator = VaporOverlayCoordinator()
            let view = VaporFieldDetail(subject: subject, client: client, projects: [project]) {
                SessionDetailView(task: task, store: store, model: model)
            }
            .recordHeader {
                SessionHeaderView(task: task, store: store, model: model, overlayCoordinator: coordinator)
                    .padding(.horizontal, 12).frame(height: 42)
                VaporHairline(subtle: true)
            }
            .environment(coordinator)
            .environment(\.vaporFieldRecord, .session(task))
            .environment(\.conversationPanelSource, source)
            .environment(\.scenePhase, .active)
            .environment(\.accessibilityEnabled, true)
            .frame(width: size.width, height: size.height)
            .background(VaporTheme.panelBg).preferredColorScheme(.dark)
            .transaction { $0.disablesAnimations = true }
            try SnapshotRenderer.renderPNG(view: view, to: url("saved"), size: size) { host in
                let window = try XCTUnwrap(host.window)
                XCTAssertFalse(window.isVisible)
                @MainActor func button(_ id: String) throws -> AnyObject {
                    try SnapshotRenderer.element(in: host, id: "vapor.panel.app." + id, enabled: true, timeout: .seconds(5))
                }
                @MainActor func press(_ id: String) throws {
                    let action = try button(id)
                    XCTAssertEqual(action.accessibilityPerformPress?(), true)
                }
                @MainActor func capture(_ step: String) throws {
                    XCTAssertFalse(window.isVisible)
                    try SnapshotRenderer.writePNG(host, to: url(step), size: size)
                }
                _ = try button("review")
                XCTAssertTrue(library.commands.withLock { $0.isEmpty })
                try capture("suggested")
                try press("review")
                _ = try button("create")
                try capture("review")
                try press("cancel")
                _ = try button("review")
                XCTAssertTrue(edits.isEmpty)
                XCTAssertEqual(library.commands.withLock { $0 }, [.list])
                try capture("cancelled")
                try press("review")
                try press("create")
                _ = try button("review")
                XCTAssertEqual(edits.count, 1)
                try capture("retry")
                try press("review")
                try press("create")
                _ = try button("add")
                XCTAssertEqual(edits.count, 2)
                XCTAssertEqual(panel.tabs.map(\.id), ["forum", "books", "later"])
                XCTAssertEqual(panel.tabs[1].target, SuggestedLibrary.book)
                XCTAssertEqual(panel.tabs[1].title, "Custom app")
                XCTAssertEqual(panel.focus, "books")
                XCTAssertTrue(panel.tabs[1].isPinned)
                try capture("pinned")
                try press("add")
                let deadline = ContinuousClock.now + .seconds(4)
                while SnapshotRenderer.visibleTextField(in: host, placeholder: "Title") == nil, ContinuousClock.now < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                    host.layoutSubtreeIfNeeded()
                }
                let title = try XCTUnwrap(SnapshotRenderer.visibleTextField(in: host, placeholder: "Title"))
                XCTAssertTrue(window.makeFirstResponder(title))
                let editor = try XCTUnwrap(title.currentEditor() as? NSTextView)
                editor.isContinuousSpellCheckingEnabled = false
                editor.isGrammarCheckingEnabled = false
                editor.isAutomaticSpellingCorrectionEnabled = false
                editor.insertText("The lighthouse log", replacementRange: editor.selectedRange())
                XCTAssertTrue(window.makeFirstResponder(nil))
                let save = try SnapshotRenderer.element(in: host, id: "vapor.apps.item.save", enabled: true)
                try capture("item")
                XCTAssertEqual(save.accessibilityPerformPress?(), true)
                _ = try button("add")
                _ = try SnapshotRenderer.element(in: host, text: "The lighthouse log")
                XCTAssertEqual(edits.count, 2, "The item belongs to the private library.")
                let writes = library.commands.withLock { commands in
                    commands.compactMap { command -> String? in
                        guard case .save(let app, nil, let values) = command, app == SuggestedLibrary.book else { return nil }
                        return values.title
                    }
                }
                XCTAssertEqual(writes, ["The lighthouse log"])
            }
        }
    }
}
#endif
