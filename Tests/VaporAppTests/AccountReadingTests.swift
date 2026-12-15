// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

@MainActor
final class AccountReadingTests: XCTestCase {
    private let now = UInt64(Calendar.current.date(bySettingHour: 10, minute: 0, second: 0,
        of: Date(timeIntervalSince1970: 1_799_222_400))!.timeIntervalSince1970)

    private func screen(_ store: PoolStore, width: CGFloat, detailed: Bool) -> String {
        labels(AccountsSection(store: store, overlayCoordinator: VaporOverlayCoordinator(),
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

    // spec[verify ui.action.primary]
    func testFoldedAndDetailedShowWhoseAllowanceIsLeftAndWhichLoginIsInUse() {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: [])
        let reset = Date(timeIntervalSince1970: TimeInterval(now + 9_420)).formatted(date: .omitted, time: .shortened)
        for (width, detailed) in [(300.0, false), (396, false), (300, true), (480, true)] {
            let text = screen(store, width: width, detailed: detailed)
            for label in ["Refresh usage", "Claude", "Codex", "work@vapor.town", "2 active sessions",
                          "66% left", "42% left", "0% left", "24% left"] {
                XCTAssertTrue(text.contains(label), "\(width) misses \(label)")
            }
            XCTAssertEqual(text.contains("Claim reset"), detailed)
            if detailed { XCTAssertTrue(text.contains("Resets " + reset)) }
            XCTAssertFalse(text.contains("Set up Vapor Browser"))
            XCTAssertTrue(text.contains("Import from Mac"))
            XCTAssertTrue(text.contains("Add login"))
            XCTAssertFalse(text.contains("Trail estimate unavailable"))
        }
    }

    // spec[verify harness.provider.grouping-everywhere]
    func testPhoneWidthShowsTheSameRemainingAmountAsMac() throws {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: [])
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
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: [], mode: mode)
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

    func testClaimAndOptionalBrowserSetupRemainAvailableThroughManage() {
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: [])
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
        let groups = [QuotaGroup(name: "gemini", models: [], fiveHour: limit, weekly: nil),
                      QuotaGroup(name: "3p", models: [], fiveHour: nil, weekly: open)]
        let row = AccountRecord(id: "test", label: "Studio", provider: .antigravity, readiness: .ready,
                                usage: UsageSnapshot(observedAtSecs: now, fiveHour: limit, groups: groups))
        let reading = AccountReading(row, now: now)
        XCTAssertEqual(reading.meters.map(\.label), ["Gemini 5h", "Claude 7d"])
        XCTAssertEqual(reading.meters.map(\.remaining), ["0% left", "100% left"])
        XCTAssertEqual(reading.status, "Ready")
        XCTAssertTrue(AccountReading(row, now: now - 1).meters.isEmpty)
        let older = AccountReading(row, now: now + 901)
        XCTAssertFalse(older.fresh)
        XCTAssertEqual(older.meters.map(\.remaining), ["Unknown", "100% left"])
        XCTAssertTrue(older.age?.hasPrefix("Last reading") == true)
    }

    func testVerificationAndUnknownUsageHaveSeparateStatesOnFirstLoadAndReconnect() {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: [])
        store.state.accounts = [AccountRecord(id: "codex:managed:" + String(repeating: "a", count: 64),
            label: "research-development-team@example.test", provider: .codex,
            readiness: .limited(resetsAtSecs: nil, reason: "Managed profile: qualification_expired"))]
        let text = screen(store, width: 300, detailed: true)
        XCTAssertTrue(text.contains("Verify harness"))
        XCTAssertTrue(text.contains("Needs verification"))
        XCTAssertTrue(text.contains("Usage unavailable"))
        XCTAssertFalse(text.contains("% left"))
        store.state.connection = .connected(hasInitialSnapshot: false)
        let reconnect = screen(store, width: 396, detailed: false)
        XCTAssertFalse(reconnect.contains("Verify harness"))
        XCTAssertFalse(reconnect.contains("Ready"))
    }

    func testEarnedCodexResetDisappearsWithTheOffer() throws {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: [])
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
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: [])
        let group = QuotaGroup(name: "Gemini", models: [], fiveHour: nil, weekly: nil)
        store.state.accounts = [AccountRecord(id: "test", label: "Fixture", provider: .antigravity,
            readiness: .ready, usage: UsageSnapshot(observedAtSecs: now, groups: [group]))]
        let text = screen(store, width: 396, detailed: true)
        XCTAssertTrue(text.contains("1 quota group"))
        XCTAssertTrue(text.contains("Usage unavailable"))
        XCTAssertFalse(text.contains("% left"))
    }
}
