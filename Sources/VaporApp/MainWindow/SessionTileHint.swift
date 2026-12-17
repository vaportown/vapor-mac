// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Only a hovered tile mounts an anchor. A quick pass across the map should
/// neither cover the next tile nor launch a chapter read.
struct SessionTileHint: View {
    let store: PoolStore
    let model: MainWindowModel
    let target: GridMenu.Target
    let overlay: VaporOverlayCoordinator
    @State private var visible = false

    var body: some View {
        Color.clear
            .task {
                do { try await Task.sleep(for: .milliseconds(550)) } catch { return }
                visible = true
            }
            .vaporHoverCard(id: "grid.peek." + target.task.hostIdentity, coordinator: overlay, isPresented: visible) {
                SessionTilePreview(store: store, model: model, target: target)
            }
            .allowsHitTesting(false)
    }
}

/// The root overlay can outlive the row. Look up the current record and
/// observe the same summary permissions and revocations as the grid.
struct SessionTilePreview: View {
    let store: PoolStore
    let model: MainWindowModel
    let target: GridMenu.Target

    var body: some View {
        if let task = model.drawn(store).first(where: { $0.hostIdentity == target.task.hostIdentity }),
           target.sameSession(as: .init(task: task)), !store.pendingDispatches.hides(task) {
            let display = store.display(task)
            let state = display.progress ?? SessionMarkView.spokenState(TaskPresentation.mark(for: task))
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if !task.project.isEmpty {
                        VaporProjectChip(name: task.project, slot: store.marks.slot(for: task.project), maxWidth: 112)
                    }
                    Text(verbatim: state).lineLimit(1)
                    Spacer(minLength: 0)
                    LiveClock(store: store) { now in
                        Text(VaporTheme.relativeTime(since: task.updatedAtSecs, nowSecs: now)).fixedSize()
                    }
                }
                .font(VaporFont.regular(10.5)).foregroundStyle(VaporTheme.inkMuted)
                if let topic = model.sessionMap.subject(for: task, store: store, model: model) {
                    Text("Topic · \(topic.name)").font(VaporFont.regular(10.5)).foregroundStyle(VaporTheme.inkMuted)
                }
                VaporMarkdownPreview(display.titleSource, size: 12, role: .heading)
                    .foregroundStyle(VaporTheme.ink).lineLimit(4)
                if let line = display.status, !line.isEmpty, line != state {
                    display.rowText(line, task: task, ink: VaporTheme.ink)
                        .foregroundStyle(VaporTheme.ink).lineLimit(4)
                }
                if let note = display.supplement { SessionSummaryNote(note: note, lines: 3) }
            }
            .privacySensitive()
            .frame(width: 260, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 9).fill(VaporTheme.fieldBg))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(VaporTheme.rule, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.2), radius: 9, y: 3)
            .allowsHitTesting(false)
        }
    }
}
