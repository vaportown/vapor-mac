// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class SessionIdentityTests: XCTestCase {
    private let mode = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture")
    private let first = "caf\u{e9}"
    private let second = "cafe\u{301}"

    private func row(_ host: String?, _ id: String, _ name: String = "Sample", wrapper: String? = nil) -> TaskRecord {
        TaskRecord(id: id, prompt: "Review", title: name, provider: .codex, cwd: "/fixture", project: "demo",
                   rexSession: "main", sessionId: wrapper, state: .idle, headline: "Ready", createdAtSecs: 1, updatedAtSecs: 2, hostId: host)
    }

    private func mac(_ id: String, _ name: String, online: Bool) -> HostSummary {
        HostSummary(hostId: id, name: name, online: online, lastSeenSecs: 2, projectCount: 1, activeTasks: 1)
    }

    // spec[verify sync.compat.released-apps+2]
    func testLocalAndPairedKeysAreDistinctWithoutChangingOrdinaryIDsOrWireBytes() throws {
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
