// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Everything about a prompt that has no session yet: what state it is in and for how
/// long, the whole reason when it did not start, what Vapor knows about that reason, the
/// prompt itself, and where it was aimed. A row shows one line of this; the panel shows
/// all of it, selectable, including a warning before a second send.
/// spec[impl ui.action.primary] spec[impl ui.button.effect]
struct PendingDispatchDetailView: View {
    let pending: PendingDispatch
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel

    /// The Copy button that last copied something, to confirm it for a moment.
    @State private var copied: String?
    @FocusState private var hasFocus: Bool

    private var tint: Color { QueuedDispatchRow.tint(pending) }
    private var choices: PendingDispatchActions {
        PendingDispatchActions(pending, connection: store.connectionMode, state: store.state, canEdit: store.canEditFailedDispatch)
    }

    var body: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 18) {
                statusBlock
                if let context = LocalHealthContext.dispatch(pending, mode: store.connectionMode, state: store.state,
                                                             daemonHost: store.daemonFeatures?.host) {
                    LocalHealthSection(context: context, visible: store.allowConnections && store.isMainWindowOpen, unconfirmed: true)
                }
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
        .focusable()
        .focusEffectDisabled()
        .focused($hasFocus)
        .onChange(of: model.panelFocusRequest, initial: true) { _, request in
            guard request == .pending(pending.id) else { return }
            hasFocus = true
            model.panelFocusRequest = nil
        }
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
                AnimatedSessionMark(kind: QueuedDispatchRow.markKind(pending))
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
        if pending.isFailed && pending.connection == nil { return PendingDispatchCopy.unknownConnection }
        if pending.isFailed && choices.recovery == nil {
            return "The original destination is unavailable. Check your sessions before editing this draft."
        }
        if let launchHelp = pending.launchHelp { return launchHelp }
        switch pending.failureCause {
        case nil:
            guard pending.isSlow(nowSecs: nowSecs) else { return "Sent. Vapor is opening a pane in Rex." }
            return store.isConnected
                ? "Waiting for \(store.daemonServiceName) to answer. You can leave this panel open or return to your sessions."
                : "Waiting to reconnect to \(store.daemonServiceName). Your prompt is saved."
        case .timedOut, .interrupted, .unconfirmed:
            let observation = store.candidateListed(pending) ? "Review the listed session with this prompt."
                : pending.awaitsSession(nowSecs: nowSecs, sessionsListed: store.sessionsCurrent)
                    ? "The session may open late. Check Rex first." : "Vapor found no matching session. Check Rex first."
            return [observation, choices.repeatWarning].compactMap { $0 }.joined(separator: " ")
        case .unreachable:
            return store.connectionMode.isLocalLoopback
                ? "Nothing was sent. Check that vapord is running in Settings, then retry."
                : "Nothing was sent. Check the connection in Settings, then retry."
        case .refused:
            return "Retry sends the same prompt. Edit draft returns it to the composer."
        }
    }

    private var actions: some View {
        let choices = choices
        let edit = VaporActionLabel(.editDraft, disabledReason: choices.canEdit ? nil : PendingDispatchCopy.editBlocked)
        return MainFlowLayout(spacing: 8, lineSpacing: 8) {
            ForEach(choices.detailOrder, id: \.self) { step in
                switch step {
                case .recover(let recovery):
                    recoveryButton(recovery, choices: choices)
                        .accessibilityIdentifier("vapor.dispatch.pending.detail.retry")
                case .editDraft:
                    edit.button {
                        model.request(.editFailed(pending), store: store)
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: edit.variant(primary: choices.primary), compact: true))
                    .accessibilityIdentifier("vapor.dispatch.pending.detail.edit")
                }
            }

            VaporActionLabel(.dismiss, target: "prompt", hint: "Remove this prompt from the list.").button {
                store.dismissPendingDispatch(pending.id)
                model.closePending()
            }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .accessibilityIdentifier("vapor.dispatch.pending.detail.dismiss")

            if pending.connection != nil && pending.failureCause != .refused {
                VaporActionLabel(.openSettings).button {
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

    @ViewBuilder
    private func recoveryButton(_ recovery: PendingDispatch.Recovery, choices: PendingDispatchActions) -> some View {
        let perform: () -> Void = {
            Task {
                let current = self.choices
                guard current.recovery == recovery, current.destination == choices.destination else { return }
                await store.retryDispatch(pending)
            }
        }
        switch recovery {
        case .retry:
            Button(pending.retryLabel, action: perform)
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .accessibilityHint("Send the same prompt to \(choices.destination ?? "the original destination").")
        case .checkLaunch, .sendAgain:
            let label = VaporActionLabel(recovery == .checkLaunch ? .checkLaunch : .sendAgain, hint: choices.repeatWarning)
            label.button(perform: perform)
                .buttonStyle(VaporActionButtonStyle(variant: label.variant(primary: choices.primary), compact: true))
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
            AnimatedSessionMark(kind: QueuedDispatchRow.markKind(pending))
                .frame(width: 14, height: 15)
            Text(pending.title)
                .font(VaporFont.regular(13))
                .foregroundStyle(VaporTheme.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, 6)

            Spacer(minLength: 8)

            VaporActionLabel(.close, at: .compactToolbar, target: "prompt panel", shortcut: VaporShortcut.escape)
                .toolButton(iconSize: 12) { model.closePending() }
                .accessibilityIdentifier("vapor.dispatch.pending.detail.close")
        }
    }
}
