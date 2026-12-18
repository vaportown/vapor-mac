// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class MissionEditTests: XCTestCase {
    private typealias Object = [String: Any]
    private let now: UInt64 = 1_800_000_000
    private let prompt = "Update the instructions to check the guide, then run every two hours at 8 fuel per day."

    // Each test reads one fixture. Mutations below work on dictionary copies.
    private var examples: [String: Object]?

    private func object(_ key: String) throws -> Object {
        if examples == nil {
            let url = try XCTUnwrap(Bundle.module.url(forResource: "mission-edit-v1", withExtension: "json", subdirectory: "Fixtures"))
            examples = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Object]
        }
        return try XCTUnwrap(examples?[key])
    }

    // Only the canonical wire checks need sorted keys.
    private func bytes(_ value: Object, options: JSONSerialization.WritingOptions = []) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: options)
    }

    private func mission(_ change: (inout Object, inout Object) -> Void = { _, _ in }) throws -> VaporMission {
        var row: Object = [
            "id": "guides", "host": "studio", "revision": 7, "status": "paused", "pending_wake": false,
            "balance_microfuel": 0, "goals": []
        ]
        var brief: Object = [
            "title": "Review", "project": "demo", "cwd": "/demo", "instructions": "Check the links.",
            "work_class": "routine", "daily_microfuel": 12_000_000, "capacity_microfuel": 20_000_000,
            "estimate_microfuel": 1, "wake": ["kind": "interval", "next_at_secs": 1_893_456_000, "every_secs": 3600] as Object
        ]
        change(&row, &brief)
        row["brief"] = brief
        return try MissionWire.decode(VaporMission.self, from: bytes(row))
    }

    private func preview() throws -> MissionEdit.Request {
        try XCTUnwrap(MissionEdit.Request(mission: mission(), prompt: prompt, now: now,
                                          id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!))
    }

    private func review() throws -> MissionEdit.Review {
        let result = try preview().read(bytes(object("proposal")), mission: mission(), now: now)
        guard case .proposal(let review) = result else { throw VaporClientError.invalidResponse }
        return review
    }

    // spec[verify mission.edit.chat] spec[verify mission.edit.proposal] spec[verify mission.edit.metered+2]
    func testHostFixtureShowsTheFullReviewAndOnlySendsItsIDOnAcceptance() throws {
        let current = try mission()
        XCTAssertTrue(MissionEdit.supports(try bytes(object("capabilities"))))
        let draft = try preview()
        XCTAssertEqual(try draft.data, try bytes(object("preview"), options: .sortedKeys))
        let proposed = try review()
        XCTAssertEqual(proposed.status, .paused)
        XCTAssertFalse(proposed.schedule.runs)
        XCTAssertEqual(proposed.schedule.next, 1_893_456_000)
        XCTAssertEqual(proposed.changes.map(\.field), [.instructions, .daily, .interval])
        XCTAssertEqual(proposed.changes.map(\.before), ["Check the links.", "12000000", "3600"])
        XCTAssertEqual(proposed.changes.map(\.after), ["Check the guide.", "8000000", "7200"])
        XCTAssertEqual(proposed.cost, 375_000)
        let apply = try XCTUnwrap(proposed.acceptance(current, draft: prompt, now: now))
        XCTAssertEqual(try apply.data, try bytes(object("apply"), options: .sortedKeys))
        let reply = try bytes(object("applied"))
        guard case let .applied(revision, cost) = try apply.read(reply, mission: current, now: now)
        else { return XCTFail("An accepted definition should have a receipt.") }
        XCTAssertEqual(revision, 8)
        XCTAssertEqual(cost, proposed.cost)
        XCTAssertThrowsError(try draft.read(reply, mission: current, now: now))
        XCTAssertThrowsError(try apply.read(bytes(object("proposal")), mission: current, now: now))
        for (key, value) in [("new_revision", 9), ("microfuel", 1)] {
            var changed = try object("applied")
            changed[key] = value
            XCTAssertThrowsError(try apply.read(bytes(changed), mission: current, now: now))
        }
    }

    func testReplyLimitIsIndependentOfTheOutgoingRequestLimit() throws {
        let request = try preview()
        let current = try mission()
        var reply = try bytes(object("proposal"))
        reply.append(Data(repeating: 32, count: 65_536 - reply.count))
        guard case .proposal = try request.read(reply, mission: current, now: now) else {
            return XCTFail("The response boundary must include 64 KiB.")
        }
        XCTAssertFalse(PortableViewJSON.accepts(reply))
        reply.append(32)
        XCTAssertThrowsError(try request.read(reply, mission: current, now: now))
        let largest = try XCTUnwrap(MissionEdit.Request(mission: current, prompt: String(repeating: "/", count: 4096), now: now))
        XCTAssertLessThanOrEqual(try largest.data.count, 32_768)
    }

    func testAcceptanceDoesNotFollowAChangedDraftMissionOrFirstDeadline() throws {
        let proposed = try review()
        XCTAssertNil(proposed.acceptance(try mission(), draft: prompt + " ", now: now))
        XCTAssertNil(proposed.acceptance(try mission(), draft: prompt, now: 1_893_456_000))
        for (key, value) in ["host": "other", "id": "other", "revision": 8, "pending_wake": true,
                             "active_run_id": "run", "next_work_class": "routine", "funding_pool": "group",
                             "status": "active"] as Object {
            let next = try mission { row, _ in row[key] = value }
            XCTAssertNil(proposed.acceptance(next, draft: prompt, now: now), key)
        }
        let changed = try mission { _, brief in brief["instructions"] = "New instructions" }
        XCTAssertNil(proposed.acceptance(changed, draft: prompt, now: now))
        let earlier = try mission { _, brief in
            brief["wake"] = ["kind": "interval", "every_secs": 3600, "next_at_secs": 1_893_455_999] as Object
        }
        XCTAssertNil(proposed.acceptance(earlier, draft: prompt, now: now))
        let ended = try mission { row, _ in row["status"] = "ended" }
        XCTAssertNil(MissionEdit.Request(mission: ended, prompt: prompt, now: now))
        let waiting = try mission { _, brief in brief["wake"] = ["kind": "question", "question_id": "q"] }
        XCTAssertNil(MissionEdit.Request(mission: waiting, prompt: prompt, now: now))
    }

    func testProposalMustNameTheSameRequestAndExactlyMatchThePriorDefinition() throws {
        let request = try preview(), current = try mission()
        let wrong: Object = ["host": "elsewhere", "id": "wiki", "revision": 8, "status": "active", "microfuel": 3_000_001,
                             "request_id": String(repeating: "2", count: 32), "proposal_id": "bad", "extra": 0]
        for (key, value) in wrong {
            var reply = try object("proposal")
            reply[key] = value
            XCTAssertThrowsError(try request.read(bytes(reply), mission: current, now: now), key)
        }
        for (key, value) in ["time_zone": "EST", "kind": "at", "runs": true, "next_at_secs": 1_893_455_999] as Object {
            var reply = try object("proposal"), schedule = try XCTUnwrap(reply["schedule"] as? Object)
            schedule[key] = value
            reply["schedule"] = schedule
            XCTAssertThrowsError(try request.read(bytes(reply), mission: current, now: now), key)
        }
        let raw = try bytes(object("proposal"))
        let duplicate = Data(#"{"\u0069d":"wrong","#.utf8) + raw.dropFirst()
        XCTAssertThrowsError(try request.read(duplicate, mission: current, now: now))
        let changes = try XCTUnwrap(object("proposal")["changes"] as? [Object])
        for (key, value) in ["field": "cwd", "before": "Not the displayed text", "after": "Check the links.", "extra": "hide"] {
            var reply = try object("proposal"), first = changes[0]
            first[key] = value
            reply["changes"] = [first]
            XCTAssertThrowsError(try request.read(bytes(reply), mission: current, now: now), key)
        }
        for invalid in [[], [changes[0], changes[0]]] as [[Object]] {
            var reply = try object("proposal")
            reply["changes"] = invalid
            XCTAssertThrowsError(try request.read(bytes(reply), mission: current, now: now))
        }
    }

    func testExactTextNumbersAndHelperCap() throws {
        for (key, value) in ["max_prompt_bytes": 8192, "max_microfuel": 3_000_001, "timeout_secs": 61] {
            var fields = try object("capabilities")
            fields[key] = value
            XCTAssertFalse(MissionEdit.supports(try bytes(fields)))
        }
        let full = String(repeating: "é", count: 2048)
        XCTAssertTrue(MissionEdit.validPrompt(full))
        for value in [full + "a", "\n\t ", "go\rnow", "go\u{2066}now", "one\u{2028}two"] {
            XCTAssertFalse(MissionEdit.validPrompt(value))
        }
        XCTAssertTrue(MissionEdit.Field.instructions.valid("first\n\tsecond"))
        XCTAssertFalse(MissionEdit.Field.title.valid("first\nsecond"))
        XCTAssertTrue(MissionEdit.Field.daily.valid("0"))
        XCTAssertFalse(MissionEdit.Field.interval.valid("0"))
        XCTAssertTrue(MissionEdit.Field.daily.valid(String(1 << 52)))
        XCTAssertFalse(MissionEdit.Field.daily.valid(String((1 << 52) + 1)))
        XCTAssertTrue(MissionEdit.Field.interval.valid(String(Int64.max)))
        for value in ["00", "+1", " 1", "1.0", "-1", "1e6", "9223372036854775808"] {
            XCTAssertFalse(MissionEdit.Field.interval.valid(value))
            XCTAssertFalse(MissionEdit.Field.daily.valid(value))
        }
        let current = try mission { _, brief in brief["instructions"] = "café" }
        var patch = try object("proposal")
        patch["changes"] = [["field": "instructions", "before": "cafe\u{301}", "after": "new"]]
        XCTAssertThrowsError(try preview().read(bytes(patch), mission: current, now: now))
    }

    // spec[verify mission.edit.proposal]
    func testPhoneScheduleReviewHidesTheLocalProposalAndBindsOneVisit() throws {
        let record = try mission()
        let draft = try preview()
        let input = try NearbyMissionSchedule.preview(draft.data, for: record, now: now)
        var response = try object("proposal")
        let changes = try XCTUnwrap(response["changes"] as? [Object])
        XCTAssertThrowsError(try NearbyMissionSchedule.Offer(bytes(response), request: input, mission: record, now: now))
        response["changes"] = changes.filter { $0["field"] as? String == "interval_secs" }
        let data = try bytes(response)
        let offer = try NearbyMissionSchedule.Offer(data, request: input, mission: record, now: now)
        let later = try NearbyMissionSchedule.Offer(data, request: input, mission: record, now: now)
        XCTAssertNotEqual(offer.reply, later.reply)
        let proposal = try XCTUnwrap(response["proposal_id"] as? String)
        XCTAssertFalse(String(decoding: offer.reply, as: UTF8.self).contains(proposal))
        guard case .proposal(let onPhone) = try draft.read(offer.reply, mission: record, now: now)
        else { return XCTFail("Missing schedule review") }
        XCTAssertEqual(onPhone.status, .paused)
        XCTAssertEqual(onPhone.cost, 375_000)
        XCTAssertEqual(onPhone.schedule.next, 1_893_456_000)
        XCTAssertFalse(onPhone.schedule.runs)
        let choice = try XCTUnwrap(onPhone.acceptance(record, draft: prompt, now: now)).data
        let local = try XCTUnwrap(offer.confirmation(choice, mission: record, now: now))
        XCTAssertEqual(local.proposalId, proposal)
        XCTAssertNil(local.prompt)
        let receipt = try local.receipt(record.revision + 1, cost: onPhone.cost)
        let phone = try XCTUnwrap(onPhone.acceptance(record, draft: prompt, now: now))
        guard case let .applied(revision, cost) = try phone.read(receipt, mission: record, now: now) else {
            return XCTFail("Missing the exact schedule receipt")
        }
        XCTAssertEqual(revision, record.revision + 1)
        XCTAssertEqual(cost, onPhone.cost)
        XCTAssertThrowsError(try local.receipt(record.revision + 2, cost: onPhone.cost))
        XCTAssertThrowsError(try draft.receipt(record.revision + 1, cost: onPhone.cost))
        let refusal = try input.refusal(.stale, cost: 0)
        guard case .refused(.stale, 0) = try draft.read(refusal, mission: record, now: now) else {
            return XCTFail("A stale draft needs a new read")
        }
        XCTAssertNil(later.confirmation(choice, mission: record, now: now))
        XCTAssertNil(offer.confirmation(try local.data, mission: record, now: now))
        XCTAssertNil(offer.confirmation(choice, mission: record, now: 1_893_456_000))
        let newer = try mission { row, _ in row["revision"] = 8 }
        XCTAssertNil(offer.confirmation(choice, mission: newer, now: now))
        XCTAssertThrowsError(try NearbyMissionSchedule.preview(choice, for: record, now: now))
    }

    func testPhoneScheduleCodeRequiresTheSameAccountAndExactMissionDefinition() throws {
        let live = try mission()
        let request = try preview().data
        let original = try NearbyMissionSchedule.binding(live, owner: "first", now: now)
        XCTAssertNotEqual(try NearbyMissionSchedule.binding(live, owner: "other", now: now), original)
        XCTAssertThrowsError(try NearbyMissionSchedule.binding(live, owner: "", now: now))
        for changed in [
            try mission { row, _ in row["host"] = "another" },
            try mission { row, _ in row["id"] = "other" },
            try mission { row, _ in row["revision"] = 8 },
            try mission { _, brief in brief["instructions"] = "Different scope." }
        ] {
            XCTAssertNotEqual(try NearbyMissionSchedule.binding(changed, owner: "first", now: now), original)
        }
        for locked in [
            try mission { row, _ in row["status"] = "ended" },
            try mission { row, _ in row["pending_wake"] = true },
            try mission { _, brief in brief["wake"] = ["kind": "manual"] }
        ] {
            XCTAssertThrowsError(try NearbyMissionSchedule.preview(request, for: locked, now: now))
        }
        var altered = try XCTUnwrap(JSONSerialization.jsonObject(with: request) as? Object)
        XCTAssertEqual(try bytes(altered, options: .sortedKeys), request)
        altered["unchecked"] = true
        let extraField = try bytes(altered, options: .sortedKeys)
        XCTAssertThrowsError(try NearbyMissionSchedule.preview(extraField, for: live, now: now))
    }

    func testRefusalsNeverBecomeAnAcceptedEdit() throws {
        let original = try mission(), request = try preview()
        for key in ["stale", "unsure", "unavailable"] {
            guard case .refused(let refusal, let cost) = try request.read(bytes(object(key)), mission: original, now: now)
            else { return XCTFail("Expected a refusal.") }
            XCTAssertEqual(refusal.rawValue, key)
            XCTAssertEqual(cost, key == "unavailable" ? 0 : 375_000)
        }
    }
}
