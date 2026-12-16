// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation
import XCTest
@testable import VaporApp
import VaporMacCore

final class CloudHostLinkerTests: XCTestCase {
    @MainActor func testOverlengthCaptureIsKeptForExplicitCopy() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("prompt")
        let draft = CurrentPromptDraft(file: file)
        let text = String(repeating: "a", count: 1_048_577)
        draft.meeting.begin(Date())
        draft.meeting.receive(text)
        XCTAssertTrue(draft.meeting.finish(Date()))
        let reopened = CurrentPromptDraft(file: file)
        XCTAssertTrue(reopened.meeting.exceedsNoteLimit)
        XCTAssertTrue(reopened.meeting.draft.body.text.utf8.elementsEqual(text.utf8))
        XCTAssertTrue(reopened.body.text.isEmpty)
    }

    @MainActor func testTerminalNoteAndLargestTranscriptRoundTrip() async throws {
        let scope = FieldSubject(kind: .session, id: "session-a", host: "east", project: "paper")
        let value = MeetingNote(subject: try .init(scope), id: UUID(), title: "TUI note",
            transcript: String(repeating: "\"\n", count: 524_288), source: .terminal, timing: nil)
        let body = try value.saveBody()
        XCTAssertGreaterThan(body.count, 2 * 1_048_576)
        XCTAssertLessThanOrEqual(body.count, MeetingNote.envelopeLimit)
        let result = try await CloudHostLinker.run(executable: "/bin/cat", arguments: [], input: body,
                                                   endpoint: .defaultLocal, timeout: .seconds(10))
        XCTAssertEqual(result, body)
        let decoded = try JSONDecoder().decode(MeetingNote.self, from: result)
        XCTAssertEqual(decoded.transcript?.utf8.count, 1_048_576)
        XCTAssertEqual(decoded.source, .terminal)
        var saved = decoded
        saved.created_at = 4_500
        let response = try JSONEncoder().encode(saved)
        let receipt = try MeetingNote.receipt(response, for: value.subject, id: value.id)
        XCTAssertTrue(receipt.confirms(value))
        XCTAssertThrowsError(try MeetingNote.receipt(Data(repeating: 32, count: MeetingNote.envelopeLimit + 1),
                                                     for: value.subject, id: value.id))
    }

    @MainActor
    func testTokenTravelsOnStdinAndEOFClosesTheCommand() async throws {
        let payload = Data(#"{"token":"fixture-only"}"#.utf8)
        let result = try await CloudHostLinker.run(executable: "/bin/cat", arguments: [], input: payload, endpoint: .defaultLocal)
        XCTAssertEqual(result, payload)
    }

    @MainActor
    func testLargeReceiptsAreDrainedWhileTheCLIIsRunning() async throws {
        let result = try await CloudHostLinker.run(executable: "/bin/dd", arguments: ["if=/dev/zero", "bs=65536", "count=8"],
                                                  endpoint: .defaultLocal, timeout: .seconds(2))
        XCTAssertEqual(result, Data(repeating: 0, count: 524_288))
    }

    @MainActor
    func testEachInheritedSessionMarkerPreventsAnAppLaunch() {
        for marker in ["VAPOR_SESSION_ID", "VAPOR_ACCOUNT_ID", "VAPOR_TASK_ID", "VAPOR_SESSION_TOKEN"] {
            XCTAssertThrowsError(try CloudHostLinker.requirePerson { $0 == marker }) { error in
                XCTAssertEqual(error as? NativeModelDispatch.StartError, .insideSession)
                XCTAssertEqual(PoolStore.dispatchFailureCause(error), .refused)
                XCTAssertFalse(PoolStore.isDaemonAnswer(error))
            }
        }
        XCTAssertNoThrow(try CloudHostLinker.requirePerson { _ in false })
    }

    @MainActor
    func testImmediateCommandFailureDoesNotImplyADeadlineExpired() async {
        for (reply, uncertain) in [("", true), (#"{"status":502,"error":"Unconfirmed"}"#, true),
                                  (#"{"status":403,"error":"Start from Applications."}"#, false),
                                  (#"{"status":401,"error":"Check the local host."}"#, false)] {
            do {
                _ = try await CloudHostLinker.run(executable: "/bin/sh", arguments: ["-c", "printf '%s' \"$1\"; exit 1", "fixture", reply],
                                                  endpoint: .defaultLocal, modelDispatch: true)
                XCTFail("A nonzero exit cannot confirm a launch")
            } catch {
                XCTAssertFalse(PoolStore.isDaemonTimeout(error))
                XCTAssertEqual(PoolStore.dispatchFailureCause(error).mayStillStart, uncertain)
            }
        }
    }

    @MainActor
    func testLargePromptCannotBlockTheMainActorOrItsDeadline() async {
        do {
            _ = try await CloudHostLinker.run(executable: "/bin/sleep", arguments: ["30"],
                                              input: Data(repeating: 42, count: 512 * 1024), endpoint: .defaultLocal,
                                              timeout: .milliseconds(50), modelDispatch: true)
            XCTFail("The CLI did not read the prompt before its deadline.")
        } catch {
            XCTAssertEqual(error as? VaporClientError, .requestTimedOut(.localDaemon))
        }
    }

    @MainActor
    func testExcessiveCLIOutputIsBounded() async {
        do {
            _ = try await CloudHostLinker.run(executable: "/bin/dd", arguments: ["if=/dev/zero", "bs=65536", "count=65"],
                                             endpoint: .defaultLocal, timeout: .seconds(2))
            XCTFail("Oversized output must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("output"), error.localizedDescription)
        }
    }

    @MainActor
    func testCancellationTerminatesOwnedChildBeforeReturning() async throws {
        var pid: Int32?
        let task = Task {
            try await CloudHostLinker.run(executable: "/bin/sleep", arguments: ["30"], endpoint: .defaultLocal, onLaunch: { pid = $0 })
        }
        let deadline = Date().addingTimeInterval(2)
        while pid == nil && Date() < deadline { await Task.yield() }
        let childPid = try XCTUnwrap(pid)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation must stop linking") }
        catch is CancellationError { }
        XCTAssertEqual(kill(childPid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    @MainActor
    func testTimeoutTerminatesOwnedChild() async throws {
        var pid: Int32?
        do {
            _ = try await CloudHostLinker.run(executable: "/bin/sleep", arguments: ["30"], endpoint: .defaultLocal,
                timeout: .milliseconds(50), onLaunch: { pid = $0 })
            XCTFail("A stuck CLI must time out")
        } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        XCTAssertEqual(kill(try XCTUnwrap(pid), 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }
}
