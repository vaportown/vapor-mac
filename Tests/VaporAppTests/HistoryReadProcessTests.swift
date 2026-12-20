// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation
import XCTest
@testable import VaporApp
import VaporMacCore

private extension HistoryReadProcess {
    func isOnMainThread() -> Bool { Thread.isMainThread }
}

@MainActor
final class HistoryReadProcessTests: XCTestCase {
    private let chapters = ["history", "chapters", "--query-stdin"]
    private let summaries = ["history", "session-summaries", "--query-stdin"]

    func testOnlyTheTwoLocalReaderQueriesUseTheLaunchQueue() async throws {
        func reader(_ arguments: [String], host: String? = nil,
                    endpoint: DaemonEndpoint = .defaultLocal, model: Bool = false) -> HistoryReadProcess? {
            let probe = Process()
            probe.arguments = arguments
            return HistoryReadProcess(probe, endpoint: endpoint, host: host, modelDispatch: model)
        }
        for query in [chapters, summaries] {
            let process = try XCTUnwrap(reader(query))
            let onMain = await process.isOnMainThread()
            XCTAssertFalse(onMain)
            XCTAssertNil(reader(query, host: "elsewhere"))
            XCTAssertNil(reader(query, endpoint: try XCTUnwrap(.parse("https://example.invalid"))))
            XCTAssertNil(reader(query, model: true))
            XCTAssertNil(reader(query + ["extra"]))
        }
        XCTAssertNil(reader(["history", "turn", "--query-stdin"]))
        XCTAssertNil(reader(["history", "embed", "--next-batch"]))
        XCTAssertNil(reader(["cloud", "link", "--json-stdin"]))
        let stopped = try XCTUnwrap(reader(chapters))
        await stopped.stop()
        do { _ = try await stopped.start(); XCTFail("Cancelled before launch") }
        catch is CancellationError { }
    }

    private func fixture(_ body: String) throws -> URL {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = """
        #!/bin/sh
        set -eu
        test "$#" = 3 && test "$1" = history && test "$3" = --query-stdin || exit 74
        test "$VAPOR_DAEMON_URL" = '\(DaemonEndpoint.defaultLocal.rawString)'
        \(body)
        """
        try Data(source.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }

    func testReadDrainsBothPipesAndRequiresSuccessEvenIfTheChildExitsFirst() async throws {
        let tool = try fixture("""
        if test "$2" = chapters; then exec /bin/cat; fi
        printf partial
        exit 4
        """)
        defer { try? FileManager.default.removeItem(at: tool) }
        let input = Data(repeating: 0x3b, count: 512 * 1024)
        let result = try await CloudHostLinker.run(executable: tool.path, arguments: chapters, input: input,
                                                   endpoint: .defaultLocal, timeout: .seconds(6))
        XCTAssertEqual(result, input)
        do {
            _ = try await CloudHostLinker.run(executable: tool.path, arguments: summaries,
                                              endpoint: .defaultLocal, timeout: .seconds(6))
            XCTFail("A failed child cannot publish partial data")
        } catch VaporClientError.httpError { }
    }

    func testReadEnforcesTheStandardOutputLimit() async throws {
        let tool = try fixture("exec /bin/dd if=/dev/zero bs=65536 count=65")
        defer { try? FileManager.default.removeItem(at: tool) }
        do {
            _ = try await CloudHostLinker.run(executable: tool.path, arguments: summaries,
                                              endpoint: .defaultLocal, timeout: .seconds(6))
            XCTFail("The read must stop at four MiB")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("output"), error.localizedDescription)
        }
    }

    func testLaunchFailureDoesNotWaitForAnExitCallback() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            _ = try await CloudHostLinker.run(executable: missing.path, arguments: summaries,
                                              endpoint: .defaultLocal, timeout: .seconds(3))
            XCTFail("The reader must report the missing executable")
        } catch {
            XCTAssertNotEqual((error as? URLError)?.code, .timedOut)
            XCTAssertFalse(error is CancellationError)
        }
    }

    func testCancellationAndTimeoutReapTheReaderEvenWithFullInput() async throws {
        let tool = try fixture("exec /bin/sleep 10")
        defer { try? FileManager.default.removeItem(at: tool) }
        let input = Data(repeating: 0x3b, count: 512 * 1024)
        for cancel in [true, false] {
            var pid: Int32?
            let task = Task {
                try await CloudHostLinker.run(executable: tool.path, arguments: chapters, input: input,
                                              endpoint: .defaultLocal, timeout: cancel ? .seconds(5) : .seconds(1),
                                              onLaunch: { pid = $0 })
            }
            defer { task.cancel() }
            let deadline = ContinuousClock.now + .seconds(3)
            while pid == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            if cancel { task.cancel() }
            do { _ = try await task.value; XCTFail("Expected the reader to stop") }
            catch is CancellationError { XCTAssertTrue(cancel) }
            catch {
                XCTAssertFalse(cancel)
                XCTAssertEqual((error as? URLError)?.code, .timedOut)
            }
            let child = try XCTUnwrap(pid)
            XCTAssertEqual(kill(child, 0), -1)
            XCTAssertEqual(errno, ESRCH)
        }
    }
}
