// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import VaporMacCore

extension PoolStore {
    // spec[impl session.archive.stop-before-close]
    func archive(_ task: TaskRecord, confirmed: @escaping @MainActor () -> Void = {}) {
        let origin = connectionMode
        if task.state == .working || task.state == .launching {
            offerArchiveStop(task, origin: origin)
            return
        }
        Task {
            if await archiveAfterConfirmation(task, origin: origin) { confirmed() }
        }
    }

    // spec[impl session.archive.close-owned-pane]
    @discardableResult
    func archiveAfterConfirmation(_ task: TaskRecord, origin: RelayConnectionMode) async -> Bool {
        guard currentArchiveSelection(task, origin: origin) != nil,
              archivingSessions.insert(task.hostIdentity).inserted else { return false }
        defer { archivingSessions.remove(task.hostIdentity) }
        switch await archiveSession(task, action: .archive) {
        case .working:
            offerArchiveStop(task, origin: origin)
            return false
        case .closed:
            guard let now = currentArchiveSelection(task, origin: origin),
                  now.state != .working, now.state != .launching, now.attention == nil else { return false }
            marks.archive(now)
            return true
        case .stopRequested, nil:
            return false
        }
    }

    func currentArchiveSelection(_ task: TaskRecord, origin: RelayConnectionMode) -> TaskRecord? {
        guard connectionMode == origin,
              let now = state.tasks.first(where: { $0.hostIdentity == task.hostIdentity }),
              now.createdAtSecs == task.createdAtSecs, now.sessionId == task.sessionId,
              now.rexBlock == task.rexBlock, now.rexSession == task.rexSession,
              now.rexWindow == task.rexWindow, now.pid == task.pid else { return nil }
        return now
    }

    private func canStopArchive(_ task: TaskRecord, origin: RelayConnectionMode) -> Bool {
        guard currentArchiveSelection(task, origin: origin) != nil else {
            showNotice(VaporNotice(tone: .warning, message: "The selected session or connection changed. Select it again."))
            return false
        }
        return true
    }

    private func offerArchiveStop(_ task: TaskRecord, origin: RelayConnectionMode) {
        showNotice(VaporNotice(tone: .warning, message: "Stop this session before archiving it.",
            primaryAction: VaporNoticeAction(label: "Stop") { [weak self] in
                guard let self, self.canStopArchive(task, origin: origin) else { return }
                Task {
                    guard self.canStopArchive(task, origin: origin) else { return }
                    if await self.archiveSession(task, action: .stop) == .stopRequested {
                        self.showNotice(VaporNotice(tone: .info, message: "Stop requested. Archive the session after it stops."))
                    }
                }
            }))
    }
}
