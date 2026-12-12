// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Everything about a prompt that has no session yet: what state it is in and for how
/// long, the whole reason when it did not start, what Vapor knows about that reason, the
/// prompt itself, and where it was aimed. A row shows one line of this; the panel shows
/// all of it, selectable, with the same actions the row offers.
struct PendingDispatchDetailView: View {
    let pending: PendingDispatch
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel

    /// The Copy button that last copied something, to confirm it for a moment.
    @State private var copied: String?

    private var tint: Color { QueuedDispatchRow.tint(awaits: store.awaitsSession(pending)) }

    var body: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 18) {
                statusBlock
                promptBlock
                factsBlock
            }
            .padding(.horizontal, MainWindowMetrics.detailPadding)
            .padding(.top, 18)
            .padding(.bottom, 24)
            .frame(maxWidth: MainWindowMetrics.readableWidth + MainWindowMetrics.detailPadding * 2, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.dispatch.pending.detail")
        // Another prompt starts with nothing copied.
        .id(pending.id)
    }

    // MARK: - Status

    private var statusBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Status")
            HStack(spacing: 7) {
                AnimatedSessionMark(kind: QueuedDispatchRow.markKind(pending, awaits: store.awaitsSession(pending)))
                    .frame(width: 14, height: 15)
                LiveClock(store: store) { now in
                    HStack(spacing: 7) {
                        Text(pending.launchID == nil && pending.isSlow(nowSecs: now)
                             ? "Queued, taking longer than usual"
                             : pending.stateLabel(nowSecs: now, sessionsListed: store.sessionsCurrent,
                                                  candidateListed: store.candidateListed(pending)))
                            .font(VaporFont.regular(12.5))
                            .foregroundStyle(VaporTheme.ink)
                        Text("· sent \(VaporTheme.relativeTime(since: pending.sentAtSecs, nowSecs: now))\(now >= pending.sentAtSecs + 10 ? " ago" : "")")
                            .font(VaporFont.regular(11))
                            .monospacedDigit()
                            .foregroundStyle(VaporTheme.inkSubtle)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("vapor.dispatch.pending.detail.state")

            if let message = pending.failureMessage {
                errorCard(message)
            }
            LiveClock(store: store) { now in
                Text(knownLine(nowSecs: now))
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vapor.dispatch.pending.detail.known")
            }
            if pending.isFailed {
                actions
                    .padding(.top, 2)
            }
        }
    }

    /// The whole reason, wrapped and selectable, with a way to copy it.
    private func errorCard(_ message: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return HStack(alignment: .top, spacing: 10) {
            Text(message)
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.ink.opacity(0.92))
                .lineSpacing(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("vapor.dispatch.pending.detail.error")
            copyButton("Copy error", id: "copyError", text: message)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(shape.fill(tint.opacity(0.10)))
        .overlay(alignment: .leading) {
            Rectangle().fill(tint).frame(width: 2)
        }
        .clipShape(shape)
    }

    /// What Vapor knows beyond the error text, and what to do about it.
    private func knownLine(nowSecs: UInt64) -> String {
        let service = store.daemonServiceName
        let local = store.connectionMode.isLocalLoopback
        if let launchHelp = pending.launchHelp { return launchHelp }
        switch pending.failureCause {
        case nil:
            guard pending.isSlow(nowSecs: nowSecs) else { return "Sent. Vapor is opening a pane in Rex." }
            return store.isConnected
                ? "Vapor is connected to \(service), which has not answered this request yet. Vapor keeps waiting and says so here if it stops."
                : "Vapor is not connected to \(service) at the moment. This row says so if the request fails."
        case .timedOut, .interrupted, .unconfirmed:
            if store.candidateListed(pending) {
                return "\(PendingDispatchCopy.mayBeListed) Retry sends the prompt again, and leaves two sessions if that one is this prompt's."
            }
            guard pending.awaitsSession(nowSecs: nowSecs, sessionsListed: store.sessionsCurrent) else {
                return "\(PendingDispatchCopy.noMatchingSession) Retry sends it again, and Edit puts it back in the composer."
            }
            if pending.failureCause == .interrupted || pending.failureCause == .unconfirmed {
                return "If the session opened, this row turns into it when the session list loads. "
                    + "Retry sends the prompt again, and can leave two sessions if the first attempt also opened."
            }
            let state = store.isConnected
                ? "Vapor is connected to \(service). The launch has no receipt."
                : "Vapor is not connected to \(service) at the moment."
            return "\(state) The session may open late. If it does, this row turns into it. "
                + "Retry sends the prompt again, and can leave two sessions if the first attempt also opens."
        case .unreachable:
            return local
                ? "Nothing was sent. Check that vapord is running in Settings, then retry."
                : "Nothing was sent. Check the connection in Settings, then retry."
        case .refused:
            return "Nothing opened. Retry sends the prompt again as it is, and Edit puts it back in the composer."
        }
    }

    private var actions: some View {
        MainFlowLayout(spacing: 8, lineSpacing: 8) {
            Button(pending.retryLabel) {
                Task { await store.retryDispatch(pending.id) }
            }
            .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
            .accessibilityIdentifier("vapor.dispatch.pending.detail.retry")

            Button("Edit") {
                // The row leaves the list as its prompt goes back to the composer.
                if store.editFailedDispatch(pending.id) { model.showNewSession(store: store) }
            }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .disabled(!store.canEditFailedDispatch)
            .help(store.canEditFailedDispatch ? "Put this prompt back in the composer" : PendingDispatchCopy.editBlocked)
            .accessibilityIdentifier("vapor.dispatch.pending.detail.edit")

            Button("Dismiss") {
                store.dismissPendingDispatch(pending.id)
                model.closePending()
            }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .help("Take this prompt off the list")
            .accessibilityIdentifier("vapor.dispatch.pending.detail.dismiss")

            // A slow or unreachable daemon is the daemon's problem: offer the way to it.
            if pending.failureCause != .refused {
                Button("Open Settings") {
                    model.showSettings(.general)
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .accessibilityIdentifier("vapor.dispatch.pending.detail.settings")

                Button(copied == "copyDiagnostics" ? "Copied" : "Copy diagnostics") {
                    copyDiagnostics()
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .help("Copy the connection state and recent events, to paste into a report")
                .accessibilityIdentifier("vapor.dispatch.pending.detail.copyDiagnostics")
            }
        }
    }

    /// The same snapshot Settings copies (`vapor.settings.copyDiagnostics`).
    private func copyDiagnostics() {
        store.writeDiagnosticsSnapshot(to: nil)
        guard let data = try? store.makeDiagnosticsSnapshot().prettyJSONData(),
              let json = String(data: data, encoding: .utf8) else { return }
        SessionActions.copy(json)
        confirmCopy("copyDiagnostics")
    }

    // MARK: - Prompt

    private var promptBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                sectionLabel("Prompt")
                Spacer(minLength: 4)
                copyButton("Copy", id: "copyPrompt", text: pending.prompt)
            }
            Text(pending.prompt)
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.ink.opacity(0.92))
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaporTheme.fieldBg))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5))
                .accessibilityIdentifier("vapor.dispatch.pending.detail.prompt")
        }
    }

    // MARK: - Facts

    private var facts: [(label: String, value: String)] {
        var facts: [(String, String)] = []
        let project = pending.project?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        facts.append(("Project", project.isEmpty ? "Auto, inferred from the prompt" : project))
        if let route = pending.route { facts.append(("Model", route.label)) }
        else if let provider = pending.provider { facts.append(("Client", provider.displayName)) }
        if store.state.hosts.count > 1, let host = store.state.hostName(for: pending.hostId) {
            facts.append(("Mac", host))
        }
        if !pending.attachments.isEmpty {
            facts.append(("Attached", pending.attachments.map(\.displayName).joined(separator: ", ")))
        }
        let sent = Date(timeIntervalSince1970: TimeInterval(pending.sentAtSecs))
        facts.append(("Sent", sent.formatted(date: .abbreviated, time: .standard)))
        return facts
    }

    private var factsBlock: some View {
        let facts = facts
        return VStack(alignment: .leading, spacing: 6) {
            sectionLabel("Details")
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(facts.enumerated()), id: \.offset) { index, fact in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(fact.label)
                            .font(VaporFont.regular(11))
                            .foregroundStyle(VaporTheme.inkSubtle)
                            .frame(width: 84, alignment: .leading)
                        Text(fact.value)
                            .font(VaporFont.regular(11.5))
                            .foregroundStyle(VaporTheme.ink.opacity(0.9))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(fact.value)
                        Spacer(minLength: 4)
                    }
                    .frame(minHeight: 24)
                    if index < facts.count - 1 {
                        VaporHairline(subtle: true)
                    }
                }
            }
        }
    }

    // MARK: - Pieces

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(VaporFont.regular(10))
            .tracking(0.8)
            .foregroundStyle(VaporTheme.inkSubtle)
    }

    private func copyButton(_ label: String, id: String, text: String) -> some View {
        Button {
            SessionActions.copy(text)
            confirmCopy(id)
        } label: {
            HStack(spacing: 4) {
                VaporGlyphIcon(glyph: copied == id ? .check : .copy, size: 11)
                Text(copied == id ? "Copied" : label)
                    .font(VaporFont.regular(10.5))
            }
            .foregroundStyle(copied == id ? VaporTheme.ok : VaporTheme.inkSubtle)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityIdentifier("vapor.dispatch.pending.detail.\(id)")
    }

    private func confirmCopy(_ id: String) {
        copied = id
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            if copied == id { copied = nil }
        }
    }
}

/// The strip above a queued or failed prompt's panel: its mark and first line, and the way
/// back to the grid.
struct PendingDispatchHeaderView: View {
    let pending: PendingDispatch
    let store: PoolStore
    @Bindable var model: MainWindowModel

    var body: some View {
        HStack(spacing: 8) {
            AnimatedSessionMark(kind: QueuedDispatchRow.markKind(pending, awaits: store.awaitsSession(pending)))
                .frame(width: 14, height: 15)
            Text(pending.title)
                .font(VaporFont.regular(13))
                .foregroundStyle(VaporTheme.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, 6)

            Spacer(minLength: 8)

            Button {
                model.closePending()
            } label: {
                VaporGlyphIcon(glyph: .close, size: 12)
                    .foregroundStyle(VaporTheme.inkMuted)
                    .frame(width: 28, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(VaporToolButtonStyle())
            .help("Close (Esc)")
            .accessibilityLabel("Close prompt panel")
            .accessibilityIdentifier("vapor.dispatch.pending.detail.close")
        }
    }
}
