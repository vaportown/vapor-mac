// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

// Presentation only. A press must still pass the live selection, grant and prompt checks.
enum SessionDetailActions {
    case readOnly
    case copy(hasPrompt: Bool)
    case openAndCopy(hasPrompt: Bool)

    init?(slot: VaporSlotId, task: VaporTask?, hasHandler: Bool) {
        if slot == .sessionDetailHeaderVisual { self = .readOnly; return }
        guard slot == .sessionDetailBodyCards || slot == .sessionDetailFooter ||
            slot == .sessionDetailAttentionCard else { return nil }
        self = .readOnly
        #if os(macOS)
        if hasHandler, let task { self = .openAndCopy(hasPrompt: !task.prompt.isEmpty) }
        #endif
    }

    func unavailableReason(for id: String) -> String? {
        switch (self, id) {
        case (.openAndCopy, "session.open"): nil
        case (.copy(let hasPrompt), "session.copy_prompt"), (.openAndCopy(let hasPrompt), "session.copy_prompt"):
            hasPrompt ? nil : "No prompt to copy"
        default: "Unavailable here"
        }
    }
}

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
        if slot == .sessionDetailBodyCards || slot == .sessionDetailFooter {
            detailActions = .copy(hasPrompt: !task.prompt.isEmpty)
        }
    }
}
