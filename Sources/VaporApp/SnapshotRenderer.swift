// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import SwiftUI
import VaporMacCore
import VaporUI

/// Headless 2× Retina (`840×1080px`) visual verification snapshot renderer for `--render-snapshots <dir>`.
@MainActor
enum SnapshotRenderer {
    // Use a command path so setup never reads a version from an installed app bundle.
    static let rexCommand = URL(fileURLWithPath: "/fixture/bin/rex")

    static func renderAll(to outputDir: String) throws -> [String] {
        VaporFonts.register()
        guard VaporFontRegistry.isRegularAvailable, VaporFontRegistry.isBoldAvailable else {
            throw NSError(domain: "VaporSnapshotRenderer", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "The native journey requires both bundled OpenMono fonts."])
        }
        let dirURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let baseNow: UInt64 = 1_765_000_600
        // Settings and the welcome show permissions; a replay must not read this Mac's.
        PermissionCenter.shared.freeze([
            .automation: .granted, .notifications: .notDetermined,
            .microphone: .denied, .loginItem: .needsApproval,
        ])
        let specs: [(filename: String, makeView: () -> AnyView)] = [
            ("01-home-accounts-first.png", {
                let store = makeStore(
                    nowSecs: baseNow,
                    tasks: [],
                    browserTabs: []
                )
                return AnyView(makeRoot(store: store))
            }),
            ("02-home-with-active-sessions.png", {
                let store = makeStore(
                    nowSecs: baseNow,
                    tasks: sampleActiveTasks(nowSecs: baseNow),
                    dispatchPrompt: "audit rate-limit backoff in vapord"
                )
                return AnyView(makeRoot(store: store))
            }),
            ("04-add-harness.png", {
                let store = MarketingRenderer.makeStore(nowSecs: baseNow, accounts: [], tasks: [], browserTabs: [])
                store.isSetupHidden = true
                store.isInlineAddExpanded = true
                store.harnessLogin = .failed(provider: .claude, message: "Claude sign-in was cancelled.")
                return AnyView(makeRoot(store: store))
            }),
            ("06-home-completed-tasks.png", {
                let tasks = sampleActiveTasks(nowSecs: baseNow).map { task in
                    TaskRecord(
                        id: task.id,
                        prompt: task.prompt,
                        title: task.title,
                        provider: task.provider,
                        cwd: task.cwd,
                        project: task.project,
                        rexSession: task.rexSession,
                        rexWindow: task.rexWindow,
                        rexBlock: task.rexBlock,
                        state: .exited,
                        headline: "Finished",
                        createdAtSecs: task.createdAtSecs,
                        updatedAtSecs: task.updatedAtSecs,
                        tier: task.tier,
                        model: task.model
                    )
                }
                let store = makeStore(nowSecs: baseNow, tasks: tasks)
                return AnyView(makeRoot(store: store))
            }),
            ("07-home-offline.png", {
                let store = makeStore(nowSecs: baseNow, tasks: [])
                store.state.connection = .disconnected
                return AnyView(makeRoot(store: store))
            }),
            ("08-cloud-host-control.png", {
                let store = makeCloudStore(nowSecs: baseNow)
                precondition(store.state.filteredAccounts.allSatisfy { $0.hostId == "studio" })
                precondition(store.state.filteredTasks.allSatisfy { $0.hostId == "studio" })
                return AnyView(makeRoot(store: store))
            }),
            ("09-cloud-subscription.png", {
                let store = makeCloudStore(nowSecs: baseNow)
                PoolReducer.markSubscriptionRequired(state: &store.state, upgradeURL: nil)
                return AnyView(makeRoot(store: store))
            }),
            ("12-browser-existing-tabs.png", {
                let store = makeBrowserStore(nowSecs: baseNow)
                return AnyView(makeRoot(store: store))
            }),
            ("13-browser-empty.png", {
                let store = makeBrowserStore(nowSecs: baseNow)
                store.browserStatus = .running(version: LocalBrowserDiscovery.pinnedVersion, tabs: [], profiles: [])
                return makeMainWindow(store: store) { model, _ in model.showSettings(.tools) }
            }),
            ("14-browser-stopped.png", {
                let store = makeBrowserStore(nowSecs: baseNow)
                store.browserStatus = .stopped(binaryPath: "/fixture/vapor-browser")
                return makeMainWindow(store: store) { model, _ in model.showSettings(.tools) }
            }),
            ("15-browser-missing.png", {
                let store = makeBrowserStore(nowSecs: baseNow)
                store.browserStatus = .notInstalled
                return makeMainWindow(store: store) { model, _ in model.showSettings(.tools) }
            }),
            ("16-browser-open-error.png", {
                let store = makeBrowserStore(nowSecs: baseNow)
                store.errorMessage = store.closedBrowserTabMessage
                return AnyView(makeRoot(store: store))
            }),
            ("17-cloud-offline-recovery.png", {
                let store = makeCloudStore(nowSecs: baseNow)
                store.state.connection = .disconnected
                precondition(store.connectionMode.isCloudRelay)
                precondition(store.endpoint.isLocalLoopback)
                return AnyView(makeRoot(store: store))
            }),
            ("18-cloud-account-setup.png", {
                let store = makeCloudStore(nowSecs: baseNow)
                store.isInlineAddExpanded = true
                precondition(store.connectionMode.isCloudRelay && store.endpoint.isLocalLoopback)
                return AnyView(makeRoot(store: store))
            }),
            ("08-home-busy-multiline.png", {
                let sample = sampleActiveTasks(nowSecs: baseNow)
                let tasks = (0..<8).map { index in
                    let task = sample[index % 2]
                    return TaskRecord(
                        id: "busy-\(index)",
                        prompt: task.prompt,
                        title: "\(task.title)-\(index)",
                        provider: task.provider,
                        cwd: task.cwd,
                        project: task.project,
                        rexSession: task.rexSession,
                        rexWindow: task.rexWindow,
                        rexBlock: task.rexBlock,
                        state: task.state,
                        headline: task.headline,
                        createdAtSecs: task.createdAtSecs,
                        updatedAtSecs: task.updatedAtSecs,
                        tier: task.tier,
                        model: task.model
                    )
                }
                let store = makeStore(
                    nowSecs: baseNow,
                    tasks: tasks,
                    dispatchPrompt: "Inspect the router\nCheck the recovery path\nSummarize the findings"
                )
                precondition(tasks.filter { $0.state == .waiting || $0.state == .failed }.count == 4)
                precondition(tasks.filter { $0.state == .working || $0.state == .launching }.count == 4)
                return AnyView(makeRoot(store: store))
            }),
            ("09-custom-provider-menu-open.png", {
                let store = makeStore(
                    nowSecs: baseNow,
                    tasks: [],
                    browserTabs: []
                )
                let coordinator = VaporOverlayCoordinator()
                store.openModelPicker(in: coordinator, inMenu: true)
                return AnyView(makeRoot(store: store, overlayCoordinator: coordinator))
            }),
            ("10-onboarding-no-daemon.png", {
                let store = makeStore(nowSecs: baseNow, tasks: [])
                store.state.connection = .disconnected
                store.localDaemonPath = nil
                store.daemonVersion = nil
                return AnyView(makeRoot(store: store))
            }),
            ("11-onboarding-empty-pool.png", {
                let store = makeStore(nowSecs: baseNow, tasks: [], browserTabs: [])
                store.state.accounts = []
                return AnyView(makeRoot(store: store))
            }),
            ("11a-first-harness-setup.png", {
                let store = MarketingRenderer.makeStore(nowSecs: baseNow, accounts: [], tasks: [], browserTabs: [])
                store.isInlineAddExpanded = true
                return AnyView(makeRoot(store: store))
            }),
            ("11b-first-harness-hidden.png", {
                let store = MarketingRenderer.makeStore(nowSecs: baseNow, accounts: [], tasks: [], browserTabs: [])
                store.isSetupHidden = true
                return AnyView(makeRoot(store: store))
            }),
            ("52-onboarding-update-daemon.png", {
                let store = makeStore(nowSecs: baseNow, tasks: [], browserTabs: [], daemonVersion: "0.6.4")
                store.state.accounts = []
                return AnyView(makeRoot(store: store))
            }),
            ("54-onboarding-prerelease-host.png", {
                let store = makeStore(nowSecs: baseNow, tasks: [], browserTabs: [], daemonVersion: "0.8.0-beta.1")
                store.state.accounts = []
                return AnyView(makeRoot(store: store))
            }),
            ("12-recovery-claim-reset-signin.png", {
                let store = makeStore(nowSecs: baseNow, tasks: [], browserTabs: [])
                store.showNotice(
                    VaporNotice(
                        tone: .warning,
                        message: PoolStore.resetSignInMessage,
                        primaryAction: VaporNoticeAction(label: "Open Sign-In") {},
                        secondaryAction: VaporNoticeAction(label: "Retry") {}
                    )
                )
                return AnyView(makeRoot(store: store))
            }),
            ("13-recovery-remote-offline.png", {
                let store = makeStore(nowSecs: baseNow, tasks: [])
                store.daemonURLString = "https://mac-studio.tailnet.ts.net:7845"
                store.state.connection = .disconnected
                return AnyView(makeRoot(store: store))
            }),
            ("14-account-menu-open.png", {
                let store = makeStore(nowSecs: baseNow, tasks: [], browserTabs: [])
                store.localBrowserPath = "/fixture/browser"
                let coordinator = harnessMenu(store: store)
                return AnyView(makeRoot(store: store, overlayCoordinator: coordinator))
            }),
            ("15-inline-add-account-open.png", {
                let store = makeStore(nowSecs: baseNow, tasks: [], browserTabs: [])
                store.isInlineAddExpanded = true
                return AnyView(makeRoot(store: store))
            }),
            ("16-active-sessions-model-tiers.png", {
                let tierTasks = [
                    TaskRecord(
                        id: "tier-heavy-claude",
                        prompt: "Design lock-free ring buffer in vapor-core",
                        title: "lockfree-ring-buffer",
                        provider: .claude,
                        cwd: "/home/dev/src/vapor",
                        project: "vapor",
                        rexSession: "vapor",
                        rexWindow: "core",
                        accountId: "claude:work",
                        sessionId: "sess-t1",
                        state: .working,
                        headline: "",
                        createdAtSecs: baseNow - 240,
                        updatedAtSecs: baseNow - 8,
                        tier: .frontier,
                        model: "claude-opus-4-6"
                    ),
                    TaskRecord(
                        id: "tier-heavy-codex",
                        prompt: "Prove fencing token monotonicity in state machine",
                        title: "fencing-token-proof",
                        provider: .codex,
                        cwd: "/home/dev/src/vapor",
                        project: "vapor",
                        rexSession: "vapor",
                        rexWindow: "sim",
                        accountId: "codex:team",
                        sessionId: "sess-t2",
                        state: .working,
                        headline: "",
                        createdAtSecs: baseNow - 190,
                        updatedAtSecs: baseNow - 19,
                        tier: .frontier,
                        model: "o3"
                    ),
                    TaskRecord(
                        id: "tier-std-claude",
                        prompt: "Update Sparkle appcast release workflow",
                        title: "sparkle-appcast-ci",
                        provider: .claude,
                        cwd: "/home/dev/src/vapor-mac",
                        project: "vapor-mac",
                        rexSession: "vapor-mac",
                        rexWindow: "ci",
                        accountId: "claude:work",
                        sessionId: "sess-t3",
                        state: .working,
                        headline: "",
                        createdAtSecs: baseNow - 95,
                        updatedAtSecs: baseNow - 32,
                        tier: .standard,
                        model: "claude-sonnet-4-6"
                    ),
                    TaskRecord(
                        id: "tier-light-agy",
                        prompt: "Sync CLI changelog and docs examples",
                        title: "sync-cli-docs",
                        provider: .antigravity,
                        cwd: "/home/dev/src/vapor",
                        project: "vapor",
                        rexSession: "vapor",
                        rexWindow: "docs",
                        accountId: "antigravity:local",
                        sessionId: "sess-t4",
                        state: .working,
                        headline: "",
                        createdAtSecs: baseNow - 50,
                        updatedAtSecs: baseNow - 12,
                        tier: .hydrogen,
                        model: "gemini-2.5-flash"
                    ),
                ]
                let store = makeStore(
                    nowSecs: baseNow,
                    tasks: tierTasks,
                    browserTabs: []
                )
                store.state.accounts = Array(store.state.accounts.prefix(1))
                return AnyView(makeRoot(store: store))
            }),
            ("17-home-needs-you.png", {
                let store = makeStore(
                    nowSecs: baseNow,
                    tasks: sampleNeedsYouTasks(nowSecs: baseNow)
                )
                return AnyView(makeRoot(store: store))
            }),
            ("21-composer-attachments.png", {
                let store = makeStore(
                    nowSecs: baseNow,
                    tasks: sampleNeedsYouTasks(nowSecs: baseNow),
                    dispatchPrompt: "Compare the failing screenshot with the design and fix the spacing.\nKeep the change to the header."
                )
                store.composerAttachments = [
                    ComposerAttachment(kind: .image, path: "/tmp/vapor/Screenshot 2026-01-02 at 10.14.22.png"),
                    ComposerAttachment(kind: .file, path: "/home/dev/src/vapor-mac/Sources/VaporApp/PoolView.swift"),
                    ComposerAttachment(kind: .folder, path: "/home/dev/src/vapor-mac/Tests"),
                    ComposerAttachment(kind: .text, path: "/tmp/vapor/pasted-1.txt", displayName: "Pasted text · 84 lines"),
                ]
                return AnyView(makeRoot(store: store))
            }),
            ("22-composer-long-prompt-attachment.png", {
                let store = makeStore(
                    nowSecs: baseNow,
                    tasks: sampleNeedsYouTasks(nowSecs: baseNow),
                    dispatchPrompt: Array(repeating: "Keep typing until the prompt has to scroll inside itself.", count: 14).joined(separator: "\n")
                )
                store.composerAttachments = [
                    ComposerAttachment(kind: .image, path: "/tmp/vapor/pasted.png", displayName: "Pasted image"),
                ]
                return AnyView(makeRoot(store: store))
            }),
            ("24-composer-three-images.png", {
                AnyView(makeRoot(store: pastedImagesStore(count: 3, nowSecs: baseNow)))
            }),
            ("25-composer-six-images.png", {
                AnyView(makeRoot(store: pastedImagesStore(count: 6, nowSecs: baseNow)))
            }),
            ("26-composer-fourteen-images.png", {
                AnyView(makeRoot(store: pastedImagesStore(count: 14, nowSecs: baseNow)))
            }),
            ("23-harness-hover-cards.png", {
                AnyView(VStack(alignment: .leading, spacing: 10) {
                    ForEach(sampleAccounts(nowSecs: baseNow), id: \.id) { account in
                        AccountHoverCard(account: account, title: account.label, plan: nil, now: baseNow)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(VaporTheme.panelBg))
            }),
            ("20-menu-bar-badge.png", {
                AnyView(menuBarBadgeSheet())
            }),
            ("82-menu-bar-row-menu.png", {
                menuBarRowMenu(baseNow: baseNow)
            }),
            ("90-menu-bar-dispatch-no-answer.png", {
                menuBarUnansweredDispatch(baseNow: baseNow)
            }),
        ]

        var writtenPaths: [String] = []
        for spec in specs {
            let fileURL = dirURL.appendingPathComponent(spec.filename)
            try renderPNG(view: spec.makeView(), to: fileURL)
            writtenPaths.append(fileURL.path)
        }
        for spec in mainWindowSpecs(baseNow: baseNow) {
            let fileURL = dirURL.appendingPathComponent(spec.filename)
            try renderPNG(view: spec.makeView(), to: fileURL, size: spec.size)
            writtenPaths.append(fileURL.path)
        }
        #if DEBUG
        let previewFolder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: previewFolder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: previewFolder) }
        let selectedFile = previewFolder.appendingPathComponent("Palette.swift")
        try Data("enum Palette {\n    case violet\n    case rose\n    case gold\n}\n".utf8).write(to: selectedFile)
        guard let attachment = ComposerAttachmentStore.importFileURLs([selectedFile]).first else {
            throw CocoaError(.fileReadUnknown)
        }
        for file in ["attachment-code-preview.png", "attachment-replaced.png"] {
            if file == "attachment-replaced.png" { try Data("changed".utf8).write(to: selectedFile, options: .atomic) }
            let url = dirURL.appendingPathComponent(file)
            try renderPNG(view: SelectedAttachmentSheet(attachment: attachment, remove: {}, close: {}).preferredColorScheme(.dark),
                          to: url, size: NSSize(width: 460, height: 280))
            writtenPaths.append(url.path)
        }
        writtenPaths.append(contentsOf: try renderCompact(to: dirURL, baseNow: baseNow))
        writtenPaths.append(contentsOf: try renderQuestionSharing(in: dirURL))
        writtenPaths.append(contentsOf: try renderSessionPhone(in: dirURL))
        writtenPaths.append(contentsOf: try renderKeyboard(in: dirURL, baseNow: baseNow))
        writtenPaths.append(contentsOf: try renderSystemSettings(in: dirURL))
        writtenPaths.append(contentsOf: try renderOpenCode(to: dirURL, baseNow: baseNow))
        writtenPaths.append(contentsOf: try renderChapterChanges(to: dirURL))
        writtenPaths.append(contentsOf: try renderSessionScenes(to: dirURL))
        writtenPaths.append(contentsOf: try renderMenuScenes(to: dirURL))
        writtenPaths.append(contentsOf: try renderMissionSummary(in: dirURL))
        writtenPaths.append(contentsOf: try renderMeetingNotes(in: dirURL))
        writtenPaths.append(contentsOf: try renderForumSketch(in: dirURL))
        writtenPaths.append(contentsOf: try renderLibrary(in: dirURL))
        writtenPaths.append(contentsOf: try renderFiles(in: dirURL))
        writtenPaths.append(contentsOf: try renderApps(to: dirURL, baseNow: baseNow))
        let missionScenes: [(String, MissionJourneyView.Scene)] = [
            ("50-mission-detail.png", .detail), ("51-mission-retry.png", .recovery), ("53-mission-pool-update.png", .poolUpdate),
            ("55-mission-answer-received.png", .answerReceived), ("56-mission-pass-fuel.png", .passFuel),
            ("57-mission-brief.png", .longBrief),
            ("mission-schedule.png", .schedule),
            ("mission-phone-question.png", .phoneQuestion), ("mission-phone-unconfirmed.png", .phoneUnconfirmed),
            ("mission-phone-next.png", .phoneNextQuestion),
        ]
        for (file, scene) in missionScenes {
            let url = dirURL.appendingPathComponent(file)
            try renderPNG(view: MissionJourneyView(scene, localSummaries: scene == .schedule).preferredColorScheme(.dark), to: url,
                          size: scene == .phoneQuestion || scene == .phoneUnconfirmed || scene == .phoneNextQuestion || scene == .schedule ? NSSize(width: 320, height: 536)
                            : scene == .longBrief ? NSSize(width: 486, height: 920) : NSSize(width: 420, height: 680))
            writtenPaths.append(url.path)
        }
        for width in [320, 420] {
            let url = dirURL.appendingPathComponent("mission-pass-stop-\(width).png")
            try renderPassStops(width: width, to: url)
            writtenPaths.append(url.path)
        }
        #endif
        writtenPaths.append(contentsOf: try renderOnboarding(to: dirURL, baseNow: baseNow))
        writtenPaths.append(contentsOf: try renderMainWindowChrome(to: dirURL, baseNow: baseNow))
        writtenPaths.append(contentsOf: try renderLanding(to: dirURL, baseNow: baseNow))
        return writtenPaths
    }

    /// The welcome window's pages on a new Mac: Rex missing, no harness yet, and one
    /// permission of each kind of state.
    #if DEBUG
    private static func renderPassStops(width: Int, to url: URL) throws {
        let view = MissionJourneyView(.passStops)
            .preferredColorScheme(.dark)
            .environment(\.accessibilityEnabled, true)
            .transaction { $0.disablesAnimations = true }
        // A preparation step fixes the hosting view to the requested width.
        // Wait for the last row too, before AppKit captures the whole panel.
        let size = CGSize(width: CGFloat(width), height: 680)
        try renderPNG(view: view, to: url, size: size) { host in
            guard host.bounds.size == size else { throw failure("Unexpected pass history size.") }
            for id in ["running", "saved", "recovered"] {
                _ = try element(in: host, id: "vapor.mission.pass-state." + id)
                _ = try element(in: host, id: "vapor.mission.pass-amount." + id)
            }
            _ = try element(in: host, text: "The host may hold more until the price is final.")
        }
        // The accessibility tree can precede the actual paint. A flat panel
        // passed the tree checks at both widths, so also inspect the PNG.
        guard let image = NSBitmapImageRep(data: try Data(contentsOf: url)),
              image.pixelsWide == width * 2, image.pixelsHigh == 1360 else {
            throw failure("Invalid pass history image.")
        }
        for start in [0, image.pixelsHigh / 2] {
            var low: CGFloat = 1, high: CGFloat = 0
            for y in stride(from: start + 24, to: start + image.pixelsHigh / 2 - 24, by: 8) {
                for x in stride(from: 104, to: image.pixelsWide - 40, by: 8) {
                    if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                        low = min(low, color.brightnessComponent)
                        high = max(high, color.brightnessComponent)
                    }
                }
            }
            guard high - low > 0.35 else { throw failure("Empty pass history in " + url.lastPathComponent) }
        }
    }

    static func renderSystemSettings(in folder: URL) throws -> [String] {
        let permissions = PermissionCenter()
        let before = folder.appendingPathComponent("settings-check.png")
        let after = folder.appendingPathComponent("settings-confirmed.png")
        let card = VStack(alignment: .leading, spacing: 12) {
            LoginItemSetting(permissions: permissions, isTranslocated: false)
            PermissionRow(kind: .microphone, permissions: permissions)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VaporTheme.panelBg)
        .environment(\.accessibilityEnabled, true)
        let size = CGSize(width: 420, height: 280)
        permissions.freeze([.loginItem: .needsApproval, .microphone: .denied])
        try renderPNG(view: card, to: before, size: size) { host in
            _ = try element(in: host, id: "vapor.permission.loginItem")
            _ = try element(in: host, id: "vapor.permission.microphone")
        }
        permissions.freeze([.loginItem: .granted, .microphone: .granted])
        try renderPNG(view: card, to: after, size: size) { host in
            _ = try element(in: host, id: "vapor.settings.loginItem")
            _ = try element(in: host, id: "vapor.permission.microphone")
        }
        let staged = folder.appendingPathComponent("settings-summary-update.png")
        let allowance = folder.appendingPathComponent("settings-summary-allowance.png")
        let old = DaemonFeatures(version: "0.7.35", features: [],
                                 updatePending: .init(version: String(LocalDaemonDiscovery.pinnedRelease.dropFirst())),
                                 liveSessions: 2)
        let pending = SummaryHostNotice(capabilities: .init(healthVersion: old.version, features: old))
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(VaporTheme.panelBg)
            .environment(\.accessibilityEnabled, true)
        try renderPNG(view: pending, to: staged, size: CGSize(width: 344, height: 148)) { host in
            _ = try element(in: host, id: "vapor.settings.summaries.unavailable")
        }
        let form = AutomaticSummaryForm { arguments in
            guard arguments == ["history", "auto-summaries", "status"] else { throw CocoaError(.userCancelled) }
            return Data(#"{"enabled":true,"source":"claude","daily_microfuel":20000000,"per_turn_microfuel":2000000,"used_microfuel":19000000,"since":1799222427}"#.utf8)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VaporTheme.panelBg)
        .environment(\.accessibilityEnabled, true)
        try renderPNG(view: form, to: allowance, size: CGSize(width: 394, height: 364)) { host in
            let start = Date(timeIntervalSince1970: 1_799_222_427).formatted(date: .abbreviated, time: .standard)
            _ = try element(in: host, text: "The first turn must start after \(start).")
            _ = try element(in: host, id: "vapor.summaries.edit", enabled: true)
            _ = try element(in: host, id: "vapor.settings.summaries.fuel")
            _ = try element(in: host, text: "Turn off summaries", enabled: true)
        }
        let backups = try renderSummaryBackups(in: folder)
        let session = folder.appendingPathComponent("session-summary-setup.png")
        var reads = 0
        let setup = SessionSummarySetup(provider: .codex, supported: true,
                                        capabilities: .init(healthVersion: old.version, features: old)) { arguments in
            guard arguments == ["history", "auto-summaries", "status"] else { throw CocoaError(.userCancelled) }
            reads += 1
            return Data(#"{"enabled":false,"source":"off","daily_microfuel":0,"per_turn_microfuel":0,"used_microfuel":0,"since":0}"#.utf8)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VaporTheme.panelBg)
        .environment(\.accessibilityEnabled, true)
        try renderPNG(view: setup, to: session, size: CGSize(width: 320, height: 470)) { host in
            let toggle = try element(in: host, id: "vapor.session.summaries.setup")
            guard reads == 0, toggle.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
            _ = try element(in: host, text: "Send to Claude Sonnet", enabled: true)
            _ = try element(in: host, text: "Off on this Mac. After turning summaries on, wait one second and start a new conversation.")
            try rejectChapterText(["Summaries recommended", "Last summary on this Mac", "Open new prompt"], in: host)
            guard reads == 1 else { throw CocoaError(.userCancelled) }
        }
        let cutoff = folder.appendingPathComponent("session-summary-cutoff.png")
        try renderSessionSummaryCutoff(to: cutoff)
        return [before.path, after.path, staged.path, allowance.path] + backups + [session.path, cutoff.path]
    }

    // spec[verify summary.turn.automatic] spec[verify summary.reader.recovery]
    static func renderSessionSummaryCutoff(to url: URL) throws {
        let status = ["history", "auto-summaries", "status"]
        let models = ["history", "auto-summaries", "models"]
        var calls: [[String]] = []
        var opened = 0
        var savedReads = 0
        let check = SessionSummaryCache.ReaderCheck(revision: 0, eligible: true, retry: {
            savedReads += 1
            return true
        })
        let form = AutomaticSummaryForm(sessionProvider: .codex, sessionContext: .gap(4, reply: 5),
                                        sessionCheck: check, host: "studio", catalog: true, openPrompt: { opened += 1 }) { arguments in
            calls.append(arguments)
            if arguments == models {
                return Data(#"{"host_id":"studio","availability":"ready","models":[{"model":"claude-sonnet-4-6","efforts":["low"]}]}"#.utf8)
            }
            guard arguments == status else { throw CocoaError(.userCancelled) }
            return Data(#"""
            {"host_id":"studio","revision":3,"enabled":true,"source":"all","daily_microfuel":20000000,
             "per_turn_microfuel":2000000,"used_microfuel":0,"reserved_microfuel":0,"since":1799222427,
             "model":"sonnet","effort":"low","last_issue":"","last_generated_at_secs":0}
            """#.utf8)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VaporTheme.panelBg)
        .transaction { $0.disablesAnimations = true }
        .environment(\.accessibilityEnabled, true)
        try renderPNG(view: form, to: url, size: CGSize(width: 320, height: 520)) { host in
            let start = Date(timeIntervalSince1970: 1_799_222_427).formatted(date: .abbreviated, time: .standard)
            _ = try element(in: host, id: "vapor.summaries.session.context",
                            text: "Turn 4 has no summary. Chat previews the reply to turn 5.")
            _ = try element(in: host, text: "Settings on this Mac")
            _ = try element(in: host, text: "The first turn must start after \(start).")
            _ = try element(in: host, id: "vapor.summaries.session.cutoff",
                            text: "If the first turn started at that second or earlier, later replies won’t get summaries. Start a new conversation to use these settings.")
            _ = try element(in: host, id: "vapor.settings.summaries.fuel")
            _ = try element(in: host, text: "Refresh settings", enabled: true)
            let saved = try element(in: host, id: "vapor.summaries.session.check",
                                    text: "Check for a saved summary", enabled: true)
            guard savedReads == 0, saved.accessibilityPerformPress?() == true else {
                throw failure("The session lookup needs one explicit press.")
            }
            _ = try element(in: host, id: "vapor.summaries.session.result", text: "No newer summary found.")
            _ = try element(in: host, text: "Refresh settings", enabled: true)
            try rejectChapterText(["Wait one second", "Checking available models", "Change limits"], in: host)
            let prompt = try element(in: host, id: "vapor.summaries.session.prompt", text: "Open new prompt", enabled: true)
            guard opened == 0, prompt.accessibilityPerformPress?() == true, opened == 1 else {
                throw failure("Expected one explicit request to open the prompt.")
            }
        }
        guard calls == [status, models], savedReads == 1 else {
            throw failure("Expected one summary read, one policy check and one model check.")
        }
    }

    // spec[verify helper.vendor-setting] spec[verify helper.no-step-up]
    private static func renderSummaryBackups(in folder: URL) throws -> [String] {
        let limited = Data(#"{"host_id":"studio","availability":"limited","models":[]}"#.utf8)
        let status = Data(#"{"enabled":false,"source":"off","daily_microfuel":0,"per_turn_microfuel":0,"used_microfuel":0,"since":0,"host_id":"studio","revision":0,"model":"sonnet","effort":"low","reserved_microfuel":0,"last_generated_at_secs":0,"last_issue":"","fallbacks":[],"supported_fallbacks":["codex","agy","opencode"],"subscription_estimates":false,"over_turn_limit":false}"#.utf8)
        var wrote = false
        // Start every review with its own draft. Copying the same View
        // between hosts would reuse its observable model and selections.
        func form() -> some View {
            AutomaticSummaryForm(host: "studio", catalog: true) { args in
                switch args {
                case ["history", "auto-summaries", "status"]: return status
                case ["history", "auto-summaries", "models"]: return limited
                default: wrote = true; throw CocoaError(.userCancelled)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(VaporTheme.panelBg)
            .transaction { $0.disablesAnimations = true }
            .environment(\.accessibilityEnabled, true)
        }
        let initial = folder.appendingPathComponent("summary-no-backups.png")
        let narrow = folder.appendingPathComponent("summary-local-backup.png")
        let wide = folder.appendingPathComponent("summary-backup-order.png")
        try renderPNG(view: form(), to: initial, size: CGSize(width: 380, height: 750)) { host in
            _ = try element(in: host, text: "Backups are available for all three sources with Sonnet at low effort.")
            let send = try element(in: host, id: "vapor.summaries.send")
            guard send.isAccessibilityEnabled?() == false else { throw failure("Unexpected recipient") }
        }
        for (file, width, choices) in [(narrow, 320, ["opencode"]), (wide, 552, ["opencode", "agy", "codex"])] {
            try renderPNG(view: form(), to: file, size: CGSize(width: width, height: 860)) { host in
                _ = try element(in: host, text: "Backups are available for all three sources with Sonnet at low effort.")
                for control in ["sources"] + choices.map({ "backup." + $0 }) {
                    let toggle = try element(in: host, id: "vapor.summaries." + control, enabled: true)
                    guard toggle.accessibilityPerformPress?() == true else { throw failure("Cannot select " + control) }
                }
                _ = try element(in: host, text: "Allow Sonnet and selected backups", enabled: true)
                _ = try element(in: host, text: "For the last backup, Vapor calls Ollama directly on this host without opening OpenCode or using OpenRouter.")
            }
        }
        guard !wrote else { throw failure("Reviewing backups must never grant access") }
        return [initial.path, narrow.path, wide.path]
    }

    #endif

    private static func renderOnboarding(to dirURL: URL, baseNow: UInt64) throws -> [String] {
        var paths: [String] = []
        for page in OnboardingPage.allCases {
            let store = makeStore(nowSecs: baseNow, tasks: [])
            store.rexAppURL = nil
            store.state.accounts = []
            let model = OnboardingModel()
            model.page = page
            let url = dirURL.appendingPathComponent("60-onboarding-\(page.rawValue)-\(page.title.lowercased().replacingOccurrences(of: " ", with: "-")).png")
            try renderPNG(view: OnboardingView(store: store, model: model, permissions: PermissionCenter.shared, onFinish: {}),
                          to: url, size: CGSize(width: 640, height: 520))
            paths.append(url.path)
        }
        return paths
    }

    /// Draws the real main window, title bar and window buttons included, without ever
    /// putting it on screen, and writes down what the title bar measured and which view
    /// a click in it would reach. The strips under the bar depend on both.
    /// Draws the main window as a real `NSWindow`, title bar and window buttons included,
    /// without ever ordering it on screen. Returns the window's frame view and the
    /// hosting view inside it, for callers that go on to hit-test.
    @discardableResult
    static func renderMainWindowInChrome(
        store: PoolStore,
        model: MainWindowModel,
        size: CGSize = MainWindowMetrics.defaultSize,
        to pngURL: URL
    ) throws -> (frameView: NSView, hosting: NSView) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        MainWindowController.configureChrome(window)
        let hosting = NSHostingView(
            rootView: MainWindowView(
                store: store,
                model: model,
                overlayCoordinator: VaporOverlayCoordinator(),
                canCheckForUpdates: true,
                onCheckForUpdates: {},
                onQuit: {}
            )
        )
        MainWindowController.configureContent(hosting)
        window.contentView = hosting
        window.setContentSize(size)
        MainWindowController.measureChrome(window, into: model)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        hosting.layoutSubtreeIfNeeded()

        guard let frameView = window.contentView?.superview else {
            throw NSError(domain: "VaporSnapshotRenderer", code: 4,
                userInfo: [NSLocalizedDescriptionKey: "The main window has no frame view."])
        }
        let bounds = frameView.bounds
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw NSError(domain: "VaporSnapshotRenderer", code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Could not allocate the main window bitmap."])
        }
        frameView.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "VaporSnapshotRenderer", code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Could not encode the main window bitmap."])
        }
        try png.write(to: pngURL, options: .atomic)
        return (frameView, hosting)
    }

    private static func renderMainWindowChrome(to dirURL: URL, baseNow: UInt64) throws -> [String] {
        let store = makeStore(
            nowSecs: baseNow,
            tasks: mainWindowTasks(nowSecs: baseNow)
        )
        let model = MainWindowModel(defaults: nil)
        model.syncSelection(store)
        model.select("task-long")

        let pngURL = dirURL.appendingPathComponent("42-main-window-chrome.png")
        let (frameView, hosting) = try renderMainWindowInChrome(store: store, model: model, to: pngURL)
        let bounds = frameView.bounds

        // Which view takes a click at a point in the strip, measured from the top left.
        func hit(_ x: CGFloat, fromTop y: CGFloat) -> String {
            let point = NSPoint(x: x, y: bounds.height - y)
            guard let view = frameView.hitTest(point) else { return "nothing" }
            var inContent = false
            var cursor: NSView? = view
            while let current = cursor {
                if current === hosting { inContent = true; break }
                cursor = current.superview
            }
            return "\(inContent ? "content" : "chrome"):\(type(of: view))"
        }
        let mid = model.titlebarHeight / 2
        // The filter shares the strip with the session button. Measure the native
        // field after layout, since the sidebar narrows when a session is open.
        guard let field = visibleTextField(in: hosting, placeholder: "Filter") else {
            throw NSError(domain: "VaporSnapshotRenderer", code: 7,
                userInfo: [NSLocalizedDescriptionKey: "Missing session filter in the title bar."])
        }
        let filter = field.convert(field.bounds, to: frameView)
        let sidebarSpacer = model.windowButtonsInset + 4
        let lines = [
            "titlebar_height=\(model.titlebarHeight)",
            "window_buttons_inset=\(model.windowButtonsInset)",
            "frame=\(Int(bounds.width))x\(Int(bounds.height))",
            "hit_new_session=\(hit(filter.minX - 60, fromTop: mid))",
            "hit_title=\(hit(bounds.midX + 80, fromTop: mid))",
            "hit_empty_strip=\(hit(sidebarSpacer, fromTop: mid))",
            "hit_filter=\(hit(filter.midX, fromTop: bounds.height - filter.midY))",
        ]
        let textURL = dirURL.appendingPathComponent("42-main-window-chrome.txt")
        try lines.joined(separator: "\n").appending("\n").write(to: textURL, atomically: true, encoding: .utf8)
        return [pngURL.path, textURL.path]
    }

    // MARK: - Main window

    typealias WindowSpec = (filename: String, size: CGSize, makeView: () -> AnyView)

    static func makeMainWindow(
        store: PoolStore,
        compatibility: Bool = false,
        configure: (MainWindowModel, VaporOverlayCoordinator) -> Void = { _, _ in }
    ) -> AnyView {
        let model = MainWindowModel(defaults: nil)
        if compatibility { model.useCompatibilityFixture(store) }
        let coordinator = VaporOverlayCoordinator()
        model.syncSelection(store)
        configure(model, coordinator)
        return AnyView(
            MainWindowView(
                store: store,
                model: model,
                overlayCoordinator: coordinator,
                canCheckForUpdates: true,
                onCheckForUpdates: {},
                onQuit: {}
            )
        )
    }

    /// A day's worth of sessions in every state, for the main window.
    private static func mainWindowTasks(nowSecs: UInt64) -> [TaskRecord] {
        sampleNeedsYouTasks(nowSecs: nowSecs) + [
            TaskRecord(
                id: "task-long",
                prompt: """
                The session list reorders while I am reading it. Keep a row where it is for a few \
                seconds after its state changes, then move it.

                - Needs you still jumps to the top at once.
                - Do not animate the move; fade the old row out and the new one in.
                - Add a test that feeds the reducer three updates inside the settle window.
                """,
                title: "settle-session-rows",
                provider: .claude,
                cwd: "/home/dev/src/vapor-mac",
                project: "vapor-mac",
                rexSession: "sess-vapor-mac",
                rexWindow: "win-2",
                rexBlock: "blk-31",
                accountId: "claude:work",
                state: .working,
                headline: "Editing files",
                createdAtSecs: nowSecs - 1_260,
                updatedAtSecs: nowSecs - 14,
                tier: .frontier,
                model: "claude-opus-4-6"
            ),
        ]
    }

    static func chapterExample() -> WindowSpec {
        let size = NSSize(width: 440, height: 500)
        return ("session-chapters-expanded.png", size, {
            // Render the production list in the expanded state. All prose is synthetic.
            let projection = #"""
            {"host_id":"demo","task_id":"demo-task","trail_session_id":"demo-trail","source":"supplied_digests",
             "chapters":[{"first_turn":1,"last_turn":2,"title":"Baseline samples","summary":"Compared the two baseline samples.",
                         "turns":[{"exchange_id":"e1","turn":1,"summary":"Measured the first sample."},
                                  {"exchange_id":"e2","turn":2,"summary":"Repeated the measurement."}]},
                        {"first_turn":3,"last_turn":3,"title":"Release checks","summary":"The release uses a signed archive. Its checksum needs to match the published package."}],
             "latest_turn":{"exchange_id":"e3","turn":3,"summary":"Verified the package checksum."},"pending_from":4,
             "pending_turn":{"turn":4,"exchange_id":"e4","request":"Check the signature too.","response":"The signature matches the release key."}}
            """#
            guard let page = try? JSONDecoder().decode(SessionChapters.self, from: Data(projection.utf8)) else {
                preconditionFailure("Invalid chapter snapshot")
            }
            // Supply the same finite width as the session reader. A zero-width
            // size probe can wrap every character and enlarge the offscreen window.
            return AnyView(SessionChapterList(result: page, expanded: .constant(.init(1)), preview: page.pendingTurn)
                .padding(18).frame(width: size.width, height: size.height, alignment: .topLeading)
                .foregroundStyle(VaporTheme.ink).background(VaporTheme.fieldBg).preferredColorScheme(.dark))
        })
    }

    private static func mainWindowSpecs(baseNow: UInt64) -> [WindowSpec] {
        let size = MainWindowMetrics.defaultSize
        func store(_ tasks: [TaskRecord]) -> PoolStore {
            makeStore(nowSecs: baseNow, tasks: tasks)
        }
        return [
            ("30-main-needs-you.png", size, {
                makeMainWindow(store: store(mainWindowTasks(nowSecs: baseNow)))
            }),
            ("30a-main-needs-you-open.png", size, {
                let s = store(mainWindowTasks(nowSecs: baseNow))
                return makeMainWindow(store: s) { model, _ in model.select("task-q", store: s) }
            }),
            ("31-main-working-session.png", size, {
                makeMainWindow(store: store(mainWindowTasks(nowSecs: baseNow))) { model, _ in
                    model.select("task-long")
                }
            }),
            ("32-main-filter.png", size, {
                let s = store(mainWindowTasks(nowSecs: baseNow))
                return makeMainWindow(store: s) { model, _ in
                    model.filter = "mac"
                    model.syncSelection(s)
                }
            }),
            ("32a-main-filter-open.png", size, {
                let s = store(mainWindowTasks(nowSecs: baseNow))
                return makeMainWindow(store: s) { model, _ in
                    model.filter = "mac"
                    model.select("task-long", store: s)
                }
            }),
            ("33-main-new-session.png", size, {
                let s = store(mainWindowTasks(nowSecs: baseNow))
                s.dispatchPrompt = "@vapor Fix the flaky reconnect test"
                return makeMainWindow(store: s) { model, _ in
                    model.pane = .newSession
                }
            }),
            ("33a-main-transcripts.png", size, {
                let s = store(mainWindowTasks(nowSecs: baseNow))
                s.dispatchPrompt = "Write the release notes from these two recordings.\n\n"
                s.currentDraft.appendSpeech("We tested the reconnect flow on the train. The prompt stayed in the editor through both tunnels.", id: UUID())
                s.dispatchPrompt += "\n\nInclude the fix from design review.\n\n"
                s.currentDraft.appendSpeech("Move the recording controls above the keyboard so the stop button stays in reach.", id: UUID())
                return makeMainWindow(store: s) { model, _ in
                    model.pane = .newSession
                    model.promptLayout = .expanded
                }
            }),
            ("34-main-empty.png", size, {
                makeMainWindow(store: store([]))
            }),
            ("43-main-no-accounts.png", size, {
                let s = store([])
                s.state.accounts = []
                return makeMainWindow(store: s)
            }),
            ("35-main-settings-accounts.png", size, {
                let s = store(mainWindowTasks(nowSecs: baseNow))
                let accounts = s.state.accounts
                s.trailRunways = TrailRunways([
                    (accounts[0], TrailRunway(bucket: .primary, hours: [4.1, 5.8], observedAt: baseNow - 15,
                                              resetsAt: baseNow + 9_420, resetFirst: true)),
                    (accounts[1], TrailRunway(bucket: .weekly, hours: [2.1, 4.8], observedAt: baseNow - 42,
                                              resetsAt: baseNow + 180_000, resetFirst: false))
                ])
                return makeMainWindow(store: s) { model, _ in
                    model.showSettings(.accounts)
                }
            }),
            ("51-account-discovery-and-recovery.png", size, {
                let s = store([])
                let agy = AccountRecord(id: "antigravity:local", label: "Antigravity (local)", provider: .antigravity,
                    readiness: .ready, usage: UsageSnapshot(observedAtSecs: baseNow, groups: [
                        QuotaGroup(name: "Gemini", models: [], fiveHour: nil, weekly: nil)
                    ]))
                let managed = AccountRecord(id: "codex:managed:" + String(repeating: "b", count: 64),
                    label: "Workspace Codex", provider: .codex, readiness: .limited(resetsAtSecs: nil, reason: "Managed profile: qualification_expired"))
                s.state.accounts = [agy, managed]
                // Use the production direct-snapshot decoder, including a generic WS label.
                let raw = try! JSONEncoder().encode(agy)
                var projected = try! JSONSerialization.jsonObject(with: raw) as! [String: Any]
                projected["facets"] = ["vapor-native-login": ["email": "fixture@example.test", "plan": "Google AI Ultra", "observed_at_secs": baseNow]]
                let snapshot = try! JSONSerialization.data(withJSONObject: ["accounts": [projected]])
                s.trailRunways = try! JSONDecoder().decode(TrailRunways.self, from: snapshot)
                let data = Data(#"{"imported":[],"skipped":[],"inventory":[{"provider":"antigravity","source":"local","status":"existing"},{"provider":"codex","source":"managed","status":"unavailable","reason":"qualification_expired"}]}"#.utf8)
                s.accountInventory = try! JSONDecoder().decode(ImportAccountsResponse.self, from: data)
                return makeMainWindow(store: s) { model, _ in model.showSettings(.accounts) }
            }),
            ("36-main-settings-extensions.png", size, {
                let s = store(mainWindowTasks(nowSecs: baseNow))
                s.plugins = [
                    PluginInfo(
                        name: "builtin:session-namer",
                        mode: "builtin",
                        capabilities: ["name_task"],
                        manifestPath: "",
                        builtin: true
                    ),
                    PluginInfo(
                        name: "claude-reset",
                        mode: "worker",
                        capabilities: ["claim_reset:claude"],
                        manifestPath: "/home/dev/.config/vapor/plugins/claude-reset/plugin.toml"
                    ),
                    PluginInfo(
                        name: "notify-slack",
                        mode: "hook",
                        events: ["task_lifecycle"],
                        manifestPath: "/home/dev/.config/vapor/plugins/notify-slack/plugin.toml",
                        lastError: "exit 1: SLACK_WEBHOOK is not set"
                    ),
                ]
                return makeMainWindow(store: s) { model, _ in
                    model.showSettings(.tools)
                }
            }),
            ("36a-main-settings-intelligence.png", size, {
                makeMainWindow(store: store(mainWindowTasks(nowSecs: baseNow))) { model, _ in
                    model.showSettings(.intelligence)
                }
            }),
            ("37-main-settings-general.png", size, {
                makeMainWindow(store: store(mainWindowTasks(nowSecs: baseNow))) { model, _ in
                    model.showSettings(.general)
                }
            }),
            ("10-cloud-sign-in-recovery.png", size, {
                let s = store([])
                s.cloudToken = nil
                s.errorMessage = "Your sign-in expired. Sign in again to reconnect."
                precondition(!s.isSignedInToCloud)
                return makeMainWindow(store: s) { model, _ in model.showSettings(.general) }
            }),
            ("11-cloud-device-approval.png", size, {
                let s = store([])
                s.cloudToken = nil
                s.isSigningInToCloud = true
                s.cloudAuthSession = DeviceAuthStartResponse(
                    deviceCode: "fixture", userCode: "VAPR-1234", verificationUrl: "https://vapor.town/device",
                    expiresAtMs: (baseNow + 600) * 1_000, interval: 3
                )
                return makeMainWindow(store: s) { model, _ in model.showSettings(.general) }
            }),
            ("38-main-offline.png", size, {
                let s = store([])
                s.state.connection = .disconnected
                return makeMainWindow(store: s)
            }),
            ("39-main-narrow.png", MainWindowMetrics.minimumSize, {
                makeMainWindow(store: store(mainWindowTasks(nowSecs: baseNow))) { model, _ in model.compactLayout = true }
            }),
            ("44-main-narrow-detail.png", MainWindowMetrics.minimumSize, {
                let s = store(mainWindowTasks(nowSecs: baseNow))
                return makeMainWindow(store: s) { model, _ in
                    model.select("task-long", store: s, pushCompactDetail: true)
                }
            }),
            ("47-main-compact-session.png", MainWindowMetrics.compactPreviewSize, {
                let s = store(mainWindowTasks(nowSecs: baseNow))
                return makeMainWindow(store: s) { model, _ in
                    model.select("task-long", store: s, pushCompactDetail: true)
                }
            }),
            ("45-main-forum-recovery.png", MainWindowMetrics.minimumSize, {
                let s = store(mainWindowTasks(nowSecs: baseNow))
                return makeMainWindow(store: s) { model, _ in
                    model.showForum()
                    s.forumFilter = "archived migration"
                }
            }),
            ("48-archived-build.png", MainWindowMetrics.compactPreviewSize, {
                let historic = TaskRecord(id: "archived-build", prompt: "Recover the previous build and check its packaging log.",
                    title: "Recover a previous build", provider: .codex, cwd: "/work/vapor", project: "vapor",
                    rexSession: "vapor", state: .exited, headline: "Finished", createdAtSecs: baseNow - 9000, updatedAtSecs: baseNow - 8000)
                let s = store([historic])
                s.marks.archive(historic)
                return makeMainWindow(store: s) { model, _ in
                    model.selectTab(.archived, store: s)
                    model.filter = "build"
                }
            }),
            chapterExample(),
            ("composer-prompt-history.png", NSSize(width: 410, height: 470), {
                let records = [
                    ("mix", "studio", "Find the room microphone track from the rehearsal and compare its timing with the close microphone."),
                    ("guide", "manual", "Update the installation guide for the new release and check the first example on a clean machine.")
                ].enumerated().map { index, input in
                    TaskRecord(id: input.0, prompt: input.2, title: input.0, provider: .codex,
                        cwd: "", project: input.1, rexSession: "", state: .exited, headline: "",
                        createdAtSecs: baseNow - UInt64(index * 7200), updatedAtSecs: baseNow)
                }
                let historyStore = makeStore(nowSecs: baseNow, tasks: records)
                precondition(!historyStore.allowConnections)
                return AnyView(ComposerHistoryHostView(store: historyStore, menus: VaporOverlayCoordinator(), close: {})
                    .padding(14).frame(maxHeight: .infinity, alignment: .top)
                    .background(VaporTheme.panelBg).preferredColorScheme(.dark))
            }),
            ("49-sessions-after-archive.png", MainWindowMetrics.compactPreviewSize, {
                let s = store(mainWindowTasks(nowSecs: baseNow))
                return makeMainWindow(store: s) { model, _ in
                    model.selectTab(.archived, store: s)
                    model.selectTab(.forum, store: s)
                    model.selectTab(.sessions, store: s)
                }
            }),
            ("46-device-extension-approval.png", MainWindowMetrics.minimumSize, {
                let permissions: [String: Any] = ["storage": false, "facets_read": [], "facets_write": [],
                    "ml": ["image.icon"], "network": [], "ui_slots": ["session.row.leading_visual"]]
                let added: [String: Any] = ["added_storage": false, "added_facets_read": [], "added_facets_write": [],
                    "added_ml": ["image.icon"], "added_network": [], "added_ui_slots": []]
                let draft: [String: Any] = ["id": "sample/session-art", "version": "1.1.0", "publisher": String(repeating: "a3", count: 32),
                    "sha256": String(repeating: "d7", count: 32), "approval_token": "fixture-only",
                    "requested_permissions": permissions, "added_permissions": added]
                guard let data = try? JSONSerialization.data(withJSONObject: draft),
                      let preview = try? JSONDecoder().decode(RegistryPreview.self, from: data),
                      let grants = try? preview.grants() else { preconditionFailure("Invalid signed package visual fixture") }
                return AnyView(RegistryApprovalCard(preview: preview, grants: grants, destination: "this device", onApprove: {}, onCancel: {})
                    .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(VaporTheme.panelBg).preferredColorScheme(.dark))
            }),
            ("40-main-session-menu.png", size, {
                let s = store(mainWindowTasks(nowSecs: baseNow))
                return makeMainWindow(store: s) { model, coordinator in
                    model.select("task-long")
                    if let task = s.state.tasks.first(where: { $0.id == "task-long" }) {
                        coordinator.open(
                            id: "main.detail.more",
                            anchorRect: CGRect(x: size.width - 40, y: 7, width: 28, height: 24),
                            minWidth: 190,
                            maxWidth: 240,
                            alignment: .trailing,
                            items: SessionActions.menuItems(task: task, store: s, model: model)
                        )
                    }
                }
            }),
            ("public-workflow-summary.png", CGSize(width: 544, height: 560), {
                let revision = "f90992d54b63112be830b17e1f7dfdf5627a9dfbb6e1928622d33752dcd5a17d"
                let link = "https://vapor.town/workflows/review-a-change?rev=\(revision)#step-summarize"
                return AnyView(PublicWorkflowView(link: link))
            }),
            ("41-main-summary.png", size, {
                let s = store(mainWindowTasks(nowSecs: baseNow))
                installChapterExamples(in: s)
                return makeMainWindow(store: s) { model, _ in
                    if let task = s.state.tasks.first(where: { $0.id == "task-long" }) {
                        model.select(task.hostIdentity, store: s, reveal: true)
                    }
                }
            }),
        ] + gridSpecs(baseNow: baseNow) + dispatchSpecs(baseNow: baseNow) + healthSpecs()
    }

    /// Exercise both states of the Settings control without contacting the CLI.
    private static func healthSpecs() -> [WindowSpec] {
        func scene(_ name: String, size: NSSize, enabled: Bool) -> WindowSpec {
            ("health-\(name).png", size, {
                AnyView(LocalMeasurementControls(enabled: enabled, change: { _ in })
                    .padding(14).frame(width: size.width, height: size.height, alignment: .topLeading)
                    .background(VaporTheme.panelBg).preferredColorScheme(.dark))
            })
        }
        return [
            scene("setup", size: NSSize(width: 310, height: 206), enabled: false),
            scene("enabled", size: NSSize(width: 460, height: 90), enabled: true)
        ]
    }

    static func makeRoot(
        store: PoolStore,
        overlayCoordinator: VaporOverlayCoordinator = VaporOverlayCoordinator()
    ) -> some View {
        RootPopoverView(
            store: store,
            keepAwake: KeepAwakeController(defaults: nil),
            overlayCoordinator: overlayCoordinator
        )
    }

    /// `VAPOR_SNAPSHOT_APPEARANCE=light` draws the checkpoints in the light system
    /// appearance, to check that nothing depends on the dark one.
    static var snapshotAppearance: NSAppearance.Name {
        ProcessInfo.processInfo.environment["VAPOR_SNAPSHOT_APPEARANCE"] == "light" ? .aqua : .darkAqua
    }

    static func renderPNG<V: View>(
        view: V,
        to url: URL,
        size: CGSize = CGSize(width: VaporTheme.panelWidth, height: VaporTheme.panelHeight),
        prepare: ((NSView) throws -> Void)? = nil
    ) throws {
        let width = size.width
        let height = size.height
        let frame = NSRect(x: 0, y: 0, width: width, height: height)

        let hostingView = NSHostingView(rootView: view)
        if prepare != nil { hostingView.sizingOptions = [] }
        hostingView.frame = frame
        hostingView.appearance = NSAppearance(named: snapshotAppearance)
        hostingView.wantsLayer = true

        // Attach to a non-ordered offscreen window so AppKit-backed SwiftUI views
        // (TextField, Menu, ScrollView) perform full layout & drawing without ever showing a window.
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = NSAppearance(named: snapshotAppearance)
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hostingView.layoutSubtreeIfNeeded()
        if let prepare {
            try prepare(hostingView)
            hostingView.layoutSubtreeIfNeeded()
        }

        try writePNG(hostingView, to: url, size: size)
    }

    static func visibleReply(in view: NSView, placeholder: String) -> VaporComposerTextView? {
        if let field = view as? VaporComposerTextView, field.isSessionReply, field.placeholder == placeholder,
           field.isEditable, !field.isHiddenOrHasHiddenAncestor, !field.visibleRect.isEmpty,
           let scroll = field.enclosingScrollView, !scroll.bounds.isEmpty,
           scroll.visibleRect.insetBy(dx: -1, dy: -1).contains(scroll.bounds) { return field }
        for child in view.subviews {
            if let field = visibleReply(in: child, placeholder: placeholder) { return field }
        }
        return nil
    }

    // SwiftUI text fields may omit their identifier in the offscreen accessibility tree.
    static func visibleTextField(in view: NSView, placeholder: String) -> NSTextField? {
        if let field = view as? NSTextField, field.placeholderString == placeholder,
           field.isEditable, field.isEnabled, !field.isHiddenOrHasHiddenAncestor, !field.bounds.isEmpty,
           field.visibleRect.insetBy(dx: -1, dy: -1).contains(field.bounds) { return field }
        for child in view.subviews {
            if let field = visibleTextField(in: child, placeholder: placeholder) { return field }
        }
        return nil
    }

    /// A non-ordered window has no reliable display cadence. Drive only the
    /// requested frames. An idle view never redraws to satisfy a checkpoint.
    @discardableResult
    static func flushScenes(in host: NSView) -> [VaporSceneView] {
        var scenes = [VaporSceneView]()
        func visit(_ view: NSView) {
            if let scene = view as? VaporSceneView {
                scenes.append(scene)
                return
            }
            for child in view.subviews { visit(child) }
        }
        visit(host)
        for scene in scenes { scene.flushFrame() }
        return scenes
    }

    static func writePNG(_ hostingView: NSView, to url: URL, size: CGSize) throws {
        if hostingView.window?.isVisible == false { flushScenes(in: hostingView) }
        let width = size.width
        let height = size.height
        let scale = 2
        let pixelWidth = Int(width) * scale
        let pixelHeight = Int(height) * scale
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw NSError(
                domain: "VaporSnapshotRenderer",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to allocate 2x bitmap for \(url.lastPathComponent)"]
            )
        }
        rep.size = NSSize(width: width, height: height)
        hostingView.cacheDisplay(in: hostingView.bounds, to: rep)

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            throw NSError(
                domain: "VaporSnapshotRenderer",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG for \(url.lastPathComponent)"]
            )
        }
        try pngData.write(to: url, options: .atomic)
        #if DEBUG
        try verifyScenePaint(rep, in: hostingView, checkpoint: url.lastPathComponent)
        #endif
    }

    // MARK: - Realistic Synthetic State

    private static func makeBrowserStore(nowSecs: UInt64) -> PoolStore {
        let store = makeStore(nowSecs: nowSecs, tasks: [])
        store.state.accounts = [sampleAccounts(nowSecs: nowSecs)[0]]
        return store
    }

    private static func makeCloudStore(nowSecs: UInt64) -> PoolStore {
        let store = makeStore(nowSecs: nowSecs, tasks: [],
            mode: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture"))
        store.useCloudRelay = true
        store.cloudToken = "fixture"
        store.cloudBilling = CloudBillingStatus(plan: "pro", active: true)
        store.state.hosts = [
            HostSummary(hostId: "studio", name: "Mac Studio", online: true, lastSeenSecs: nowSecs, projectCount: 1, activeTasks: 1),
            HostSummary(hostId: "laptop", name: "MacBook", online: false, lastSeenSecs: nowSecs - 60, projectCount: 1, activeTasks: 0),
        ]
        store.state.selectedHostId = "studio"
        let account = sampleAccounts(nowSecs: nowSecs)[0]
        store.state.accounts = ["studio", "laptop"].map { host in
            AccountRecord(id: account.id, label: account.label, provider: account.provider, hostId: host,
                          readiness: account.readiness, usage: account.usage)
        }
        let task = sampleActiveTasks(nowSecs: nowSecs)[0]
        store.state.tasks = [TaskRecord(id: task.id, prompt: task.prompt, title: task.title, provider: task.provider,
            cwd: task.cwd, project: task.project, rexSession: task.rexSession, state: task.state,
            headline: task.headline, createdAtSecs: task.createdAtSecs, updatedAtSecs: task.updatedAtSecs, hostId: "studio")]
        store.state.projects = [ProjectInfo(name: "vapor", path: "/home/dev/src/vapor", activeRexSession: true, hostId: "studio")]
        return store
    }

    private static func pastedImagesStore(count: Int, nowSecs: UInt64) -> PoolStore {
        let store = makeStore(
            nowSecs: nowSecs,
            tasks: sampleNeedsYouTasks(nowSecs: nowSecs),
            dispatchPrompt: "Match the header to these screenshots."
        )
        store.composerAttachments = (1...count).map {
            ComposerAttachment(kind: .image, path: "/tmp/vapor/pasted-\($0).png", displayName: "Pasted image")
        }
        return store
    }

    static func harnessMenu(store: PoolStore) -> VaporOverlayCoordinator {
        guard let account = store.state.accounts.first(where: { $0.id == "claude:work" }) else {
            preconditionFailure("The harness menu fixture requires claude:work.")
        }
        let target = AccountActionTarget(row: account, origin: store.connectionMode, hosts: store.state.hosts)
        let coordinator = VaporOverlayCoordinator()
        coordinator.open(
            id: "account.\(account.hostIdentity)",
            anchorRect: CGRect(x: 312, y: 135, width: 72, height: 28),
            minWidth: 184, maxWidth: 280, alignment: .trailing,
            items: HarnessMenu.items(for: target, in: store) { _ in }
        )
        return coordinator
    }

    static func makeStore(
        nowSecs: UInt64,
        tasks: [TaskRecord],
        dispatchPrompt: String = "",
        browserTabs: [BrowserTab]? = nil,
        mode: RelayConnectionMode? = nil,
        session: URLSession? = nil,
        daemonVersion: String = String(LocalDaemonDiscovery.pinnedRelease.dropFirst()),
        sessionInputs: SessionInputs? = nil
    ) -> PoolStore {
        // A replay must not load a real account or start lifecycle networking.
        var environment = ProcessInfo.processInfo.environment
        environment["VAPOR_DAEMON_URL"] = "http://127.0.0.1:7845"
        let store = PoolStore(session: session, environment: environment, allowConnections: false,
            storeCloudToken: { _ in }, linkCloudHost: { _, _ in }, clearCloudToken: {}, unlinkCloudHost: { _, _ in },
            findBrowserExecutable: { nil }, startBrowserService: { _ in }, installBrowser: {}, connectionModeOverride: mode,
            locateRex: { SnapshotRenderer.rexCommand }, marksURL: nil, sessionInputs: sessionInputs)
        store.marks.replaceForJourney(SessionMarks(), now: Date(timeIntervalSince1970: TimeInterval(nowSecs)))
        store.nowSecs = nowSecs
        store.dispatchPrompt = dispatchPrompt
        store.localDaemonPath = "/usr/local/bin/vapord"
        store.daemonVersion = daemonVersion
        store.sessionsLoaded = true
        store.state = PoolState(
            connection: .connected(hasInitialSnapshot: true),
            accounts: sampleAccounts(nowSecs: nowSecs),
            leases: [],
            tasks: tasks,
            projects: sampleProjects(),
            metadata: ["daemon": "vapord", "version": daemonVersion],
            lastSnapshotAtSecs: nowSecs - 8
        )
        let resolvedTabs = browserTabs ?? sampleBrowserTabs()
        store.browserStatus = .running(
            version: LocalBrowserDiscovery.pinnedVersion,
            tabs: resolvedTabs,
            profiles: [
                BrowserProfileSummary(profile: "default", storeId: "store-1", openTabs: 1, persisted: true),
                BrowserProfileSummary(profile: "work", storeId: "store-2", openTabs: 2, persisted: true),
            ]
        )
        return store
    }

    /// The menu bar item as it appears on a dark and a light menu bar, idle and with counts.
    private static func menuBarBadgeSheet() -> some View {
        func strip(dark: Bool) -> some View {
            HStack(spacing: 22) {
                ForEach([0, 1, 3, 12], id: \.self) { count in
                    HStack(spacing: 2) {
                        Image(systemName: "cloud.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(dark ? Color.white : Color.black)
                            .frame(width: 18, height: 18)
                        if count > 0 {
                            Image(nsImage: StatusItemBadge.image(count: count))
                        }
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 26)
            .frame(maxWidth: .infinity)
            .background(dark ? Color(white: 0.16) : Color(white: 0.90))
        }
        return VStack(spacing: 14) {
            strip(dark: true)
            strip(dark: false)
            Spacer()
        }
        .padding(.top, 20)
        .frame(width: VaporTheme.panelWidth, height: VaporTheme.panelHeight)
        .background(VaporTheme.panelBg)
    }

    private static func sampleProjectsWithWorktrees() -> [ProjectInfo] {
        let home = NSHomeDirectory()
        var projects = [
            ProjectInfo(name: "vapor", path: "\(home)/src/vapor", activeRexSession: true),
            ProjectInfo(name: "vapor-mac", path: "\(home)/src/vapor-mac", activeRexSession: true),
            ProjectInfo(name: "vapor-browser", path: "\(home)/src/vapor-browser", activeRexSession: false),
            ProjectInfo(name: "rex", path: "\(home)/src/rex", activeRexSession: false),
            ProjectInfo(name: "acme-marketing-site", path: "\(home)/src/acme-marketing-site", activeRexSession: false),
            ProjectInfo(
                name: "vapor-mac-app-activity-riff-native-1202",
                path: "\(home)/src/vapor-mac-app-activity-riff-native-1202",
                activeRexSession: true,
                worktreeOf: "vapor-mac"
            ),
        ]
        for suffix in ["agy-full-1203", "compact-rows-1204", "badge-1204", "composer-1205"] {
            projects.append(
                ProjectInfo(
                    name: "vapor-mac-app-\(suffix)",
                    path: "\(home)/src/vapor-mac-app-\(suffix)",
                    activeRexSession: false,
                    worktreeOf: "vapor-mac"
                )
            )
        }
        return projects
    }

    private static func sampleNeedsYouTasks(nowSecs: UInt64) -> [TaskRecord] {
        [
            TaskRecord(
                id: "session-s1",
                prompt: "",
                title: "vapor",
                provider: .claude,
                cwd: "/home/dev/src/vapor",
                project: "vapor",
                rexSession: "vapor",
                rexBlock: "blk-11",
                accountId: "claude:work",
                sessionId: "s1",
                state: .waiting,
                headline: "Allow Bash: cargo test --workspace",
                createdAtSecs: nowSecs - 900,
                updatedAtSecs: nowSecs - 95,
                tier: .frontier,
                model: "claude-opus-4-6",
                attention: TaskAttention(
                    kind: .permission,
                    message: "Allow Bash: cargo test --workspace",
                    sinceSecs: nowSecs - 95
                ),
                origin: .terminal
            ),
            TaskRecord(
                id: "task-q",
                prompt: "Migrate the session store to the new schema",
                title: "migrate-session-store",
                provider: .codex,
                cwd: "/home/dev/src/vapor-mac",
                project: "vapor-mac",
                rexSession: "vapor-mac",
                rexWindow: "core",
                rexBlock: "blk-12",
                accountId: "codex:team",
                sessionId: "s2",
                state: .waiting,
                headline: "Which database should the migration target?",
                createdAtSecs: nowSecs - 700,
                updatedAtSecs: nowSecs - 20,
                tier: .frontier,
                model: "o3",
                attention: TaskAttention(
                    kind: .question,
                    message: "Which database should the migration target?",
                    sinceSecs: nowSecs - 20
                )
            ),
            TaskRecord(
                id: "task-w1",
                prompt: "Verify WebSocket reconnect backoff under packet loss",
                title: "ws-reconnect-fuzz",
                provider: .codex,
                cwd: "/home/dev/src/vapor",
                project: "vapor",
                rexSession: "vapor",
                rexWindow: "daemon",
                rexBlock: "blk-07",
                accountId: "codex:team",
                sessionId: "s3",
                state: .working,
                headline: "Running on team@example.com",
                createdAtSecs: nowSecs - 480,
                updatedAtSecs: nowSecs - 30,
                tier: .frontier,
                model: "o3"
            ),
            TaskRecord(
                id: "task-w2",
                prompt: "Update Sparkle appcast release workflow",
                title: "sparkle-appcast-ci",
                provider: .claude,
                cwd: "/home/dev/src/vapor-mac",
                project: "vapor-mac",
                rexSession: "vapor-mac",
                rexWindow: "ci",
                accountId: "claude:work",
                sessionId: "s4",
                state: .working,
                headline: "Continued on personal@example.com",
                createdAtSecs: nowSecs - 300,
                updatedAtSecs: nowSecs - 12,
                tier: .standard,
                model: "claude-sonnet-4-6"
            ),
            TaskRecord(
                id: "task-r1",
                prompt: "Sync CLI changelog and docs examples",
                title: "sync-cli-docs",
                provider: .antigravity,
                cwd: "/home/dev/src/vapor",
                project: "vapor",
                rexSession: "vapor",
                rexWindow: "docs",
                accountId: "antigravity:local",
                sessionId: "s5",
                state: .idle,
                headline: "Ready",
                createdAtSecs: nowSecs - 1_900,
                updatedAtSecs: nowSecs - 640,
                tier: .hydrogen,
                model: "gemini-2.5-flash"
            ),
            TaskRecord(
                id: "task-d1",
                prompt: "Fix flaky login test",
                title: "fix-flaky-login-test",
                provider: .claude,
                cwd: "/home/dev/src/vapor",
                project: "vapor",
                rexSession: "vapor",
                state: .exited,
                headline: "Exited with status 0",
                createdAtSecs: nowSecs - 7_000,
                updatedAtSecs: nowSecs - 3_700
            ),
            TaskRecord(
                id: "task-d2",
                prompt: "Bump dependencies",
                title: "bump-dependencies",
                provider: .codex,
                cwd: "/home/dev/src/rex",
                project: "rex",
                rexSession: "rex",
                state: .failed,
                headline: "Exited with status 1",
                createdAtSecs: nowSecs - 9_000,
                updatedAtSecs: nowSecs - 8_200
            ),
        ]
    }

    private static func sampleBrowserTabs() -> [BrowserTab] {
        [
            BrowserTab(
                tabId: "tab-1",
                profile: "work",
                url: "https://github.com/vaportown/vapor-mac/pulls",
                title: "Pull requests · vaportown/vapor-mac",
                epoch: 4
            ),
            BrowserTab(
                tabId: "tab-2",
                profile: "default",
                url: "https://vapor.town/docs/cli",
                title: "Vapor CLI Reference",
                epoch: 2
            ),
        ]
    }

    private static func sampleProjects() -> [ProjectInfo] {
        [
            ProjectInfo(name: "0thernet-oh-pin-20261119", path: "/home/dev/src/0thernet-oh-pin-20261119", activeRexSession: true),
            ProjectInfo(name: "vapor", path: "/home/dev/src/vapor", activeRexSession: true),
            ProjectInfo(name: "vapor-mac", path: "/home/dev/src/vapor-mac", activeRexSession: true),
            ProjectInfo(name: "vapor-browser", path: "/home/dev/src/vapor-browser", activeRexSession: false),
            ProjectInfo(name: "rex", path: "/home/dev/src/rex", activeRexSession: true),
        ]
    }

    private static func sampleAccounts(nowSecs: UInt64) -> [AccountRecord] {
        [
            AccountRecord(
                id: "claude:work",
                label: "work@vapor.town",
                provider: .claude,
                configDir: "/home/dev/.config/vapor/profiles/claude/work",
                readiness: .ready,
                usage: UsageSnapshot(
                    observedAtSecs: nowSecs - 15,
                    fiveHour: QuotaWindow(used: 3400, resetsAtSecs: nowSecs + 9_420, windowSecs: 18_000),
                    weekly: QuotaWindow(used: 5800, resetsAtSecs: nowSecs + 291_600, windowSecs: 604_800),
                    earnedResetAvailable: true
                ),
                activeSessions: 2,
                activeFrontierSessions: 1
            ),
            AccountRecord(
                id: "codex:team",
                label: "team@vapor.town",
                provider: .codex,
                configDir: "/home/dev/.config/vapor/profiles/codex/team",
                readiness: .limited(resetsAtSecs: nowSecs + 2_640, reason: "5h rate limit reached"),
                usage: UsageSnapshot(
                    observedAtSecs: nowSecs - 42,
                    fiveHour: QuotaWindow(used: 10_000, resetsAtSecs: nowSecs + 2_640, windowSecs: 18_000),
                    weekly: QuotaWindow(used: 7600, resetsAtSecs: nowSecs + 180_000, windowSecs: 604_800),
                    earnedResetAvailable: false
                ),
                activeSessions: 0,
                activeFrontierSessions: 0
            ),
            AccountRecord(
                id: "antigravity:local",
                label: "Antigravity (local)",
                provider: .antigravity,
                configDir: "/home/dev/.gemini/antigravity-cli",
                readiness: .ready,
                usage: UsageSnapshot(
                    observedAtSecs: nowSecs - 60,
                    fiveHour: QuotaWindow(used: 1800, resetsAtSecs: nowSecs + 14_100, windowSecs: 18_000),
                    weekly: nil,
                    earnedResetAvailable: false
                ),
                activeSessions: 1,
                activeFrontierSessions: 0
            ),
        ]
    }

    private static func sampleActiveTasks(nowSecs: UInt64) -> [TaskRecord] {
        [
            TaskRecord(
                id: "task-02",
                prompt: "Verify WebSocket reconnect backoff under packet loss",
                title: "ws-reconnect-fuzz",
                provider: .codex,
                cwd: "/home/dev/src/vapor",
                project: "vapor",
                rexSession: "vapor",
                rexWindow: "daemon",
                rexBlock: "blk-07",
                accountId: "codex:team",
                sessionId: "sess-102",
                pid: 4903,
                state: .waiting,
                headline: "Waiting for confirmation before updating lockfile",
                createdAtSecs: nowSecs - 480,
                updatedAtSecs: nowSecs - 30,
                tier: .frontier,
                model: "o3"
            ),
            TaskRecord(
                id: "task-01",
                prompt: "Rebuild Vapor.app with unified Home view and 14pt symmetry",
                title: "unified-home-layout",
                provider: .claude,
                cwd: "/home/dev/src/vapor-mac",
                project: "vapor-mac",
                rexSession: "vapor-mac",
                rexWindow: "ui",
                rexBlock: "blk-11",
                accountId: "claude:work",
                sessionId: "sess-101",
                pid: 4821,
                state: .working,
                headline: "Aligning harnesses & sessions to 14pt grid",
                createdAtSecs: nowSecs - 135,
                updatedAtSecs: nowSecs - 4,
                tier: .frontier,
                model: "claude-opus-4-6"
            ),
            TaskRecord(
                id: "task-03",
                prompt: "Refresh CLI usage flags documentation",
                title: "docs-cli-flags",
                provider: .antigravity,
                cwd: "/home/dev/src/vapor",
                project: "vapor",
                rexSession: "vapor",
                rexWindow: "docs",
                rexBlock: "blk-14",
                accountId: "antigravity:local",
                sessionId: "sess-103",
                pid: 4950,
                state: .working,
                headline: "",
                createdAtSecs: nowSecs - 65,
                updatedAtSecs: nowSecs - 12,
                tier: .hydrogen,
                model: "gemini-2.5-flash"
            ),
        ]
    }
}
