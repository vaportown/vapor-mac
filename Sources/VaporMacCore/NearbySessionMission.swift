// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A nearby phone can propose an action for a selected running wrapper.
/// The kept Mission ID, revision, local command and request ID stay on Mac.
// spec[impl mission.keep.no-copy] spec[impl mission.domain.prompt-into]
package enum NearbySessionMission {
    package enum Action: String, Codable, Sendable { case keep, prompt }
    package enum State: String, Codable, Sendable {
        case kept, queued, waiting, started, stopped, changed, declined, unconfirmed
    }

    package static func eligible(_ row: TaskRecord) -> Bool {
        guard let host = row.hostId, !host.isEmpty, let wrapper = row.sessionId, !wrapper.isEmpty,
              !row.id.isEmpty, row.createdAtSecs > 0, let pid = row.pid, pid > 0,
              row.state.isActive, row.state != .launching, row.facets["vapor.mission"] == nil else { return false }
        return true
    }

    /// Both sides derive this digest locally. A host, login, project, wrapper
    /// or process change means the same code no longer finds a matching peer.
    package static func binding(_ row: TaskRecord, owner: String) throws -> Data {
        guard eligible(row), !owner.isEmpty, owner.utf8.count <= 256,
              let pid = row.pid else { throw VaporClientError.invalidResponse }
        let fields: [String?] = ["session.mission.v1", owner, row.hostId, row.id, row.sessionId,
                                 String(row.createdAtSecs), String(pid), row.accountId, row.provider.rawValue,
                                 row.cwd, row.project]
        return Data(TelemetryHash.sha256(Array(try MissionWire.encode(fields))))
    }

    // Independent of the command ID. The Mac holds the immutable subject
    // and revision for this one invitation until the person decides.
    package struct Offer: Codable, Equatable, Sendable {
        let request: UUID
        let invitation: UUID
        package let action: Action

        package init(first: Data, action: Action) throws {
            request = try decode(UUID.self, first, limit: 64)
            invitation = UUID()
            self.action = action
        }

        package static func read(_ data: Data, request: UUID) throws -> Self {
            let offer = try decode(Self.self, data, limit: 256)
            guard offer.request == request else { throw VaporClientError.invalidResponse }
            return offer
        }

        package func propose(_ text: String?) throws -> Proposal {
            try Proposal(offer: self, text: text)
        }

        package func proposal(_ data: Data) throws -> Proposal {
            let proposal = try decode(Proposal.self, data, limit: 32_768)
            guard self == proposal.offer, proposal.valid else { throw VaporClientError.invalidResponse }
            return proposal
        }
    }

    package struct Proposal: Codable, Sendable {
        package let offer: Offer
        package let text: String?

        fileprivate init(offer: Offer, text: String?) throws {
            self.offer = offer
            self.text = text
            guard valid else { throw VaporClientError.invalidResponse }
        }

        fileprivate var valid: Bool {
            switch (offer.action, text) {
            case (.keep, nil): return true
            case (.prompt, .some(let prompt)): return reviewablePrompt(prompt)
            default: return false
            }
        }

        private struct Reply: Codable {
            let invitation: UUID
            let state: State
        }

        // The encrypted transport additionally authenticates the full
        // request bytes, including the exact text, against this reply.
        package func reply(_ state: State) throws -> Data {
            try MissionWire.encode(Reply(invitation: offer.invitation, state: state))
        }

        package func receipt(_ data: Data) throws -> State {
            let reply = try decode(Reply.self, data, limit: 256)
            guard reply.invitation == offer.invitation else { throw VaporClientError.invalidResponse }
            switch (offer.action, reply.state) {
            case (_, .declined), (_, .changed), (_, .unconfirmed), (.keep, .kept),
                 (.prompt, .queued), (.prompt, .started), (.prompt, .stopped), (.prompt, .waiting): return reply.state
            default: throw VaporClientError.invalidResponse
            }
        }
    }

    /// Do not let a remote sender reorder or hide text on the approval screen.
    /// Keep normal scripts, tabs, line breaks and composed emoji intact.
    package static func reviewablePrompt(_ text: String) -> Bool {
        MissionEdit.text(text, limit: 8192, multiline: true) && validPrompt(text)
    }

    /// Keep the exact same command envelope budget as the local editor.
    package static func validPrompt(_ text: String) -> Bool {
        guard text.utf8.count <= 8192, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !text.utf8.contains(0) else { return false }
        let args = ["child": ["name": "work-" + String(repeating: "0", count: 32)], "prompt": ["text": text]]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return ((try? encoder.encode(args).count) ?? Int.max) <= 16_384
    }

    private static func decode<T: Codable>(_ type: T.Type, _ data: Data, limit: Int) throws -> T {
        guard data.count <= limit else { throw VaporClientError.invalidResponse }
        let value = try MissionWire.decode(type, from: data)
        guard try MissionWire.encode(value) == data else { throw VaporClientError.invalidResponse }
        return value
    }
}
