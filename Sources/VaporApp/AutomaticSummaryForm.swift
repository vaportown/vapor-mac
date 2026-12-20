// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// The same host-bound decision is shown in setup, Settings, and the session
/// reader. The preview is local sample text. Only the named button can enroll.
// spec[impl summary.turn.automatic] spec[impl helper.vendor-setting]
struct AutomaticSummaryForm: View {
    var sessionProvider: ProviderKind?
    let run: AutomaticSummaries.Run
    let advance: (() -> Void)?
    let openLogins: () -> Void
    @State private var model: AutomaticSummaries
    @State private var editing = false
    @State private var custom = false

    init(sessionProvider: ProviderKind? = nil, host: String? = nil, catalog: Bool = false,
         advance: (() -> Void)? = nil, openLogins: @escaping () -> Void = {},
         run: @escaping AutomaticSummaries.Run) {
        self.sessionProvider = sessionProvider
        self.advance = advance
        self.openLogins = openLogins
        self.run = run
        _model = State(initialValue: AutomaticSummaries(expectedHost: host, requiresCatalog: catalog))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let policy = model.policy {
                if let sessionProvider {
                    Text(policy.guidance(for: sessionProvider))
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

    @ViewBuilder private func current(_ policy: AutomaticSummaries.Policy) -> some View {
        Text("Claude Sonnet · \(policy.reasoning.capitalized) effort")
            .font(VaporFont.regular(13)).foregroundStyle(VaporTheme.ink)
        if policy.selection != "sonnet" { Text(verbatim: policy.selection) }
        Text(policy.source == "all" ? "Claude Code, Codex, and Antigravity" : "Claude Code only")
        SummaryBackupOrder(backups: policy.backups)
        Text("For conversations started after \(Date(timeIntervalSince1970: Double(policy.since)).formatted(date: .abbreviated, time: .shortened)).")
        SummaryFuelUsage(policy: policy)
        if let date = policy.lastGenerated {
            if date > 0 {
                Text("Last summary \(Date(timeIntervalSince1970: Double(date)).formatted(date: .abbreviated, time: .shortened))")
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
        Button("Refresh") { Task { await refresh() } }.disabled(model.busy || model.checkingModels)
    }

    @ViewBuilder private func editor(_ policy: AutomaticSummaries.Policy) -> some View {
        if !policy.enabled {
            Text("Summaries recommended")
                .font(VaporFont.regular(13)).foregroundStyle(VaporTheme.ink)
            Text("A completed turn can give you a short summary, a session title, and a running chapter summary.")
        } else {
            Text("Changing these settings starts a new eligibility period. Earlier conversations keep their replies and saved summaries.")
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
            if sessionProvider == nil { Text(AutomaticSummaries.Policy.unavailableNotice) }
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
        } else if policy.enabled && !editing && policy.hasRoomForTurn {
            switch policy.lastIssue {
            case "model" where !policy.backups.isEmpty:
                Text("No selected helper was available at the last check. Vapor will check again.")
            case "model": Text("The last check couldn’t find the selected model and effort. Vapor will check again.")
            case "capacity": Text("The last check found too little available capacity. Vapor will check again.")
            case "" where policy.lastGenerated == 0 && policy.reserved == 0 && sessionProvider == nil:
                Text(policy.source == "claude"
                     ? "Finish a turn in a new Claude Code conversation to try summaries."
                     : "Finish a turn in a new conversation to try summaries.")
            default: EmptyView()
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
