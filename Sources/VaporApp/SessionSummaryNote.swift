// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// This history belongs to the visible row. A new connection gets a fresh
/// observer even when it reuses a host name and a session identifier.
// spec[impl session.activity.tools-summarized] spec[impl session.activity.no-arguments]
struct RecentSessionTools<Content: View>: View {
    let sample: PublicSessionActivity.Sample?
    @ViewBuilder let content: ([String]) -> Content
    @State private var tools = PublicSessionActivity()

    var body: some View {
        content(tools.recentTools(for: sample))
            .onChange(of: sample, initial: true) { _, next in tools.observe(next) }
    }
}

extension PoolStore {
    func liveToolSample(_ task: TaskRecord, display: SessionDisplay, visible: Bool) -> PublicSessionActivity.Sample? {
        PublicSessionActivity.Sample(task, current: visible && liveActivity(task, display: display))
    }

    private func liveActivity(_ task: TaskRecord, display: SessionDisplay) -> Bool {
        sessionsCurrent && display.activity == task.headline
            && (!connectionMode.isCloudRelay || accountPresentation.uniqueHost(task.hostId)?.online == true)
    }

    // spec[impl session.live.freshness] spec[impl session.grid.activity]
    // Only the public activity the person can read can light the title.
    // A request or a pending summary gets the row's attention instead.
    func canSweep(_ task: TaskRecord, display: SessionDisplay) -> Bool {
        task.state == .working && !task.needsYou && task.browserNeed == nil
            && !display.isSwitching && !display.showingPreview && !display.reportsLanding && !selectionNeedsSessionList
            && wakeHosts == nil && liveActivity(task, display: display)
            && sessionRequests[row: Data(task.id.utf8)].isEmpty
    }
}

/// spec[impl session.grid.activity] spec[impl markdown.rich.shared]
/// A saved reply and a generated turn share the same renderer. Landing and
/// interrupted turn reports are status labels.
struct SessionSummaryNote: View {
    let note: SessionDisplay.Supplement
    let lines: Int

    var body: some View {
        Group {
            switch note {
            case .turn(let text):
                let turn = SessionDisplay.Prose.turn(text)
                VaporMarkdownPreview(turn.source, size: 11, ink: VaporTheme.inkMuted, prefix: turn.prefix)
            case .reply(let text):
                VaporMarkdownPreview(text, size: 11, ink: VaporTheme.inkMuted, prefix: SessionDisplay.Supplement.replyPrefix)
            case .report(let text): Text(verbatim: text)
            }
        }
        .font(VaporFont.regular(10.5))
        .foregroundStyle(VaporTheme.inkMuted)
        .lineLimit(lines)
        .multilineTextAlignment(.leading)
        .privacySensitive()
    }
}
