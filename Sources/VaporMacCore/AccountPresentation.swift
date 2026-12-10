// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// What an account row says about itself, kept apart from the views so it can be tested on Linux.
public enum AccountPresentation {
    public static func isExhausted(_ window: QuotaWindow?, now: UInt64) -> Bool {
        guard let window, window.used >= 10_000 else { return false }
        return window.resetsAtSecs.map { $0 > now } ?? true
    }

    /// True when either account-wide window is spent, so the account takes no new work.
    public static func isUsedUp(_ account: AccountRecord, now: UInt64) -> Bool {
        isExhausted(account.usage?.fiveHour, now: now) || isExhausted(account.usage?.weekly, now: now)
    }

    /// The inline meter's value: percent used, or when a spent window comes back.
    public static func meterText(_ window: QuotaWindow, now: UInt64) -> String {
        guard isExhausted(window, now: now) else { return "\(Int(window.percentUsed.rounded(.down)))%" }
        guard let resets = window.resetsAtSecs else { return "used up" }
        return "resets " + DurationFormatter.formatResetCountdown(resetsAtSecs: resets, nowSecs: now)
    }

    public struct Line: Equatable, Identifiable, Sendable {
        public let label: String
        public let value: String
        public let exhausted: Bool
        public var id: String { label }
    }

    /// One line per quota window, including per-model groups, for the hover card.
    public static func lines(for usage: UsageSnapshot, now: UInt64) -> [Line] {
        var lines: [Line] = []
        func add(_ label: String, _ window: QuotaWindow?) {
            guard let window else { return }
            let spent = isExhausted(window, now: now)
            let percent = Int(window.percentUsed.rounded(.down))
            var value = spent ? "used up" : "\(percent)% used"
            if let resets = window.resetsAtSecs, resets > now {
                value += " · resets in " + DurationFormatter.formatResetCountdown(resetsAtSecs: resets, nowSecs: now)
            }
            lines.append(Line(label: label, value: value, exhausted: spent))
        }
        add("5-hour", usage.fiveHour)
        add("Weekly", usage.weekly)
        for group in usage.groups {
            let name = group.name == "3p" ? "Claude" : group.name.capitalized
            add("\(name) 5-hour", group.fiveHour)
            add("\(name) weekly", group.weekly)
        }
        return lines
    }

    /// The signed-in email Claude Code recorded for a profile. Reads no credentials.
    public static func claudeEmail(configDir: String?, homeDirectory: String) -> String? {
        let value = ProfileLoginPlan.extractDiscoveredIdentity(profileDir: configDir ?? homeDirectory, provider: .claude)
        return value?.contains("@") == true ? value : nil
    }
}
