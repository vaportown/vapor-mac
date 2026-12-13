// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class AccountPresentationTests: XCTestCase {
    private func window(_ used: UInt16, resets: UInt64?) -> QuotaWindow {
        QuotaWindow(used: used, resetsAtSecs: resets, windowSecs: 604_800)
    }

    func testOnlyASpentWindowShowsItsResetInsteadOfThePercent() {
        XCTAssertEqual(AccountPresentation.meterText(window(9_960, resets: 10_000), now: 1_000), "99%")
        XCTAssertTrue(AccountPresentation.meterText(window(10_000, resets: 10_000), now: 1_000).hasPrefix("resets "))
        XCTAssertEqual(AccountPresentation.meterText(window(10_000, resets: nil), now: 1_000), "used up")
        // Past its reset, a stale reading is not "used up".
        XCTAssertFalse(AccountPresentation.isExhausted(window(10_000, resets: 900), now: 1_000))
    }

    func testClaudeEmailComesFromTheProfileAndIgnoresDisplayNames() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(".claude.json")
        try Data(#"{"oauthAccount":{"emailAddress":"a@example.com"}}"#.utf8).write(to: file)
        XCTAssertEqual(AccountPresentation.claudeEmail(configDir: dir.path, homeDirectory: "/nonexistent"), "a@example.com")
        XCTAssertEqual(AccountPresentation.claudeEmail(configDir: nil, homeDirectory: dir.path), "a@example.com")
        try Data(#"{"oauthAccount":{"displayName":"Ada"}}"#.utf8).write(to: file)
        XCTAssertNil(AccountPresentation.claudeEmail(configDir: dir.path, homeDirectory: "/nonexistent"))
    }

    func testReadinessBadgeDistinguishesBusySignedOutCooldownAndRealLimits() {
        let now: UInt64 = 1_000
        func makeAccount(
            id: String = "codex:a",
            readiness: AccountReadiness,
            activeSessions: UInt32 = 0
        ) -> AccountRecord {
            AccountRecord(
                id: id,
                label: "a",
                provider: .codex,
                pinnedHost: nil,
                configDir: nil,
                readiness: readiness,
                usage: nil,
                activeSessions: activeSessions,
                supportsImages: true
            )
        }

        // Busy managed profile with an active session shows a subtle dot (no "limited" text).
        let busyActive = makeAccount(
            id: "codex:managed:1",
            readiness: .limited(resetsAtSecs: nil, reason: "Managed profile: busy"),
            activeSessions: 1
        )
        XCTAssertEqual(
            AccountPresentation.readinessBadge(for: busyActive, usedUp: false, hasUsage: false, now: now),
            .init(tone: .subtle, text: nil)
        )

        // Busy managed profile with 0 reported active sessions shows "in use", never "limited".
        let busyIdle = makeAccount(
            id: "codex:managed:2",
            readiness: .limited(resetsAtSecs: nil, reason: "Managed profile: busy"),
            activeSessions: 0
        )
        XCTAssertEqual(
            AccountPresentation.readinessBadge(for: busyIdle, usedUp: false, hasUsage: false, now: now),
            .init(tone: .subtle, text: "in use")
        )

        // Unavailable local login shows "signed out" in red, never "limited".
        let unavailable = makeAccount(
            readiness: .limited(resetsAtSecs: nil, reason: "Local login unavailable")
        )
        XCTAssertEqual(
            AccountPresentation.readinessBadge(for: unavailable, usedUp: false, hasUsage: false, now: now),
            .init(tone: .err, text: "signed out")
        )

        // Session cooldown with headroom on the weekly meter shows "cooldown <duration>".
        let cooldown = makeAccount(
            readiness: .limited(resetsAtSecs: now + 1_800, reason: "Usage limit reached in a session")
        )
        XCTAssertEqual(
            AccountPresentation.readinessBadge(for: cooldown, usedUp: false, hasUsage: true, now: now),
            .init(tone: .warn, text: "cooldown 30m")
        )

        // Genuine quota limit without usage meters shows the reset countdown or "limited".
        let limited = makeAccount(
            readiness: .limited(resetsAtSecs: nil, reason: "Quota exceeded")
        )
        XCTAssertEqual(
            AccountPresentation.readinessBadge(for: limited, usedUp: false, hasUsage: false, now: now),
            .init(tone: .warn, text: "limited")
        )
    }
}
