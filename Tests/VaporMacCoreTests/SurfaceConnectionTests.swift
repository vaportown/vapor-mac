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
            connection.stop()
            let ended = try await connection.next()
            XCTAssertNil(ended)
        }
        do {
            _ = try await VaporClient(mode: .cloudRelay(baseURL: relay, token: "denied")).fetchHealth()
            XCTFail("A mismatched bearer must fail")
        } catch let error as VaporClientError { XCTAssertEqual(error, .unauthorized) }
    }
    #endif
}
