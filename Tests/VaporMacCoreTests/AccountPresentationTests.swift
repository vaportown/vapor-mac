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

        // Unverified Claude sign-in shows "unverified" and dedicated recovery guidance.
        let unverifiedClaude = makeAccount(
            id: "claude:local",
            readiness: .limited(resetsAtSecs: nil, reason: "Claude sign-in unverified")
        )
        XCTAssertEqual(
            AccountPresentation.readinessBadge(for: unverifiedClaude, usedUp: false, hasUsage: false, now: now),
            .init(tone: .warn, text: "unverified")
        )
        XCTAssertEqual(
            AccountAvailability.recovery(for: unverifiedClaude, now: now),
            "Run Claude Code or sign in on the Mac that runs your sessions to verify this login."
        )

        // Timed hold until reset shows "paused <duration>", counts as held, and offers resume guidance.
        let timedHold = makeAccount(
            readiness: .limited(resetsAtSecs: now + 7_200, reason: "Held until reset: weekly limit hit")
        )
        XCTAssertTrue(timedHold.readiness.isHeld)
        XCTAssertEqual(
            AccountPresentation.readinessBadge(for: timedHold, usedUp: false, hasUsage: true, now: now),
            .init(tone: .subtle, text: "paused 2h")
        )
        XCTAssertEqual(
            AccountAvailability.recovery(for: timedHold, now: now),
            "Resume routing in the login menu when this login can take work."
        )

        // Timed non-exhausted limit keeps its reset countdown visible beside usage meters.
        let timedLimited = makeAccount(
            readiness: .limited(resetsAtSecs: now + 3_600, reason: "Quota exceeded")
        )
        XCTAssertFalse(timedLimited.readiness.isHeld)
        XCTAssertEqual(
            AccountPresentation.readinessBadge(for: timedLimited, usedUp: false, hasUsage: true, now: now),
            .init(tone: .warn, text: "limited 1h")
        )
        XCTAssertEqual(
            AccountPresentation.readinessBadge(for: timedLimited, usedUp: true, hasUsage: false, now: now),
            .init(tone: .err, text: "1h")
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

    func testAntigravityGroupsPlaceGeminiFirstAndLabelThirdPartyClaude() {
        let now: UInt64 = 1_000
        let open = QuotaWindow(used: 0, resetsAtSecs: now + 3_600, windowSecs: 18_000)
        let usage = UsageSnapshot(
            observedAtSecs: now,
            groups: [
                QuotaGroup(name: "3p", models: ["Claude Opus 5.5", "Claude Sonnet 5.5"], fiveHour: open, weekly: nil),
                QuotaGroup(name: "gemini", models: ["Gemini 4 Neon"], fiveHour: open, weekly: nil),
            ]
        )
        let lines = AccountPresentation.lines(for: usage, now: now, provider: .antigravity)
        XCTAssertEqual(lines.map(\.label), ["Gemini 5-hour", "3P Claude 5-hour"])

        // Mixed-case group names and Gemini prefixes still normalize and order Gemini first.
        let mixedCase = UsageSnapshot(
            observedAtSecs: now,
            groups: [
                QuotaGroup(name: "3P", models: ["Claude Sonnet 5.5"], fiveHour: open, weekly: nil),
                QuotaGroup(name: "gemini-pro", models: ["Gemini 4 Pro"], fiveHour: open, weekly: nil),
                QuotaGroup(name: "Gemini", models: ["Gemini 4 Neon"], fiveHour: open, weekly: nil),
            ]
        )
        XCTAssertEqual(
            AccountPresentation.lines(for: mixedCase, now: now, provider: .antigravity).map(\.label),
            ["Gemini-Pro 5-hour", "Gemini 5-hour", "3P Claude 5-hour"]
        )

        let nonClaudeThirdParty = QuotaGroup(name: "3P", models: ["GPT-5"], fiveHour: open, weekly: nil)
        XCTAssertEqual(AccountPresentation.groupDisplayName(for: nonClaudeThirdParty), "3P")
    }
}
