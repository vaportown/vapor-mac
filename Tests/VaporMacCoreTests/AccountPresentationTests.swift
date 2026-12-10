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
}
