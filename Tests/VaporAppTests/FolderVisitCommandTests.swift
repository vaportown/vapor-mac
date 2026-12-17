// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporApp

final class FolderVisitCommandTests: XCTestCase, @unchecked Sendable {
    /// A real CLI closes stdout only on withdrawal. Waiting for EOF here
    /// would deadlock even when the whole reply is already in the pipe.
    func testTwoRepliesFromOneLivePipeNeedNeitherEOFNorAFullBuffer() async throws {
        let requests = Pipe()
        let responses = Pipe()
        let writer = responses.fileHandleForWriting
        // Bound the test even if a future implementation blocks inside read.
        let release = Task.detached {
            do {
                try await Task.sleep(for: .seconds(3))
                try writer.close()
            } catch {}
        }
        defer { release.cancel() }
        for op in ["open", "check"] {
            let reply = Data("{\"kind\":\"\(op)\"}".utf8)
            try writer.write(contentsOf: reply + Data([10]))
            let result = try await FolderVisitCommand.transfer(Data(op.utf8), input: requests.fileHandleForWriting,
                output: responses.fileHandleForReading, timeout: .seconds(1))
            XCTAssertEqual(result, reply)
        }
        try requests.fileHandleForWriting.close()
        XCTAssertEqual(try requests.fileHandleForReading.readToEnd(), Data("open\ncheck\n".utf8))
    }

    func testPartialReplyExpiresWithoutWaitingForTheChildToExit() async throws {
        let requests = Pipe()
        let responses = Pipe()
        let writer = responses.fileHandleForWriting
        let release = Task.detached {
            do {
                try await Task.sleep(for: .seconds(2))
                try writer.close()
            } catch {}
        }
        defer { release.cancel() }
        try writer.write(contentsOf: Data("{".utf8))
        do {
            _ = try await FolderVisitCommand.transfer(Data("list".utf8), input: requests.fileHandleForWriting,
                output: responses.fileHandleForReading, timeout: .milliseconds(150))
            XCTFail("Partial replies must not be returned.")
        } catch let failure as URLError {
            XCTAssertEqual(failure.code, .timedOut)
        }
    }

    func testOneRequestAndOneResponsePerExchange() async throws {
        for (request, response) in [("", ""), ("a\nb", "{}\n"), ("a\rb", "{}\n"),
                                    (String(repeating: "a", count: 513), "{}\n"),
                                    ("a", ""), ("a", "\n"), ("a", "incomplete"), ("a", "{}\n{}\n")] {
            let requests = Pipe()
            let responses = Pipe()
            try responses.fileHandleForWriting.write(contentsOf: Data(response.utf8))
            try responses.fileHandleForWriting.close()
            do {
                _ = try await FolderVisitCommand.transfer(Data(request.utf8), input: requests.fileHandleForWriting,
                    output: responses.fileHandleForReading, timeout: .seconds(1))
                XCTFail("Accepted a malformed exchange.")
            } catch is CocoaError {}
        }
    }
}
