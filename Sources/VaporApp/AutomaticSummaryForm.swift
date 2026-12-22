// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Retain only the selected turn numbers and a known outcome. Neither the
/// reply text nor this Mac's last helper check explains a missing summary.
// spec[impl summary.reader.recovery] spec[impl summary.final.fallback]
enum SessionSummaryContext: Equatable {
    case unknown
    case gap(Int, reply: Int?)
    case excerpt(Int)
    case activity(Int)
    case status(Int, SessionChapters.SummaryStatus)

    init?(_ summary: SessionSummary?) {
        guard let summary else { self = .unknown; return }
        guard summary.pendingTurn == nil else { return nil }
        if let first = summary.pendingFrom {
            self = .gap(first, reply: summary.replyTurn?.turn)
        } else if let reply = summary.replyTurn {
            self = .excerpt(reply.turn)
        } else if !summary.hasDigest {
            self = .activity(summary.latest.turn)
        } else if let status = SessionChapters.SummaryStatus(rawValue: summary.latest.summary) {
            self = .status(summary.latest.turn, status)
        } else if SessionChapters.isExcerpt(summary.latest.summary) {
            self = .excerpt(summary.latest.turn)
        } else {
            return nil
        }
    }

    var suggestsNewPrompt: Bool {
        switch self {
        case .status(_, .failed), .status(_, .interrupted), .status(_, .oversized), .status(_, .fuel): false
        default: true
        }
    }

    var text: String {
        switch self {
        case .unknown: return "Vapor can’t tell why this session has no summary."
        case .gap(let turn, let reply):
            let missing = "Turn \(turn) has no summary."
            guard let reply else { return missing }
            return missing + " Chat previews the reply to turn \(reply)."
        case .excerpt(let turn): return "Chat shows an excerpt of the reply to turn \(turn). No generated summary is available for that turn."
        case .activity(let turn): return "Vapor recorded activity for turn \(turn) without a generated summary."
        case .status(let turn, let status):
            switch status {
            case .failed: return "Turn \(turn) failed before Vapor could summarize it."
            case .interrupted: return "Turn \(turn) was interrupted before Vapor could summarize it."
            case .oversized: return "Turn \(turn) was too large to summarize."
            case .fuel: return "The estimated cost to summarize turn \(turn) exceeded the per-turn fuel limit."
            case .original, .first: return "No generated summary is available for turn \(turn)."
            }
        }
    }
}

/// Keep the lookup separate from the controls that can change the policy.
/// A new result replaces this view. Only an unchanged row needs a receipt.
private struct SavedSessionSummary: View {
    let check: SessionSummaryCache.ReaderCheck
    @State private var read: Task<Void, Never>?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Check for a saved summary") {
                guard read == nil, let retry = check.retry else { return }
                message = nil
                read = Task {
                    let confirmed = await retry()
                    guard !Task.isCancelled else { return }
                    message = confirmed ? "No newer summary found." : "Couldn’t confirm a saved summary. Try again."
                    read = nil
                }
            }
            .disabled(read != nil || check.checkingSummary || check.retry == nil)
            .accessibilityIdentifier("vapor.summaries.session.check")
            if read != nil || check.checkingSummary {
                Text("Checking this session…")
            } else if let message {
                Text(verbatim: message)
                    .accessibilityIdentifier("vapor.summaries.session.result")
            }
        }
        .onChange(of: check.checkingSummary) { _, checking in
            if checking && read == nil { message = nil }
        }
        .onDisappear {
            read?.cancel()
            read = nil
        }
    }
}

/// The same host-bound decision is shown in setup, Settings, and the session
/// reader. The preview is local sample text. Only the named button can enroll.
// spec[impl summary.turn.automatic] spec[impl helper.vendor-setting]
struct AutomaticSummaryForm: View {
    var sessionProvider: ProviderKind?
    var sessionContext: SessionSummaryContext?
    private let sessionCheck: SessionSummaryCache.ReaderCheck?
    let run: AutomaticSummaries.Run
    let openPrompt: (@MainActor () -> Void)?
    let advance: (() -> Void)?
    let openLogins: () -> Void
    @State private var model: AutomaticSummaries
    @State private var editing = false
    @State private var custom = false

    init(sessionProvider: ProviderKind? = nil, sessionContext: SessionSummaryContext? = nil,
         sessionCheck: SessionSummaryCache.ReaderCheck? = nil,
         host: String? = nil, catalog: Bool = false,
         openPrompt: (@MainActor () -> Void)? = nil,
         advance: (() -> Void)? = nil, openLogins: @escaping () -> Void = {},
         run: @escaping AutomaticSummaries.Run) {
        self.sessionProvider = sessionProvider
        self.sessionContext = sessionContext
        self.sessionCheck = sessionCheck
        self.openPrompt = openPrompt
        self.advance = advance
        self.openLogins = openLogins
        self.run = run
        _model = State(initialValue: AutomaticSummaries(expectedHost: host, requiresCatalog: catalog))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let sessionContext {
                Text(verbatim: sessionContext.text)
                    .foregroundStyle(VaporTheme.ink)
                    .accessibilityIdentifier("vapor.summaries.session.context")
                if let sessionCheck, !editing {
                    SavedSessionSummary(check: sessionCheck).id(sessionCheck.visit)
                }
                Text("Settings on this Mac")
                    .font(VaporFont.bold(13)).foregroundStyle(VaporTheme.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            if let policy = model.policy {
                if !policy.enabled || !editing, let sessionProvider, let notice = policy.sourceNotice(for: sessionProvider) {
                    Text(notice)
                        .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.ink)
                }
                if advance != nil && !policy.undecided {
                    Text(policy.enabled ? "You’ve enabled summaries on this Mac." : "You chose original replies on this Mac.")
                        .font(VaporFont.regular(14)).foregroundStyle(VaporTheme.ink)
                    if policy.enabled { current(policy) }
                    Text("Change your choice in Settings › Intelligence.")
                    Button("Keep my settings") { advance?() }
                        .accessibilityIdentifier("vapor.summaries.keep")
                } else if policy.enabled && !editing {
                    current(policy)
                    ViewThatFits(in: .horizontal) {
                        HStack { editActions }
                        VStack(alignment: .leading) { editActions }
                    }
                } else {
                    if sessionProvider == nil { SummaryExample() }
                    editor(policy)
                }
                if model.changedElsewhere {
                    Text("The host returned different settings. Review them before trying again.")
                        .foregroundStyle(VaporTheme.ink)
                }
                if model.saving { Text("Confirming your choice…") }
            } else if model.failed {
                Text("Couldn’t check this Mac’s settings. You can read original replies while the host reconnects.")
                Button("Check again") { Task { await refresh() } }
                if let advance { Button("Continue without changes", action: advance) }
            } else {
                Text("Checking automatic summaries on this Mac…")
            }
        }
        .font(VaporFont.reading(12))
        .foregroundStyle(VaporTheme.inkMuted)
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .fixedSize(horizontal: false, vertical: true)
        .disabled(model.saving)
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
    }

    private func refresh() async {
        await model.read(run: run)
        if !Task.isCancelled, !model.busy { await model.readModels(run: run) }
    }

    // The host reports the settings time, not the selected conversation’s first turn.
    private func showsSessionCutoff(_ policy: AutomaticSummaries.Policy) -> Bool {
        guard policy.since > 0, let sessionProvider, policy.sourceNotice(for: sessionProvider) == nil else { return false }
        if case .unknown = sessionProvider { return false }
        return true
    }

    @ViewBuilder private func current(_ policy: AutomaticSummaries.Policy) -> some View {
        Text("Claude Sonnet · \(policy.reasoning.capitalized) effort")
            .font(VaporFont.regular(13)).foregroundStyle(VaporTheme.ink)
        if policy.selection != "sonnet" { Text(verbatim: policy.selection) }
        Text(policy.source == "all" ? "Claude Code, Codex, and Antigravity" : "Claude Code only")
        SummaryBackupOrder(backups: policy.backups)
        if policy.since > 0 {
            let start = Date(timeIntervalSince1970: Double(policy.since)).formatted(date: .abbreviated, time: .standard)
            Text("The first turn must start after \(start).")
            if showsSessionCutoff(policy) {
                Text("If the first turn started at that second or earlier, later replies won’t get summaries. Start a new conversation to use these settings.")
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vapor.summaries.session.cutoff")
                if let openPrompt, let sessionProvider, sessionContext?.suggestsNewPrompt == true,
                   model.canOpenPrompt(policy, for: sessionProvider) {
                    Button("Open new prompt") {
                        guard !editing, model.canOpenPrompt(policy, for: sessionProvider) else { return }
                        openPrompt()
                    }
                    .accessibilityIdentifier("vapor.summaries.session.prompt")
                }
            }
        }
        SummaryFuelUsage(policy: policy)
        if let date = policy.lastGenerated {
            if date > 0 {
                Text("Last summary on this Mac \(Date(timeIntervalSince1970: Double(date)).formatted(date: .abbreviated, time: .standard))")
            } else {
                Text("No summaries with these settings yet.")
            }
        }
        availability(policy)
    }

    @ViewBuilder private var editActions: some View {
        Button("Change settings") {
            model.resetDraft()
            custom = true
            editing = true
        }
        .accessibilityIdentifier("vapor.summaries.edit")
        Button("Turn off summaries") { commit(enabled: false) }
            .disabled(model.busy)
            .accessibilityIdentifier("vapor.summaries.stop")
        Button(sessionCheck == nil ? "Refresh" : "Refresh settings") {
            Task { await refresh() }
        }
        .disabled(model.busy || model.checkingModels)
    }

    @ViewBuilder private func editor(_ policy: AutomaticSummaries.Policy) -> some View {
        if !policy.enabled && sessionProvider == nil {
            Text("Summaries recommended")
                .font(VaporFont.regular(13)).foregroundStyle(VaporTheme.ink)
            Text("A completed turn can give you a short summary, a session title, and a running chapter summary.")
        } else if policy.enabled {
            Text("After saving changes, wait one second and start a new conversation. Replies in older conversations won’t get new summaries. Saved summaries stay available.")
        }
        Toggle("Include Codex and Antigravity", isOn: $model.includeOthers)
            .toggleStyle(VaporToggleStyle())
            .accessibilityRepresentation {
                Toggle("Include Codex and Antigravity", isOn: $model.includeOthers)
                    .accessibilityIdentifier("vapor.summaries.sources")
            }
        Text("For new \(model.includeOthers ? "Claude Code, Codex, and Antigravity" : "Claude Code") conversations on this Mac, Vapor can send scrubbed requests and replies, attachment labels, the turn number, and recent chapter summaries to Claude Sonnet\(model.backups.isEmpty ? "" : " or a selected backup"). Files stay on this Mac.")
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("vapor.summaries.consent")
        if !model.offeredBackups.isEmpty {
            SummaryBackupPicker(model: model)
        }
        if let allowance = model.allowance {
            Text("Reserve \(allowance.perTurn) fuel per turn from \(allowance.daily) per UTC day. \(model.effort.capitalized) reasoning effort.")
                .foregroundStyle(VaporTheme.ink)
        } else {
            Text("Use whole numbers. Allow 1 to 100 fuel per turn and up to 10,000 per day. The daily limit must cover a turn.")
        }
        VaporDisclosure(model.supportsSelection ? "Change model and limits" : "Change limits",
                        expanded: $custom, identifier: "vapor.summaries.custom") {
            if model.supportsSelection {
                SummaryModelPicker(model: model)
            } else {
                Text("Update the host on this Mac to choose a Sonnet release and reasoning effort.")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { limits }
                VStack(alignment: .leading, spacing: 6) { limits }
            }
        }
        availability(policy)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { decisions(policy) }
            VStack(alignment: .leading, spacing: 8) { decisions(policy) }
        }
        if !policy.enabled && advance == nil {
            Text("With summaries off or pending, Vapor shows a short reply. Open Original for the full response.")
        }
    }

    @ViewBuilder private func availability(_ policy: AutomaticSummaries.Policy) -> some View {
        if model.needsClientHelp {
            Text(model.saveUnconfirmed ? "The host kept your previous summary settings." : "Vapor couldn’t load summary models.")
            Text("Check the host connection and update the Vapor CLI on this Mac if needed.")
            Button("Check again") { Task { await refresh() } }
                .disabled(model.busy || model.checkingModels)
            if policy.undecided, let advance {
                Button("Continue without changes", action: advance)
                    .accessibilityIdentifier("vapor.summaries.continue")
            }
        } else if model.supportsSelection && (model.checkingModels || !model.checkedModels) {
            Text("Checking available models…")
        } else if policy.enabled && !editing && !policy.hasRoomForTurn {
            // SummaryFuelUsage already explains the pause.
            EmptyView()
        } else if policy.enabled && !editing && policy.lastIssue == "unavailable" {
            Text(AutomaticSummaries.Policy.unavailableNotice)
        } else if model.canEditWithoutClaude && !model.choices.contains(model.effort) {
            Text(model.backups.isEmpty
                 ? "You can remove all backups now. Summaries will wait for Claude."
                 : "Sonnet isn’t available now. Vapor will check the selected backups when a turn qualifies.")
        } else if model.supportsSelection && !model.canSend && model.backups.isEmpty {
            if model.catalog?.availability == "sign_in" {
                Text(model.offeredBackups.isEmpty
                     ? "Add a Claude Code login to use summaries. Original replies work without a summary model."
                     : "Add a Claude Code login or select a backup. Original replies are always available.")
                Button("Open Logins", action: openLogins)
            } else {
                Text(model.catalog?.availability == "limited"
                     ? "Claude Code is at its limit. Original replies stay available."
                     : "The selected model or effort is unavailable. Vapor keeps your replies and won’t switch models.")
                Button("Check models again") { Task { await model.readModels(run: run) } }
            }
        } else if policy.enabled && !editing {
            if let notice = policy.lastCheckNotice {
                Text(notice)
            } else if !showsSessionCutoff(policy), let tip = policy.firstTurnTip(for: sessionProvider) {
                Text(tip)
            }
        }
    }

    @ViewBuilder private func decisions(_ policy: AutomaticSummaries.Policy) -> some View {
        Button(decisionTitle) {
            commit(enabled: true)
        }
        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
        .disabled(model.change(enabled: true) == nil)
        .accessibilityIdentifier("vapor.summaries.send")
        if policy.enabled {
            Button("Cancel") { model.resetDraft(); editing = false }
        } else if policy.undecided {
            Button("Show original replies") { commit(enabled: false) }
                .disabled(model.busy)
                .accessibilityIdentifier("vapor.summaries.decline")
        }
    }

    private var decisionTitle: String {
        if !model.backups.isEmpty { return "Allow Sonnet and selected backups" }
        if model.policy?.backups.isEmpty == false { return "Use only Claude Sonnet" }
        return model.includeOthers ? "Send all three to Claude Sonnet" : "Send to Claude Sonnet"
    }

    private func commit(enabled: Bool) {
        guard let change = model.change(enabled: enabled, decline: !enabled) else { return }
        Task {
            if await model.apply(change, run: run), !Task.isCancelled {
                editing = false
                advance?()
            }
        }
    }

    @ViewBuilder private var limits: some View {
        limit("Fuel per day (UTC)", value: $model.daily)
        limit("Fuel per turn", value: $model.perTurn)
    }

    private func limit(_ label: String, value: Binding<String>) -> some View {
        HStack(spacing: 6) {
            Text(label)
            TextField(label, text: value)
                .textFieldStyle(.plain).padding(6).frame(width: 60)
                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
        }
    }
}

// spec[impl helper.no-step-up]
private struct SummaryModelPicker: View {
    @Bindable var model: AutomaticSummaries

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Summary model").font(VaporFont.regular(12)).foregroundStyle(VaporTheme.ink)
            choice("Claude Sonnet · Follow available releases", selected: model.selection == "sonnet") {
                model.selection = "sonnet"
            }
            ForEach(model.catalog?.models ?? [], id: \.model) { option in
                choice(option.model, selected: model.selection == option.model) { model.selection = option.model }
            }
            if model.choices.isEmpty && !model.offeredBackups.isEmpty && model.selection == "sonnet" {
                choice("Low effort", selected: model.effort == "low") { model.effort = "low" }
            } else if model.choices.count == 1, let only = model.choices.first, only == model.effort {
                Text("Reasoning effort · \(only.capitalized)")
            } else if !model.choices.isEmpty {
                Text("Reasoning effort").font(VaporFont.regular(12)).foregroundStyle(VaporTheme.ink)
                ForEach(model.choices, id: \.self) { level in
                    choice(level.capitalized, selected: model.effort == level) { model.effort = level }
                }
            }
        }
    }

    private func choice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Circle().stroke(selected ? VaporTheme.accent : VaporTheme.rule, lineWidth: 1)
                    .overlay { if selected { Circle().fill(VaporTheme.accent).padding(2) } }
                    .frame(width: 11, height: 11)
                Text(verbatim: title).multilineTextAlignment(.leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("vapor.summaries.choice." + title)
    }
}

/// Both examples are fixed text. Switching the preview never saves a choice.
struct SummaryExample: View {
    @State private var original = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Compare examples").font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
            VaporMiniSegmented(selection: $original, options: [
                .init(id: false, label: "Summaries", accessibilityId: "vapor.summaries.sample.summary"),
                .init(id: true, label: "Original replies", accessibilityId: "vapor.summaries.sample.reply"),
            ])
            VStack(alignment: .leading, spacing: 4) {
                Text(original ? "Export my receipts" : "Receipt export")
                    .font(VaporFont.bold(13)).foregroundStyle(VaporTheme.ink)
                Text(original
                     ? "Reply · I saved 42 receipts to receipts.csv. Which project should I use for the two unmatched receipts?"
                     : "Exported 42 receipts. Two need a project.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
            .padding(10)
            .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 9))
            .accessibilityIdentifier("vapor.summaries.sample")
        }
        .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
        .fixedSize(horizontal: false, vertical: true)
    }
}
