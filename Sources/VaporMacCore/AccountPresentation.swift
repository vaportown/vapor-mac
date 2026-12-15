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

    private static func normalizedGroupName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isGeminiGroup(_ normalized: String) -> Bool {
        normalized == "gemini"
            || normalized.hasPrefix("gemini ")
            || normalized.hasPrefix("gemini-")
            || normalized.hasPrefix("gemini_")
    }

    /// Orders provider quota groups with the primary model family first.
    public static func orderedGroups(for usage: UsageSnapshot, provider: ProviderKind) -> [QuotaGroup] {
        guard provider == .antigravity else { return usage.groups }
        return usage.groups.enumerated().sorted { lhs, rhs in
            let leftName = normalizedGroupName(lhs.element.name)
            let rightName = normalizedGroupName(rhs.element.name)
            let leftRank = isGeminiGroup(leftName) ? 0 : (leftName == "3p" ? 2 : 1)
            let rightRank = isGeminiGroup(rightName) ? 0 : (rightName == "3p" ? 2 : 1)
            if leftRank != rightRank { return leftRank < rightRank }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// Distinguishes Antigravity's third-party model quota from native Claude Code harnesses.
    public static func groupDisplayName(for group: QuotaGroup) -> String {
        let trimmed = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased() == "3p" else { return trimmed.capitalized }
        let includesClaude = group.models.isEmpty
            || group.models.contains { $0.localizedCaseInsensitiveContains("claude") }
        return includesClaude ? "3P Claude" : "3P"
    }

    /// One line per quota window, including per-model groups, for the hover card.
    public static func lines(for usage: UsageSnapshot, now: UInt64, provider: ProviderKind = .antigravity) -> [Line] {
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
        for group in orderedGroups(for: usage, provider: provider) {
            let name = groupDisplayName(for: group)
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

    public struct ReadinessBadge: Equatable, Sendable {
        public enum Tone: Equatable, Sendable {
            case ok
            case warn
            case err
            case subtle
        }

        public let tone: Tone
        public let text: String?

        public init(tone: Tone, text: String?) {
            self.tone = tone
            self.text = text
        }
    }

    /// Semantic status dot and label for an account row. Distinguishes busy managed
    /// seats, unavailable local logins, and short session cooldowns from actual quota limits.
    public static func readinessBadge(
        for account: AccountRecord,
        usedUp: Bool,
        hasUsage: Bool,
        now: UInt64
    ) -> ReadinessBadge {
        switch account.readiness {
        case .ready:
            return ReadinessBadge(tone: usedUp ? .err : .ok, text: nil)
        case .held:
            return ReadinessBadge(tone: .subtle, text: "paused")
        case .signedOut:
            return ReadinessBadge(tone: .err, text: "signed out")
        case .unknown:
            return ReadinessBadge(tone: .subtle, text: hasUsage ? nil : "unverified")
        case .limited(let resetsAtSecs, let reason):
            if let managed = AccountAvailability.managedReason(for: account) {
                switch managed {
                case "busy":
                    return ReadinessBadge(
                        tone: .subtle,
                        text: account.activeSessions > 0 ? nil : "in use"
                    )
                case "signed_out":
                    return ReadinessBadge(tone: .err, text: "signed out")
                case "qualification_expired":
                    return ReadinessBadge(tone: .warn, text: "verify")
                default:
                    break
                }
            }
            if reason == "Local login unavailable" {
                return ReadinessBadge(tone: .err, text: "signed out")
            }
            if reason == "Claude sign-in unverified" {
                return ReadinessBadge(tone: .warn, text: "unverified")
            }
            if reason.hasPrefix("Held until "), !usedUp {
                let text: String
                if let resetsAtSecs, resetsAtSecs > now {
                    text = "paused " + DurationFormatter.formatResetCountdown(resetsAtSecs: resetsAtSecs, nowSecs: now)
                } else {
                    text = "paused"
                }
                return ReadinessBadge(tone: .subtle, text: text)
            }
            if reason == "Usage limit reached in a session", !usedUp {
                let text: String
                if let resetsAtSecs, resetsAtSecs > now {
                    text = "cooldown " + DurationFormatter.formatResetCountdown(resetsAtSecs: resetsAtSecs, nowSecs: now)
                } else {
                    text = "cooldown"
                }
                return ReadinessBadge(tone: .warn, text: text)
            }
            let text: String?
            if let resetsAtSecs, resetsAtSecs > now, (!usedUp || !hasUsage) {
                let countdown = DurationFormatter.formatResetCountdown(resetsAtSecs: resetsAtSecs, nowSecs: now)
                text = hasUsage ? "limited \(countdown)" : countdown
            } else if hasUsage {
                text = nil
            } else {
                text = "limited"
            }
            return ReadinessBadge(tone: usedUp ? .err : .warn, text: text)
        }
    }
}
