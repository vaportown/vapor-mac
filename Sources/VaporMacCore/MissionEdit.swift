// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The helper suggests changes. Only a person can submit the opaque proposal
/// ID for the exact Mission, version and request they just reviewed.
// spec[impl mission.edit.chat] spec[impl mission.edit.proposal] spec[impl mission.edit.metered+2]
package enum MissionEdit {
    package static let maxCost: Int64 = 3_000_000
    package static let timeout = 60
    package static let promptLimit = 4096
    static let requestLimit = 32 * 1024
    package static let responseLimit = 64 * 1024

    package static func supports(_ data: Data) -> Bool {
        guard PortableViewJSON.accepts(data, unsignedIntegersOnly: true),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return false }
        return value == .object([
            "feature": .string("mission-edit-v1"), "max_prompt_bytes": .int(Int64(promptLimit)),
            "max_microfuel": .int(maxCost), "timeout_secs": .int(Int64(timeout))
        ])
    }

    static func text(_ value: String, limit: Int, multiline: Bool = false) -> Bool {
        guard (1...limit).contains(value.utf8.count), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }
        return value.unicodeScalars.allSatisfy {
            switch $0.value {
            case 9, 10: return multiline
            case 0...31, 127...159, 0x061c, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069: return false
            default: return true
            }
        }
    }

    static func token(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    package static func validPrompt(_ value: String) -> Bool {
        text(value, limit: promptLimit, multiline: true)
    }

    package struct Schedule: Equatable, Sendable {
        package let kind: MissionWakeKind
        package let next: UInt64?
        package let runs: Bool

        package init?(_ mission: VaporMission, now: UInt64) {
            let wake = mission.brief.wake
            guard mission.status != .ended, !mission.pendingWake, mission.activeRunId == nil,
                  mission.nextWorkClass == nil, mission.pendingEvent == nil, mission.brief.spareCapacity == nil,
                  mission.revision < UInt64(Int64.max), text(mission.host, limit: 256), text(mission.id, limit: 256),
                  Field.instructions.valid(mission.brief.instructions) else { return nil }
            kind = wake.kind
            switch kind {
            case .question: return nil
            case .manual, .event: next = nil
            case .at:
                guard let at = wake.atSecs, at > now, at <= UInt64(Int64.max) else { return nil }
                next = at
            case .interval:
                guard let every = wake.everySecs, every > 0, every <= UInt64(Int64.max),
                      let at = wake.nextAtSecs, at > now, at <= UInt64(Int64.max) else { return nil }
                next = at
            }
            runs = mission.status == .active && next != nil
        }

        var expected: JSONValue {
            .object(["kind": .string(kind.rawValue), "time_zone": .string("UTC"),
                     "next_at_secs": next.map { .int(Int64($0)) } ?? .null, "runs": .bool(runs)])
        }
    }

    package enum Field: String, Sendable, CaseIterable {
        case title, instructions, daily = "daily_microfuel", interval = "interval_secs"

        func current(_ mission: VaporMission) -> String? {
            switch self {
            case .title: return mission.brief.title
            case .instructions: return mission.brief.instructions
            case .daily: return mission.fundingPool == nil ? String(mission.brief.dailyMicrofuel) : nil
            case .interval:
                guard mission.brief.wake.kind == .interval, let every = mission.brief.wake.everySecs else { return nil }
                return String(every)
            }
        }

        func valid(_ value: String) -> Bool {
            switch self {
            case .title: return text(value, limit: 1024)
            case .instructions: return validPrompt(value)
            case .daily, .interval:
                guard let number = Int64(value), String(number) == value else { return false }
                return self == .daily ? (0...(1 << 52)).contains(number) : number > 0
            }
        }
    }

    package struct Change: Sendable {
        package let field: Field
        package let before, after: String

        init?(_ value: JSONValue, mission: VaporMission) {
            guard let fields = value.objectValue, fields.count == 3,
                  let name = fields["field"]?.stringValue, let field = Field(rawValue: name),
                  let before = fields["before"]?.stringValue, let after = fields["after"]?.stringValue,
                  field.valid(before), field.valid(after), SessionIdentity.same(field.current(mission), before),
                  !SessionIdentity.same(before, after) else { return nil }
            self.field = field
            self.before = before
            self.after = after
        }
    }

    package enum Failure: String, Sendable { case stale, unsure, unavailable }
    package enum Result: Sendable {
        case proposal(Review)
        case applied(revision: UInt64, cost: Int64)
        case refused(Failure, cost: Int64)
    }

    package struct Request: Encodable, Sendable {
        package let host, id: String
        package let revision: UInt64
        package let requestId: String
        let action: String
        package let prompt: String?
        let proposalId: String?
        private let reviewedCost: Int64?

        private enum CodingKeys: String, CodingKey {
            case host, id, revision, requestId, action, prompt, proposalId
        }

        package init?(mission: VaporMission, prompt: String, now: UInt64, id: UUID = UUID()) {
            guard Schedule(mission, now: now) != nil, validPrompt(prompt) else { return nil }
            host = mission.host
            self.id = mission.id
            revision = mission.revision
            requestId = id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            action = "preview"
            self.prompt = prompt
            proposalId = nil
            reviewedCost = nil
        }

        fileprivate init(accepting review: Review) {
            let preview = review.request
            host = preview.host
            id = preview.id
            revision = preview.revision
            requestId = preview.requestId
            action = "apply"
            prompt = nil
            proposalId = review.proposalId
            reviewedCost = review.cost
        }

        package func matches(_ mission: VaporMission) -> Bool {
            SessionIdentity.same(host, mission.host) && SessionIdentity.same(id, mission.id) && revision == mission.revision
        }

        package var data: Data {
            get throws {
                let encoded = try MissionWire.encode(self)
                guard encoded.count <= requestLimit else { throw VaporClientError.invalidResponse }
                return encoded
            }
        }

        package func read(_ data: Data, mission: VaporMission, now: UInt64) throws -> Result {
            let invalid = VaporClientError.invalidResponse
            guard matches(mission), PortableViewJSON.acceptsMissionEdit(data),
                  let reply = try JSONDecoder().decode(JSONValue.self, from: data).objectValue,
                  SessionIdentity.same(reply["host"]?.stringValue, host),
                  SessionIdentity.same(reply["id"]?.stringValue, id),
                  reply["revision"] == .int(Int64(revision)), reply["request_id"] == .string(requestId),
                  let kind = reply["kind"]?.stringValue, case .int(let cost) = reply["microfuel"],
                  (0...maxCost).contains(cost) else { throw invalid }
            if let refusal = Failure(rawValue: kind), reply.count == 6 {
                return .refused(refusal, cost: cost)
            }
            guard cost > 0 else { throw invalid }
            if action == "apply" {
                guard kind == "applied", cost == reviewedCost, reply.count == 7, reply["new_revision"] == .int(Int64(revision + 1))
                else { throw invalid }
                return .applied(revision: revision + 1, cost: cost)
            }
            guard kind == "proposal", reply.count == 10, let key = reply["proposal_id"]?.stringValue, token(key),
                  let schedule = Schedule(mission, now: now), reply["schedule"] == schedule.expected,
                  reply["status"] == .string(mission.status.rawValue),
                  let edits = reply["changes"]?.arrayValue, (1...Field.allCases.count).contains(edits.count)
            else { throw invalid }
            let changes = edits.compactMap { Change($0, mission: mission) }
            guard Set(changes.map(\.field)).count == edits.count else { throw invalid }
            return .proposal(Review(request: self, proposalId: key, cost: cost, schedule: schedule,
                                    status: mission.status, changes: changes))
        }
    }

    package struct Review: Sendable {
        package let request: Request
        fileprivate let proposalId: String
        package let cost: Int64
        package let schedule: Schedule
        package let status: MissionStatus
        package let changes: [Change]

        package func acceptance(_ mission: VaporMission, draft: String, now: UInt64) -> Request? {
            guard request.matches(mission), SessionIdentity.same(request.prompt, draft), status == mission.status,
                  Schedule(mission, now: now) == schedule,
                  changes.allSatisfy({ SessionIdentity.same($0.field.current(mission), $0.before) }) else { return nil }
            return Request(accepting: self)
        }
    }
}
