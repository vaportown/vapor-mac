// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class SurfaceConnectionTests: XCTestCase, @unchecked Sendable {
    func testSyncHintPreservesItsSequenceAndDoesNotApplyRowsToTheLiveHost() throws {
        let bytes = Data(#"{"kind":"event","sequence":2,"body":{"type":"sync_delta","serverSeq":9007199254740993,"changes":[{"id":"foreign"}]}}"#.utf8)
        let frame = try JSONDecoder().decode(SurfaceFrame.self, from: bytes)
        guard case .syncDelta(let sequence) = frame.change else { return XCTFail("missing sync hint") }
        XCTAssertEqual(sequence, 9_007_199_254_740_993)
        var feed = SurfaceFeed(), state = PoolState()
        let update = feed.apply(frame, state: &state, now: 100)
        XCTAssertTrue(state.tasks.isEmpty)
        XCTAssertFalse(update.confirmedTasks)
    }

    // spec[verify ui.action.primary]
    func testReconnectRequiresAHostListFromTheNewConnection() throws {
        let old = HostSummary(hostId: "old", name: "Old", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        let next = HostSummary(hostId: "next", name: "Next", online: false, lastSeenSecs: 2, projectCount: 0, activeTasks: 0)
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [old], selectedHostId: "old")
        var feed = SurfaceFeed()
        func apply(_ raw: String) throws -> SurfaceUpdate {
            try feed.apply(JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8)), state: &state, now: 4)
        }
        XCTAssertTrue(state.hasCurrentHosts)
        _ = try apply(#"{"kind":"reconnecting","sequence":4,"attempt":1,"delay_ms":1000}"#)
        XCTAssertFalse(state.hasCurrentHosts)
        _ = try apply(#"{"kind":"connecting","sequence":5}"#)
        _ = try apply(#"{"kind":"connected","sequence":6}"#)
        let pool = String(decoding: try JSONEncoder().encode(PoolSnapshot(generatedAtSecs: 4, accounts: [])), as: UTF8.self)
        _ = try apply(#"{"kind":"http","resource":"snapshot","sequence":7,"started_sequence":3,"status":200,"body":\#(pool)}"#)
        XCTAssertFalse(state.hasInitialSnapshot)
        _ = try apply(#"{"kind":"http","resource":"snapshot","sequence":8,"started_sequence":6,"status":200,"body":\#(pool)}"#)
        XCTAssertTrue(state.hasInitialSnapshot)
        XCTAssertFalse(state.hasCurrentHosts)
        let rows = String(decoding: try JSONEncoder().encode([next]), as: UTF8.self)
        let late = try apply(#"{"kind":"http","resource":"hosts","sequence":9,"started_sequence":3,"status":200,"body":\#(rows)}"#)
        XCTAssertFalse(late.confirmedCatalog)
        XCTAssertFalse(late.confirmedHosts)
        XCTAssertEqual(state.hosts, [old])
        XCTAssertEqual(state.selectedHostId, "old")
        XCTAssertNil(state.uniqueHost("old"))
        let fresh = try apply(#"{"kind":"http","resource":"hosts","sequence":10,"started_sequence":6,"status":200,"body":\#(rows)}"#)
        XCTAssertTrue(fresh.confirmedCatalog)
        XCTAssertTrue(fresh.confirmedHosts)
        XCTAssertTrue(state.hasCurrentHosts)
        XCTAssertNil(state.selectedHostId)
        XCTAssertEqual(state.uniqueHost("next"), next)
        _ = try apply(#"{"kind":"stopped","sequence":11}"#)
        XCTAssertFalse(state.hasCurrentHosts)
    }

    func testHostLookupUsesExactNonemptyIDsAndWaitsForBothResources() throws {
        let a = "caf\u{e9}", b = "cafe\u{301}"
        func host(_ id: String, _ name: String) -> HostSummary {
            HostSummary(hostId: id, name: name, online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        }
        let first = host(a, "First"), second = host(b, "Second")
        var state = PoolState()
        var feed = SurfaceFeed()
        func apply(_ raw: String) throws -> SurfaceUpdate {
            try feed.apply(JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8)), state: &state, now: 4)
        }
        _ = try apply(#"{"kind":"connected","sequence":1}"#)
        let rows = String(decoding: try JSONEncoder().encode([first, second, host("", "Blank")]), as: UTF8.self)
        let fresh = try apply(#"{"kind":"http","resource":"hosts","sequence":2,"started_sequence":1,"status":200,"body":\#(rows)}"#)
        XCTAssertTrue(fresh.confirmedHosts)
        XCTAssertFalse(state.hasCurrentHosts)
        XCTAssertNil(state.uniqueHost(a))
        let pool = String(decoding: try JSONEncoder().encode(PoolSnapshot(generatedAtSecs: 4, accounts: [])), as: UTF8.self)
        _ = try apply(#"{"kind":"http","resource":"snapshot","sequence":3,"started_sequence":1,"status":200,"body":\#(pool)}"#)
        XCTAssertTrue(state.hasCurrentHosts)
        XCTAssertEqual(state.uniqueHost(a)?.name, "First")
        XCTAssertEqual(state.uniqueHost(b)?.name, "Second")
        XCTAssertNil(state.uniqueHost(nil))
        XCTAssertNil(state.uniqueHost(""))
        PoolReducer.setHosts(state: &state, hosts: [first, first, second])
        XCTAssertNil(state.uniqueHost(a))
        XCTAssertEqual(state.uniqueHost(b)?.name, "Second")
        state.subscriptionRequired = true
        XCTAssertNil(state.uniqueHost(b))
    }

    func testHTTPFallbackWhileWaitingForTheFirstSocketCanShowSessions() throws {
        var state = PoolState(), feed = SurfaceFeed()
        func apply(_ raw: String) throws -> SurfaceUpdate {
            let frame = try JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8))
            return feed.apply(frame, state: &state, now: 100)
        }
        _ = try apply(#"{"kind":"connecting","sequence":1}"#)
        _ = try apply(#"{"kind":"reconnecting","sequence":2,"attempt":1,"delay_ms":500}"#)
        XCTAssertTrue(try apply(#"{"kind":"http","sequence":3,"started_sequence":0,"status":200,"resource":"tasks","body":[]}"#).loadedSessionList)
        XCTAssertTrue(try apply(#"{"kind":"http","sequence":4,"started_sequence":0,"status":200,"resource":"projects","body":[]}"#).confirmedCatalog)
        XCTAssertEqual(try apply(#"{"kind":"http","sequence":5,"started_sequence":0,"status":200,"resource":"health","body":{"status":"ok","version":"initial"}}"#).daemonVersion, "initial")
        XCTAssertFalse(state.hasCurrentHosts)
        _ = try apply(#"{"kind":"connected","sequence":6}"#)
        _ = try apply(#"{"kind":"reconnecting","sequence":7,"attempt":1,"delay_ms":500}"#)
        XCTAssertFalse(try apply(#"{"kind":"http","sequence":8,"started_sequence":6,"status":200,"resource":"tasks","body":[]}"#).loadedSessionList)
        _ = try apply(#"{"kind":"connecting","sequence":9}"#)
        XCTAssertTrue(try apply(#"{"kind":"http","sequence":10,"started_sequence":7,"status":200,"resource":"tasks","body":[]}"#).loadedSessionList)
    }

    func testAnOldResponseCannotConfirmTheNewCatalogOrVersion() throws {
        var state = PoolState(), feed = SurfaceFeed()
        func apply(_ raw: String) throws -> SurfaceUpdate {
            let frame = try JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8))
            return feed.apply(frame, state: &state, now: 100)
        }
        _ = try apply(#"{"kind":"reconnecting","sequence":2,"attempt":1,"delay_ms":500}"#)
        _ = try apply(#"{"kind":"connected","sequence":3}"#)
        XCTAssertFalse(try apply(#"{"kind":"http","sequence":4,"started_sequence":1,"status":200,"resource":"projects","body":[]}"#).confirmedCatalog)
        XCTAssertNil(try apply(#"{"kind":"http","sequence":5,"started_sequence":1,"status":200,"resource":"health","body":{"status":"ok","version":"old"}}"#).daemonVersion)
        XCTAssertTrue(try apply(#"{"kind":"http","sequence":6,"started_sequence":3,"status":200,"resource":"projects","body":[]}"#).confirmedCatalog)
        XCTAssertEqual(try apply(#"{"kind":"http","sequence":7,"started_sequence":3,"status":200,"resource":"health","body":{"status":"ok","version":"current"}}"#).daemonVersion, "current")
    }

    func testLargeSessionListPreservesWireTiesAndUnshownRequestsAcrossEventReplay() throws {
        func task(_ id: String, _ title: String, host: String = "a", time: UInt64 = 9, waiting: Bool = false) -> TaskRecord {
            TaskRecord(id: id, prompt: title, title: title, provider: .codex, cwd: "/tmp", project: "local",
                       rexSession: "fixture", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: time,
                       hostId: host, attention: waiting ? .init(kind: .permission, message: "Review", sinceSecs: time) : nil)
        }
        let old = task("old", "Older", time: 2, waiting: true)
        let removed = task("gone", "Removed", time: 1, waiting: true)
        var tasks = (0..<PoolState.maxTrackedTasks).map { task("other-\($0)", "Other") }
        tasks += [old, removed, task("same", "First", time: 12, waiting: true), task("same", "Last", time: 12),
                  task("same", "Stale", time: 11, waiting: true), task("same", "Other host", host: "b", time: 12)]
        let body = String(decoding: try JSONEncoder().encode(tasks), as: UTF8.self)
        let bytes = Data(#"{"kind":"http","sequence":11,"started_sequence":9,"status":200,"resource":"tasks","body":\#(body)}"#.utf8)
        let frame = try JSONDecoder().decode(SurfaceFrame.self, from: bytes)
        guard case .tasks(let received) = frame.change else { return XCTFail("Expected a task list") }
        XCTAssertEqual(received, tasks)
        var state = PoolState(), feed = SurfaceFeed()
        let removal = Data(#"{"kind":"event","sequence":10,"body":{"type":"task_removed","task_id":"gone","host_id":"a"}}"#.utf8)
        _ = feed.apply(try JSONDecoder().decode(SurfaceFrame.self, from: removal), state: &state, now: 14)
        let update = feed.apply(frame, state: &state, now: 15)
        XCTAssertEqual(state.tasks.count, PoolState.maxTrackedTasks)
        XCTAssertEqual(state.tasks.prefix(2).map(\.title), ["Last", "Other host"])
        XCTAssertFalse(state.tasks.contains { $0.id == old.id })
        XCTAssertEqual(update.listedNeedsYou?.openIdentifiers, [NeedsYouReminders.identifier(for: old)])
        feed.requireTaskRefresh(1)
        XCTAssertFalse(feed.apply(frame, state: &state, now: 16).loadedSessionList)
    }

    func testResourceGenerationsAndEventOrderProtectConfirmedState() throws {
        var state = PoolState(), feed = SurfaceFeed()
        func apply(_ raw: String) throws -> SurfaceUpdate {
            let frame = try JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8))
            return feed.apply(frame, state: &state, now: 100)
        }
        _ = try apply(#"{"kind":"event","sequence":10,"body":{"type":"task_removed","task_id":"gone","host_id":"a"}}"#)
        let older = ["gone", "keep"].map { id in
            TaskRecord(id: id, prompt: id, title: id, provider: .codex, cwd: "/tmp", project: "local", rexSession: "fixture",
                       state: .working, headline: "Running", createdAtSecs: 1, updatedAtSecs: 2, hostId: "a")
        }
        let body = String(decoding: try JSONEncoder().encode(older), as: UTF8.self)
        XCTAssertTrue(try apply(#"{"kind":"http","sequence":11,"started_sequence":9,"status":200,"resource":"tasks","body":\#(body)}"#).confirmedTasks)
        XCTAssertEqual(state.tasks.map(\.id), ["keep"])
        feed.requireTaskRefresh(3)
        XCTAssertFalse(try apply(#"{"kind":"http","sequence":12,"started_sequence":11,"refresh_generation":2,"status":200,"resource":"tasks","body":[]}"#).confirmedTasks)
        XCTAssertTrue(try apply(#"{"kind":"http","sequence":13,"started_sequence":12,"refresh_generation":3,"status":200,"resource":"tasks","body":[]}"#).confirmedTasks)
        _ = try apply(#"{"kind":"reconnecting","sequence":14,"attempt":2,"delay_ms":1800}"#)
        XCTAssertEqual(state.connection, .reconnecting(attempt: 2, nextRetrySecs: 1.8))
        XCTAssertEqual(try apply(#"{"kind":"http","sequence":15,"status":401,"resource":"tasks","body":null}"#).accessError, .unauthorized)
    }

    #if os(macOS) && canImport(VaporCoreBindings)
    func testLiveAppleClientReadsLocalUnixAndAuthenticatedRelay() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let scenario = fixtures.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/scenario-server.py")
        let socket = URL(fileURLWithPath: "/tmp/vapor-fixture-" + UUID().uuidString + ".sock")
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [fixtures.appendingPathComponent("Fixtures/surface-network.py").path, scenario.path, socket.path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }
        let ports = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        XCTAssertEqual(ports.count, 2)
        guard ports.count == 2 else { return }
        let relay = URL(string: "http://127.0.0.1:\(ports[1])/api/relay")!
        let modes: [RelayConnectionMode] = [
            .local(try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:\(ports[0])"))),
            .local(try XCTUnwrap(DaemonEndpoint.parse("unix://" + socket.path))),
            .cloudRelay(baseURL: relay, token: "fixture-only")
        ]
        for mode in modes {
            if case .local(let local) = mode, let path = local.unixSocketPath {
                XCTAssertTrue(FileManager.default.fileExists(atPath: path), "The fixture must own a live Unix listener")
            }
            do {
                let health = try await VaporClient(mode: mode).fetchHealth()
                XCTAssertEqual(health.version, "0.3.1-scenario")
            } catch { XCTFail("Synthetic standalone health over \(mode.displayURLString) failed: \(error)"); return }
            let connection = try SurfaceConnection(mode: mode)
            let deadline = Task {
                try await Task.sleep(for: .seconds(10))
                connection.stop()
            }
            defer { connection.stop(); deadline.cancel() }
            let client = VaporClient(mode: mode).connected(to: connection)
            let tasks: [TaskRecord]
            do { tasks = try await client.fetchTasks() }
            catch { XCTFail("Synthetic host fetch over \(mode.displayURLString) failed: \(error)"); return }
            XCTAssertFalse(tasks.isEmpty)
            var sawUpdate = false, sawHealth = false
            do {
                while let frame = try await connection.next() {
                    if case .event(.snapshot, _) = frame.change { sawUpdate = true }
                    if case .health = frame.change { sawHealth = true }
                    if sawUpdate && sawHealth { break }
                }
            } catch { XCTFail("Synthetic live frame over \(mode.displayURLString) failed: \(error)"); return }
            XCTAssertTrue(sawUpdate && sawHealth)
            if mode.isCloudRelay {
                try await checkRelayInterruption(client, connection: connection)
            }
            connection.stop()
            let ended = try await connection.next()
            XCTAssertNil(ended)
        }
        do {
            _ = try await VaporClient(mode: .cloudRelay(baseURL: relay, token: "denied")).fetchHealth()
            XCTFail("A mismatched bearer must fail")
        } catch let error as VaporClientError { XCTAssertEqual(error, .unauthorized) }
    }

    // spec[verify ui.action.check-before-repeat]
    private func checkRelayInterruption(_ client: VaporClient, connection: SurfaceConnection) async throws {
        do {
            _ = try await client.dispatchTask(.init(prompt: "refuse", hostId: "desk"))
            XCTFail("The launch endpoint refused this request")
        } catch let error as VaporClientError { XCTAssertEqual(error, .unauthorized) }

        // Drain the live SDK stream while the host holds the launch reply.
        async let launch = client.dispatchTask(.init(prompt: "launch", hostId: "desk"))
        var revoked = false
        while let frame = try await connection.next() {
            if case .rejected(.unauthorized) = frame.change { revoked = true }
        }
        XCTAssertTrue(revoked)
        do {
            _ = try await launch
            XCTFail("The host did not return a launch receipt")
        } catch let error as VaporClientError {
            XCTAssertEqual(error, .invalidResponse, "A monitor denial cannot rule out a launch on the host")
        }
        do {
            _ = try await client.dispatchTask(.init(prompt: "later", hostId: "desk"))
            XCTFail("A revoked session cannot launch again")
        } catch let error as VaporClientError { XCTAssertEqual(error, .unauthorized) }
    }
    #endif
}
