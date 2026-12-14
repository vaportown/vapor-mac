// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

extension PoolStore {
    var installationHealth: LocalHealthContext? {
        LocalHealthContext.installation(mode: connectionMode, state: state, daemonHost: daemonFeatures?.host)
    }

    func sessionHealth(_ task: TaskRecord) -> LocalHealthContext? {
        LocalHealthContext.session(task, mode: connectionMode, state: state, daemonHost: daemonFeatures?.host)
    }
}

struct LocalHealthHandoff {
    let blocked: @MainActor () -> String?
    let open: @MainActor (String) -> Bool
}

/// Only the owner of the main window can move a preview into its empty composer.
/// spec[impl writing.send.draft-only] spec[impl health.development.local]
@MainActor
struct LocalHealthComposer {
    let store: PoolStore
    let model: MainWindowModel

    func handoff(_ context: LocalHealthContext, target: LocalHealthContext.Target) -> LocalHealthHandoff {
        func blocked() -> String? {
            guard context.canOpen(target, mode: store.connectionMode, state: store.state, daemonHost: store.daemonFeatures?.host) else {
                return "Reconnect to this Mac and reopen Health to use this draft."
            }
            guard model.pendingNavigation == nil, !model.needsNavigationConfirmation else {
                return "Finish your changes before leaving this view, or copy the draft."
            }
            guard DispatchBar.canRecoverDraft(store), !store.speech.isRecordingOpen else {
                return "Finish editing or dictating in New session first."
            }
            guard store.currentDraft.body.isEmpty else {
                return "New session already has a draft. Copy these measurements or finish that draft first."
            }
            return nil
        }
        return LocalHealthHandoff(blocked: blocked) { text in
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, blocked() == nil else { return false }
            model.request(.pane(.newSession), store: store)
            guard model.pendingNavigation == nil, model.pane == .newSession else { return false }
            return store.currentDraft.replaceDocument(text: text)
        }
    }
}

extension EnvironmentValues {
    @Entry var localHealthComposer: LocalHealthComposer? = nil
}

struct LocalHealthSection: View {
    let context: LocalHealthContext
    let visible: Bool
    var unconfirmed = false
    var managesInstallation = false
    var load: LocalHealthReader.Load = { arguments in
        try await CloudHostLinker.runInstalledCLI(arguments: arguments, input: Data(), endpoint: .defaultLocal, timeout: .seconds(5))
    }

    var body: some View {
        Disclosure(context: context, visible: visible, unconfirmed: unconfirmed,
                   managesInstallation: managesInstallation && !unconfirmed && context.targets == [.mac], load: load)
            .id(context)
    }

    private struct Disclosure: View {
        let context: LocalHealthContext
        let visible: Bool
        let unconfirmed: Bool
        let managesInstallation: Bool
        let load: LocalHealthReader.Load
        @State private var expanded = false
        @State private var selection: LocalHealthContext.Target?
        @State private var draft: String?

        private var target: LocalHealthContext.Target { selection ?? context.targets[0] }

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    guard draft == nil else { return }
                    expanded.toggle()
                } label: {
                    HStack(spacing: 8) {
                        Text("Health").font(VaporFont.regular(14)).foregroundStyle(VaporTheme.ink)
                        if !expanded || context.targets.count == 1 {
                            Text(target.label).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
                        }
                        Spacer()
                        VaporGlyphIcon(glyph: expanded ? .chevronDown : .chevronRight, size: 14)
                            .foregroundStyle(VaporTheme.inkMuted).accessibilityHidden(true)
                    }
                    .frame(minHeight: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(draft != nil)
                .accessibilityLabel("Health, \(target.label)")
                .accessibilityHint(draft == nil ? "" : "Finish or cancel the draft to close Health.")
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("vapor.health.disclosure")
                if expanded && visible {
                    if context.targets.count > 1 {
                        VaporMiniSegmented(selection: Binding(get: { target }, set: { if draft == nil { selection = $0 } }),
                                           options: context.targets.map {
                            .init(id: $0, label: $0.label, accessibilityId: $0.controlID)
                        })
                        .disabled(draft != nil)
                    }
                    if unconfirmed {
                        note("This prompt has no confirmed session. These measurements cover this Mac.")
                    }
                    if case .harness = target {
                        note("Shows measurements linked to this harness across sessions on this Mac.")
                    }
                    Read(context: context, target: target, managesInstallation: managesInstallation,
                         load: load, draft: $draft).id(target)
                    if managesInstallation {
                        LocalSystemReadingsSection(visible: visible)
                    }
                }
            }
            .onChange(of: visible) { _, visible in if !visible { draft = nil; expanded = false } }
        }
    }

    private struct Read: View {
        let context: LocalHealthContext
        let target: LocalHealthContext.Target
        let managesInstallation: Bool
        let load: LocalHealthReader.Load
        @Binding var draft: String?
        @Environment(\.localHealthComposer) private var composer
        @State private var reader = LocalHealthReader()
        @State private var revision = 0

        private var captureAction: ((Bool) -> Void)? {
            guard managesInstallation else { return nil }
            return { enabled in changeCapture(enabled) }
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                if let report = reader.report {
                    LocalHealthContent(report: report, target: target, draft: $draft,
                                       handoff: composer?.handoff(context, target: target),
                                       changeCapture: captureAction, refresh: refresh)
                } else if reader.changing {
                    note("Updating development measurements…")
                } else if reader.failed {
                    if reader.changeUnconfirmed {
                        note("Vapor couldn’t confirm the change. Refresh to check this Mac before trying again. If you started Vapor from a session, reopen it from Applications.")
                    } else {
                        note("Health is unavailable. Check that the Vapor CLI on this Mac supports local measurements.")
                    }
                    VaporActionLabel(.refresh, target: "Health").button(perform: refresh)
                        .buttonStyle(VaporActionButtonStyle(compact: true))
                        .accessibilityIdentifier("vapor.health.retry")
                } else {
                    note("Reading Health on this Mac…")
                }
            }
            .task(id: revision) { await reader.read(target, using: load) }
            .onDisappear { reader.clear() }
        }

        private func changeCapture(_ enabled: Bool) {
            guard managesInstallation, draft == nil else { return }
            Task { await reader.changeCapture(enabled, using: load) }
        }

        private func refresh() {
            reader.clear()
            revision += 1
        }
    }
}

/// Also used by the offscreen journey. Only the enclosing disclosure can run a command.
struct LocalHealthContent: View {
    let report: LocalHealthReport
    let target: LocalHealthContext.Target
    let refresh: () -> Void
    let handoff: LocalHealthHandoff?
    let changeCapture: ((Bool) -> Void)?
    @State private var confirmingStop = false
    @State private var showsDetails = false
    @State private var showsStages = false
    @State private var showsApprovals = false
    @State private var showsCodexTurns = false
    @State private var showsComparison = false
    @Binding private var draft: String?
    @State private var copied = false

    init(report: LocalHealthReport, target: LocalHealthContext.Target, details: Bool = false,
         draft: Binding<String?> = .constant(nil), handoff: LocalHealthHandoff? = nil,
         changeCapture: ((Bool) -> Void)? = nil, refresh: @escaping () -> Void) {
        self.report = report
        self.target = target
        self.refresh = refresh
        _showsDetails = State(initialValue: details)
        _draft = draft
        self.handoff = handoff
        self.changeCapture = changeCapture
    }

    private var development: LocalHealthReport.Development { report.development }
    private var current: LocalHealthReport.Window { development.current }

    // A running session cannot join a later period of capture. The report
    // describes this build, so it cannot tell us when a session started.
    // spec[impl health.development.local] spec[impl health.review.outcomes]
    private var explainCoverage: Bool {
        switch target {
        case .session, .mac:
            let approvals = current.approvals
            return approvals.auto == 0 && approvals.review == 0 && approvals.off == 0
        case .harness, .mission:
            return false
        }
    }

    private var approvalCoverage: some View {
        note("Vapor measures approvals in sessions you start after turning on measurements. Earlier sessions can stay open.")
            .accessibilityIdentifier("vapor.health.approvalCoverage")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                let sampled = Date(timeIntervalSince1970: Double(development.atSecs))
                note("Report as of \(sampled.formatted(date: .abbreviated, time: .shortened))")
                Spacer(minLength: 4)
                VaporActionLabel(.refresh, target: "Health", disabledReason: draft == nil ? nil : "Close the draft before refreshing.")
                    .button(perform: refresh)
                    .buttonStyle(VaporActionButtonStyle(compact: true))
                    .accessibilityIdentifier("vapor.health.refresh")
            }
            if !development.enabled {
                Text("Development measurements are off").font(VaporFont.bold(13))
                if let changeCapture {
                    note("Measure delays, approvals, and harness switches on this Mac. Vapor keeps up to 8,192 observations here. Each read or write removes observations older than seven days.")
                    approvalCoverage
                    Button("Turn on measurements") { changeCapture(true) }
                        .buttonStyle(VaporActionButtonStyle(compact: true))
                        .accessibilityIdentifier("vapor.health.enable")
                } else {
                    note("To compare delays and outcomes on this Mac, open Health in General settings.")
                }
            } else {
                note("Last 7 days · \(current.observations) \(current.observations == 1 ? "observation" : "observations") · \(current.build)")
                if report.hasEvidence {
                    evidence
                } else if explainCoverage {
                    note("No measurements match this scope and build.")
                } else {
                    note("No measurements match this scope and build. Refresh after a request in this scope finishes.")
                }
                if explainCoverage { approvalCoverage }
                if let previous = development.previous {
                    comparison(previous)
                }
                if development.otherBuildObservations > 0 {
                    let count = development.otherBuildObservations
                    note("\(count) \(count == 1 ? "observation belongs" : "observations belong") to other builds in the same seven days.")
                }
            }
            if target == .mac, let disk = report.disk {
                HealthRow(row: disk)
            }
            if development.enabled, let changeCapture, draft == nil {
                if confirmingStop {
                    note("Stop measuring and erase the development history for every build on this Mac? You can’t undo this.")
                    HStack(spacing: 8) {
                        VaporActionLabel(.cancel).button { confirmingStop = false }
                            .buttonStyle(VaporActionButtonStyle(compact: true))
                            .accessibilityIdentifier("vapor.health.keep")
                        Button("Stop and erase") { changeCapture(false) }
                            .buttonStyle(VaporActionButtonStyle(variant: .destructive, compact: true))
                            .accessibilityIdentifier("vapor.health.erase")
                    }
                } else {
                    Button("Stop measurements…") { confirmingStop = true }
                        .buttonStyle(VaporActionButtonStyle(compact: true))
                        .accessibilityIdentifier("vapor.health.stop")
                }
            }
        }
        .font(VaporFont.regular(12))
        .foregroundStyle(VaporTheme.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.health.result")
        .onChange(of: draft != nil) { _, _ in confirmingStop = false }
    }

    @ViewBuilder private var evidence: some View {
        let attention = current.attention
        ForEach(attention.prefix(3), id: \.label) { row in
            HealthRow(row: row, warning: true)
        }
        let approval = LocalHealthReport.ApprovalTiming(current, for: target)
        if let approval { approvalTiming(approval) }
        let measured = current.timings(includingApprovals: approval == nil)
        let turns = current.codexTurnTime
        let details = current.details
        ForEach(measured.prefix(2), id: \.label) { row in HealthRow(row: row) }
        if !turns.isEmpty {
            expand("Codex turn time", isOpen: $showsCodexTurns)
                .accessibilityIdentifier("vapor.health.codexTurns")
            if showsCodexTurns {
                ForEach(turns, id: \.label) { row in HealthRow(row: row) }
                note(LocalHealthReport.CodexTurns.note)
            }
        } else if measured.isEmpty && approval?.reviewTime == nil && (approval?.intervals.isEmpty ?? true) {
            note("No recorded timings to display.")
        }
        let additional = attention.dropFirst(3).count
        let stages = measured.dropFirst(2)
        if additional > 0 || !details.isEmpty || !stages.isEmpty {
            let title = additional > 0 ? "Details and \(additional) more \(additional == 1 ? "outcome" : "outcomes")" : "Timing and outcomes"
            expand(title, isOpen: $showsDetails)
            if showsDetails {
                ForEach(attention.dropFirst(3), id: \.label) { row in HealthRow(row: row, warning: true) }
                ForEach(details, id: \.label) { row in HealthRow(row: row) }
                if stages.count > 4 {
                    expand("More timings (\(stages.count))", isOpen: $showsStages)
                }
                if stages.count <= 4 || showsStages {
                    ForEach(stages, id: \.label) { row in HealthRow(row: row) }
                }
                if current.hostLatency != nil {
                    note("First token ranges reflect clock precision. Client samples can include later turns.")
                }
            }
        }
        if let draft {
            draftEditor(draft)
        } else if !measured.isEmpty || !attention.isEmpty || !details.isEmpty || !turns.isEmpty {
            Button("Optimize…") { self.draft = report.draft(for: target) }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .accessibilityHint("Review a local draft with these measurements. Nothing is sent.")
                .accessibilityIdentifier("vapor.health.optimize")
        }
    }

    @ViewBuilder private func approvalTiming(_ approval: LocalHealthReport.ApprovalTiming) -> some View {
        if let row = approval.handoffs {
            HealthRow(row: row)
            note("Includes only automatic approvals and handoffs to you in Auto.")
        }
        if let row = approval.withdrawals {
            HealthRow(row: row)
            note("A withdrawal means the request closed without a confirmed answer. A handoff can end in a withdrawal.")
        }
        if let row = approval.reviewTime { HealthRow(row: row) }
        if let row = approval.untimed { HealthRow(row: row) }
        if !approval.intervals.isEmpty || !approval.observations.isEmpty || approval.reviewTime != nil {
            expand("Approval details", isOpen: $showsApprovals)
                .accessibilityIdentifier("vapor.health.approvals")
            if showsApprovals {
                note("Review time runs from recognition to handoff or client acceptance. Intervals can overlap and use different samples.")
                    .accessibilityIdentifier("vapor.health.approvals.intervals")
                ForEach(approval.intervals, id: \.label) { row in HealthRow(row: row) }
                ForEach(approval.observations, id: \.label) { row in HealthRow(row: row) }
            }
        }
    }

    @ViewBuilder private func comparison(_ old: LocalHealthReport.Previous) -> some View {
        expand("Compare builds", isOpen: $showsComparison)
        if showsComparison {
            note("Previous build \(old.build) · \(old.observations) \(old.observations == 1 ? "observation" : "observations")")
            let notes = development.comparisonNotes
            if notes.isEmpty {
                note("No comparisons are available for this scope.")
            } else {
                note("Vapor compares equal sample counts per build, matching harness, model, and client version where available.")
            }
            switch target {
            case .session, .harness:
                note("Check This Mac for dispatch failures. A launch can fail before Vapor identifies a session or harness.")
            case .mac, .mission:
                if development.comparisons.contains(where: { $0.metric == "dispatch_failure" }) {
                    note("Vapor compares dispatch failures across all harnesses to include launches that failed before selection.")
                }
            }
            ForEach(notes, id: \.label) { row in HealthRow(row: row) }
        }
    }

    private func expand(_ text: String, isOpen: Binding<Bool>) -> some View {
        Button { isOpen.wrappedValue.toggle() } label: {
            HStack(spacing: 6) {
                VaporGlyphIcon(glyph: isOpen.wrappedValue ? .chevronDown : .chevronRight, size: 12).accessibilityHidden(true)
                Text(verbatim: text).font(VaporFont.regular(12))
            }
            .foregroundStyle(VaporTheme.ink)
            .frame(minHeight: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isOpen.wrappedValue ? "Expanded" : "Collapsed")
    }

    private func draftEditor(_ text: String) -> some View {
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let reason = handoff?.blocked()
        return VStack(alignment: .leading, spacing: 8) {
            Text("Review optimization draft").font(VaporFont.bold(13))
            note("Edit these measurements, then review the prompt and model in New session. Only Send starts a session.")
            TextEditor(text: Binding(get: { draft ?? "" }, set: { draft = $0; copied = false }))
                .font(VaporFont.regular(12)).scrollContentBackground(.hidden)
                .padding(6).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                .frame(height: 170)
                .accessibilityLabel("Optimization draft")
                .accessibilityIdentifier("vapor.health.draft")
            if let reason { note(reason) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { draftActions(empty: empty, reason: reason) }.fixedSize()
                VStack(alignment: .leading, spacing: 8) { draftActions(empty: empty, reason: reason) }
            }
        }
    }

    @ViewBuilder private func draftActions(empty: Bool, reason: String?) -> some View {
        if let handoff {
            Button("Open in New session") {
                guard let draft, handoff.open(draft) else { return }
                self.draft = nil
                copied = false
            }
            .buttonStyle(VaporActionButtonStyle(variant: reason == nil && !empty ? .inverted : .secondary, compact: true))
            .disabled(empty || reason != nil)
            .accessibilityHint(reason ?? "Move the edited draft to the composer without sending it.")
            .accessibilityIdentifier("vapor.health.open")
        }
        HStack(spacing: 8) {
            Button(copied ? "Copied" : "Copy draft") {
                guard let text = draft, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(text, forType: .string)
            }
            .buttonStyle(VaporActionButtonStyle(compact: true))
            .disabled(empty)
            VaporActionLabel(.cancel).button { draft = nil; copied = false }
                .buttonStyle(VaporActionButtonStyle(compact: true))
                .accessibilityIdentifier("vapor.health.cancel")
        }
    }
}

private struct HealthRow: View {
    let row: LocalHealthReport.Row
    var warning = false

    private var label: some View {
        Text(verbatim: row.label).foregroundStyle(warning ? VaporTheme.warn : VaporTheme.inkMuted)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                label.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                Text(verbatim: row.value).monospacedDigit().fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 3) {
                label
                Text(verbatim: row.value).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(warning ? VaporTheme.warn : VaporTheme.ink)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
private func note(_ text: String) -> some View {
    Text(verbatim: text)
        .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
        .fixedSize(horizontal: false, vertical: true)
}
