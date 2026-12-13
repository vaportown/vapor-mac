// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The app acknowledges a staged selection only after writing its UUID and text
/// together to the paired draft. No durable step depends on an open view.
@MainActor public enum PromptShareTransfer {
    public static func next(in inbox: PromptShareInbox, draft: CurrentPromptDraft) throws -> UUID? {
        guard let scope = draft.shareDestination else { throw PromptShareInbox.InboxError.unavailable }
        if let previous = draft.appliedShareID {
            if try inbox.isClaimed(previous, for: scope) { return previous }
            // A preceding process removed the staging file after saving the draft.
            draft.acknowledgeSharedText(id: previous)
        }
        return try inbox.next(for: scope)
    }

    /// A Shortcut can put a different item first before the review refreshes.
    public static func discard(_ id: UUID, from inbox: PromptShareInbox, draft: CurrentPromptDraft) throws {
        guard let scope = draft.shareDestination else { throw PromptShareInbox.InboxError.unavailable }
        guard draft.appliedShareID == nil, try inbox.next(for: scope) == id else { return }
        try inbox.discard(id, for: scope)
    }

    public static func append(_ id: UUID, from inbox: PromptShareInbox, to draft: CurrentPromptDraft) throws {
        guard let scope = draft.shareDestination else { throw PromptShareInbox.InboxError.unavailable }
        let item = try inbox.claim(id, for: scope)
        guard draft.appendSharedItem(item.body, capture: item.capture, id: item.id) else { throw PromptShareInbox.InboxError.unavailable }
        try inbox.finish(item.id, for: scope)
        draft.acknowledgeSharedText(id: item.id)
    }
}
