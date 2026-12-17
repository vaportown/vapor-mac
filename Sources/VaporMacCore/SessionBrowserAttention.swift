// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Session lists carry an action and a digest of the request. The page and
/// the agent's instructions stay in the local Browser window.
// spec[impl notification.browser.private]
public struct SessionBrowserAttention: Equatable, Sendable {
    public let kind: String
    public let count: Int
    public let requestId: String
    public let primary: Bool
    public let shared: Bool

    public init?(facet: JSONValue) {
        guard let fields = facet.objectValue,
              let kind = fields["kind"]?.stringValue, kind == "handoff" || kind == "pick",
              let count = fields["count"]?.intValue, (1...64).contains(count),
              let request = fields["request_id"]?.stringValue,
              request.isBrowserRequestID,
              let primary = fields["primary"]?.boolValue,
              let shared = fields["shared"]?.boolValue, !shared || kind == "handoff"
        else { return nil }
        self.kind = kind
        self.count = Int(count)
        self.requestId = request
        self.primary = primary
        self.shared = shared
    }

    public func matches(_ tab: SessionBrowserTab) -> Bool {
        tab.requestId == requestId && tab.requestKind == kind
    }
}

public extension TaskRecord {
    var browserNeed: SessionBrowserAttention? {
        guard needsYou else { return nil }
        return facets["vapor.browser"].flatMap(SessionBrowserAttention.init(facet:))
    }
}

/// A pin names a request on the selected row. It grants no access to the
/// page. Opening it still needs the paired Mac's challenge and presence proof.
// spec[ref view.browser.pin]
public struct PhoneBrowserPin: Hashable, Sendable {
    package let subject: FieldSubject
    public let requestID: String
    private let visit: UUID

    public init?(_ selected: TaskRecord, current: TaskRecord, visit: UUID) {
        guard let need = selected.browserNeed, need.shared, need.primary, selected.attention?.kind == .question,
              let live = current.browserNeed, live.shared, live.primary, current.attention?.kind == .question,
              live.requestId == need.requestId, let host = selected.hostId, !host.isEmpty, host != "*",
              !selected.id.isEmpty, selected.project != "*", !selected.project.isEmpty,
              selected.hasSameArchiveBinding(as: current), selected.provider == current.provider,
              SessionIdentity.same(selected.accountId, current.accountId),
              SessionIdentity.Native(selected) == SessionIdentity.Native(current),
              SessionIdentity.same(selected.project, current.project), SessionIdentity.same(selected.cwd, current.cwd)
        else { return nil }
        subject = FieldSubject(kind: .session, id: selected.id, host: host, project: selected.project)
        requestID = need.requestId
        self.visit = visit
    }
}
