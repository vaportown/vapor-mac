// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

public enum SessionArchiveAction: String, Codable, Sendable { case archive, stop }
public enum SessionArchiveOutcome: String, Codable, Sendable { case working, closed, stopRequested = "stop_requested" }

extension SessionIdentity {
    /// Wrapper IDs can survive a change of native conversation. The whole
    /// facet must match, including the bytes of its opaque identifiers.
    package struct Native: Hashable, Sendable {
        private let facet: JSONValue?
        // Keep the full facet and compare opaque IDs by their exact bytes.
        // A binding can be checked several times while a row is visible.
        private let id: Data?
        private let account: Data?

        package init(_ task: TaskRecord) {
            facet = task.facets["vapor.native_session"]
            id = facet?["id"]?.stringValue.map { Data($0.utf8) }
            account = facet?["account_id"]?.stringValue.map { Data($0.utf8) }
        }
    }
}

public extension TaskRecord {
    /// The host may update state while a sheet is open, or another session may take its place.
    func hasSameArchiveBinding(as other: TaskRecord) -> Bool {
        hostIdentity == other.hostIdentity && createdAtSecs == other.createdAtSecs &&
        SessionIdentity.same(sessionId, other.sessionId) && pid == other.pid && SessionIdentity.same(rexSession, other.rexSession) &&
        SessionIdentity.same(rexWindow, other.rexWindow) && SessionIdentity.same(rexBlock, other.rexBlock)
    }
}

struct SessionArchiveReply: Decodable { let outcome: SessionArchiveOutcome }

struct SessionArchiveRequest: Encodable {
    let action: SessionArchiveAction
    let hostId: String
    let sessionId: String?
    let pid: UInt32?
    let createdAt: UInt64
    let updatedAt: UInt64
    let rexSession: String
    let rexWindow: String?
    let rexBlock: String?

    private enum CodingKeys: String, CodingKey {
        case action, pid
        case hostId = "host_id", sessionId = "session_id"
        case createdAt = "created_at_secs", updatedAt = "updated_at_secs"
        case rexSession = "rex_session", rexWindow = "rex_window", rexBlock = "rex_block"
    }

    init(_ task: TaskRecord, action: SessionArchiveAction, host: String) {
        self.action = action
        hostId = host
        sessionId = task.sessionId
        pid = task.pid
        createdAt = task.createdAtSecs
        updatedAt = task.updatedAtSecs
        rexSession = task.rexSession
        rexWindow = task.rexWindow
        rexBlock = task.rexBlock
    }
}
