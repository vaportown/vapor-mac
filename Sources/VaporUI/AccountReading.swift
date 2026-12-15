// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// Keep host readiness separate from usage. A login can be paused with quota left,
/// or have active sessions while it waits for a reset.
public struct AccountReading {
    package struct Meter: Equatable {
        package let label: String
        package let window: QuotaWindow
        package let expired: Bool
        package let today: Date

        package var remaining: String {
            guard !expired, window.used <= 10_000 else { return "Unknown" }
            let left = 10_000 - window.used
            return (1..<100).contains(left) ? "<1% left" : "\(left / 100)% left"
        }

        package var reset: String {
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

    public let status: String
    public let age: String?
    package let fresh: Bool
    package let meters: [Meter]

    // spec[impl harness.provider.grouping-everywhere]
    public static func grouped(_ rows: [AccountRecord]) -> [AccountRecord] {
        let groups = Dictionary(grouping: rows, by: \.provider)
        var seen = Set<ProviderKind>()
        return rows.filter { seen.insert($0.provider).inserted }.flatMap { groups[$0.provider] ?? [] }
    }

    public init(_ account: AccountRecord, now: UInt64, unavailable: String? = nil) {
        if let unavailable {
            status = unavailable
        } else {
            let count = account.activeSessions
            let active = count == 0 ? nil : "\(count) active session\(count == 1 ? "" : "s")"
            status = [Self.readiness(account, now: now), active].compactMap { $0 }.joined(separator: " · ")
        }
        guard !account.isPreviousLogin, let usage = account.usage, usage.observedAtSecs > 0, usage.observedAtSecs <= now else {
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
        for group in AccountPresentation.orderedGroups(for: usage, provider: account.provider) {
            let name = AccountPresentation.groupDisplayName(for: group)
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
        case .signedOut: return account.isPreviousLogin ? "Previous login" : "Signed out"
        case .unknown: return "Unverified"
        case .limited(_, let reason):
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
            if reason == "Local login unavailable" { return "Signed out" }
            if reason == "Claude sign-in unverified" { return "Unverified" }
            if exhausted { return "Limit reached" }
            let badge = AccountPresentation.readinessBadge(for: account, usedUp: false, hasUsage: true, now: now)
            return badge.text.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "Limited"
        }
    }
}

public struct AccountMeters: View, Equatable {
    let meters: [AccountReading.Meter]
    let detailed: Bool
    let fresh: Bool

    public init(_ reading: AccountReading, detailed: Bool) {
        meters = reading.meters
        fresh = reading.fresh
        self.detailed = detailed
    }

    public var body: some View {
        Group {
            if meters.isEmpty {
                Text("Usage unavailable")
            } else if !detailed {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 125), spacing: 12)], alignment: .leading, spacing: 4) {
                    ForEach(Array(meters.enumerated()), id: \.offset) { _, meter in value(meter) }
                }
            } else {
                // Compare every allowance on one scale. A longer reset date moves
                // all reset labels below the bars together.
                let indexed = Array(meters.enumerated())
                ViewThatFits(in: .horizontal) {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                        ForEach(indexed, id: \.offset) { _, meter in
                            GridRow {
                                value(meter)
                                // Each login has its own grid. Keep the date column
                                // the same width for short times and longer dates.
                                Text(meter.reset)
                                    .frame(width: 176, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(indexed, id: \.offset) { _, meter in
                            VStack(alignment: .leading, spacing: 3) {
                                value(meter)
                                Text(meter.reset)
                            }
                        }
                    }
                }
            }
        }
        #if os(iOS)
        .font(VaporFont.regular(14))
        #else
        .font(VaporFont.regular(11.5))
        #endif
        .monospacedDigit()
        .foregroundStyle(VaporTheme.inkMuted)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func value(_ meter: AccountReading.Meter) -> some View {
        HStack(spacing: 6) {
            Text(meter.label).frame(minWidth: 15, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            if !meter.expired && meter.window.used <= 10_000 {
                let used = meter.window.clampedFractionUsed
                GeometryReader { geometry in
                    Capsule().fill(VaporTheme.rule)
                        .overlay(alignment: .leading) {
                            Capsule().fill(fresh ? VaporTheme.quotaColor(for: used) : VaporTheme.inkMuted)
                                .frame(width: geometry.size.width * (1 - used))
                        }
                }
                .frame(minWidth: detailed ? 80 : 28, idealWidth: detailed ? 96 : 36,
                       maxWidth: .infinity, minHeight: 5, maxHeight: 5)
                .accessibilityHidden(true)
            }
            Text(meter.remaining)
                .frame(minWidth: 64, alignment: .trailing)
                .foregroundStyle(fresh ? VaporTheme.ink : VaporTheme.inkMuted)
                .fixedSize()
        }
    }
}
