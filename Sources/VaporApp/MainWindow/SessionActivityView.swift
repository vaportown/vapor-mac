// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// What Vapor did in one session, newest first: the requests it approved or left for the
/// person, the moves to another harness, and the copies of a native session it had the
/// client make. Rows Vapor acted on by itself carry the Vapor
/// mark, so a person can see where the session was moved along without them.
/// spec[impl session.switch.shown]
struct SessionActivityView: View {
    let entries: [SessionActivityEntry]
    let nowSecs: UInt64
    let accountLabel: (String) -> String

    @State private var expanded: Set<String> = []

    /// Rows shown before "Show all", so a busy session does not push its details away.
    private static let foldedCount = 8
    @State private var shownCount = Self.foldedCount
    @State private var folded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("VAPOR ACTIVITY")
                    .font(VaporFont.regular(10))
                    .tracking(0.8)
                    .foregroundStyle(VaporTheme.inkSubtle)
                Spacer(minLength: 4)
                if entries.count > Self.foldedCount {
                    Button(shownCount > Self.foldedCount ? "Show less" : "Show all \(entries.count)") {
                        folded = shownCount > Self.foldedCount
                        shownCount = folded ? Self.foldedCount : entries.count
                    }
                    .buttonStyle(.plain)
                    .font(VaporFont.regular(10.5))
                    .foregroundStyle(VaporTheme.inkSubtle)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                let shown = Array(entries.prefix(shownCount))
                ForEach(shown) { entry in
                    row(entry).vaporListRow("activity.\(entry.id)")
                    if entry.id != shown.last?.id {
                        VaporHairline(subtle: true)
                    }
                }
                if !folded, entries.count > shownCount {
                    VaporPageFooter("More activity", limit: $shownCount, step: Self.foldedCount)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.main.detail.activity")
    }

    @ViewBuilder
    private func row(_ entry: SessionActivityEntry) -> some View {
        switch entry.kind {
        case .approval(let record): approvalRow(entry, record)
        case .switched(let receipt): switchRow(entry, receipt)
        case .copied(let copy): copyRow(entry, copy)
        }
    }

    private func leading(_ entry: SessionActivityEntry, tint: Color) -> some View {
        Group {
            if entry.byVapor {
                VaporMark(size: 13).foregroundStyle(tint)
            } else {
                Circle().fill(tint).frame(width: 5, height: 5)
            }
        }
        .frame(width: 14, height: 15)
    }

    private func approvalRow(_ entry: SessionActivityEntry, _ record: ApprovalRecord) -> some View {
        let isOpen = expanded.contains(entry.id)
        let tint: Color = switch record.state {
        case .approved, .reviewing: VaporTheme.accent
        case .escalated: VaporTheme.warn
        default: VaporTheme.inkSubtle
        }
        let quiet = record.state == .answered || record.state == .withdrawn
        return Button {
            if isOpen { expanded.remove(entry.id) } else { expanded.insert(entry.id) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                leading(entry, tint: tint)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(ApprovalPresentation.outcome(record))
                            .font(VaporFont.regular(11.5))
                            .foregroundStyle(quiet ? VaporTheme.inkMuted : VaporTheme.ink)
                        Text("· \(VaporTheme.relativeTime(since: entry.atSecs, nowSecs: nowSecs))")
                            .font(VaporFont.regular(10.5))
                            .monospacedDigit()
                            .foregroundStyle(VaporTheme.inkSubtle)
                    }
                    Text(ApprovalPresentation.summaryLine(record, limit: isOpen ? 2000 : 160))
                        .font(VaporFont.regular(11.5))
                        .foregroundStyle(quiet ? VaporTheme.inkSubtle : VaporTheme.ink.opacity(0.88))
                        .lineLimit(isOpen ? nil : 2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if isOpen {
                        details(record)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isOpen ? "Hide why" : "Show why")
        .accessibilityIdentifier("vapor.main.detail.activity.\(record.approvalId)")
    }

    @ViewBuilder
    private func details(_ record: ApprovalRecord) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let judge = record.judge {
                fact("Judged by", ApprovalPresentation.judgeLine(judge))
            }
            if let event = ApprovalPresentation.closingEvent(record) {
                fact("Closed", event)
            }
            if let message = ApprovalPresentation.reviewMessage(record) {
                fact(record.state == .withdrawn || record.state == .answered ? "Review" : "Why", message)
            }
            if let reason = record.clientReason, !reason.isEmpty {
                fact("Client said", reason)
            }
            fact("Folder", record.cwd)
        }
        .padding(.top, 3)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(VaporFont.regular(10.5))
                .foregroundStyle(VaporTheme.inkSubtle)
                .frame(width: 74, alignment: .leading)
            Text(value)
                .font(VaporFont.regular(11))
                .foregroundStyle(VaporTheme.inkMuted)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func switchRow(_ entry: SessionActivityEntry, _ receipt: HandoffReceipt) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            leading(entry, tint: VaporTheme.accent)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Vapor switched harness")
                        .font(VaporFont.regular(11.5))
                        .foregroundStyle(VaporTheme.ink)
                    Text("· \(VaporTheme.relativeTime(since: entry.atSecs, nowSecs: nowSecs))")
                        .font(VaporFont.regular(10.5))
                        .monospacedDigit()
                        .foregroundStyle(VaporTheme.inkSubtle)
                }
                Text(ApprovalPresentation.switchLine(receipt, label: accountLabel))
                    .font(VaporFont.regular(11.5))
                    .foregroundStyle(VaporTheme.ink.opacity(0.88))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let reason = ApprovalPresentation.switchReason(receipt) {
                    fact("Why", reason)
                        .accessibilityIdentifier("vapor.main.detail.activity.switch.\(receipt.swapEpoch).reason")
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        // Keep the reason line's own identifier instead of letting the row's replace it.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.main.detail.activity.switch.\(receipt.swapEpoch)")
    }

    private func copyRow(_ entry: SessionActivityEntry, _ copy: NativeSessionCopy) -> some View {
        let quiet = copy.outcome != .continued
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            leading(entry, tint: quiet ? VaporTheme.inkSubtle : VaporTheme.accent)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(ApprovalPresentation.copyOutcome(copy))
                        .font(VaporFont.regular(11.5))
                        .foregroundStyle(quiet ? VaporTheme.inkMuted : VaporTheme.ink)
                    Text("· \(VaporTheme.relativeTime(since: entry.atSecs, nowSecs: nowSecs))")
                        .font(VaporFont.regular(10.5))
                        .monospacedDigit()
                        .foregroundStyle(VaporTheme.inkSubtle)
                }
                Text(ApprovalPresentation.copyLine(copy, label: accountLabel))
                    .font(VaporFont.regular(11.5))
                    .foregroundStyle(quiet ? VaporTheme.inkSubtle : VaporTheme.ink.opacity(0.88))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("vapor.main.detail.activity.\(entry.id)")
    }
}
