// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import Observation
import VaporMacCore

/// A phone can read either its paired workspace or one Mac, even with no Mac selected.
/// Keep their editors separate when both have the same project and thread IDs.
/// spec[impl writing.body.exact] spec[impl compose.send.observed-revision]
@MainActor @Observable public final class CompanionForumDrafts {
    public private(set) var selection = CompanionForumSelection()
    public private(set) var replica = ForumDrafts()
    public private(set) var opening = Opening()
    public private(set) var host: ForumDrafts? = ForumDrafts()
    @ObservationIgnored private var suspended: (id: String, drafts: ForumDrafts)?

    public init() {}

    public func observe(_ state: PoolState, previousSelection: String?) {
        var next = selection
        next.observe(state)
        if next.visit != selection.visit {
            if state.subscriptionRequired || !SessionIdentity.same(previousSelection, state.selectedHostId) {
                replica = ForumDrafts()
                opening = Opening()
                if state.subscriptionRequired || !SessionIdentity.same(suspended?.id, state.selectedHostId) {
                    suspended = nil
                }
            } else if let id = selection.remoteHost, let host, host.hasEdits {
                suspended = (id, host)
            }
            host = suspended == nil ? ForumDrafts() : nil
            selection = next
        }
        // Two ambiguous lists can have the same visit. Removal or duplicate
        // IDs break continuity even if a later list includes the original ID.
        if let id = suspended?.id {
            var matches = state.hosts.lazy.filter { SessionIdentity.same($0.hostId, id) }.makeIterator()
            if matches.next() == nil || matches.next() != nil {
                suspended = nil
                host = ForumDrafts()
            }
        }
    }

    /// A cached read can display the thread. Wait for the Mac before restoring its composer.
    public func confirm(host id: String) {
        guard let suspended, SessionIdentity.same(id, suspended.id),
              SessionIdentity.same(id, selection.remoteHost) else { return }
        host = suspended.drafts
        self.suspended = nil
    }

    /// A device save can complete while the Mac list changes. Acknowledge
    /// the submitted revision only while its editor belongs to this pairing.
    public func retains(_ editor: ForumDrafts) -> Bool {
        editor === replica || editor === host || editor === suspended?.drafts
    }

    public func clear() {
        suspended = nil
        host = ForumDrafts()
        replica = ForumDrafts()
        opening = Opening()
    }

    public func invalidate() {
        selection.invalidate()
        clear()
    }

    @MainActor @Observable public final class Opening {
        public var showing = false
        public var title = "" { didSet { if creating { edited = true } } }
        public var body = "" { didSet { if creating { edited = true } } }
        public private(set) var creating = false
        private var edited = false

        public var canSubmit: Bool {
            !creating && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        public func submit(_ save: @MainActor (String, String) async throws -> Void) async throws {
            guard showing, canSubmit else { return }
            creating = true
            edited = false
            defer { creating = false }
            try await save(title, body)
            guard !edited else { return }
            showing = false
            title = ""
            body = ""
        }
    }
}
