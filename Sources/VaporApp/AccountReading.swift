// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

/// Keep host readiness separate from usage. A login can be paused with quota left,
/// or have active sessions while it waits for a reset.
struct AccountReading {
    struct Meter: Equatable {
        let label: String
        let window: QuotaWindow
        let expired: Bool
        let today: Date

        var remaining: String {
            guard !expired, window.used <= 10_000 else { return "Unknown" }
            let left = 10_000 - window.used
            return (1..<100).contains(left) ? "<1% left" : "\(left / 100)% left"
        }

        var reset: String {
            if expired { return "Awaiting new reading" }
            guard let time = window.resetsAtSecs, time < 253_402_300_800 else { return "Reset unknown" }
            let date = Date(timeIntervalSince1970: TimeInterval(time))
            if Calendar.current.isDate(today, inSameDayAs: date) {
                return "Resets " + date.formatted(date: .omitted, time: .shortened)
            }
            if Calendar.current.isDate(today, equalTo: date, toGranularity: .year) {
                return "Resets " + date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
            }
            return "Resets " + date.formatted(date: .abbreviated, time: .shortened)
        }
    }

    let status: String
    let age: String?
    let fresh: Bool
    let meters: [Meter]

    // spec[impl harness.provider.grouping-everywhere]
    static func grouped(_ rows: [AccountRecord]) -> [AccountRecord] {
        let groups = Dictionary(grouping: rows, by: \.provider)
        var seen = Set<ProviderKind>()
        return rows.filter { seen.insert($0.provider).inserted }.flatMap { groups[$0.provider] ?? [] }
    }

    init(_ account: AccountRecord, now: UInt64, unavailable: String? = nil) {
        if let unavailable {
            status = unavailable
        } else {
            let count = account.activeSessions
            let active = count == 0 ? nil : "\(count) active session\(count == 1 ? "" : "s")"
            status = [Self.readiness(account, now: now), active].compactMap { $0 }.joined(separator: " · ")
        }
        guard let usage = account.usage, usage.observedAtSecs > 0, usage.observedAtSecs <= now else {
            fresh = false
            age = nil
            meters = []
            return
        }
        // Match the provider observation horizon used by AccountAvailability.
        fresh = unavailable == nil && now - usage.observedAtSecs <= 900
        let elapsed = DurationFormatter.formatElapsed(since: usage.observedAtSecs, nowSecs: now)

        let today = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(now)))
        var rows = [Meter]()
        func add(_ window: QuotaWindow?, group: String? = nil) {
            guard let window else { return }
            let span = window.windowSecs
            let period = span == 0 ? nil : DurationFormatter.formatRemaining(seconds: span)
            let label = [group, period].compactMap { $0 }.joined(separator: " ")
            rows.append(Meter(label: label.isEmpty ? "Quota" : label, window: window,
                              expired: window.resetsAtSecs.map { $0 <= now } ?? false, today: today))
        }
        // Antigravity's top-level value repeats one of its model groups.
        if account.provider != .antigravity || !usage.groups.contains(where: { $0.fiveHour != nil || $0.weekly != nil }) {
            add(usage.fiveHour)
            add(usage.weekly)
        }
        for group in usage.groups {
            let name = group.name == "3p" ? "Claude" : group.name.capitalized
            add(group.fiveHour, group: name)
            add(group.weekly, group: name)
        }
        meters = rows
        let source = fresh && rows.contains(where: { !$0.expired }) ? "Usage" : "Last reading"
        age = rows.isEmpty ? nil : source + (usage.observedAtSecs == now ? " received" : " " + elapsed + " ago")
    }

    private static func readiness(_ account: AccountRecord, now: UInt64) -> String {
        let exhausted = AccountAvailability.ordinaryQuotaExhausted(account, now: now)
        switch account.readiness {
        case .ready: return exhausted ? "Limit reached" : "Ready"
        case .held: return "Paused"
        case .signedOut: return "Signed out"
        case .unknown: return "Unverified"
        case .limited:
            if let reason = AccountAvailability.managedReason(for: account) {
                switch reason {
                case "busy": return "In use"
                case "signed_out": return "Signed out"
                case "qualification_expired": return "Needs verification"
                case "authority_offline": return "Manager offline"
                case "other_machine": return "Assigned elsewhere"
                case "quota_limited": return "Limit reached"
                default: return "Unavailable"
                }
            }
            if exhausted { return "Limit reached" }
            let badge = AccountPresentation.readinessBadge(for: account, usedUp: false, hasUsage: true, now: now)
            return badge.text.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "Limited"
        }
    }
}
