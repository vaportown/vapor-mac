// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

@MainActor
final class LoginReadingTests: XCTestCase {
    private let now = UInt64(Calendar.current.date(bySettingHour: 10, minute: 0, second: 0,
        of: Date(timeIntervalSince1970: 1_799_222_400))!.timeIntervalSince1970)

    func testACompactLoginRefreshesAtResetAndStalenessBoundaries() {
        let account = AccountRecord(id: "work", label: "Work", provider: .codex, readiness: .ready,
            usage: UsageSnapshot(observedAtSecs: now,
                fiveHour: QuotaWindow(used: 3_400, resetsAtSecs: now + 300, windowSecs: 18_000)))
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        store.state.accounts = [account]
        func at(_ offset: UInt64, detailed: Bool = false) -> LoginReading {
            LoginReading(account, store: store, detailed: detailed, now: now + offset)
        }
        XCTAssertEqual(at(0), at(1))
        XCTAssertEqual(at(1), at(299))
        XCTAssertNotEqual(at(299), at(300))
        XCTAssertNotEqual(at(900), at(901))
        XCTAssertNil(at(900).age)
        XCTAssertNotNil(at(901).age)
        XCTAssertNotEqual(at(1, detailed: true), at(2, detailed: true))
    }

    private func screen(_ store: PoolStore, width: CGFloat, detailed: Bool) -> String {
        labels(ProviderLoginsSection(store: store, overlayCoordinator: VaporOverlayCoordinator(),
                               detailed: detailed, openBrowserSettings: {}), width: width)
    }

    private func labels(_ view: some View, width: CGFloat, inspect: ((String, NSRect) -> Void)? = nil) -> String {
        let bounds = NSRect(x: 0, y: 0, width: width, height: 760)
        let host = NSHostingView(rootView:
            view
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(VaporTheme.panelBg)
                .environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return labels(in: host, inspect: inspect)
    }

    private func labels(in host: NSView, inspect: ((String, NSRect) -> Void)? = nil) -> String {
        var labels = [String]()
        let children = NSSelectorFromString("accessibilityChildren")
        func visit(_ node: NSObject, depth: Int) {
            guard depth < 32 else { return }
            for name in ["accessibilityLabel", "accessibilityValue"] {
                let selector = NSSelectorFromString(name)
                if node.responds(to: selector), let text = node.perform(selector)?.takeUnretainedValue() as? String {
                    labels.append(text)
                    if let inspect, let frame = (node as AnyObject).accessibilityFrame?() { inspect(text, frame) }
                }
            }
            guard node.responds(to: children),
                  let items = node.perform(children)?.takeUnretainedValue() as? NSArray else { return }
            for case let child as NSObject in items { visit(child, depth: depth + 1) }
        }
        visit(host, depth: 0)
        return labels.joined(separator: "\n")
    }

    #if DEBUG
    // spec[verify onboarding.harness.several]
    func testOpeningALoginKeepsTheProviderActionsInsideThePanel() throws {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [], browserTabs: [])
        let host = NSHostingView(rootView: SnapshotRenderer.makeRoot(store: store)
            .environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        let frame = NSRect(x: 0, y: 0, width: VaporTheme.panelWidth, height: VaporTheme.panelHeight)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }

        let add = try SnapshotRenderer.element(in: host, id: "vapor.accounts.inlineAdd", inScroll: true)
        XCTAssertEqual(add.accessibilityPerformPress?(), true)
        _ = try SnapshotRenderer.element(in: host, id: "vapor.inlineAdd.signIn", inScroll: true)
        let agy = try SnapshotRenderer.element(in: host, text: "AGY", inScroll: true)
        XCTAssertEqual(agy.accessibilityPerformPress?(), true)
        _ = try SnapshotRenderer.element(in: host, text: "Sign in to Antigravity", inScroll: true)
        _ = try SnapshotRenderer.element(in: host, text: "Find on this Mac", inScroll: true)
    }

    // spec[verify ui.empty.next-action] spec[verify ui.design.site-and-app]
    func testFirstLoginUsesTheWidthOfItsOwnColumnBesideAnApp() throws {
        _ = NSApplication.shared
        let journey = try AppsJourney()
        defer { try? journey.close() }
        for split in [true, false] {
            let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [], browserTabs: [])
            store.state.accounts = []
            let view = SnapshotRenderer.makeMainWindow(store: store) { model, _ in
                if split {
                    model.apps = journey.model
                    model.pane = .apps
                }
            }
            let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
            host.sizingOptions = []
            let bounds = NSRect(origin: .zero, size: MainWindowMetrics.defaultSize)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            let message = try SnapshotRenderer.element(in: host, text: store.loginDiscoveryDetail)
            let detail = try XCTUnwrap(message.accessibilityFrame?())
            XCTAssertGreaterThan(detail.width, MainWindowMetrics.sidebarWidth * 0.65)
            for id in ["vapor.main.new.syncAccounts", "vapor.main.new.addLogin"] {
                let action = try SnapshotRenderer.element(in: host, id: id, enabled: true)
                let frame = try XCTUnwrap(action.accessibilityFrame?())
                if split {
                    XCTAssertLessThanOrEqual(frame.maxY, detail.minY)
                    XCTAssertLessThanOrEqual(frame.maxX, window.frame.minX + MainWindowMetrics.sidebarWidth)
                } else {
                    XCTAssertGreaterThanOrEqual(frame.minX, detail.maxX)
                }
            }
        }
    }

    // spec[verify onboarding.harness.several] spec[verify ui.empty.next-action]
    func testFirstLoginFromSessionsOpensProviderChoicesWithoutScanningOrSigningIn() throws {
        _ = NSApplication.shared
        for size in [MainWindowMetrics.minimumSize, MainWindowMetrics.defaultSize] {
            let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [], dispatchPrompt: "Keep this draft")
            store.state.accounts = []
            let host = NSHostingView(rootView: SnapshotRenderer.makeMainWindow(store: store)
                .environment(\.accessibilityEnabled, true))
            host.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            _ = try SnapshotRenderer.element(in: host, text: HarnessSetupInventory.findAction, enabled: true)
            let add = try SnapshotRenderer.element(in: host, text: HarnessSetupInventory.addAction, enabled: true)
            XCTAssertEqual(add.accessibilityPerformPress?(), true)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.inlineAdd.signIn", inScroll: true, enabled: true)
            XCTAssertTrue(store.isInlineAddExpanded)
            XCTAssertNil(store.accountSyncOperation)
            XCTAssertFalse(store.harnessLogin.isActive)
            XCTAssertEqual(store.dispatchPrompt, "Keep this draft")
        }
    }

    // spec[verify ui.action.primary]
    func testOpeningOrReturningToAFailedSignInKeepsTheProviderAndReason() throws {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        let failure = HarnessLoginState.failed(provider: .codex, message: "Codex unavailable")
        for initial in [failure, .starting(provider: .codex, plan: nil)] {
            store.harnessLogin = initial
            let host = NSHostingView(rootView:
                InlineAddAccountSection(store: store, isExpanded: .constant(true))
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 396, height: 254),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            store.harnessLogin = failure
            host.layoutSubtreeIfNeeded()
            let text = labels(in: host)
            XCTAssertTrue(text.contains("Codex unavailable"), text)
            XCTAssertNoThrow(try SnapshotRenderer.element(in: host, text: "Sign in to Codex", enabled: true))
        }
    }

    func testSharedRecoveryGuidanceDoesNotPromiseALocalOnlyAction() {
        for reason in ["needs_reconciliation", "authority_offline", "identity_unverified", "signed_out", "unavailable"] {
            XCTAssertFalse(AccountAvailability.guidance(for: reason).contains(HarnessSetupInventory.findAction), reason)
        }
        let row = AccountRecord(id: "unknown", label: "Work", provider: .claude, readiness: .unknown("unconfirmed"))
        XCTAssertFalse(AccountAvailability.recovery(for: row, now: now)?.contains(HarnessSetupInventory.findAction) == true)
    }

    func testSwitchingFromFailedAntigravityToCodexKeepsOnlyTheSelectedSignIn() throws {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        let host = NSHostingView(rootView:
            InlineAddAccountSection(store: store, isExpanded: .constant(true))
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 396, height: 254),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }

        func choose(_ label: String) throws {
            let segment = try SnapshotRenderer.element(in: host, text: label, enabled: true)
            XCTAssertEqual(segment.accessibilityPerformPress?(), true, label)
        }
        try choose("AGY")
        store.harnessLogin = .failed(provider: .antigravity, message: "Antigravity failed")
        _ = try SnapshotRenderer.element(in: host, id: "vapor.inlineAdd.error")
        XCTAssertTrue(labels(in: host).contains("Sign in"))
        XCTAssertFalse(labels(in: host).contains("Try again"))

        try choose("Codex")
        _ = try SnapshotRenderer.element(in: host, text: "Sign in to Codex", enabled: true)
        let text = labels(in: host)
        XCTAssertTrue(text.contains("Sign in"))
        XCTAssertFalse(text.contains("Try again"))
        XCTAssertFalse(text.contains("Antigravity failed"))
    }
    #endif

    // spec[verify onboarding.harness.several]
    func testLoginChoicesMatchBeforeAndAfterHidingSetup() {
        _ = NSApplication.shared
        let store = MarketingRenderer.makeStore(nowSecs: now, accounts: [], tasks: [], browserTabs: [])
        let setup = labels(SetupSection(store: store), width: 300)
        XCTAssertFalse(screen(store, width: 300, detailed: false).contains("Add login"))
        store.isSetupHidden = true
        for text in [setup, screen(store, width: 300, detailed: false), screen(store, width: 480, detailed: true)] {
            XCTAssertTrue(text.contains("Find on this Mac"), text)
            XCTAssertTrue(text.contains("Add login"), text)
        }
        store.isInlineAddExpanded = true
        let expanded = screen(store, width: 300, detailed: false)
        XCTAssertTrue(expanded.contains("Sign in to Claude"))
        XCTAssertFalse(expanded.contains("Find on this Mac"))
    }

    // spec[verify ui.action.primary]
    func testFoldedAndDetailedShowWhoseAllowanceIsLeftAndWhichLoginIsInUse() {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        let reset = Date(timeIntervalSince1970: TimeInterval(now + 9_420)).formatted(date: .omitted, time: .shortened)
        for (width, detailed) in [(300.0, false), (396, false), (300, true), (480, true)] {
            let text = screen(store, width: width, detailed: detailed)
            XCTAssertFalse(text.contains("Refresh usage"))
            for label in ["Claude", "Codex", "work@vapor.town", "2 active sessions",
                          "66% left", "42% left", "0% left", "24% left"] {
                XCTAssertTrue(text.contains(label), "\(width) misses \(label)")
            }
            XCTAssertEqual(text.contains("Claim reset"), detailed)
            if detailed { XCTAssertTrue(text.contains("Resets " + reset)) }
            XCTAssertFalse(text.contains("Set up Vapor Browser"))
            XCTAssertTrue(text.contains("Find on this Mac"))
            XCTAssertTrue(text.contains("Add login"))
            XCTAssertFalse(text.contains("Trail estimate unavailable"))
        }
    }

    // spec[verify harness.provider.grouping-everywhere]
    func testPhoneWidthShowsTheSameRemainingAmountAsMac() throws {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        let row = try XCTUnwrap(store.state.accounts.first)
        let window = try XCTUnwrap(row.usage?.fiveHour)
        XCTAssertEqual(window.used, 3_400)
        let meter = AccountMeters(AccountReading(row, now: now), detailed: true)
        let text = labels(meter, width: 248)
        XCTAssertTrue(text.contains("66% left"), text)
        XCTAssertFalse(text.contains("34%"), text)
        XCTAssertTrue(text.contains("Resets "), text)
    }

    func testResetLengthsCannotPutTheTwoPercentagesInDifferentColumns() throws {
        _ = NSApplication.shared
        let row = AccountRecord(id: "work", label: "Work", provider: .codex, readiness: .ready,
            usage: UsageSnapshot(observedAtSecs: now,
                fiveHour: QuotaWindow(used: 3_400, resetsAtSecs: now + 300, windowSecs: 18_000),
                weekly: QuotaWindow(used: 5_800, resetsAtSecs: now + 40_000_000, windowSecs: 604_800)))
        let meter = AccountMeters(AccountReading(row, now: now), detailed: true)
        let other = AccountRecord(id: "other", label: "Personal", provider: .claude, readiness: .ready,
            usage: UsageSnapshot(observedAtSecs: now,
                fiveHour: QuotaWindow(used: 500, resetsAtSecs: now + 300, windowSecs: 18_000)))
        let secondLogin = AccountMeters(AccountReading(other, now: now), detailed: true)
        for width: CGFloat in [248, 310, 320, 330, 340, 360, 415, 560] {
            var right: [String: CGFloat] = [:]
            _ = labels(meter, width: width) { text, frame in right[text] = frame.maxX }
            _ = labels(secondLogin, width: width) { text, frame in right[text] = frame.maxX }
            let first = try XCTUnwrap(right["66% left"])
            XCTAssertEqual(first, try XCTUnwrap(right["95% left"]), accuracy: 1, "Use the same scale across logins")
            let second = try XCTUnwrap(right["42% left"])
            XCTAssertEqual(first, second, accuracy: 1, "The same bar width must mean the same amount at \(width) pt")
        }
    }

    func testOfflineMacCannotLookReadyOrReportCurrentUsage() {
        _ = NSApplication.shared
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [], mode: mode)
        var row = store.state.accounts[0]
        row.hostId = "desk"
        store.state.accounts = [row]
        store.state.hosts = [HostSummary(hostId: "desk", name: "Studio", online: false,
                                         lastSeenSecs: now - 500, projectCount: 0, activeTasks: 0)]
        let text = screen(store, width: 396, detailed: true)
        XCTAssertTrue(text.contains("Studio"))
        XCTAssertTrue(text.localizedCaseInsensitiveContains("offline"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("ready"))
        XCTAssertFalse(text.contains("2 active sessions"))
        XCTAssertFalse(text.contains("Claim reset"))
    }

    // spec[verify harness.identity.not-fungible]
    func testParkedLoginAndClaudeRenewalStayWithTheSelectedHarness() async {
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        store.localBrowserPath = "/fixture/browser"
        let parked = AccountRecord(id: "agy:second", label: "second@example.com", provider: .antigravity, readiness: .ready)
            .withExclusiveSlot(.init(state: .parked, email: "second@example.com", browserProfile: "agy:second"))
        var claude = AccountRecord(id: "claude:one", label: "One", provider: .claude, readiness: .signedOut)
        func titles(_ row: AccountRecord) -> [String] {
            let target = AccountActionTarget(row: row, origin: store.connectionMode, hosts: store.state.hosts)
            return HarnessMenu.items(for: target, in: store) { _ in
                XCTFail("Viewing the menu must not sign in.")
            }.map(\.title)
        }
        store.state.accounts = [parked, claude]
        XCTAssertTrue(titles(parked).contains("Sign in to Google…"))
        XCTAssertTrue(titles(parked).contains("Switch active login"))
        XCTAssertFalse(titles(parked).contains("Renew sign-in"))
        XCTAssertTrue(titles(claude).contains("Renew sign-in"))
        XCTAssertFalse(titles(claude).contains("Switch active login"))
        XCTAssertNotNil(store.antigravityEnrollmentTarget)
        let duplicate = await store.addParkedAntigravity(email: " SECOND@example.com ")
        XCTAssertFalse(duplicate)
        XCTAssertEqual(store.state.accounts.count, 2)
        let active = parked.withExclusiveSlot(.init(state: .active))
        claude.readiness = .ready
        store.state.accounts = [active, claude]
        XCTAssertFalse(titles(parked).contains("Switch active login"))
        XCTAssertFalse(titles(claude).contains("Renew sign-in"))
        for width: CGFloat in [320, 540] {
            let text = screen(store, width: width, detailed: true)
            XCTAssertTrue(text.contains("Active slot"))
            XCTAssertTrue(text.contains(parked.id))
        }
        store.state.selectedHostId = "another-mac"
        XCTAssertNil(store.antigravityEnrollmentTarget)
    }

    func testClaimAndOptionalBrowserSetupRemainAvailableThroughManage() {
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        let target = AccountActionTarget(row: store.state.accounts[0], origin: store.connectionMode, hosts: [])
        func titles(settings: Bool) -> [String] {
            HarnessMenu.items(for: target, in: store, showsBrowserSettings: settings) { _ in
                XCTFail("Opening Manage must not run an action.")
            }.map(\.title)
        }
        XCTAssertEqual(titles(settings: false).filter { $0 == "Claim reset" }.count, 1)
        XCTAssertTrue(titles(settings: true).contains("Set up Vapor Browser"))
        XCTAssertFalse(titles(settings: true).contains("Claim reset"))
        store.localBrowserPath = "/fixture/browser"
        XCTAssertTrue(titles(settings: true).contains("Sign in to claude.ai…"))
        store.state.accounts[0].usage = nil
        XCTAssertFalse(titles(settings: false).contains("Claim reset"))
        XCTAssertFalse(titles(settings: true).contains("Sign in to claude.ai…"))
    }

    // spec[verify harness.provider.grouping-everywhere]
    func testGroupingKeepsEachLoginAndItsOwnReading() {
        let first = AccountRecord(id: "first", label: "Work", provider: .codex,
                                  readiness: .held(reason: "Paused"), usage: nil)
        let second = AccountRecord(id: "other", label: "Test", provider: .claude, readiness: .signedOut)
        let third = AccountRecord(id: "third", label: "Work", provider: .codex, readiness: .ready,
                                  usage: UsageSnapshot(observedAtSecs: now, fiveHour: QuotaWindow(
                                    used: 9_999, resetsAtSecs: nil, windowSecs: 18_000)))
        XCTAssertEqual(AccountReading.grouped([first, second, third]), [first, third, second])
        XCTAssertEqual(AccountReading(first, now: now).status, "Paused")
        XCTAssertTrue(AccountReading(first, now: now).meters.isEmpty)
        XCTAssertEqual(AccountReading(second, now: now).status, "Signed out")
        let usage = AccountReading(third, now: now)
        XCTAssertEqual(usage.meters.first?.remaining, "<1% left")
        XCTAssertEqual(usage.meters.first?.reset, "Reset unknown")
        XCTAssertEqual(usage.status, "Ready")
    }

    func testGroupsAreIndependentAndTheOldWindowCannotFillTheNewOne() {
        let limit = QuotaWindow(used: 10_000, resetsAtSecs: now + 80, windowSecs: 18_000)
        let open = QuotaWindow(used: 0, resetsAtSecs: now + 90_000, windowSecs: 604_800)
        let groups = [QuotaGroup(name: "3p", models: ["Claude Opus 5.5"], fiveHour: nil, weekly: open),
                      QuotaGroup(name: "gemini", models: ["Gemini 4 Neon"], fiveHour: limit, weekly: nil)]
        let row = AccountRecord(id: "test", label: "Studio", provider: .antigravity, readiness: .ready,
                                usage: UsageSnapshot(observedAtSecs: now, fiveHour: limit, groups: groups))
        let reading = AccountReading(row, now: now)
        XCTAssertEqual(reading.meters.map(\.label), ["Gemini 5h", "3P Claude 7d"])
        XCTAssertEqual(reading.meters.map(\.remaining), ["0% left", "100% left"])
        XCTAssertEqual(reading.status, "Ready")
        XCTAssertTrue(AccountReading(row, now: now - 1).meters.isEmpty)
        let older = AccountReading(row, now: now + 901)
        XCTAssertFalse(older.fresh)
        XCTAssertEqual(older.meters.map(\.remaining), ["Unknown", "100% left"])
        XCTAssertTrue(older.age?.hasPrefix("Last reading") == true)
    }

    func testCodexProfileEmailRemembersVerifiedLoginAcrossSnapshots() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vapor-codex-email-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let authURL = dir.appendingPathComponent("auth.json")
        try Data("{}".utf8).write(to: authURL)

        let suite = "town.vapor.tests.identity.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PoolStore(
            environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845"],
            allowConnections: false,
            loadCloudToken: { nil },
            identityDefaults: defaults
        )
        store.nowSecs = now

        let profile = AccountRecord(
            id: "codex:codex-5",
            label: "codex-5",
            provider: .codex,
            configDir: dir.path,
            readiness: .ready
        )
        let managed = AccountRecord(
            id: "codex:managed:" + String(repeating: "b", count: 64),
            label: "Codex work",
            provider: .codex,
            configDir: dir.path,
            readiness: .ready
        )
        store.state.accounts = [profile, managed]
        let payload = """
        {"accounts":[
          {"id":"codex:codex-5","provider":"codex","label":"codex-5","config_dir":"\(dir.path)","readiness":"ready","active_sessions":0,"active_frontier_sessions":0,"supports_images":true,"facets":{"vapor-native-login":{"email":"builder@example.test","plan":"promax","observed_at_secs":\(now)}}},
          {"id":"\(managed.id)","provider":"codex","label":"Codex work","config_dir":"\(dir.path)","readiness":"ready","active_sessions":0,"active_frontier_sessions":0,"supports_images":true,"facets":{"vapor-native-login":{"email":"managed@example.test","plan":"pro","observed_at_secs":\(now)}}}
        ]}
        """
        store.trailRunways = try JSONDecoder().decode(TrailRunways.self, from: Data(payload.utf8))
        store.rememberEmails()
        XCTAssertEqual(store.accountTitle(profile), "builder@example.test")

        // Across a snapshot gap, local profiles keep their remembered email while managed seats do not.
        store.trailRunways = TrailRunways()
        XCTAssertEqual(store.accountTitle(profile), "builder@example.test")
        XCTAssertEqual(store.accountTitle(managed), "Codex work")

        // Changing auth.json mtime invalidates the remembered email.
        let futureDate = Date(timeIntervalSinceNow: 60)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: authURL.path)
        XCTAssertEqual(store.accountTitle(profile), "codex-5")

        // Unverified Claude sign-in stays Unverified even if a recent exhausted reading is cached.
        let unverifiedClaude = AccountRecord(
            id: "claude:unverified",
            label: "claude@example.test",
            provider: .claude,
            readiness: .limited(resetsAtSecs: nil, reason: "Claude sign-in unverified"),
            usage: UsageSnapshot(
                observedAtSecs: now,
                fiveHour: QuotaWindow(used: 10_000, resetsAtSecs: now + 3_600, windowSecs: 18_000)
            )
        )
        XCTAssertEqual(AccountReading(unverifiedClaude, now: now).status, "Unverified")
    }

    func testVerificationAndUnknownUsageHaveSeparateStatesOnFirstLoadAndReconnect() {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        store.state.accounts = [AccountRecord(id: "codex:managed:" + String(repeating: "a", count: 64),
            label: "research-development-team@example.test", provider: .codex,
            readiness: .limited(resetsAtSecs: nil, reason: "Managed profile: qualification_expired"))]
        let text = screen(store, width: 300, detailed: true)
        XCTAssertTrue(text.contains("Verify login"))
        XCTAssertTrue(text.contains("Needs verification"))
        XCTAssertTrue(text.contains("Usage unavailable"))
        XCTAssertFalse(text.contains("% left"))
        store.state.connection = .connected(hasInitialSnapshot: false)
        let reconnect = screen(store, width: 396, detailed: false)
        XCTAssertFalse(reconnect.contains("Verify login"))
        XCTAssertFalse(reconnect.contains("Ready"))
    }

    // spec[verify harness.quota.shared-meters]
    func testPreviousLoginExplainsItsRunningSessionsWithoutOfferingNewWork() {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        let id = "codex:managed:" + String(repeating: "a", count: 64)
        let prior = AccountRecord(id: id, label: "Team", provider: .codex, readiness: .signedOut,
                                  usage: store.state.accounts[1].usage, activeSessions: 2)
        let ready = AccountRecord(id: "codex:work", label: "Work", provider: .codex, readiness: .ready)
        store.state.accounts = [ready, prior]
        let reading = AccountReading(prior, now: now)
        XCTAssertEqual(reading.status, "Previous login · 2 active sessions")
        XCTAssertNil(reading.age)
        XCTAssertEqual(AccountReading(prior, now: now, unavailable: "Offline").status, "Offline")
        let target = AccountActionTarget(row: prior, origin: store.connectionMode, hosts: [])
        XCTAssertFalse(HarnessMenu.hasCommands(target, in: store.state))
        XCTAssertTrue(HarnessMenu.items(for: target, in: store) { _ in XCTFail() }.isEmpty)
        XCTAssertEqual(MainSidebarView.HarnessStatus(store: store, accounts: store.state.accounts).label(at: now), "1 ready")
        let text = screen(store, width: 396, detailed: true)
        XCTAssertTrue(text.contains("Previous login"))
        XCTAssertFalse(text.contains("Sign in with the provider"))
        let current = AccountRecord(id: id, label: "Team", provider: .codex, configDir: "/work",
                                    readiness: .signedOut, activeSessions: 2)
        XCTAssertEqual(AccountReading(current, now: now).status, "Signed out · 2 active sessions")
        var ended = prior
        ended.activeSessions = 0
        store.state.accounts = [ready, ended]
        XCTAssertEqual(AccountReading(ended, now: now).status, "Previous login")
        XCTAssertTrue(HarnessMenu.items(for: target, in: store) { _ in XCTFail() }.isEmpty)
        XCTAssertEqual(MainSidebarView.HarnessStatus(store: store, accounts: store.state.accounts).label(at: now), "1 ready")
        var managed = prior
        managed.readiness = .limited(resetsAtSecs: nil, reason: "Managed profile: busy")
        XCTAssertEqual(AccountReading(managed, now: now).status, "In use · 2 active sessions")
    }

    // spec[verify onboarding.harness.several]
    func testSetupGivesOneNextStepWithoutACurrentLogin() {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        let prior = AccountRecord(id: "codex:managed:" + String(repeating: "b", count: 64),
                                  label: "Old", provider: .codex, readiness: .signedOut)
        for rows in [[], [prior]] {
            store.state.accounts = rows
            let empty = labels(SnapshotRenderer.makeMainWindow(store: store), width: 910)
            XCTAssertTrue(empty.contains("Find on this Mac"))
            XCTAssertTrue(empty.contains(HarnessSetupInventory.addAction))
            XCTAssertFalse(empty.contains("Send a prompt here"))
            XCTAssertEqual(HarnessSetupInventory(accounts: rows, now: now), .observed(enrolled: 0, ready: 0))
        }
        store.state.accounts = [AccountRecord(id: "codex:work", label: "Work", provider: .codex, readiness: .ready)]
        let ready = labels(SnapshotRenderer.makeMainWindow(store: store), width: 910)
        XCTAssertTrue(ready.contains("No sessions yet"))
        XCTAssertFalse(ready.contains("Find on this Mac"))
    }

    // spec[verify ui.empty.next-action]
    func testFirstLoginOnAnotherHostDoesNotOfferLocalSignIn() throws {
        _ = NSApplication.shared
        let forwarded = try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:9000"))
        let remote = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture")
        for (mode, action) in [(RelayConnectionMode.local(forwarded), "Find on host"), (remote, "Open Logins")] {
            let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [], mode: mode)
            store.state.accounts = []
            let text = labels(SnapshotRenderer.makeMainWindow(store: store), width: 390)
            XCTAssertTrue(text.contains(action), text)
            XCTAssertFalse(text.contains(HarnessSetupInventory.findAction))
            XCTAssertFalse(text.contains(HarnessSetupInventory.addAction))
        }
    }

    func testEarnedCodexResetDisappearsWithTheOffer() throws {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        var row = store.state.accounts[1]
        row.usage = UsageSnapshot(observedAtSecs: now, fiveHour: row.usage?.fiveHour, earnedResetAvailable: true)
        store.state.accounts = [row]
        let target = AccountActionTarget(row: row, origin: store.connectionMode, hosts: [])
        let menu = HarnessMenu.items(for: target, in: store) { _ in XCTFail("Offer already withdrawn") }
        XCTAssertTrue(screen(store, width: 480, detailed: true).contains("Claim reset"))
        store.state.accounts[0].usage = nil
        try XCTUnwrap(menu.first { $0.title == "Claim reset" }).action()
    }

    func testGroupWithoutAReadingDoesNotInventAnAllowance() {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        let group = QuotaGroup(name: "Gemini", models: [], fiveHour: nil, weekly: nil)
        store.state.accounts = [AccountRecord(id: "test", label: "Fixture", provider: .antigravity,
            readiness: .ready, usage: UsageSnapshot(observedAtSecs: now, groups: [group]))]
        let text = screen(store, width: 396, detailed: true)
        XCTAssertTrue(text.contains("1 quota group"))
        XCTAssertTrue(text.contains("Usage unavailable"))
        XCTAssertFalse(text.contains("% left"))
    }
}
