// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

// spec[verify harness.identity.not-fungible]
final class PoolProjectionTests: XCTestCase {
    private let first = "caf\u{e9}"
    private let second = "cafe\u{301}"
    private func row(_ id: String, _ host: String?, _ label: String) -> AccountRecord {
        AccountRecord(id: id, label: label, provider: .codex, hostId: host, readiness: .ready)
    }

    private func recoveredLimit() throws -> PoolEvent {
        let json = #"{"type":"limit_hit","session_id":"s","account_id":"work","provider":"codex","reason":"limit","resolved_by_reset":true}"#
        return try JSONDecoder().decode(PoolEvent.self, from: Data(json.utf8))
    }

    // spec[verify sync.compat.released-apps+2]
    func testAnInlineResetDoesNotReopenALimitOrConsumeTheNextWarning() throws {
        let account = row("work", "studio", "Work")
        var state = PoolState()
        let snapshot = PoolSnapshot(generatedAtSecs: 1, accounts: [account])
        _ = PoolReducer.reduce(state: &state, event: .snapshot(snapshot), nowSecs: 1)
        let resolved = try recoveredLimit()
        XCTAssertTrue(PoolReducer.reduce(state: &state, event: resolved, nowSecs: 2, hostId: "studio").isEmpty)
        XCTAssertEqual(state.accounts, [account])
        XCTAssertTrue(state.notificationPolicy.lastEmittedAt.isEmpty)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(resolved)) as? [String: Any]
        XCTAssertEqual(encoded?["resolved_by_reset"] as? Bool, true)
        let blocked = PoolEvent.limitHit(sessionId: "s", accountId: "work", provider: .codex, reason: "limit")
        let legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(blocked)) as? [String: Any]
        XCTAssertNil(legacy?["resolved_by_reset"])
        XCTAssertEqual(PoolReducer.reduce(state: &state, event: blocked, nowSecs: 3, hostId: "studio").count, 1)
        XCTAssertTrue(state.accounts[0].readiness.isLimited)
    }

    func testRowsAndNoticesKeepByteDistinctAccountsAndHostsSeparate() {
        let rows = [row(first, first, "One"), row(second, first, "Two"), row(second, second, "Three"),
                    row("a:b", "c", "Four"), row("b", "c:a", "Five")]
        XCTAssertEqual(Set(rows.map(\.hostIdentity)).count, rows.count)
        XCTAssertEqual(row("example", nil, "Example").hostIdentity, ":example")
        var state = PoolState()
        _ = PoolReducer.reduce(state: &state, event: .snapshot(.init(generatedAtSecs: 1, accounts: rows)), nowSecs: 1)
        var notices = Set<String>()
        for (index, row) in rows.enumerated() {
            let event = PoolEvent.limitHit(sessionId: "s", accountId: row.id, provider: .codex, reason: "limit")
            let intents = PoolReducer.reduce(state: &state, event: event, nowSecs: 2, hostId: row.hostId)
            XCTAssertEqual(state.accountLabel(for: row.id, hostId: row.hostId), row.label)
            XCTAssertEqual(intents.first?.body, "\(row.label): limit")
            XCTAssertTrue(SessionIdentity.same(intents.first?.accountId, row.id))
            if let intent = intents.first { XCTAssertTrue(notices.insert(intent.identifier).inserted) }
            XCTAssertTrue(state.accounts[index].readiness.isLimited)
            XCTAssertTrue(state.accounts.dropFirst(index + 1).allSatisfy(\.readiness.isReady))
            XCTAssertTrue(PoolReducer.reduce(state: &state, event: event, nowSecs: 3, hostId: row.hostId).isEmpty)
        }
        XCTAssertEqual(notices.count, rows.count)
    }

    func testRelayHandoffsDeduplicateWithinTheirOwnHost() {
        var state = PoolState()
        _ = PoolReducer.reduce(state: &state, event: .snapshot(.init(generatedAtSecs: 1)), nowSecs: 1)
        let event = PoolEvent.handoffCommitted(.init(sessionId: "s", swapEpoch: 1, fromAccount: "a",
            toAccount: "b", toProvider: .codex, committedAtSecs: 2))
        var identifiers = Set<String>()
        for host in [first, second] {
            let intents = PoolReducer.reduce(state: &state, event: event, nowSecs: 2, hostId: host)
            XCTAssertEqual(intents.count, 1)
            if let intent = intents.first { identifiers.insert(intent.identifier) }
            XCTAssertTrue(PoolReducer.reduce(state: &state, event: event, nowSecs: 9, hostId: host).isEmpty)
        }
        XCTAssertEqual(identifiers.count, 2)
    }

    func testFutureFieldsSurviveAnUnrelatedUpdate() {
        let other = AccountRecord(id: "other", label: "Other", provider: .unknown("future"),
                                  hostId: "studio", readiness: .unknown("future"))
        var state = PoolState(accounts: [other])
        _ = PoolReducer.reduce(state: &state, event: .accountUpdated(row("work", nil, "Work")), nowSecs: 1, hostId: "studio")
        XCTAssertEqual(state.accounts, [other, row("work", "studio", "Work")])
    }

    func testScopedSnapshotRejectsAMismatchedAccountBeforeRemovingAnyRows() {
        let previous = row(first, first, "Work")
        var state = PoolState(accounts: [previous], metadata: ["owner": first], lastSnapshotAtSecs: 100)
        let foreign = row(second, second, "Other")
        let bad = PoolSnapshot(generatedAtSecs: 101, accounts: [previous, foreign], metadata: ["added": "wrong"])
        _ = PoolReducer.reduce(state: &state, event: .snapshot(bad), nowSecs: 101, hostId: first)
        XCTAssertEqual(state.lastSnapshotAtSecs, 100)
        XCTAssertEqual(state.metadata, ["owner": first])
        XCTAssertEqual(state.accounts, [previous])
    }

    #if canImport(VaporCoreBindings)
    // spec[verify sync.compat.released-apps+2]
    func testTypedEventsMatchTheSDKAfterEachChange() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let usage = UsageSnapshot(observedAtSecs: 10,
                                 fiveHour: QuotaWindow(used: 100, resetsAtSecs: 20, windowSecs: 18_000))
        func lease(_ host: String, _ session: String) -> Lease {
            Lease(token: 12, sessionId: session, hostId: host, accountId: "work", provider: .codex,
                  tier: .frontier, acquiredAtSecs: 1, expiresAtSecs: 100)
        }
        var state = PoolState()
        var sdk = PoolSnapshot(generatedAtSecs: 0)
        func apply(_ event: PoolEvent, host: String? = nil, line: UInt = #line) throws {
            sdk = try PoolReducer.reducedSnapshot(sdk, event: event, hostId: host)
            _ = PoolReducer.reduce(state: &state, event: event, nowSecs: 40, hostId: host)
            let projected = PoolSnapshot(generatedAtSecs: state.lastSnapshotAtSecs ?? 0,
                accounts: state.accounts, leases: state.leases, metadata: state.metadata)
            // Swift String equality alone would not detect a different spelling of an ID.
            XCTAssertEqual(try encoder.encode(projected), try encoder.encode(sdk), line: line)
        }
        let pinned = AccountRecord(id: first, label: "Pinned", provider: .codex, pinnedHost: first, readiness: .ready)
        try apply(.snapshot(.init(generatedAtSecs: 40, accounts: [pinned, row(first, second, "Other")],
                                  metadata: ["scope": "shared", "key": "old"])))
        try apply(.accountUpdated(row(first, nil, "Replaced")), host: first)
        try apply(.accountUpdated(row(second, nil, "Distinct")), host: first)
        try apply(.usageObserved(accountId: second, provider: .codex, usage: usage), host: first)
        try apply(.limitHit(sessionId: "s", accountId: second, provider: .codex, reason: "new"), host: first)
        try apply(.leaseAcquired(lease(second, second)), host: second)
        try apply(.leaseAcquired(lease(first, second)), host: first)
        try apply(.leaseAcquired(lease(first, first)), host: first)
        try apply(.leaseReleased(token: 12, sessionId: second), host: first)
        try apply(.leaseReleased(token: 12, sessionId: first), host: first)
        try apply(.snapshot(.init(generatedAtSecs: 4, accounts: [row("work", nil, "Work")],
                                  leases: [lease(first, second)], metadata: ["key": "incoming"])), host: first)
        try apply(recoveredLimit(), host: first)
        try apply(.leaseReleased(token: 12, sessionId: second))
        try apply(.accountUpdated(AccountRecord(id: "work", label: "Work", provider: .codex,
            readiness: .limited(resetsAtSecs: nil, reason: "old"), usage: usage)), host: first)
        try apply(.limitHit(sessionId: "s", accountId: "work", provider: .codex, reason: "changed"), host: first)
        try apply(.snapshot(.init(generatedAtSecs: 5)))
    }
    #endif
}
