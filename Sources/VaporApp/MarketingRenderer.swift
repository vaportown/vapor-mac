// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import SwiftUI
import VaporMacCore

/// Product screenshots for the website and READMEs, written by `--render-marketing <dir>`.
///
/// Every image is the shipping `RootPopoverView` laid out offscreen at the real panel size
/// (`396×516pt`, 2× pixels) over synthetic pool state. Nothing here is a redrawn mockup:
/// when the app's views change, rerun `scripts/render-marketing.sh` and the pictures follow.
@MainActor
enum MarketingRenderer {
    static func renderAll(to outputDir: String) throws -> [String] {
        VaporFonts.register()
        let dirURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let now: UInt64 = 1_765_000_600
        // The main window: every session in the grid, the selected one in the panel.
        let windowStore = makeStore(nowSecs: now, accounts: pool(nowSecs: now), tasks: activeTasks(nowSecs: now))
        let windowURL = dirURL.appendingPathComponent("window.png")
        let windowModel = MainWindowModel(defaults: nil)
        // The waiting session is pinned, so it sits at the top with its request in the panel.
        if let first = windowStore.state.tasks.first(where: \.needsYou) ?? windowStore.state.tasks.first {
            windowModel.togglePin(first, store: windowStore)
            windowModel.select(first.hostIdentity, store: windowStore)
        }
        try SnapshotRenderer.renderMainWindowInChrome(store: windowStore, model: windowModel, to: windowURL)

        // Settings live in the main window: the connection, sign-in, and preferences.
        let settingsStore = makeStore(nowSecs: now, accounts: pool(nowSecs: now), tasks: activeTasks(nowSecs: now))
        let settingsModel = MainWindowModel(defaults: nil)
        settingsModel.showSettings(.general)
        _ = try SnapshotRenderer.renderMainWindowInChrome(
            store: settingsStore, model: settingsModel, to: dirURL.appendingPathComponent("settings.png")
        )

        let scenes: [(filename: String, makeView: () -> AnyView)] = [
            // Type a prompt, pick an agent, send it. Harnesses and usage stay in view.
            ("dispatch.png", {
                let store = makeStore(
                    nowSecs: now,
                    accounts: pool(nowSecs: now),
                    tasks: activeTasks(nowSecs: now),
                    dispatchPrompt: "add retries to the webhook sender"
                )
                return AnyView(SnapshotRenderer.makeRoot(store: store))
            }),
            // Every subscription in one list: 5-hour and weekly usage, time to reset, what is in use.
            ("accounts.png", {
                let store = makeStore(nowSecs: now, accounts: pool(nowSecs: now), tasks: [])
                return AnyView(SnapshotRenderer.makeRoot(store: store))
            }),
            // What each agent is doing, and which one is waiting on you.
            ("tasks.png", {
                let store = makeStore(
                    nowSecs: now,
                    accounts: [pool(nowSecs: now)[1]],
                    tasks: activeTasks(nowSecs: now),
                    browserTabs: []
                )
                return AnyView(SnapshotRenderer.makeRoot(store: store))
            }),
            // Per-account controls.
            ("account-menu.png", {
                // The Codex account goes first so its Claim Reset stays in view above the open menu.
                let all = pool(nowSecs: now)
                let store = makeStore(
                    nowSecs: now,
                    accounts: [all[2], all[0], all[1], all[3]],
                    tasks: [],
                    browserTabs: []
                )
                let coordinator = VaporOverlayCoordinator()
                coordinator.open(
                    id: "account.claude:work",
                    anchorRect: CGRect(x: 358, y: 168, width: 26, height: 26),
                    minWidth: 184,
                    maxWidth: 280,
                    alignment: .trailing,
                    items: [
                        VaporMenuItem(
                            id: "signin-reset.claude:work",
                            title: "Sign in to claude.ai…",
                            glyph: .key,
                            action: {}
                        ),
                        VaporMenuItem(
                            id: "hold.claude:work",
                            title: "Pause routing",
                            glyph: .pause,
                            action: {}
                        ),
                        VaporMenuItem(
                            id: "remove.claude:work",
                            title: "Remove harness",
                            glyph: .trash,
                            isDestructive: true,
                            isDividerBefore: true,
                            action: {}
                        ),
                    ]
                )
                return AnyView(SnapshotRenderer.makeRoot(store: store, overlayCoordinator: coordinator))
            }),
            // Adding another subscription without leaving the panel.
            ("add-account.png", {
                let store = makeStore(
                    nowSecs: now,
                    accounts: Array(pool(nowSecs: now).prefix(2)),
                    tasks: [],
                    browserTabs: []
                )
                store.isInlineAddExpanded = true
                return AnyView(SnapshotRenderer.makeRoot(store: store))
            }),
            // Vapor Browser status: which pages agents have open, in which profile.
            ("browser.png", {
                let store = makeStore(
                    nowSecs: now,
                    accounts: [pool(nowSecs: now)[1]],
                    tasks: [],
                    browserTabs: browserTabs()
                )
                return AnyView(SnapshotRenderer.makeRoot(store: store))
            }),
            // First run on a Mac that already has agent CLIs signed in.
            ("first-run.png", {
                let store = makeStore(nowSecs: now, accounts: [], tasks: [], browserTabs: [])
                // Nothing has opened the browser yet on a fresh install.
                store.browserStatus = .stopped(binaryPath: store.localBrowserPath ?? "")
                return AnyView(SnapshotRenderer.makeRoot(store: store))
            }),
        ]

        var written: [String] = [windowURL.path]
        for scene in scenes {
            let fileURL = dirURL.appendingPathComponent(scene.filename)
            try SnapshotRenderer.renderPNG(view: scene.makeView(), to: fileURL)
            written.append(fileURL.path)
        }
        return written
    }

    // MARK: - Synthetic state

    static func makeStore(
        nowSecs: UInt64,
        accounts: [AccountRecord],
        tasks: [TaskRecord],
        dispatchPrompt: String = "",
        page: PopoverPage = .pool,
        browserTabs: [BrowserTab]? = nil
    ) -> PoolStore {
        // No marks file: a render keeps its marks in memory, with a fixed clock so the
        // chips' colours are the same on every machine.
        // A screenshot must never look up a saved login or ask the running daemon
        // about its pending update, even when SwiftUI remounts the session list.
        let store = PoolStore(
            environment: ["VAPOR_DAEMON_URL": DaemonEndpoint.defaultLocal.rawString, "VAPOR_MAC_LOG_PATH": "/dev/null"],
            allowConnections: false, locateRex: { URL(fileURLWithPath: "/Applications/Rex.app") },
            marksURL: nil, modelDefaults: nil
        )
        store.marks.replaceForJourney(SessionMarks(), now: Date(timeIntervalSince1970: TimeInterval(nowSecs)))
        store.nowSecs = nowSecs
        store.page = page
        store.dispatchPrompt = dispatchPrompt
        store.localDaemonPath = "/usr/local/bin/vapord"
        // Fixed helper state, so the Settings line does not depend on the machine that renders.
        store.localBrowserPath = "/Applications/Vapor.app/Contents/Helpers/VaporBrowser.app/Contents/MacOS/vapor-browser"
        store.localClaudeResetPath = "/Applications/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset"
        // The version this app expects, so no screenshot asks for a daemon update.
        let daemonVersion = String(LocalDaemonDiscovery.pinnedRelease.dropFirst())
        store.daemonVersion = daemonVersion
        store.state = PoolState(
            connection: .connected(hasInitialSnapshot: true),
            accounts: accounts,
            leases: [],
            tasks: tasks,
            projects: projects(),
            metadata: ["daemon": "vapord", "version": daemonVersion],
            lastSnapshotAtSecs: nowSecs - 8
        )
        SnapshotRenderer.installChapterExamples(in: store)
        let tabs = browserTabs ?? Array(Self.browserTabs().prefix(1))
        store.browserStatus = .running(
            version: LocalBrowserDiscovery.pinnedVersion,
            tabs: tabs,
            profiles: [
                BrowserProfileSummary(profile: "work", storeId: "store-1", openTabs: 2, persisted: true),
                BrowserProfileSummary(profile: "staging", storeId: "store-2", openTabs: 1, persisted: true),
            ]
        )
        return store
    }

    private static func projects() -> [ProjectInfo] {
        [
            ProjectInfo(name: "api", path: "/home/dev/src/api", activeRexSession: true),
            ProjectInfo(name: "web", path: "/home/dev/src/web", activeRexSession: true),
            ProjectInfo(name: "mobile", path: "/home/dev/src/mobile", activeRexSession: false),
            ProjectInfo(name: "infra", path: "/home/dev/src/infra", activeRexSession: false),
        ]
    }

    /// Two Claude subscriptions, one Codex, one Antigravity. The first Claude account has just
    /// run out; the second is carrying its sessions.
    private static func pool(nowSecs: UInt64) -> [AccountRecord] {
        [
            AccountRecord(
                id: "claude:personal",
                label: "personal",
                provider: .claude,
                configDir: "/home/dev/.claude",
                readiness: .limited(resetsAtSecs: nowSecs + 2_640, reason: "5h rate limit reached"),
                usage: UsageSnapshot(
                    observedAtSecs: nowSecs - 20,
                    fiveHour: QuotaWindow(used: 10_000, resetsAtSecs: nowSecs + 2_640, windowSecs: 18_000),
                    weekly: QuotaWindow(used: 7_100, resetsAtSecs: nowSecs + 180_000, windowSecs: 604_800),
                    earnedResetAvailable: false
                ),
                activeSessions: 0,
                activeFrontierSessions: 0
            ),
            AccountRecord(
                id: "claude:work",
                label: "work",
                provider: .claude,
                configDir: "/home/dev/.config/vapor/profiles/claude/work",
                readiness: .ready,
                usage: UsageSnapshot(
                    observedAtSecs: nowSecs - 15,
                    fiveHour: QuotaWindow(used: 3_400, resetsAtSecs: nowSecs + 9_420, windowSecs: 18_000),
                    weekly: QuotaWindow(used: 4_200, resetsAtSecs: nowSecs + 291_600, windowSecs: 604_800),
                    earnedResetAvailable: false
                ),
                activeSessions: 2,
                activeFrontierSessions: 1
            ),
            AccountRecord(
                id: "codex:team",
                label: "team",
                provider: .codex,
                configDir: "/home/dev/.codex",
                readiness: .ready,
                usage: UsageSnapshot(
                    observedAtSecs: nowSecs - 42,
                    fiveHour: QuotaWindow(used: 1_200, resetsAtSecs: nowSecs + 16_200, windowSecs: 18_000),
                    weekly: QuotaWindow(used: 3_100, resetsAtSecs: nowSecs + 432_000, windowSecs: 604_800),
                    earnedResetAvailable: true
                ),
                activeSessions: 1,
                activeFrontierSessions: 1
            ),
            AccountRecord(
                id: "antigravity:local",
                label: "Antigravity",
                provider: .antigravity,
                configDir: "/home/dev/.gemini/antigravity-cli",
                readiness: .ready,
                usage: UsageSnapshot(
                    observedAtSecs: nowSecs - 60,
                    fiveHour: QuotaWindow(used: 1_800, resetsAtSecs: nowSecs + 14_100, windowSecs: 18_000),
                    weekly: nil,
                    earnedResetAvailable: false
                ),
                activeSessions: 0,
                activeFrontierSessions: 0
            ),
        ]
    }

    private static func activeTasks(nowSecs: UInt64) -> [TaskRecord] {
        [
            TaskRecord(
                id: "task-041",
                prompt: "Upgrade the payments SDK and run the migration",
                title: "Upgrade the payments SDK",
                provider: .codex,
                cwd: "/home/dev/src/api",
                project: "api",
                rexSession: "api",
                rexWindow: "main",
                rexBlock: "blk-07",
                accountId: "codex:team",
                sessionId: "sess-102",
                pid: 4903,
                state: .waiting,
                headline: "Allow Bash: npm run migrate",
                createdAtSecs: nowSecs - 480,
                updatedAtSecs: nowSecs - 30,
                tier: .frontier,
                model: "gpt-5.3-codex",
                attention: TaskAttention(
                    kind: .permission,
                    message: "Allow Bash: npm run migrate",
                    sinceSecs: nowSecs - 30
                )
            ),
            TaskRecord(
                id: "task-042",
                prompt: "Fix the flaky sync test",
                title: "fix-flaky-sync-test",
                provider: .claude,
                cwd: "/home/dev/src/api",
                project: "api",
                rexSession: "api",
                rexWindow: "ci",
                rexBlock: "blk-11",
                accountId: "claude:work",
                sessionId: "sess-101",
                pid: 4821,
                state: .working,
                headline: "Running commands",
                createdAtSecs: nowSecs - 135,
                updatedAtSecs: nowSecs - 4,
                tier: .frontier,
                model: "claude-opus-4-6"
            ),
            TaskRecord(
                id: "task-043",
                prompt: "Tighten the settings page spacing",
                title: "settings-page-spacing",
                provider: .claude,
                cwd: "/home/dev/src/web",
                project: "web",
                rexSession: "web",
                rexWindow: "ui",
                rexBlock: "blk-14",
                accountId: "claude:work",
                sessionId: "sess-103",
                pid: 4950,
                state: .working,
                headline: "Editing files",
                createdAtSecs: nowSecs - 65,
                updatedAtSecs: nowSecs - 12,
                tier: .standard,
                model: "claude-sonnet-4-6"
            ),
            TaskRecord(
                id: "task-044",
                prompt: "Refresh the changelog and CLI examples",
                title: "refresh-changelog",
                provider: .antigravity,
                cwd: "/home/dev/src/web",
                project: "web",
                rexSession: "web",
                rexWindow: "main",
                rexBlock: "blk-15",
                accountId: "antigravity:local",
                sessionId: "sess-104",
                pid: 4977,
                state: .working,
                headline: "Reading files",
                createdAtSecs: nowSecs - 40,
                updatedAtSecs: nowSecs - 9,
                tier: .hydrogen,
                model: "gemini-2.5-flash"
            ),
        ]
    }

    private static func browserTabs() -> [BrowserTab] {
        [
            BrowserTab(
                tabId: "tab-1",
                profile: "work",
                url: "https://github.com/acme/api/pull/482",
                title: "Fix flaky sync test · Pull Request #482",
                epoch: 4
            ),
            BrowserTab(
                tabId: "tab-2",
                profile: "work",
                url: "https://app.example.com/billing/invoices",
                title: "Invoices · Billing",
                epoch: 2
            ),
            BrowserTab(
                tabId: "tab-3",
                profile: "staging",
                url: "https://staging.example.com/settings",
                title: "Settings · Staging",
                epoch: 7
            ),
        ]
    }
}
