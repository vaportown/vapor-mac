// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

/// Hot-path latency benchmark for `PoolReducer.reduce`.
///
/// Emits a machine-readable `PERF_METRIC reducer_event_us_p99=<microseconds>` line
/// consumed by `scripts/check-budgets.sh` against `budgets.json`.
final class PerfBudgetTests: XCTestCase {
    func testPoolReducerHotPathLatency() {
        var state = PoolState()
        PoolReducer.markConnected(state: &state)

        let baseTime: UInt64 = 1_765_000_000
        let initialSnapshot = makeSnapshot(generatedAt: baseTime, seed: 0)
        _ = PoolReducer.reduce(state: &state, event: .snapshot(initialSnapshot), nowSecs: baseTime)

        let accounts: [(String, ProviderKind)] = [
            ("claude:work", .claude),
            ("claude:personal", .claude),
            ("codex:team", .codex),
            ("antigravity:local", .antigravity),
        ]

        // Warmup
        for i in 0..<50 {
            let now = baseTime + UInt64(i)
            let (accId, provider) = accounts[i % accounts.count]
            _ = PoolReducer.reduce(
                state: &state,
                event: .limitHit(sessionId: "warm-\(i)", accountId: accId, provider: provider, reason: "5h"),
                nowSecs: now
            )
        }

        // Measure 1,000 mixed hot-path events (snapshots + limit hits + reset eligible)
        let iterations = 1_000
        var samplesUs: [Double] = []
        samplesUs.reserveCapacity(iterations)
        let clock = ContinuousClock()

        for i in 0..<iterations {
            let now = baseTime + 100 + UInt64(i * 5)
            let (accId, provider) = accounts[i % accounts.count]
            let event: PoolEvent
            switch i % 4 {
            case 0:
                event = .snapshot(makeSnapshot(generatedAt: now, seed: i))
            case 1, 2:
                event = .limitHit(sessionId: "bench-\(i)", accountId: accId, provider: provider, reason: "5h rate limit")
            default:
                event = .resetEligible(accountId: accId, provider: provider, claimUrl: "https://example.com/claim")
            }

            let elapsed = clock.measure {
                _ = PoolReducer.reduce(state: &state, event: event, nowSecs: now)
            }
            let nanos = Double(elapsed.components.seconds) * 1_000_000_000.0
                + Double(elapsed.components.attoseconds) / 1_000_000_000.0
            samplesUs.append(nanos / 1_000.0)
        }

        samplesUs.sort()
        let p99Index = min(samplesUs.count - 1, Int(Double(samplesUs.count) * 0.99))
        let p99Us = samplesUs[p99Index]
        let p50Us = samplesUs[samplesUs.count / 2]

        print(String(format: "PERF_METRIC reducer_event_us_p50=%.2f", p50Us))
        print(String(format: "PERF_METRIC reducer_event_us_p99=%.2f", p99Us))

        XCTAssertGreaterThan(samplesUs.count, 0)
        XCTAssertLessThan(p99Us, 5_000.0, "PoolReducer hot path unexpectedly slow: \(p99Us) us")
    }

    /// What the session grid recomputes on every change of the session list: the title
    /// filter, sections, the person's order, and each cell's mark reads, against many
    /// stored marks. Emits `PERF_METRIC grid_arrange_ms_p99`. Most marks are stored under `host:id` while the sessions arrive with
    /// bare ids, so a read that scanned the stored marks per cell would cost cells × marks
    /// and break the budget; the index keeps each read a dictionary lookup. 101 samples, so
    /// p99 is not the single slowest one.
    func testSessionGridArrangeLatency() {
        let tasks = (0..<30).map { i -> TaskRecord in
            let state: TaskState = i % 5 == 0 ? .exited : .working
            let created = UInt64(1_000 + i)
            return TaskRecord(id: "s\(i)", prompt: "", title: "session \(i)", provider: .claude, cwd: "/w",
                              project: "p\(i % 12)", rexSession: "", state: state, headline: "",
                              createdAtSecs: created, updatedAtSecs: created + 1_000)
        }
        var marks = SessionMarks(localHostId: "h0")
        for n in 0..<600 {
            marks.sessions["h\(n % 3):s\(n)"] = SessionMark(
                taskId: "s\(n)", hostId: "h\(n % 3)", pinned: n % 50 == 0,
                gridKey: FractionalKey.between(nil, nil) + String(n % 7 + 1))
        }
        // Built once, as the app's store builds it once per change of marks.
        let lookup = SessionMarks.Lookup(marks)
        let open = tasks.filter { $0.state != TaskState.exited }
        let ended = tasks.filter { $0.state == TaskState.exited }
        let clock = ContinuousClock()
        var samplesMs: [Double] = []
        var matchedMarks = 0
        let titles = Dictionary(uniqueKeysWithValues: tasks.enumerated().compactMap { index, task in
            index % 3 == 0 ? (task.id, "named \(index)") : nil
        })
        for i in 0..<101 {
            let elapsed = clock.measure {
                let shown = SessionGrid.filter(open, query: i % 2 == 0 ? "" : "named", matched: []) { titles[$0.id] }
                _ = SessionGrid.arrange(open: shown, ended: ended, lookup: lookup, archived: false)
                // What each drawn cell reads: its title, pin, and archive state.
                for task in tasks {
                    if lookup.mark(for: task) != nil { matchedMarks += 1 }
                    _ = lookup.isPinned(task)
                    _ = lookup.isArchived(task)
                }
            }
            samplesMs.append(Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15)
        }
        XCTAssertEqual(matchedMarks, 101 * 10, "sessions with bare ids find marks stored under this Mac's host")
        samplesMs.sort()
        let p99 = samplesMs[Int(Double(samplesMs.count) * 0.99)]
        print(String(format: "PERF_METRIC grid_arrange_ms_p99=%.2f", p99))
        XCTAssertLessThan(p99, 500)
    }

    private func makeSnapshot(generatedAt: UInt64, seed: Int) -> PoolSnapshot {
        let accounts: [AccountRecord] = [
            AccountRecord(
                id: "claude:work",
                label: "claude:work",
                provider: .claude,
                readiness: seed % 3 == 0 ? .limited(resetsAtSecs: generatedAt + 3600, reason: "5h") : .ready,
                usage: UsageSnapshot(
                    observedAtSecs: generatedAt,
                    fiveHour: QuotaWindow(used: UInt16((seed * 97) % 10_001), resetsAtSecs: generatedAt + 18_000, windowSecs: 18_000),
                    earnedResetAvailable: seed % 5 == 0
                )
            ),
            AccountRecord(
                id: "claude:personal",
                label: "claude:personal",
                provider: .claude,
                readiness: .ready,
                usage: UsageSnapshot(
                    observedAtSecs: generatedAt,
                    fiveHour: QuotaWindow(used: UInt16((seed * 53) % 10_001), resetsAtSecs: generatedAt + 18_000, windowSecs: 18_000),
                    earnedResetAvailable: false
                )
            ),
            AccountRecord(
                id: "codex:team",
                label: "codex:team",
                provider: .codex,
                readiness: .ready,
                usage: UsageSnapshot(
                    observedAtSecs: generatedAt,
                    fiveHour: QuotaWindow(used: UInt16((seed * 31) % 10_001), resetsAtSecs: generatedAt + 18_000, windowSecs: 18_000),
                    earnedResetAvailable: false
                )
            ),
            AccountRecord(
                id: "antigravity:local",
                label: "antigravity:local",
                provider: .antigravity,
                readiness: .ready,
                usage: UsageSnapshot(
                    observedAtSecs: generatedAt,
                    fiveHour: QuotaWindow(used: UInt16((seed * 17) % 10_001), resetsAtSecs: generatedAt + 18_000, windowSecs: 18_000),
                    earnedResetAvailable: false
                )
            ),
        ]
        return PoolSnapshot(generatedAtSecs: generatedAt, accounts: accounts)
    }
}
