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
    /// Rows moving between Needs you, Working and Ready fly to their new place.
    @Namespace private var rowSpace

    /// spec[impl session.archive.still-notifies]
    /// Archived sessions leave the list unless they are waiting on the person.
    private var visibleTasks: [TaskRecord] {
        store.state.filteredTasks.filter { !store.marks.isArchived($0) || $0.needsYou }
    }

    /// Rows name their Mac only when there is more than one to tell apart.
    private var showHostBadges: Bool {
        store.state.hosts.count > 1 && store.state.selectedHostId == nil
    }

    var body: some View {
        let groups = VaporAppCoreBridge.shared.sessionGroups(visibleTasks, query: "", width: 360)
        let pending = store.visiblePendingDispatches
        let rows = sections.map { section in
            (section, SessionListItem.items(section: section, tasks: groups.tasks(in: section),
                                            pending: pending, ledger: store.pendingDispatches))
        }.filter { !$0.1.isEmpty }

        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows, id: \.0) { row in
                sectionView(row.0, items: row.1)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Every arrival, departure, reorder and state change animates on one spring,
        // whether it came from ⌘↩, the daemon's reply, an event or a refresh.
        .animation(SessionListMotion.spring, value: rows.flatMap { $0.1.map(\.motionSignature) })
        .animation(SessionListMotion.spring, value: showsAllRecent)
    }

    @ViewBuilder
    private func sectionView(_ section: TaskSection, items: [SessionListItem]) -> some View {
        let folds = section == .done && items.count > TaskPresentation.recentLimit
        let shown = folds && !showsAllRecent ? Array(items.prefix(TaskPresentation.recentLimit)) : items

        VaporSectionHeader(
            TaskPresentation.header(for: section, count: items.count - items.filter(\.isFailedDispatch).count),
            dotColor: section == .needsYou ? VaporTheme.warn : nil
        ) {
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
        .accessibilityIdentifier("vapor.tasks.section.\(section.rawValue)")

        VStack(spacing: 1) {
            ForEach(shown) { item in
                Group {
                    switch item {
                    case .queued(let pending):
                        QueuedDispatchRow(pending: pending, store: store,
                                          onSelect: { store.openMainWindow(selecting: pending.id) })
                    case .task(let task, _):
                        TaskRowView(task: task, store: store, showHostBadge: showHostBadges, overlayCoordinator: overlayCoordinator)
                    }
                }
                // The queued row and the session it becomes share this identity: the
                // content crossfades in place while the row itself stays put.
                .transition(.opacity)
                .matchedGeometryEffect(id: item.id, in: rowSpace)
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
private struct TaskRowView: View {
    let task: TaskRecord
    let store: PoolStore
    let showHostBadge: Bool
    let overlayCoordinator: VaporOverlayCoordinator
    @State private var isHovering = false
    @State private var controlChangedAt: Date?

    @Environment(\.vaporSessionSlotProjection) private var slots

    private func handleSlotAction(_ id: String) {
        SessionActions.handleSlotAction(id, task: task, store: store)
    }

    private var mark: TaskMark { TaskPresentation.mark(for: task) }

    /// A session started outside Rex has no pane the daemon can bring forward.
    private var canFocus: Bool {
        !task.rexSession.isEmpty || !(task.rexBlock ?? "").isEmpty
    }

    var body: some View {
        let model = TaskModelResolver.resolve(
            task: task,
            leases: store.state.leases,
            accounts: store.state.accounts
        )
        // With more than one Mac in view, the line opens with the Mac the session runs on.
        let hostName = showHostBadge ? store.state.hostName(for: task.hostId) : nil
        let segments = metaSegments(hostName: hostName, modelLabel: model.shortLabel)
        let meta = segments.line
        let reportsLanding = TaskPresentation.landingStatus(task) != nil
        let since = (task.needsYou ? task.attention?.sinceSecs : nil) ?? task.updatedAtSecs

        ZStack(alignment: .trailing) {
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
                        VaporSessionSlot(.sessionRowTitle, task: task) {
                            Text(store.marks.title(for: task))
                                .font(VaporFont.regular(12))
                                .foregroundStyle(VaporTheme.ink)
                                .lineLimit(1)
                                .truncationMode(.tail)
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
                                    Text(meta)
                                        .font(VaporFont.regular(10.5))
                                        .foregroundStyle(
                                            mark == .needsYou ? VaporTheme.ink.opacity(0.86) : VaporTheme.inkMuted
                                        )
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .contentTransition(.opacity)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VaporSessionSlot(.sessionRowBadges, task: task)
                    VaporSessionSlot(.sessionRowTrailingActions, task: task, onAction: handleSlotAction)
                    LiveClock(store: store) { now in
                        Text(VaporTheme.relativeTime(since: since, nowSecs: now))
                            .font(VaporFont.regular(10.5))
                            .monospacedDigit()
                            .foregroundStyle(mark == .needsYou ? VaporTheme.warn : VaporTheme.inkSubtle)
                            .opacity(isHovering ? 0 : 1)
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
            .accessibilityLabel(accessibilityText(meta: meta))

            // Sibling of the row button (never nested inside it), revealed on hover. A working
            // session offers Stop instead: it is never closed out from under itself.
            Button {
                guard TaskRowControl.acceptsClick(controlChangedAt: controlChangedAt) else { return }
                switch TaskRowControl.control(for: task) {
                case .stop: Task { await store.stopTask(task) }
                case .close: Task { await store.closeTask(task) }
                case nil: store.archive(task)
                }
            } label: {
                VaporGlyphIcon(glyph: hoverGlyph, size: 12)
                    .foregroundStyle(VaporTheme.inkMuted)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(VaporTheme.fieldBg)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(dismissHelp)
            .accessibilityLabel("\(dismissHelp): \(store.marks.title(for: task))")
            .padding(.trailing, 6)
            .opacity(isHovering ? 1 : 0)
            .allowsHitTesting(isHovering)
        }
        .background(rowBackground)
        .flashOnChange(of: TaskPresentation.changeSignal(for: task), key: store.pendingDispatches.rowKey(for: task), tint: mark == .needsYou ? VaporTheme.warn : VaporTheme.accent)
        .onHover { hovering in
            isHovering = hovering
        }
        .onChange(of: TaskRowControl.control(for: task)) { _, _ in controlChangedAt = Date() }
        .vaporContextMenu(id: "task.\(task.id)", coordinator: overlayCoordinator) {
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
            items.append(
                VaporMenuItem(
                    id: "rename.\(task.id)",
                    title: "Rename…",
                    glyph: .edit,
                    action: {
                        store.pendingRename = task.hostIdentity
                        store.openMainWindow(pane: .sessions, selecting: task.hostIdentity)
                    }
                )
            )
            if !task.prompt.isEmpty {
                items.append(
                    VaporMenuItem(
                        id: "copy.\(task.id)",
                        title: "Copy Prompt",
                        glyph: .copy,
                        action: {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(task.prompt, forType: .string)
                        }
                    )
                )
            }
            if !store.marks.isArchived(task) {
                items.append(
                    VaporMenuItem(
                        id: "archive.\(task.id)",
                        title: "Archive",
                        glyph: .archive,
                        isDividerBefore: true,
                        action: { store.archive(task) }
                    )
                )
            }
            return VaporSessionMenu.items(node: slots.node(.sessionRowContextMenu, task: task), defaults: items,
                                          hasPrompt: !task.prompt.isEmpty, onAction: handleSlotAction)
        }
    }

    private func metaSegments(hostName: String?, modelLabel: String?) -> TaskPresentation.MetaSegments {
        var segments = TaskPresentation.metaSegments(task: task, modelLabel: modelLabel)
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
        case .stop: return "Stop"
        case .close: return "Close in Rex"
        case nil: return "Archive"
        }
    }

    private var hoverGlyph: VaporGlyph {
        switch TaskRowControl.control(for: task) {
        case .stop: return .stop
        case .close: return .close
        case nil: return .archive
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

    private func accessibilityText(meta: String) -> String {
        let state: String = switch mark {
        case .needsYou: "Needs you"
        case .launching: "Launching"
        case .working: "Working"
        case .ready: "Ready"
        case .done: "Finished"
        case .failed: "Failed"
        }
        return "\(store.marks.title(for: task)), \(state), \(meta). Opens in Vapor"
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
