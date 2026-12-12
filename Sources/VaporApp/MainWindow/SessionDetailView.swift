// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Everything about one session: what it is waiting for, what it was asked, where it runs,
/// and the way into its pane in Rex.
struct SessionDetailView: View {
    let task: TaskRecord
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel

    @State private var copiedPrompt = false
    @State private var showsWholePrompt = false
    /// Return in the grid moves keyboard focus here.
    @FocusState private var hasFocus: Bool

    private var mark: TaskMark { TaskPresentation.mark(for: task) }
    private func handleSlotAction(_ id: String) {
        SessionActions.handleSlotAction(id, task: task, store: store)
    }

    private var canOpen: Bool { SessionActions.canOpenInRex(task) }

    var body: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VaporSessionSlot(.sessionDetailAttentionCard, task: task, onAction: handleSlotAction) {
                    if let attention = task.attention, task.needsYou { attentionCard(attention) }
                }
                // A waiting session's card already says its state and for how long.
                if !task.needsYou {
                    statusBlock
                }
                let activity = store.state.activity(for: task)
                if let mount = approvalMount {
                    SessionApprovalControl(mount: mount, decisions: activity.compactMap {
                        if case .approval(let record) = $0.kind { return record }
                        return nil
                    }, current: { approvalMount == mount }).id(mount)
                }
                if !activity.isEmpty {
                    SessionActivityView(
                        entries: activity,
                        nowSecs: store.nowSecs,
                        accountLabel: { store.state.accountLabel(for: $0, hostId: task.hostId) }
                    )
                }
                if let scope = SessionChapterRequest(task: task, features: store.daemonFeatures,
                        local: store.allowConnections && store.connectionMode == .local(.defaultLocal)) {
                    SessionChapterPanel(request: scope, updatedAt: task.updatedAtSecs)
                        .id(scope)
                }
                if !trimmedPrompt.isEmpty {
                    promptBlock
                }
                factsBlock
                Button("Make this a Mission") {
                    model.missionSeed = task
                    model.showsMissions = true
                }.buttonStyle(VaporActionButtonStyle(variant: .secondary))
                VaporSessionSlot(.sessionDetailBodyCards, task: task, onAction: handleSlotAction)
                VaporSessionSlot(.sessionDetailFooter, task: task, onAction: handleSlotAction)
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
        .onChange(of: model.panelFocusRequest) { _, _ in hasFocus = true }
        .accessibilityIdentifier("vapor.panel.body")
        // A different session starts folded and uncopied.
        .id(task.hostIdentity)
    }

    private var approvalMount: SessionApprovalMount? {
        guard model.selection == task.hostIdentity, model.panelSelection == task.hostIdentity else { return nil }
        return SessionApprovalMount.selected(task: task, features: store.daemonFeatures,
            managed: store.allowConnections && store.sessionsCurrent && !store.state.subscriptionRequired
                && store.connectionMode == .local(.defaultLocal), currentTasks: store.state.tasks)
    }

    // MARK: - Needs you

    private func attentionCard(_ attention: TaskAttention) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                VaporGlyphIcon(glyph: .warning, size: 13)
                    .foregroundStyle(VaporTheme.warn)
                Text(attention.kind.label.uppercased())
                    .font(VaporFont.regular(10))
                    .tracking(0.8)
                    .foregroundStyle(VaporTheme.warn)
                Text("· waiting \(VaporTheme.relativeTime(since: attention.sinceSecs, nowSecs: store.nowSecs))")
                    .font(VaporFont.regular(10.5))
                    .monospacedDigit()
                    .foregroundStyle(VaporTheme.inkMuted)
            }

            Text(attention.message)
                .font(VaporFont.regular(13))
                .foregroundStyle(VaporTheme.ink)
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if attention.kind == .permission, let approval = store.state.escalatedApproval(for: task) {
                escalatedApproval(approval)
            }

            HStack(spacing: 8) {
                if canOpen {
                    Button {
                        Task { await store.focusTask(task) }
                    } label: {
                        HStack(spacing: 6) {
                            Text("Answer in Rex")
                            VaporKeycapGroup(VaporShortcut.openInRex, highlighted: true)
                        }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .accessibilityIdentifier("vapor.main.detail.answer")
                } else {
                    Text("This session runs in a terminal outside Rex. Answer it there.")
                        .font(VaporFont.regular(11.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(VaporTheme.warn.opacity(0.10)))
        .overlay(alignment: .leading) {
            Rectangle().fill(VaporTheme.warn).frame(width: 2)
        }
        .clipShape(shape)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.main.detail.attention")
    }

    /// The request itself, and why Vapor did not approve it, so the person can decide
    /// before switching to Rex.
    private func escalatedApproval(_ approval: ApprovalRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(ApprovalPresentation.summaryLine(approval, limit: 600))
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.ink.opacity(0.92))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(VaporTheme.fieldBg))
            if let reason = approval.clientReason, !reason.isEmpty {
                Text("\(approval.provider.displayName) says: \(reason)")
                    .font(VaporFont.regular(11.5))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let rationale = approval.rationale, !rationale.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    VaporMark(size: 12).foregroundStyle(VaporTheme.inkMuted)
                    Text("Left for you: \(rationale)")
                        .font(VaporFont.regular(11.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityIdentifier("vapor.main.detail.attention.approval")
    }

    // MARK: - Status

    private var stateWord: String {
        switch mark {
        case .needsYou: return "Needs you"
        case .launching: return "Launching"
        case .working: return "Working"
        case .ready: return "Ready for the next instruction"
        case .done: return "Finished"
        case .failed: return "Failed"
        }
    }

    private var statusBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("Status")
            HStack(spacing: 7) {
                SessionMarkView(mark: mark)
                    .frame(width: 14, height: 15)
                Text(stateWord)
                    .font(VaporFont.regular(12.5))
                    .foregroundStyle(VaporTheme.ink)
                Text("· \(VaporTheme.relativeTime(since: task.updatedAtSecs, nowSecs: store.nowSecs))")
                    .font(VaporFont.regular(11))
                    .monospacedDigit()
                    .foregroundStyle(VaporTheme.inkSubtle)
            }
            if let report = TaskPresentation.statusText(task) {
                Text(report)
                    .font(VaporFont.reading(12))
                    .foregroundStyle(mark == .failed ? VaporTheme.err.opacity(0.9) : VaporTheme.inkMuted)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 21)
            }
            if !task.state.isActive, !trimmedPrompt.isEmpty {
                Button("Dispatch Again…") {
                    SessionActions.dispatchAgain(task, store: store, model: model)
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .help("Put this prompt back in the composer to send again")
                .padding(.leading, 21)
                .padding(.top, 4)
                .accessibilityIdentifier("vapor.main.detail.again")
            }
        }
    }

    // MARK: - Prompt

    private var trimmedPrompt: String {
        task.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let foldedPromptLines = 10

    private var promptIsLong: Bool {
        trimmedPrompt.count > 700 || trimmedPrompt.filter(\.isNewline).count >= Self.foldedPromptLines
    }

    private var promptBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                sectionLabel("Prompt")
                Spacer(minLength: 4)
                if promptIsLong {
                    Button(showsWholePrompt ? "Show less" : "Show all") {
                        showsWholePrompt.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(VaporFont.regular(10.5))
                    .foregroundStyle(VaporTheme.inkSubtle)
                }
                Button {
                    SessionActions.copy(task.prompt)
                    copiedPrompt = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.4))
                        copiedPrompt = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        VaporGlyphIcon(glyph: copiedPrompt ? .check : .copy, size: 11)
                        Text(copiedPrompt ? "Copied" : "Copy")
                            .font(VaporFont.regular(10.5))
                    }
                    .foregroundStyle(copiedPrompt ? VaporTheme.ok : VaporTheme.inkSubtle)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("vapor.main.detail.copyPrompt")
            }

            Text(trimmedPrompt)
                .font(VaporFont.reading(12))
                .foregroundStyle(VaporTheme.ink.opacity(0.92))
                .lineSpacing(3)
                .lineLimit(promptIsLong && !showsWholePrompt ? Self.foldedPromptLines : nil)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(VaporTheme.fieldBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5)
                )
        }
    }

    // MARK: - Facts

    private var factsBlock: some View {
        let resolved = TaskModelResolver.resolve(
            task: task,
            leases: store.state.leases,
            accounts: store.state.accounts
        )
        let account = store.state.accounts.first { $0.id == task.accountId && ($0.hostId == task.hostId || task.hostId == nil) }
            ?? store.state.accounts.first { $0.id == task.accountId }
        let facts = SessionFacts.facts(
            task: task,
            accountLabel: account.map { $0.label.isEmpty ? $0.id : $0.label },
            modelLabel: resolved.shortLabel,
            hostName: store.state.hosts.count > 1 ? store.state.hostName(for: task.hostId) : nil,
            homeDirectory: NSHomeDirectory(),
            nowSecs: store.nowSecs
        )

        return VStack(alignment: .leading, spacing: 6) {
            sectionLabel("Details")
            VStack(alignment: .leading, spacing: 0) {
                ForEach(facts) { fact in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(fact.label)
                            .font(VaporFont.regular(11))
                            .foregroundStyle(VaporTheme.inkSubtle)
                            .frame(width: 84, alignment: .leading)
                        Text(fact.value)
                            .font(VaporFont.regular(11.5))
                            .foregroundStyle(VaporTheme.ink.opacity(0.9))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(fact.detail ?? fact.value)
                        Spacer(minLength: 4)
                        if fact.label == "Folder" {
                            Button {
                                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: task.cwd)
                            } label: {
                                Text("Show in Finder")
                                    .font(VaporFont.regular(10.5))
                                    .foregroundStyle(VaporTheme.inkSubtle)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!store.connectionMode.isLocalLoopback)
                            .opacity(store.connectionMode.isLocalLoopback ? 1 : 0)
                        }
                    }
                    .frame(minHeight: 24)
                    if fact.id != facts.last?.id {
                        VaporHairline(subtle: true)
                    }
                }
            }
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(VaporFont.regular(10))
            .tracking(0.8)
            .foregroundStyle(VaporTheme.inkSubtle)
    }
}

/// The strip above a session's panel: its mark and name, editable in place, the Rex button
/// beside the name, the project chip, the rest of its actions, and the way back to the grid.
struct SessionHeaderView: View {
    let task: TaskRecord
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator

    @FocusState private var renameFocused: Bool
    @State private var titleHovered = false

    private var isRenaming: Bool { model.renamingTaskId == task.hostIdentity && !model.renameInCell }
    private var title: String { store.marks.title(for: task) }

    var body: some View {
        HStack(spacing: 8) {
            VaporSessionSlot(.sessionDetailHeaderVisual, task: task)

            if isRenaming {
                renameField
            } else {
                titleButton
            }

            rexButton
            SessionCompletionBell(task: task, store: store, coordinator: overlayCoordinator)

            Spacer(minLength: 8)

            if !task.project.isEmpty {
                VaporProjectChip(name: task.project, slot: store.marks.slot(for: task.project), maxWidth: 180)
            }

            VaporMenuTrigger(
                id: "main.detail.more",
                coordinator: overlayCoordinator,
                minWidth: 190,
                maxWidth: 240,
                alignment: .trailing,
                accessibilityId: "vapor.main.detail.more",
                items: { SessionActions.menuItems(task: task, store: store, model: model) }
            ) { isOpen, isHovered in
                VaporGlyphIcon(glyph: .ellipsis, size: 14)
                    .foregroundStyle(isOpen || isHovered ? VaporTheme.ink : VaporTheme.inkMuted)
                    .frame(width: 28, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isOpen ? VaporTheme.tabActiveBg : (isHovered ? VaporTheme.rowHover : Color.clear))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .help("More actions")
            }

            Button {
                model.cancelRename()
                model.selection = nil
            } label: {
                VaporGlyphIcon(glyph: .close, size: 12)
                    .foregroundStyle(VaporTheme.inkMuted)
                    .frame(width: 28, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(VaporToolButtonStyle())
            .help("Close (Esc)")
            .accessibilityLabel("Close session panel")
            .accessibilityIdentifier("vapor.panel.close")
        }
    }

    /// spec[impl session.panel.terminal-button]
    /// Brings the session's pane forward in Rex. A session started in another terminal
    /// has no pane, so the button stays and says why it cannot.
    private var rexButton: some View {
        let canOpen = SessionActions.canOpenInRex(task)
        return Button {
            Task { await store.focusTask(task) }
        } label: {
            VaporGlyphIcon(glyph: .terminal, size: 14)
                .foregroundStyle(canOpen ? VaporTheme.ink : VaporTheme.inkSubtle)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(VaporToolButtonStyle())
        .disabled(!canOpen)
        .help(canOpen ? "Open in Rex" : "Started outside Rex")
        .accessibilityLabel("Open in Rex")
        .accessibilityHint(canOpen ? "" : "Started outside Rex")
        .accessibilityIdentifier("vapor.panel.rex")
    }

    private var titleButton: some View {
        Button {
            model.beginRename(task, store: store)
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(VaporFont.regular(13))
                    .foregroundStyle(VaporTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                // Always shown for a name the person chose; on hover otherwise.
                VaporGlyphIcon(glyph: .edit, size: 11)
                    .foregroundStyle(VaporTheme.inkSubtle)
                    .opacity(titleHovered || store.marks.hasPersonTitle(task) ? 1 : 0)
                    .help(store.marks.hasPersonTitle(task) ? "You named this session. Use Automatic Name in the menu hands it back." : "")
            }
            .padding(.horizontal, 6)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(titleHovered ? VaporTheme.rowHover : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .onHover { titleHovered = $0 }
        .help(VaporShortcut.rename.labelling("Rename"))
        .accessibilityIdentifier("vapor.main.detail.title")
        .accessibilityLabel("Session name: \(title). Activate to rename.")
    }

    private var renameField: some View {
        TextField("Session name", text: $model.renameDraft)
            .textFieldStyle(.plain)
            .font(VaporFont.regular(13))
            .foregroundStyle(VaporTheme.ink)
            .focused($renameFocused)
            .onSubmit { model.commitRename(store: store) }
            .padding(.horizontal, 6)
            .frame(height: 24)
            .frame(minWidth: 160, maxWidth: 420)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(VaporTheme.fieldBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(VaporTheme.focusRing, lineWidth: 1)
            )
            .onAppear { renameFocused = true }
            .onChange(of: renameFocused) { _, focused in
                // Clicking away keeps what was typed, as renaming a file does.
                if !focused, isRenaming {
                    model.commitRename(store: store)
                }
            }
            .accessibilityIdentifier("vapor.main.detail.rename")
    }
}
