// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

/// Deterministic SplitMix64 PRNG for reproducible simulation testing.
private struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed &+ 0x9E37_79B9_7F4A_7C15
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        Int(nextUInt64() % UInt64(upperBound))
    }
}

final class SeededDSTTests: XCTestCase {
    func testPoolReducerSeededDST500Seeds() async {
        // Each seed starts from an empty projection. Keep every event in its
        // original order and report failures from XCTest's task in seed order.
        let results = await withTaskGroup(of: (Int, [PoolSimulation.Failure]).self) { group in
            for batch in 0..<4 {
                group.addTask {
                    var simulation = PoolSimulation()
                    let first = UInt64(batch * 125 + 1)
                    simulation.run(seeds: first..<(first + 125))
                    return (batch, simulation.failures)
                }
            }
            var batches: [(Int, [PoolSimulation.Failure])] = []
            for await result in group { batches.append(result) }
            return batches.sorted { $0.0 < $1.0 }
        }
        XCTAssertEqual(results.map(\.0), [0, 1, 2, 3])
        for (_, failures) in results {
            for failure in failures {
                XCTFail(failure.message, line: failure.line)
            }
        }
    }
}

private struct PoolSimulation {
    struct Failure: Sendable {
        let message: String
        let line: UInt
    }

    private(set) var failures: [Failure] = []
    private var ids = Set<String>()

    private mutating func check(_ condition: Bool, _ message: @autoclosure () -> String, line: UInt = #line) {
        if !condition { failures.append(Failure(message: message(), line: line)) }
    }

    private let accountPool: [(String, ProviderKind)] = [
        ("claude:work", .claude),
        ("claude:personal", .claude),
        ("codex:team", .codex),
        ("antigravity:local", .antigravity),
    ]

    mutating func run(seeds: Range<UInt64>) {
        let stepsPerSeed = 50
        let decoder = JSONDecoder()
        // Reuse the fixed strings per batch. Pick a fresh index for every event
        // and still construct each record and decode each malformed payload.
        let tasks = (0..<120).map { index in
            let id = "task-\(index)"
            return (id: id, prompt: "prompt for \(id)", block: "blk-\(id)", session: "sess-\(id)")
        }
        let windows = (0..<4).map { "w\($0)" }
        let burstSessions = (0..<stepsPerSeed).map { step in (0..<4).map { "s-\(step)-\($0)" } }
        let handoffSessions = (0..<4).map { "sess-\($0)" }
        let unknownTypes = (0..<100).map { "future_event_\($0)" }
        let malformed = ["{", "{\"type\":123}", "null", "[]", "{\"missing_type\":true}"].map { Data($0.utf8) }
        let states: [TaskState] = [.launching, .working, .waiting, .idle, .exited, .failed]
        let headlines = states.map { "State \($0.rawValue)" }

        for seed in seeds {
            var rng = SeededRNG(seed: seed)
            var state = PoolState()
            var nowSecs: UInt64 = 1_765_000_000
            var reconnectAttempt = 0

            // Independent oracle tracking per-(category, accountId) last emission timestamps
            // and seen handoff identifiers.
            var oracleLastEmit: [NotificationPolicy.CooldownKey: UInt64] = [:]
            var oracleSeenHandoffIds: Set<String> = []

            for step in 0..<stepsPerSeed {
                let action = rng.nextInt(upperBound: 11)
                let hadInitialSnapshotBefore = state.hasInitialSnapshot

                switch action {
                case 0: // connect
                    PoolReducer.markConnected(state: &state)
                    reconnectAttempt = 0
                    check(!state.hasInitialSnapshot, "seed=\(seed) step=\(step)")

                case 1: // disconnect + reconnect backoff
                    reconnectAttempt += 1
                    let delay = PoolReducer.markReconnecting(state: &state, attempt: reconnectAttempt)
                    check(
                        delay >= ReconnectBackoff.minDelaySecs,
                        "Backoff below 1.0s at seed=\(seed) step=\(step)"
                    )
                    check(
                        delay <= ReconnectBackoff.maxDelaySecs,
                        "Backoff above 30.0s at seed=\(seed) step=\(step)"
                    )
                    check(state.statusBadge == .offline, "seed=\(seed) step=\(step)")

                case 2, 3: // snapshot or lag_snapshot
                    let generatedAt = action == 2 ? nowSecs : nowSecs.saturatingSub(UInt64(rng.nextInt(upperBound: 120)))
                    let snapshot = makeRandomSnapshot(rng: &rng, generatedAt: generatedAt)
                    let intents = PoolReducer.reduce(state: &state, event: .snapshot(snapshot), nowSecs: nowSecs)
                    check(
                        intents.isEmpty,
                        "Invariant 1 violated: snapshot emitted notifications at seed=\(seed) step=\(step)"
                    )
                    check(state.hasInitialSnapshot, "seed=\(seed) step=\(step)")

                case 4: // limit_hit_burst (1..4 rapid events)
                    let burstCount = 1 + rng.nextInt(upperBound: burstSessions[step].count)
                    for b in 0..<burstCount {
                        let (accId, provider) = accountPool[rng.nextInt(upperBound: accountPool.count)]
                        let ev = PoolEvent.limitHit(
                            sessionId: burstSessions[step][b],
                            accountId: accId,
                            provider: provider,
                            reason: "5h rate limit"
                        )
                        let intents = PoolReducer.reduce(state: &state, event: ev, nowSecs: nowSecs)
                        verifyNotificationInvariants(
                            intents: intents,
                            hadInitialSnapshotBefore: hadInitialSnapshotBefore,
                            nowSecs: nowSecs,
                            oracleLastEmit: &oracleLastEmit,
                            oracleSeenHandoffIds: &oracleSeenHandoffIds,
                            seed: seed,
                            step: step
                        )
                    }

                case 5: // reset_eligible
                    let (accId, provider) = accountPool[rng.nextInt(upperBound: accountPool.count)]
                    let ev = PoolEvent.resetEligible(
                        accountId: accId,
                        provider: provider,
                        claimUrl: "https://example.com/claim"
                    )
                    let intents = PoolReducer.reduce(state: &state, event: ev, nowSecs: nowSecs)
                    verifyNotificationInvariants(
                        intents: intents,
                        hadInitialSnapshotBefore: hadInitialSnapshotBefore,
                        nowSecs: nowSecs,
                        oracleLastEmit: &oracleLastEmit,
                        oracleSeenHandoffIds: &oracleSeenHandoffIds,
                        seed: seed,
                        step: step
                    )

                case 6: // handoff_committed (intentionally small session/epoch space to trigger dupes)
                    let (fromAcc, _) = accountPool[rng.nextInt(upperBound: accountPool.count)]
                    let (toAcc, toProv) = accountPool[rng.nextInt(upperBound: accountPool.count)]
                    let receipt = HandoffReceipt(
                        sessionId: handoffSessions[rng.nextInt(upperBound: handoffSessions.count)],
                        swapEpoch: UInt64(rng.nextInt(upperBound: 3)),
                        fromAccount: fromAcc,
                        toAccount: toAcc,
                        toProvider: toProv,
                        committedAtSecs: nowSecs
                    )
                    let intents = PoolReducer.reduce(
                        state: &state,
                        event: .handoffCommitted(receipt),
                        nowSecs: nowSecs
                    )
                    verifyNotificationInvariants(
                        intents: intents,
                        hadInitialSnapshotBefore: hadInitialSnapshotBefore,
                        nowSecs: nowSecs,
                        oracleLastEmit: &oracleLastEmit,
                        oracleSeenHandoffIds: &oracleSeenHandoffIds,
                        seed: seed,
                        step: step
                    )

                case 7: // unknown_event + malformed JSON resilience
                    let unknownType = unknownTypes[rng.nextInt(upperBound: unknownTypes.count)]
                    let unknownJson = "{\"type\":\"\(unknownType)\",\"extra\":\(rng.nextInt(upperBound: 1000))}"
                    let decodedUnknown = try? decoder.decode(PoolEvent.self, from: Data(unknownJson.utf8))
                    check(decodedUnknown == .unknown(unknownType), "seed=\(seed) step=\(step)")
                    if let decodedUnknown {
                        let intents = PoolReducer.reduce(state: &state, event: decodedUnknown, nowSecs: nowSecs)
                        check(intents.isEmpty, "seed=\(seed) step=\(step)")
                    }
                    // Also feed completely malformed JSON to ensure decoder throws cleanly and never crashes.
                    _ = try? decoder.decode(PoolEvent.self, from: malformed[rng.nextInt(upperBound: malformed.count)])

                case 8: // task_updated burst (1..5 rapid updates)
                    let burstCount = 1 + rng.nextInt(upperBound: 5)
                    for _ in 0..<burstCount {
                        let item = tasks[rng.nextInt(upperBound: tasks.count)]
                        let stateIndex = rng.nextInt(upperBound: states.count)
                        let task = TaskRecord(
                            id: item.id,
                            prompt: item.prompt,
                            title: item.id,
                            provider: rng.nextInt(upperBound: 2) == 0 ? .claude : .codex,
                            cwd: "/Users/dev/src/vapor",
                            project: "vapor",
                            rexSession: "vapor",
                            rexWindow: windows[rng.nextInt(upperBound: windows.count)],
                            rexBlock: item.block,
                            accountId: "claude:work",
                            sessionId: item.session,
                            pid: UInt32(1000 + rng.nextInt(upperBound: 9000)),
                            state: states[stateIndex],
                            headline: headlines[stateIndex],
                            createdAtSecs: nowSecs.saturatingSub(UInt64(rng.nextInt(upperBound: 300))),
                            updatedAtSecs: nowSecs
                        )
                        let intents = PoolReducer.reduce(state: &state, event: .taskUpdated(task), nowSecs: nowSecs)
                        check(intents.isEmpty, "Task updates must not emit notifications at seed=\(seed) step=\(step)")
                        verifyTaskInvariants(tasks: state.tasks, seed: seed, step: step)
                    }

                case 9: // task_removed burst
                    let burstCount = 1 + rng.nextInt(upperBound: 3)
                    for _ in 0..<burstCount {
                        let taskId = tasks[rng.nextInt(upperBound: tasks.count)].id
                        let intents = PoolReducer.reduce(state: &state, event: .taskRemoved(taskId: taskId), nowSecs: nowSecs)
                        check(intents.isEmpty, "Task removals must not emit notifications at seed=\(seed) step=\(step)")
                        verifyTaskInvariants(tasks: state.tasks, seed: seed, step: step)
                    }

                default: // clock_tick
                    let delta = UInt64(rng.nextInt(upperBound: 400))
                    nowSecs &+= delta
                }
            }
        }
    }

    private mutating func verifyNotificationInvariants(
        intents: [NotificationIntent],
        hadInitialSnapshotBefore: Bool,
        nowSecs: UInt64,
        oracleLastEmit: inout [NotificationPolicy.CooldownKey: UInt64],
        oracleSeenHandoffIds: inout Set<String>,
        seed: UInt64,
        step: Int
    ) {
        if !hadInitialSnapshotBefore {
            check(
                intents.isEmpty,
                "Invariant 1 violated: emitted notification before initial snapshot at seed=\(seed) step=\(step)"
            )
            return
        }

        for intent in intents {
            let key = NotificationPolicy.CooldownKey(category: intent.category, accountId: intent.accountId)
            let requiredCooldown = NotificationPolicy.cooldownSecs(for: intent.category)

            if let last = oracleLastEmit[key] {
                check(
                    nowSecs >= last,
                    "Clock regression at seed=\(seed) step=\(step)"
                )
                if nowSecs < last { continue }
                check(
                    nowSecs - last >= requiredCooldown,
                    "Invariant 2 violated: cooldown for (\(intent.category), \(intent.accountId)) violated at seed=\(seed) step=\(step) (delta=\(nowSecs - last) < \(requiredCooldown))"
                )
            }
            oracleLastEmit[key] = nowSecs

            if intent.category == NotificationPolicy.handoffCommittedCategory {
                check(
                    oracleSeenHandoffIds.insert(intent.identifier).inserted,
                    "Duplicate handoff notification \(intent.identifier) at seed=\(seed) step=\(step)"
                )
            }
        }
    }

    // Only the ID and ordering keys are needed from each record.
    private func keys(of row: borrowing TaskRecord) -> (id: String, active: Bool, updatedAtSecs: UInt64) {
        (row.id, row.state.isActive, row.updatedAtSecs)
    }

    private mutating func verifyTaskInvariants(tasks: [TaskRecord], seed: UInt64, step: Int) {
        check(
            tasks.count <= PoolState.maxTrackedTasks,
            "Task cap exceeded at seed=\(seed) step=\(step)"
        )
        // Collect IDs while checking the order. Only the previous row's
        // sort keys need to survive each iteration.
        ids.removeAll(keepingCapacity: true)
        var seenInactive = false
        var previous: (active: Bool, updatedAtSecs: UInt64)?
        var index = 0
        while index < tasks.count {
            let task = keys(of: tasks[index])
            index += 1
            ids.insert(task.id)
            let active = task.active
            if !active {
                seenInactive = true
            } else {
                check(
                    !seenInactive,
                    "Active task appeared after inactive task at seed=\(seed) step=\(step)"
                )
            }
            let updatedAtSecs = task.updatedAtSecs
            if let previous, previous.active == active {
                check(
                    previous.updatedAtSecs >= updatedAtSecs,
                    "Tasks not sorted by updatedAtSecs descending at seed=\(seed) step=\(step)"
                )
            }
            previous = (active, updatedAtSecs)
        }
        check(ids.count == tasks.count, "Duplicate task IDs at seed=\(seed) step=\(step)")
    }

    private func makeRandomSnapshot(rng: inout SeededRNG, generatedAt: UInt64) -> PoolSnapshot {
        let accounts = accountPool.map { (id, provider) -> AccountRecord in
            let readiness: AccountReadiness
            switch rng.nextInt(upperBound: 4) {
            case 0: readiness = .ready
            case 1: readiness = .limited(resetsAtSecs: generatedAt + 3600, reason: "5h")
            case 2: readiness = .held(reason: "manual")
            default: readiness = .signedOut
            }
            return AccountRecord(
                id: id,
                label: id,
                provider: provider,
                readiness: readiness,
                usage: UsageSnapshot(
                    observedAtSecs: generatedAt,
                    fiveHour: QuotaWindow(
                        used: UInt16(rng.nextInt(upperBound: 10_001)),
                        resetsAtSecs: generatedAt + 18_000,
                        windowSecs: 18_000
                    ),
                    earnedResetAvailable: rng.nextInt(upperBound: 4) == 0
                )
            )
        }
        return PoolSnapshot(generatedAtSecs: generatedAt, accounts: accounts)
    }
}

private extension UInt64 {
    func saturatingSub(_ rhs: UInt64) -> UInt64 {
        self > rhs ? self - rhs : 0
    }
}
