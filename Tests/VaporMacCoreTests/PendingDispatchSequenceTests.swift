// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

/// Deterministic SplitMix64, as in `SeededDSTTests`.
private struct SequenceRNG {
    private var state: UInt64

    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next(_ upperBound: Int) -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((z ^ (z >> 31)) % UInt64(upperBound))
    }
}

/// Random interleavings of what happens to a sent prompt (send, daemon reply, session
/// listed, timeout, retry, dismiss, the list going stale and loading again), across two
/// prompts, two projects, and two Macs. The model knows what the daemon did with every
/// send, which the ledger never does, and checks after each step that:
///
/// - no row left the ledger except by a dismiss, a reply that named its session, or an
///   adoption that met every condition for one and took a session that is the row's own;
/// - no session is hidden unless it failed;
/// - every row can be seen and dismissed.
///
/// The model keeps to what the product assumes: a daemon stores a prompt's session
/// within `lateSessionWindowSecs` of the send, and its clock is within
/// `clockToleranceSecs` of this Mac's. No disk, no clock, no waiting.
final class PendingDispatchSequenceTests: XCTestCase {
    private enum Reply { case names, refuses, silent }

    /// One send, with what the daemon does with it.
    private struct Attempt {
        let row: String
        let prompt: String
        let project: String?
        let host: String?
        let sentAt: UInt64
        let reply: Reply
        let opens: Bool
        let storesFailure: Bool
        var heardBack = false
        var session: String?
    }

    private struct World {
        var rng: SequenceRNG
        let connection: String
        let hostCount: Int
        /// The Macs a session can be on; `nil` is the one daemon of a direct connection.
        let macs: [String?]
        let skew: [Int64]
        var ledger = PendingDispatchLedger()
        var now: UInt64 = 100_000
        var current = true
        var attempts: [Attempt] = []
        /// Every session a daemon stored, and the ones in the app's list.
        var sessions: [TaskRecord] = []
        var sessionKeys: [String] = []
        var listed: [TaskRecord] = []
        /// `hostIdentity` of each listed session, in step with `listed`.
        var listedKeys: [String] = []
        var perMac: [Int]
        /// Session → the row whose send opened it.
        var owner: [String: String] = [:]
        /// Sessions accounted for: named by a reply, or adopted.
        var settled: Set<String> = []
        var sent = 0
        var adoptions = 0
        var hiddenSeen = 0

        init(seed: UInt64) {
            rng = SequenceRNG(seed: seed)
            switch seed % 5 {
            case 0: (connection, hostCount, macs) = ("local:test", 1, [nil])
            case 1: (connection, hostCount, macs) = ("relay:test", 1, ["m1"])
            case 4: (connection, hostCount, macs) = ("relay:test", 0, ["m1", "m2"])
            default: (connection, hostCount, macs) = ("relay:test", 2, ["m1", "m2"])
            }
            var skew: [Int64] = []
            for _ in macs { skew.append(Int64(rng.next(561)) - 280) }
            self.skew = skew
            perMac = Array(repeating: 0, count: macs.count)
        }

        var scope: PendingDispatchLedger.Scope {
            .init(connection: connection, hostCount: hostCount, sessionsCurrent: current)
        }

        private mutating func known(_ prompt: String) -> Set<String>? {
            guard current else { return nil }
            var keys: Set<String> = []
            for index in listed.indices where listed[index].prompt == prompt { keys.insert(listedKeys[index]) }
            return keys
        }

        private mutating func attempt(row: String, prompt: String, project: String?, host: String?) {
            // One in seven is answered with its session, two are refused (one of them with
            // a failed session stored), and four go unanswered (three of them open late).
            let kind = rng.next(7)
            let reply: Reply = kind == 0 ? .names : (kind <= 2 ? .refuses : .silent)
            let opens = kind == 0 || kind == 2 || kind >= 4
            let failure = kind == 2 || (kind >= 4 && rng.next(4) == 0)
            attempts.append(Attempt(row: row, prompt: prompt, project: project, host: host, sentAt: now, reply: reply,
                                    opens: opens, storesFailure: failure))
        }

        /// The daemon stores the session for `attempts[index]`.
        private mutating func store(_ index: Int) {
            let attempt = attempts[index]
            let mac = attempt.host.flatMap { macs.firstIndex(of: $0) } ?? rng.next(macs.count)
            perMac[mac] += 1
            let project = attempt.project ?? (rng.next(2) == 0 ? "x" : "y")
            let created = UInt64(Int64(now) + skew[mac])
            let task = TaskRecord(
                id: "t\(perMac[mac])", prompt: attempt.prompt, title: "", provider: .claude, cwd: "/src", project: project,
                rexSession: project, state: attempt.storesFailure ? .failed : .working,
                headline: attempt.storesFailure ? "rex refused" : "", createdAtSecs: created, updatedAtSecs: created,
                hostId: macs[mac], origin: rng.next(2) == 0 ? .dispatch : nil
            )
            let key = task.hostIdentity
            sessions.append(task)
            sessionKeys.append(key)
            attempts[index].session = key
            owner[key] = attempt.row
            if current {
                listed.append(task)
                listedKeys.append(key)
            }
        }

        private mutating func pick(_ fits: (Attempt) -> Bool) -> Int? {
            let indices = attempts.indices.filter { fits(attempts[$0]) }
            return indices.isEmpty ? nil : indices[rng.next(indices.count)]
        }

        private mutating func pickFailedRow() -> PendingDispatch? {
            let rows = ledger.visible(selectedHostId: nil, connection: connection).filter(\.isFailed)
            return rows.isEmpty ? nil : rows[rng.next(rows.count)]
        }

        /// One step. Returns what went wrong, if anything did.
        mutating func step() -> String? {
            let before = ledger
            var explained: String?
            var added: String?
            let action: String
            // Each sequence opens with two sends, so that a short one has rows to work on.
            switch sent < 2 ? 0 : rng.next(13) {
            case 0, 1:
                action = "send"
                sent += 1
                let row = "r\(sent)"
                let prompt = rng.next(2) == 0 ? "alpha" : "beta"
                let project: String? = [Optional("x"), "y", "x", "y", nil][rng.next(5)]
                let host: String? = rng.next(3) == 0 ? nil : macs[rng.next(macs.count)]
                ledger.enqueue(PendingDispatch(id: row, prompt: prompt, composerText: prompt, project: project, provider: .claude,
                                               hostId: host, connection: connection, knownSessions: known(prompt), createdAtSecs: now))
                attempt(row: row, prompt: prompt, project: project, host: host)
                added = row
            case 2, 3, 4:
                action = "session listed"
                let window = PendingDispatch.lateSessionWindowSecs
                let time = now
                guard let index = pick({ $0.opens && $0.session == nil && time <= $0.sentAt + window && ($0.reply == .silent || !$0.heardBack) })
                else { return nil }
                store(index)
            case 5, 6:
                action = "daemon reply"
                guard let index = pick({ !$0.heardBack && $0.reply != .silent }) else { return nil }
                attempts[index].heardBack = true
                if attempts[index].opens, attempts[index].session == nil { store(index) }
                let row = attempts[index].row
                if attempts[index].reply == .names, let key = attempts[index].session, let at = sessionKeys.firstIndex(of: key) {
                    let task = sessions[at]
                    // The reply carries the session, so it is listed with the answer.
                    if !listedKeys.contains(key) {
                        listed.append(task)
                        listedKeys.append(key)
                    }
                    ledger.resolve(row, with: task)
                    settled.insert(key)
                    explained = row
                } else {
                    ledger.fail(row, message: "refused", cause: .refused, tasks: listed)
                }
            case 7, 8:
                action = "timeout"
                guard let index = pick({ !$0.heardBack && $0.reply == .silent }) else { return nil }
                attempts[index].heardBack = true
                ledger.fail(attempts[index].row, message: "no answer", cause: .timedOut, tasks: listed)
            case 9:
                action = "retry"
                guard let row = pickFailedRow(),
                      ledger.requeue(row.id, nowSecs: now, knownSessions: known(row.prompt)) != nil else { return nil }
                attempt(row: row.id, prompt: row.prompt, project: row.project, host: row.hostId)
            case 10:
                action = "dismiss"
                guard let row = pickFailedRow() else { return nil }
                ledger.remove(row.id)
                explained = row.id
            case 11:
                action = "time passes"
                now += [1, 7, 60, 60, 400, 1_000][rng.next(6)]
            default:
                action = current ? "list goes stale" : "list loads"
                if current {
                    current = false
                    if rng.next(2) == 0 { (listed, listedKeys) = ([], []) }
                } else {
                    current = true
                    (listed, listedKeys) = (sessions, sessionKeys)
                }
            }
            let mid = ledger
            ledger.reconcile(tasks: listed, scope: scope)
            return check(before: before, mid: mid, explained: explained, added: added).map { "after \(action): \($0)" }
        }

        /// The test's own reading of "this session could be this row's".
        private func fits(_ row: PendingDispatch, _ at: Int) -> Bool {
            let task = listed[at]
            let window = PendingDispatch.lateSessionWindowSecs
            let tolerance = PendingDispatchLedger.clockToleranceSecs
            return row.connection == connection && task.prompt == row.prompt
                && (row.project == nil || row.project == task.project)
                && (row.hostId == nil || task.hostId == nil || row.hostId == task.hostId)
                && row.knownSessions?.contains(listedKeys[at]) != true
                && task.createdAtSecs + tolerance >= row.sentAtSecs
                && task.createdAtSecs <= row.sentAtSecs + window + tolerance
        }

        /// Why `row` should not have been replaced by `task`, or nil when every condition held.
        private func adoptionFault(_ row: PendingDispatch, _ at: Int, in mid: PendingDispatchLedger) -> String? {
            let task = listed[at], key = listedKeys[at]
            guard row.mayStillStart else { return "the row was not unanswered" }
            guard current else { return "the session list was not current" }
            guard row.knownSessions != nil else { return "the row recorded no session list" }
            guard task.state != .failed else { return "a failed session replaced a row" }
            guard fits(row, at) else { return "the session does not fit the row" }
            guard mid.pending.filter({ $0.mayStillStart && fits($0, at) }).count == 1 else { return "another unanswered row fits the session" }
            // A failed session that a refused row stands for is that row's failed copy,
            // not a session this row could have opened.
            let free = listed.indices.filter { at in
                guard !settled.contains(listedKeys[at]), mid.hiding[listedKeys[at]] == nil, fits(row, at) else { return false }
                return listed[at].state != .failed || !mid.pending.contains { $0.isFailed && !$0.mayStillStart && fits($0, at) }
            }
            guard free.count == 1 else { return "\(free.count) sessions fit the row" }
            guard !mid.pending.contains(where: { other in
                !other.isFailed && other.prompt == row.prompt && (other.project == nil || row.project == nil || other.project == row.project)
            }) else { return "a request with the same prompt and project was in flight" }
            guard connection.hasPrefix("local:") || hostCount == 1 || (row.hostId != nil && task.hostId == row.hostId)
            else { return "the Mac was in doubt" }
            guard owner[key] == row.id else { return "the session is \(owner[key] ?? "nobody")'s, not \(row.id)'s" }
            return nil
        }

        // These checks only need IDs. Avoid passing entire dispatch records through a
        // predicate for each pair of rows in the before, after and visible lists.
        private func containsRow(_ id: String, in rows: [PendingDispatch]) -> Bool {
            var index = 0
            while index < rows.count {
                if rows[index].id == id { return true }
                index += 1
            }
            return false
        }

        private mutating func check(before: PendingDispatchLedger, mid: PendingDispatchLedger, explained: String?, added: String?) -> String? {
            let after = ledger
            for row in before.pending where !containsRow(row.id, in: after.pending) {
                if row.id == explained { continue }
                guard let midRow = mid.pending.first(where: { $0.id == row.id }) else { return "\(row.id) was removed with no cause" }
                let taken = listed.indices.filter { after.aliases[listedKeys[$0]] == row.id && mid.aliases[listedKeys[$0]] != row.id }
                guard taken.count == 1 else { return "\(row.id) was removed and \(taken.count) sessions took its place" }
                if let fault = adoptionFault(midRow, taken[0], in: mid) { return "\(row.id) became \(listedKeys[taken[0]]): \(fault)" }
                settled.insert(listedKeys[taken[0]])
                adoptions += 1
            }
            for row in after.pending where row.id != added && !containsRow(row.id, in: before.pending) {
                return "\(row.id) appeared"
            }
            let hiding = after.hiding
            for (key, by) in hiding {
                guard let at = listedKeys.firstIndex(of: key) else { return "\(key) is hidden and not listed" }
                guard listed[at].state == .failed else { return "\(key) is hidden and did not fail" }
                guard containsRow(by, in: after.pending) else { return "\(key) is hidden behind no row" }
            }
            hiddenSeen += hiding.count
            guard !after.pending.isEmpty else { return nil }
            // Every row is on screen, as itself or as the listed session it is shown as,
            // and can be dismissed: taking each away leaves nothing behind.
            let visible = after.visible(selectedHostId: nil, connection: connection)
            var copy = after
            for row in after.pending {
                if !containsRow(row.id, in: visible) {
                    guard !row.isFailed, let key = row.linkedTask, after.aliases[key] == row.id, listedKeys.contains(key)
                    else { return "\(row.id) is not listed and no listed session stands for it" }
                }
                guard copy.remove(row.id) != nil, !copy.hiding.values.contains(row.id) else { return "\(row.id) could not be dismissed" }
            }
            guard copy.pending.isEmpty, copy.hiding.isEmpty else { return "dismissing every row left something behind" }
            return nil
        }
    }

    private static func simulate(_ seeds: ClosedRange<UInt64>) -> (adoptions: Int, hidden: Int, sent: Int, fault: String?) {
        var adoptions = 0
        var hidden = 0
        var sent = 0
        for seed in seeds {
            var world = World(seed: seed)
            for step in 0..<18 {
                if let fault = world.step() {
                    return (adoptions, hidden, sent, "seed \(seed) step \(step) \(fault)")
                }
            }
            adoptions += world.adoptions
            hidden += world.hiddenSeen
            sent += world.sent
        }
        return (adoptions, hidden, sent, nil)
    }

    func testNoPromptIsLostAcrossSeededSequences() async {
        // Worlds are independent. Keep each seed's steps together and report the first fault in seed order.
        async let first = Self.simulate(1...60)
        async let second = Self.simulate(61...120)
        async let third = Self.simulate(121...180)
        async let fourth = Self.simulate(181...240)
        let batches = await [first, second, third, fourth]
        if let fault = batches.compactMap(\.fault).first { return XCTFail(fault) }
        let adoptions = batches.reduce(0) { $0 + $1.adoptions }
        let hidden = batches.reduce(0) { $0 + $1.hidden }
        let sent = batches.reduce(0) { $0 + $1.sent }
        // The sequences reach the cases they are there for.
        XCTAssertGreaterThan(adoptions, 30)
        XCTAssertGreaterThan(hidden, 30)
        XCTAssertGreaterThan(sent, 600)
    }
}
