// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporApp
@testable import VaporUI

/// The website pairs the same conversation on Mac and iPhone. Feed the
/// shipping grid, inspector, and menu the same synthetic chapter and turn.
@MainActor
final class MarketingTourTests: XCTestCase {
    private enum Scene: String, CaseIterable {
        case draft, started, usage, answer, reply

        var onWork: Bool { self != .draft && self != .started }

        var progress: (status: String, chapter: String, latest: String)? {
            switch self {
            case .draft: nil
            case .started: ("Reading files", "The checkout button sits at the bottom of the screen. I’ll test it with the keyboard open.", "Opening checkout on iPhone.")
            case .usage: ("Editing files", "The keyboard covers Pay when a field gets focus.", "Checking the button position.")
            case .answer: ("Running commands", "You chose “Keep it above the keyboard”. I moved Pay up when a field gets focus.", "Testing with the keyboard open.")
            case .reply: ("Reading files", "I’ll update the checkout layout based on your answer.", "Reviewing the reply.")
            }
        }
    }

    private let now: UInt64 = 1_797_342_060
    private let prompt = "Fix the checkout button on mobile."

    private func makeStore(_ scene: Scene) -> PoolStore {
        var accounts = MarketingRenderer.pool(nowSecs: now)
        if !scene.onWork {
            accounts[0].readiness = .ready
            accounts[0].usage = UsageSnapshot(observedAtSecs: now - 20,
                fiveHour: QuotaWindow(used: 9_800, resetsAtSecs: now + 2_640, windowSecs: 18_000),
                weekly: accounts[0].usage?.weekly)
            accounts[0].activeSessions = scene == .started ? 1 : 0
        }
        accounts[1].activeSessions = scene.onWork ? 1 : 0
        accounts[1].activeFrontierSessions = accounts[1].activeSessions
        accounts[3] = AccountRecord(id: "codex:personal", label: "personal", provider: .codex, configDir: nil,
            readiness: .ready, usage: UsageSnapshot(observedAtSecs: now - 60,
                fiveHour: QuotaWindow(used: 1_800, resetsAtSecs: now + 14_100, windowSecs: 18_000),
                weekly: QuotaWindow(used: 2_400, resetsAtSecs: now + 263_580, windowSecs: 604_800)),
            activeSessions: 0, activeFrontierSessions: 0)
        var tasks = [TaskRecord]()
        var examples = [String: (title: String, chapter: String, latest: String)]()
        func add(_ id: String, _ title: String, _ project: String, _ account: Int,
                 _ state: TaskState, _ age: UInt64, _ latest: String, activity: String = "Ready", chapter: String? = nil) {
            let provider = accounts[account].provider
            tasks.append(TaskRecord(id: id, prompt: chapter == nil ? title : prompt, title: title, provider: provider,
                cwd: "/Users/dev/Projects/" + project, project: project, rexSession: project, rexWindow: "main",
                rexBlock: "pane-" + id, accountId: accounts[account].id, sessionId: "session-" + id,
                state: state, headline: activity, createdAtSecs: now - age - 240, updatedAtSecs: now - age,
                model: provider == .claude ? "opus" : "gpt-5"))
            examples[id] = (title, chapter ?? latest, latest)
        }
        // The session ID determines the avatar. Keep these tiles in sync
        // with the iPhone and the other frames of the checkout example.
        if let turn = scene.progress {
            add("tour-checkout-8994", "Fix mobile checkout", "web", scene.onWork ? 1 : 0, .working, 0,
                turn.latest, activity: turn.status, chapter: turn.chapter)
        }
        add("tour-cart-1790", "Test the cart API", "api", 2, .working, 24, "Testing one cart in two tabs.", activity: "Running commands")
        add("tour-receipt-5297", "Polish receipt email", "web", 1, .idle, 180, "Added the total to the subject.")
        add("tour-notes-26222", "Check the release notes", "docs", 2, .idle, 420, "All six links work.")
        add("tour-tests-12873", "Update checkout tests", "web", 3, scene == .draft ? .idle : .exited, 780, "Saved card tests passed.")
        let store = MarketingRenderer.makeStore(nowSecs: now, accounts: accounts, tasks: tasks,
                                                dispatchPrompt: scene == .draft ? "@web " + prompt : "")
        if scene == .draft { store.selectedProvider = .claude }
        SnapshotRenderer.installChapterExamples(in: store, examples: examples)
        return store
    }

    // spec[verify session.grid.activity] spec[verify session.summary.one]
    func testTheTourKeepsActivitySeparateFromTheLatestTurn() throws {
        _ = NSApplication.shared
        let output = ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"]
        if output != nil {
            MarkdownLinkTests.registerCaptureFonts()
            VaporFonts.register()
        }
        for scene in Scene.allCases {
            let store = makeStore(scene)
            XCTAssertFalse(store.allowConnections)
            let task = try XCTUnwrap(store.state.tasks.first)
            if let progress = scene.progress {
                XCTAssertEqual(store.display(task).prose?.source, progress.latest)
                XCTAssertEqual(store.display(task).activity, progress.status)
                XCTAssertEqual(task.accountId, scene.onWork ? "claude:work" : "claude:personal")
            } else {
                XCTAssertEqual(store.dispatchPrompt, "@web " + prompt)
            }
            for session in store.state.tasks {
                XCTAssertTrue(store.display(session).statusIsProse)
            }
            guard let output else { continue }
            let folder = URL(fileURLWithPath: output, isDirectory: true)
            let model = MainWindowModel(defaults: nil)
            if scene != .draft {
                model.chosenGridWidth = 354
                model.density = .list
            }
            if scene == .usage { model.showPool() }
            else if scene != .draft { model.select(task.hostIdentity, store: store) }
            _ = try SnapshotRenderer.renderMainWindowInChrome(store: store, model: model, size: CGSize(width: 876, height: 588),
                to: folder.appendingPathComponent("desktop-\(scene.rawValue).png"))
            let menu = SnapshotRenderer.makeRoot(store: store).environment(\.accessibilityEnabled, true)
            try SnapshotRenderer.renderPNG(view: menu,
                to: folder.appendingPathComponent("menu-\(scene.rawValue).png")) { host in
                if scene == .usage { try self.scrollToLogins(host) }
            }
        }
    }

    private func scrollToLogins(_ host: NSView) throws {
        func scrollView(_ node: NSView) -> NSScrollView? {
            if let view = node as? NSScrollView, let document = view.documentView,
               document.frame.height > view.contentView.bounds.height + 120 { return view }
            return node.subviews.lazy.compactMap(scrollView).first
        }
        let scroll = try XCTUnwrap(scrollView(host))
        let clip = scroll.contentView
        let document = try XCTUnwrap(scroll.documentView)
        let window = try XCTUnwrap(host.window)
        let header = try SnapshotRenderer.element(in: host, text: "Provider logins")
        let screen = try XCTUnwrap(header.accessibilityFrame?())
        let frame = document.convert(window.convertFromScreen(screen), from: nil)
        clip.scroll(to: CGPoint(x: 0, y: frame.minY - 8))
        scroll.reflectScrolledClipView(clip)
        for account in ["claude:personal", "claude:work"] {
            _ = try SnapshotRenderer.element(in: host, id: "vapor.account.row." + account, inScroll: true)
        }
    }
}
#endif
