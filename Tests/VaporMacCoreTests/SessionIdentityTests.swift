// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class SessionIdentityTests: XCTestCase {
    #if canImport(ObjectiveC)
    /// Exercise the same range reads as a draft stored in pieces without a text view.
    private final class SegmentedText: NSString {
        private var units: [UInt16] = []

        convenience init(_ units: [UInt16]) {
            self.init()
            self.units = units
        }

        override var length: Int { units.count }
        override func character(at index: Int) -> unichar { units[index] }
        override func copy(with zone: NSZone? = nil) -> Any { self }
    }

    func testEditorRangesMatchAcrossFoundationReadBoundaries() throws {
        let text = Array(repeating: UInt16(0x6771), count: 1_537)
        let before = SegmentedText(text) as String
        for index in [0, 1, 511, 512, 513, 1_023, 1_024, 1_025, 1_536] {
            for replacement: [UInt16] in [[], [0], [0xd83e, 0xdded], [0x6771, 0x6771]] {
                var changed = text
                changed.replaceSubrange(index...index, with: replacement)
                let after = SegmentedText(changed) as String
                let edges = try XCTUnwrap(PromptTextEdit.contiguousEdges(before, after))
                XCTAssertEqual(edges.0, zip(text, changed).prefix(while: { $0 == $1 }).count)
                XCTAssertEqual(edges.1, zip(text.reversed(), changed.reversed()).prefix(while: { $0 == $1 }).count)
                XCTAssertFalse(SessionIdentity.same(before, after))
                let hint = NSRange(location: index, length: 1)
                let edit = PromptTextEdit(from: before, to: after, replacing: hint)
                XCTAssertEqual(edit.old, hint)
                XCTAssertEqual(edit.new, NSRange(location: index, length: replacement.count))
            }
        }
        XCTAssertTrue(SessionIdentity.same(before, SegmentedText(text) as String))
        XCTAssertTrue(SessionIdentity.same(before, before))
    }

    func testSurrogatePairSplitBetweenReadsUsesSwiftsRepairedText() {
        let side = Array(repeating: UInt16(0x6771), count: 511)
        func bridge(_ units: [UInt16]) -> String { SegmentedText(side + units + side) as String }
        for a in [[UInt16(0xd800), 0xdc00], [0xd800, 0xfffd], [0xfffd, 0xdc00]] {
            for b in [[UInt16(0xd800), 0xdc01], [0xfffd, 0xfffd], [0xd801, 0xdc00]] {
                let lhs = bridge(a), rhs = bridge(b)
                let x = String(decoding: side + a + side, as: UTF16.self)
                let y = String(decoding: side + b + side, as: UTF16.self)
                XCTAssertEqual(SessionIdentity.same(lhs, rhs), x.utf8.elementsEqual(y.utf8))
                XCTAssertEqual(PromptTextEdit(from: lhs, to: rhs), PromptTextEdit(from: x, to: y))
            }
        }
    }
    #endif

    private let mode = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture")
    private let first = "caf\u{e9}"
    private let second = "cafe\u{301}"

    private func row(_ host: String?, _ id: String, _ name: String = "Sample", wrapper: String? = nil,
                     updated: UInt64 = 2) -> TaskRecord {
        TaskRecord(id: id, prompt: "Review", title: name, provider: .codex, cwd: "/fixture", project: "demo",
                   rexSession: "main", sessionId: wrapper, state: .idle, headline: "Ready", createdAtSecs: 1, updatedAtSecs: updated, hostId: host)
    }

    private func mac(_ id: String, _ name: String, online: Bool) -> HostSummary {
        HostSummary(hostId: id, name: name, online: online, lastSeenSecs: 2, projectCount: 1, activeTasks: 1)
    }

    // spec[verify sync.compat.released-apps+2]
    func testSessionTextEqualityPreservesExactSpellingAndPresence() {
        let long = String(repeating: "Review this paragraph.\n", count: 256)
        let copied = String(decoding: Array(long.utf8), as: UTF8.self)
        let values: [String?] = [nil, "", "\0", "a\0b", "a\0c", first, second, "👩🏽‍💻",
                                 long, copied, long + first, long + second, long + "x", long + "y"]
        for a in values {
            for b in values {
                XCTAssertEqual(SessionIdentity.same(a, b), a.map { Array($0.utf8) } == b.map { Array($0.utf8) })
            }
        }
    }

    // spec[verify sync.compat.released-apps+2]
    func testBridgedEditorTextUsesExactCodeUnits() {
        let prefix = String(repeating: "🧭京\0", count: 32)
        func bridge(_ text: String) -> String {
            let units = Array(text.utf16)
            return NSString(characters: units, length: units.count) as String
        }
        let a = prefix + "e\u{301}\u{327}"
        let b = prefix + "e\u{327}\u{301}"
        XCTAssertEqual(a, b)
        XCTAssertTrue(SessionIdentity.same(bridge(a), a))
        XCTAssertFalse(SessionIdentity.same(bridge(a), bridge(b)))
        XCTAssertFalse(SessionIdentity.same(b, bridge(a)))
        XCTAssertFalse(SessionIdentity.same(bridge(a), bridge(a + "\0")))
        #if canImport(ObjectiveC)
        // The bridge may preserve isolated halves which Swift reads as U+FFFD.
        let units = Array(prefix.utf16)
        func raw(_ tail: [UInt16]) -> String {
            let text = units + tail
            return NSString(characters: text, length: text.count) as String
        }
        XCTAssertTrue(SessionIdentity.same(raw([0xd800]), raw([0xfffd])))
        XCTAssertTrue(SessionIdentity.same(raw([0x41, 0xdc00]), raw([0x41, 0xfffd])))
        XCTAssertFalse(SessionIdentity.same(raw([0xd800, 0xdc00]), raw([0xd800, 0xfffd])))
        #endif
    }

    // spec[verify sync.compat.released-apps+2]
    func testLocalAndPairedKeysAreDistinctWithoutChangingOrdinaryIDsOrWireBytes() throws {
        for plain in ["", "task-123-4", "x\0y", "a\u{7f}"] {
            XCTAssertEqual(SessionIdentity.component(plain), plain)
        }
        for escaped in ["%", "a:b", "x%y", first, second, "a🧭", String(repeating: "x", count: 32) + ":"] {
            XCTAssertEqual(SessionIdentity.component(escaped), "%" + Data(escaped.utf8).base64EncodedString())
        }
        XCTAssertEqual(row(nil, "task-123-4").hostIdentity, "task-123-4")
        XCTAssertEqual(row("studio", "task-123-4").hostIdentity, "studio:task-123-4")
        let hosts: [String?] = [nil, "", "a", "a:b", first, second, "%", "%3A"]
        let sessions = ["b:c", "a:b:c", "c", first, second, "%3A", ":", "a:b", "%"]
        let rows = hosts.flatMap { host in sessions.map { row(host, $0) } }
        XCTAssertEqual(Set(rows.map(\.hostIdentity)).count, rows.count)
        let decoded = try JSONDecoder().decode([TaskRecord].self, from: JSONEncoder().encode(rows))
        for (old, fresh) in zip(rows, decoded) {
            XCTAssertEqual(old.hostId.map { Data($0.utf8) }, fresh.hostId.map { Data($0.utf8) })
            XCTAssertEqual(Data(old.id.utf8), Data(fresh.id.utf8))
        }
    }

    func testProjectionAndMenuResolveOnlyTheOriginalPair() throws {
        for (a, b) in [
            (row("left:part", "end", "A"), row("left", "part:end", "B")),
            (row(first, "s", "A"), row(second, "s", "B")),
            (row("h", first, "A"), row("h", second, "B")),
            (row("h", "s", "A"), row(nil, "h:s", "B")),
        ] {
            let task = JSONValue.object(["id": .string(a.id), "host_id": .string(try XCTUnwrap(a.hostId))])
            let wire = JSONValue.object(["sections": .array([.object(["bucket": .string("ready"),
                "rows": .array([.object(["task": task])])])])])
            let groups = try XCTUnwrap(VaporAppCoreBridge.groups(from: wire, tasks: [a, b]))
            XCTAssertEqual(groups.ready.first?.title, "A")
            let menu = SessionRowMenuTarget(a, mode: mode)
            XCTAssertNil(menu.record(in: [b], mode: mode))
            XCTAssertEqual(menu.record(in: [b, a], mode: mode)?.title, "A")
            XCTAssertFalse(a.hasSameArchiveBinding(as: b))
        }
    }

    func testMalformedHostNeverFallsBackToABareLocalRecord() {
        let task = JSONValue.object(["id": .string("same"), "host_id": .int(7)])
        let wire = JSONValue.object(["sections": .array([.object(["bucket": .string("ready"),
            "rows": .array([.object(["task": task])])])])])
        XCTAssertNil(VaporAppCoreBridge.groups(from: wire, tasks: [row(nil, "same")]))
    }

    func testDuplicateProjectedRowsAndBucketsCannotHideOrRepeatARecord() {
        let rows = [row("studio", "one"), row("studio", "two")]
        func section(_ bucket: String, _ id: String) -> JSONValue {
            let identity = JSONValue.object(["host_id": .string("studio"), "id": .string(id)])
            return .object(["bucket": .string(bucket), "rows": .array([.object(["task": identity])])])
        }
        for extra in [section("ready", "two"), section("working", "one")] {
            let wire = JSONValue.object(["sections": .array([section("ready", "one"), extra])])
            XCTAssertNil(VaporAppCoreBridge.groups(from: wire, tasks: rows))
        }
    }

    func testWrapperReplacementClosesTheMenuAndSeparatesSessionActivity() {
        let a = row("studio", "same", wrapper: first), b = row("studio", "same", wrapper: second)
        XCTAssertNotEqual(SessionKey(task: a), SessionKey(task: b))
        XCTAssertNil(SessionRowMenuTarget(a, mode: mode).record(in: [b], mode: mode))
        XCTAssertFalse(a.hasSameArchiveBinding(as: b))
    }

    func testNormalizationDoesNotKeepAPreviousPageOrCachedRecord() throws {
        let client = VaporClient(mode: mode)
        func scope(_ host: String?, _ catalog: String) -> SessionHistoryScope {
            .init(client: client, hostID: host, hosts: [mac(catalog, "Studio", online: true)])
        }
        XCTAssertNotEqual(scope(first, "studio"), scope(second, "studio"))
        XCTAssertNotEqual(scope(nil, first), scope(nil, second))
        let bridge = VaporAppCoreBridge(explicitLibraryPath: "/fixture/absent")
        for (a, b) in [(row(first, "s"), row(second, "s")), (row("h", first), row("h", second))] {
            _ = bridge.sessionGroups([a], query: "")
            let fresh = try XCTUnwrap(bridge.sessionGroups([b], query: "").ready.first)
            XCTAssertEqual(fresh.hostId.map { Data($0.utf8) }, b.hostId.map { Data($0.utf8) })
            XCTAssertEqual(Data(fresh.id.utf8), Data(b.id.utf8))
        }
    }

    func testAmbiguousRowsCannotBeUsedForAMenuAction() {
        let a = row("studio", "same", "A"), b = row("studio", "same", "B")
        XCTAssertNil(SessionRowMenuTarget(a, mode: mode).record(in: [a, b], mode: mode))
    }

    func testSnapshotFilterUpdateDismissalAndAvailabilityStayWithTheSelectedMac() {
        let a = row(first, "same", "A"), b = row(second, "same", "B")
        var state = PoolState(connection: .connected(hasInitialSnapshot: true),
                              hosts: [mac(second, "Laptop", online: true), mac(first, "Studio", online: false)],
                              selectedHostId: first)
        PoolReducer.setTasks(state: &state, tasks: [a, b])
        XCTAssertEqual(state.tasks.count, 2)
        XCTAssertEqual(state.filteredTasks.map(\.title), ["A"])
        XCTAssertEqual(state.hostName(for: first), "Studio")
        XCTAssertFalse(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: first))
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(row(second, "same", "Wrong host")), nowSecs: 2, hostId: first)
        XCTAssertEqual(Set(state.tasks.map(\.title)), ["A", "B"])
        PoolReducer.removeDismissedTask(state: &state, taskId: "same", hostId: first)
        XCTAssertEqual(state.tasks.map(\.title), ["B"])
        PoolReducer.setHosts(state: &state, hosts: [mac(second, "Laptop", online: true)])
        XCTAssertNil(state.selectedHostId)
    }

    func testExactUpdateRemovalAndDismissalWinOverANewerBareRow() {
        let bare = row(nil, "same", "Local", updated: 6)
        let paired = row("studio", "same", "Remote")
        var state = PoolState()
        for dismiss in [true, false] {
            PoolReducer.setTasks(state: &state, tasks: [paired, bare])
            _ = PoolReducer.reduce(state: &state, event: .taskUpdated(row(nil, "same", "Updated", updated: 4)),
                                   nowSecs: 4, hostId: "studio")
            XCTAssertEqual(state.tasks.map(\.title), ["Local", "Updated"])
            if dismiss {
                PoolReducer.removeDismissedTask(state: &state, taskId: "same", hostId: "studio")
            } else {
                _ = PoolReducer.reduce(state: &state, event: .taskRemoved(taskId: "same"), nowSecs: 7, hostId: "studio")
            }
            XCTAssertEqual(state.tasks, [bare])
        }
    }

    func testBareEventsCannotChooseBetweenHostsOrEraseTheOnlyKnownHost() {
        var state = PoolState()
        let hosts = [row("studio", "same"), row("laptop", "same")]
        PoolReducer.setTasks(state: &state, tasks: hosts)
        let before = state.tasks
        let update = PoolEvent.taskUpdated(row(nil, "same", "Changed", updated: 4))
        XCTAssertTrue(PoolReducer.reduce(state: &state, event: update, nowSecs: 4).isEmpty)
        XCTAssertEqual(state.tasks, before)
        _ = PoolReducer.reduce(state: &state, event: .taskRemoved(taskId: "same"), nowSecs: 5)
        XCTAssertEqual(state.tasks, before)
        PoolReducer.removeDismissedTask(state: &state, taskId: "same", hostId: nil)
        XCTAssertEqual(state.tasks, before)

        PoolReducer.setTasks(state: &state, tasks: [hosts[0]])
        _ = PoolReducer.reduce(state: &state, event: update, nowSecs: 4)
        XCTAssertEqual(state.tasks.map(\.title), ["Changed"])
        XCTAssertEqual(state.tasks.first?.hostId, "studio")
        PoolReducer.removeDismissedTask(state: &state, taskId: "same", hostId: nil)
        XCTAssertTrue(state.tasks.isEmpty)
    }

    func testALaterExactMatchWinsAfterAmbiguousHostsAndEquivalentSpellings() {
        let others = [row("studio", first, "A"), row("laptop", first, "B"),
                      row(first, second, "Other ID"), row(second, first, "Other Mac")]
        var state = PoolState()
        state.tasks = others + [row(first, first, "Exact")]
        PoolReducer.removeDismissedTask(state: &state, taskId: first, hostId: first)
        XCTAssertEqual(state.tasks, others)

        state.tasks.append(row(nil, first, "Bare"))
        _ = PoolReducer.reduce(state: &state, event: .taskRemoved(taskId: first), nowSecs: 4)
        XCTAssertEqual(state.tasks, others)
        _ = PoolReducer.reduce(state: &state, event: .taskRemoved(taskId: first), nowSecs: 5)
        XCTAssertEqual(state.tasks, others)
    }

    func testTaskCapDoesNotDependOnTheInputOrderForTiedIDs() {
        for pair in [[row("studio", "same"), row("laptop", "same")], [row("studio", first), row("studio", second)]] {
            let left = PoolReducer.sortAndCapTasks(pair, limit: 1)
            let right = PoolReducer.sortAndCapTasks(pair.reversed(), limit: 1)
            XCTAssertEqual(left.map(\.hostIdentity), right.map(\.hostIdentity))
        }
    }

    // spec[verify session.grid.pin] spec[verify session.archive.list]
    func testBareMarksRemainBoundToTheRecordedMacAfterALocalHostChange() throws {
        let bare = row(nil, "same")
        for (old, new) in [("old", "new"), (first, second)] {
            var marks = SessionMarks(localHostId: old)
            marks.update(bare, nowMs: 1) { $0.pinned = true }
            var next = try JSONDecoder().decode(SessionMarks.self, from: JSONEncoder().encode(marks))
            next.localHostId = new
            XCTAssertFalse(next.isPinned(bare))
            XCTAssertFalse(SessionMarks.Lookup(next).isPinned(bare))
            next.update(bare, nowMs: 2) { $0.archivedAtMs = 2 }
            XCTAssertEqual(next.sessions.count, 2)
            var saved = try JSONDecoder().decode(SessionMarks.self, from: JSONEncoder().encode(next))
            saved.localHostId = new
            let index = SessionMarks.Lookup(saved)
            XCTAssertTrue(index.isArchived(bare))
            XCTAssertFalse(index.isPinned(bare))
            XCTAssertTrue(index.isPinned(row(old, "same")))
            XCTAssertFalse(index.isArchived(row(old, "same")))
            XCTAssertTrue(index.isArchived(row(new, "same")))
            saved.update(bare, nowMs: 3) { $0.archivedAtMs = nil }
            XCTAssertEqual(saved.sessions.count, 1)
            XCTAssertFalse(saved.isPinned(bare))
            saved.localHostId = old
            XCTAssertTrue(saved.isPinned(bare))
        }
    }

    // spec[verify session.grid.pin] spec[verify session.archive.list]
    func testLegacyGridKeysFollowStoredFieldsAcrossTwoSaves() throws {
        let a = row("left:part", "end"), b = row("left", "part:end")
        let local = row(nil, "left:part:end")
        let old = SessionMarks(sessions: [
            "left:part:end": SessionMark(taskId: "end", hostId: "left:part", pinned: true),
            "local:row": SessionMark(taskId: "local:row", hostId: "studio", pinned: true)
        ])
        var loaded = try JSONDecoder().decode(SessionMarks.self, from: JSONEncoder().encode(old))
        XCTAssertTrue(loaded.isPinned(a))
        XCTAssertTrue(loaded.isPinned(row(nil, "local:row")))
        XCTAssertFalse(loaded.isPinned(b))
        XCTAssertFalse(loaded.isPinned(local))
        loaded.update(b, nowMs: 1) { $0.archivedAtMs = 1 }
        let saved = try JSONDecoder().decode(SessionMarks.self, from: JSONEncoder().encode(loaded))
        let index = SessionMarks.Lookup(saved)
        XCTAssertTrue(index.isPinned(a))
        XCTAssertFalse(index.isArchived(a))
        XCTAssertFalse(index.isPinned(b))
        XCTAssertTrue(index.isArchived(b))
    }

    func testOldDispatchKeysRemainExcludedAndAnotherHostCannotClaimThePrompt() {
        let scope = PendingDispatchLedger.Scope(connection: "fixture", hostCount: 2, sessionsCurrent: true)
        func matches(_ task: TaskRecord, host: String, known: Set<String>) -> Bool {
            let pending = PendingDispatch(id: "draft", prompt: "Review", composerText: "Review", project: "demo",
                                          provider: .codex, hostId: host, connection: "fixture", knownSessions: known, createdAtSecs: 1)
            return PendingDispatchLedger.matches(pending, task, key: task.hostIdentity, scope: scope)
        }
        XCTAssertFalse(matches(row("left:part", "end"), host: "left:part", known: ["left:part:end"]))
        XCTAssertFalse(matches(row(second, "same"), host: first, known: []))
        XCTAssertTrue(matches(row(second, "same"), host: second, known: []))
    }

    func testPendingDraftOnlyAppearsOnItsExactHost() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(PendingDispatch(id: "draft", prompt: "Review", composerText: "Review", project: "demo",
                                       provider: .codex, hostId: first, connection: "fixture", knownSessions: [], createdAtSecs: 1))
        XCTAssertTrue(ledger.visible(selectedHostId: second).isEmpty)
        XCTAssertEqual(ledger.visible(selectedHostId: first).map(\.id), ["draft"])
    }

    #if canImport(CryptoKit)
    // spec[verify session.archive.list]
    @MainActor
    func testOlderSealedArchiveKeepsTheOriginalMacAfterReopening() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try XCTUnwrap(PairedDeviceCache(mode: mode, directory: folder, domain: "town.vapor.session-archive.v1"))
        let a = row("left:part", "end"), b = row("left", "part:end")
        let old = try XCTUnwrap(CompanionArchivedSession(task: a))
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        fields["id"] = "left:part:end"
        let legacy = try JSONDecoder().decode(CompanionArchivedSession.self, from: JSONSerialization.data(withJSONObject: fields))
        try file.write(["left:part:end": legacy], name: "archived-sessions-v1")
        let archive = CompanionSessionArchive(directory: folder)
        let loaded = try await archive.entries(mode)
        XCTAssertEqual(loaded[a.hostIdentity]?.id, a.hostIdentity)
        XCTAssertNil(loaded[b.hostIdentity])
        _ = try await archive.update(try XCTUnwrap(CompanionArchivedSession(task: b)), archived: true, mode: mode)
        let reopened = try await archive.entries(mode)
        XCTAssertEqual(reopened.count, 2)
        XCTAssertTrue(reopened[a.hostIdentity]?.matches(a) == true)
        XCTAssertTrue(reopened[b.hostIdentity]?.matches(b) == true)
    }
    #endif
}
