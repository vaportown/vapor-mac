// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

public extension VaporSessionSlot where Content == EmptyView {
    // A phone can copy only the request shown in the selected conversation.
    // Recheck its binding and exact bytes at the tap, including a same-ID reattach.
    init(_ slot: VaporSlotId, task: VaporTask,
         currentSession: @escaping @MainActor () -> (PoolState, CompanionSessionSelection)?,
         copyPrompt: @escaping @MainActor (String) -> Void) {
        self.init(slot, task: task, onAction: { id in
            guard slot == .sessionDetailBodyCards || slot == .sessionDetailFooter,
                  id == "session.copy_prompt", let (pool, selection) = currentSession(),
                  !pool.subscriptionRequired, selection.reader == nil,
                  let row = VaporSessionSlotProjection.actionTarget(task, in: pool.filteredTasks,
                                                                   selectedHost: pool.selectedHostId),
                  selection.detail?.matches(row) == true, !row.prompt.isEmpty,
                  SessionIdentity.same(row.prompt, task.prompt) else { return }
            copyPrompt(row.prompt)
        })
    }
}
