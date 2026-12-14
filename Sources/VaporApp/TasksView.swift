// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Sessions grouped by what they need: the ones waiting on the person first, then running,
/// then ready for the next instruction; finished work is listed separately as "Closed".
struct TasksView: View {
    let store: PoolStore
    let overlayCoordinator: VaporOverlayCoordinator
    let sections: [TaskSection]

    @State private var showsAllRecent = false
    @State private var renderWindow = SessionRenderWindow()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Rows moving between Needs you, Working and Ready fly to their new place.
    @Namespace private var rowSpace

    /// spec[impl session.archive.still-notifies+2]
    /// Archived sessions leave the list unless they are waiting on the person.
    private var visibleTasks: [TaskRecord] {
        store.state.filteredTasks.filter { !store.marks.isArchived($0) || $0.needsYou }
    }

    /// Rows name their Mac only when there is more than one to tell apart.
    private var showHostBadges: Bool {
        store.state.showsSessionHost
    }

    var body: some View {
        let groups = VaporAppCoreBridge.shared.sessionGroups(visibleTasks, query: "", width: 360)
        let rows = SessionListSection.visible(sections, groups: groups, pending: store.visiblePendingDispatches,
                                              ledger: store.pendingDispatches)

        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                sectionView(row)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .summaryDocument(store, renderWindow: renderWindow)
        .sessionRequestUpdates(store, visible: store.isPopoverOpen)
        // Every arrival, departure, reorder and state change animates on one spring,
        // whether it came from ⌘↩, the daemon's reply, an event or a refresh.
        .animation(reduceMotion ? nil : SessionListMotion.spring, value: rows.flatMap { $0.items.map(\.motionSignature) })
        .animation(reduceMotion ? nil : SessionListMotion.spring, value: showsAllRecent)
    }

    @ViewBuilder
    private func sectionView(_ row: SessionListSection) -> some View {
        let items = row.items
        let folds = row.section == .done && items.count > TaskPresentation.recentLimit
        let shown = folds && !showsAllRecent ? Array(items.prefix(TaskPresentation.recentLimit)) : items

        VaporSectionHeader(row.title, dotColor: row.section == .needsYou ? VaporTheme.warn : nil) {
            if folds {
                Button(showsAllRecent ? "Show fewer" : "Show all") {
                    showsAllRecent.toggle()
                }
                .buttonStyle(.plain)
                .font(VaporFont.regular(10.5))
                .foregroundStyle(VaporTheme.inkSubtle)
                .accessibilityIdentifier("vapor.tasks.recent.toggle")
            }
        }
        .padding(.horizontal, VaporTheme.horizontalMargin)
        .accessibilityIdentifier("vapor.tasks.section.\(row.id)")

        VStack(spacing: 1) {
            ForEach(shown) { item in
                Group {
                    switch item {
                    case .queued(let pending):
                        QueuedDispatchRow(pending: pending, store: store,
                                          onEditDraft: { store.editFailedDispatch(ifCurrent: pending) },
                                          onSelect: { store.openMainWindow(selecting: pending.id) })
                            .matchedGeometryEffect(id: item.id, in: rowSpace)
                    case .task(let task, _):
                        SessionRenderSlot(window: renderWindow, id: task.hostIdentity,
                                          keep: overlayCoordinator.keyboardContextMenuID == "task." + task.hostIdentity
                                              || store.sessionInputs.expanded?.subject.taskID == task.id) {
                            TaskRowView(task: task, store: store, showHostBadge: showHostBadges, overlayCoordinator: overlayCoordinator)
                                .matchedGeometryEffect(id: item.id, in: rowSpace)
                        }
                        .summaryRow(task)
                    }
                }
                // The queued row and the session it becomes share this identity: the
                // content crossfades in place while the row itself stays put.
                .transition(.opacity)
                .transition(SessionListMotion.row)
            }
        }
        .padding(.horizontal, 6)
    }
}

// MARK: - Compact Two-Line Task Row

/// One session in two short lines: a state mark and title, then one muted line saying where
/// it runs and what it last reported. Clicking it opens the session in the main window;
/// Option-click brings its pane forward in Rex.
struct TaskRowView: View {
    let task: TaskRecord
    let store: PoolStore
    let showHostBadge: Bool
    let overlayCoordinator: VaporOverlayCoordinator
    var isHovering = false

    // Keep the broad pool observation here. Only rows whose inputs change
    // need to rebuild their controls, slot views, and accessibility text.
    var body: some View {
        let display = store.display(task)
        let model = TaskModelResolver.resolve(
            task: task,
            leases: store.state.leases,
            accounts: store.state.accounts, relay: store.connectionMode.isCloudRelay
        )
        // With more than one Mac in view, the line opens with the Mac the session runs on.
        let hostName = showHostBadge ? store.state.hostName(for: task.hostId) : nil
        MenuSessionRow(task: task, store: store, overlayCoordinator: overlayCoordinator,
                       display: display, modelLabel: model.shortLabel, hostName: hostName, isHovering: isHovering)
    }
}

private struct MenuSessionRow: View {
    let task: TaskRecord
    let store: PoolStore
    let overlayCoordinator: VaporOverlayCoordinator
    let display: SessionDisplay
    let modelLabel: String
    let hostName: String?
    @State var isHovering = false
    @State private var controlChangedAt: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.vaporSessionSlotProjection) private var slots

    private var mark: TaskMark { TaskPresentation.mark(for: task) }

    /// A session started outside Rex has no pane the daemon can bring forward.
    private var canFocus: Bool {
        SessionFacts.hasRex(task)
    }

    var body: some View {
        let mount = store.inputMount(task, listed: true)
        VStack(alignment: .leading, spacing: 6) {
            row(mount: mount)
            SessionRequests(task: task, store: store)
            if let mount, store.sessionInputs.expanded == mount {
                SessionInputControl(editor: store.sessionInputs.editor(mount), accepting: task.acceptsSessionInput,
                                    visible: true, state: task.state,
                                    current: { store.sessionInputs.expanded == mount && store.inputMount(task) == mount })
                    .id(mount)
                    .transition(VaporMotion.inlineReveal(reduceMotion: reduceMotion))
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
            }
        }
    }

    private func row(mount: SessionApprovalMount?) -> some View {
        let handleSlotAction = SessionActions.slotHandler(for: task, store: store)
        let segments = metaSegments(hostName: hostName, modelLabel: modelLabel, status: display.status)
        let expanded = mount != nil && store.sessionInputs.expanded == mount
        let request = expanded && task.needsYou
        let meta = request || display.latestTurn != nil || display.showingPreview ? (display.status ?? segments.line) : segments.line
        let reportsLanding = TaskPresentation.landingStatus(task) != nil
        let since = (task.needsYou ? task.attention?.sinceSecs : nil) ?? task.updatedAtSecs

        return HStack(spacing: 0) {
            Button {
                if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
                    guard canFocus else { return }
                    Task { await store.focusTask(task) }
                } else {
                    // spec[impl session.menu-bar.opens-app]
                    store.openMainWindow(pane: .sessions, selecting: task.hostIdentity)
                }
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    VaporSessionSlot(.sessionRowLeadingVisual, task: task) {
                        AnimatedSessionMark(kind: .session(mark))
                            .frame(width: 14, height: 15, alignment: .center)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            VaporSessionSlot(.sessionRowTitle, task: task) {
                                Text(verbatim: display.title)
                                    .font(VaporFont.regular(12))
                                    .foregroundStyle(VaporTheme.ink)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .privacySensitive()
                            }
                            if let label = display.progress {
                                Text(verbatim: label)
                                    .font(VaporFont.regular(10.5))
                                    .foregroundStyle(VaporTheme.inkMuted)
                                    .lineLimit(1)
                                    .layoutPriority(1)
                            }
                        }
                        HStack(spacing: 5) {
                            VaporProviderIcon(
                                provider: task.provider,
                                size: 10,
                                tint: VaporTheme.providerColor(task.provider)
                            )
                            VaporSessionSlot(.sessionRowMeta, task: task) {
                                if reportsLanding {
                                    LandingMetaLine(segments: segments, isStuck: mark == .failed)
                                } else {
                                    Text(verbatim: meta)
                                        .font(VaporFont.regular(10.5))
                                        .foregroundStyle(
                                            mark == .needsYou ? VaporTheme.ink.opacity(0.86) : VaporTheme.inkMuted
                                        )
                                        .lineLimit(request ? nil : 1)
                                        .fixedSize(horizontal: false, vertical: request)
                                        .multilineTextAlignment(.leading)
                                        .truncationMode(.tail)
                                        .modifier(SummaryShimmer(active: display.showingPreview))
                                        .privacySensitive()
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VaporSessionSlot(.sessionRowBadges, task: task)
                    VaporSessionSlot(.sessionRowTrailingActions, task: task, onAction: handleSlotAction)
                    if !isHovering {
                        LiveClock(store: store) { now in
                            Text(VaporTheme.relativeTime(since: since, nowSecs: now))
                                .font(VaporFont.regular(10.5))
                                .monospacedDigit()
                                .foregroundStyle(mark == .needsYou ? VaporTheme.warn : VaporTheme.inkSubtle)
                        }
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, 8)
                .padding(.vertical, 5.5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(helpText)
            .accessibilityIdentifier("vapor.task.\(task.id)")
            .accessibilityLabel(accessibilityText(display, meta: meta))
            .accessibilityAction(named: Text(verbatim: dismissHelp)) { performRowAction() }

            // spec[impl ui.button.effect] Reserve room for the action so it
            // never obscures the title or an approval request.
            if isHovering {
                Button(dismissHelp, action: performRowAction)
                    .buttonStyle(VaporActionButtonStyle(
                        variant: TaskRowControl.control(for: task) == nil ? .secondary : .destructive,
                        compact: true))
                    .fixedSize()
                    .help(dismissHelp)
                    .padding(.trailing, 6)
                    .accessibilityHidden(true)
            }
            if let mount, task.acceptsSessionInput || store.sessionInputs.hasReceipts(mount) {
                let open = store.sessionInputs.expanded == mount
                let action = !task.acceptsSessionInput ? "Replies…" : task.state == .working ? "Queue…" : "Reply…"
                Button(open ? "Hide" : action) {
                    guard store.inputMount(task) == mount else { return }
                    withAnimation(VaporMotion.animation(VaporMotion.reveal, reduceMotion: reduceMotion)) {
                        store.sessionInputs.expanded = open ? nil : mount
                    }
                }
                .buttonStyle(VaporActionButtonStyle(compact: true))
                .fixedSize()
                .accessibilityLabel(open ? "Hide reply" : action + " " + display.title)
                .accessibilityIdentifier("vapor.session.input.expand")
                .padding(.trailing, 6)
            }
        }
        .background(rowBackground)
        .flashOnChange(of: TaskPresentation.changeSignal(for: task), key: store.pendingDispatches.rowKey(for: task), tint: mark == .needsYou ? VaporTheme.warn : VaporTheme.accent)
        .onHover { hovering in
            isHovering = hovering
        }
        .onChange(of: TaskRowControl.control(for: task)) { _, _ in controlChangedAt = Date() }
        .vaporContextMenu(id: "task.\(task.hostIdentity)", coordinator: overlayCoordinator) {
            var items: [VaporMenuItem] = []
            if canFocus {
                items.append(
                    VaporMenuItem(
                        id: "focus.\(task.id)",
                        title: "Open in Rex",
                        detail: VaporShortcut.optionClick,
                        glyph: .external,
                        action: { Task { await store.focusTask(task) } }
                    )
                )
            }
            if !task.prompt.isEmpty {
                let copy = VaporActionLabel(.copy, at: .distinguishNeighbors, target: "prompt")
                items.append(
                    VaporMenuItem(
                        id: "copy.\(task.id)",
                        title: copy.name,
                        glyph: copy.glyph,
                        action: { handleSlotAction("session.copy_prompt") }
                    )
                )
            }
            if !store.marks.isArchived(task) {
                let archive = VaporActionLabel(.archive, at: .distinguishNeighbors)
                items.append(
                    VaporMenuItem(
                        id: "archive.\(task.id)",
                        title: archive.name,
                        glyph: archive.glyph,
                        isDividerBefore: true,
                        action: { store.archive(task) }
                    )
                )
            }
            return VaporSessionMenu.items(node: slots.node(.sessionRowContextMenu, task: task), defaults: items,
                                          hasPrompt: !task.prompt.isEmpty, onAction: handleSlotAction)
        }
    }

    private func metaSegments(hostName: String?, modelLabel: String?, status: String?) -> TaskPresentation.MetaSegments {
        var segments = TaskPresentation.metaSegments(task: task, modelLabel: modelLabel)
        segments.status = status ?? ""
        segments.place = [hostName, segments.place]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        return segments
    }

    @ViewBuilder
    private var rowBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        if mark == .needsYou {
            shape
                .fill(VaporTheme.warn.opacity(isHovering ? 0.17 : 0.11))
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(VaporTheme.warn)
                        .frame(width: 2)
                }
                .clipShape(shape)
        } else {
            shape.fill(isHovering ? VaporTheme.rowHover : Color.clear)
        }
    }

    private var dismissHelp: String {
        switch TaskRowControl.control(for: task) {
        case .stop: return VaporAction.stop.style.label
        case .close: return "Close in Rex"
        case nil: return VaporAction.archive.style.label
        }
    }

    private func performRowAction() {
        guard TaskRowControl.acceptsClick(controlChangedAt: controlChangedAt) else { return }
        switch TaskRowControl.control(for: task) {
        case .stop: Task { await store.stopTask(task) }
        case .close: Task { await store.closeTask(task) }
        case nil: store.archive(task)
        }
    }

    private var helpText: String {
        var lines: [String] = []
        if let attention = task.attention, task.needsYou {
            lines.append("\(attention.kind.label): \(attention.message)")
        }
        let prompt = task.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prompt.isEmpty {
            lines.append(String(prompt.prefix(400)))
        }
        lines.append(task.cwd)
        lines.append(canFocus ? "Click to open in Vapor. Option-click to open in Rex" : "Click to open in Vapor")
        return lines.joined(separator: "\n")
    }

    private func accessibilityText(_ display: SessionDisplay, meta: String) -> String {
        let state: String = switch mark {
        case .needsYou: "Needs you"
        case .launching: "Launching"
        case .working: display.activity ?? "Working"
        case .ready: "Ready"
        case .done: "Finished"
        case .failed: "Failed"
        }
        let progress = display.showingPreview && display.activity == nil ? ", Summarizing" : ""
        return "\(display.title), \(state)\(progress), \(meta). Opens in Vapor"
    }
}

/// The second line of a row whose pull request is landing. The landing is what the row is
/// for, so it keeps its width: the place gives way first, then the model, then the landing.
private struct LandingMetaLine: View {
    let segments: TaskPresentation.MetaSegments
    let isStuck: Bool

    var body: some View {
        let leads = segments.leads
        ViewThatFits(in: .horizontal) {
            ForEach(leads, id: \.self) { lead in
                line(lead).fixedSize()
            }
            // Nothing shorter is left to give, so the landing itself ends in an ellipsis.
            line(leads.last ?? "")
        }
    }

    private func line(_ lead: String) -> some View {
        (Text(lead).foregroundColor(VaporTheme.inkMuted)
            + Text(segments.status).foregroundColor(isStuck ? VaporTheme.err : VaporTheme.inkMuted))
            .font(VaporFont.regular(10.5))
            .lineLimit(1)
            .truncationMode(.tail)
            .contentTransition(.opacity)
    }
}
