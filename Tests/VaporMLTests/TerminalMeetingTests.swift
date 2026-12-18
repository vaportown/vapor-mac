// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import Foundation
import XCTest
@testable import VaporML

final class TerminalMeetingTests: XCTestCase {
    typealias Event = TerminalMeetingStream.Event

    // spec[verify app.notes.transcribe]
    func testOnlyConfirmedWordsAdvanceTheSequence() throws {
        var stream = TerminalMeetingStream()
        XCTAssertEqual(stream.update("", preview: "Unconfirmed"), [Event("preview", "Unconfirmed")])
        XCTAssertEqual(stream.update("First.", preview: "Maybe"), [
            Event("confirmed", "First.", sequence: 1), Event("preview", "Maybe")
        ])
        XCTAssertEqual(stream.update("First.", preview: "Maybe"), [])
        XCTAssertEqual(stream.update("First.", preview: "New"), [Event("preview", "New")])
        let last = stream.finish("First. Second.", interrupted: false)
        XCTAssertEqual(last, [Event("confirmed", " Second.", sequence: 2), Event("finished", sequence: 2)])
        XCTAssertEqual(stream.finish("Duplicate.", interrupted: false), [])
        XCTAssertEqual(stream.update("Late.", preview: "Late."), [])
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(last)) as? [NSDictionary])
        XCTAssertEqual(rows, [["kind": "confirmed", "text": " Second.", "sequence": 2],
                              ["kind": "finished", "text": "", "sequence": 2]])
    }

    func testLostCaptureRetainsTheLastCommittedWordsAndDropsThePreview() {
        var stream = TerminalMeetingStream()
        _ = stream.update("Start", preview: "private preview")
        let output = stream.finish("Start end", interrupted: true)
        XCTAssertEqual(output.first, Event("confirmed", " end", sequence: 2))
        XCTAssertEqual(output.last?.kind, "error")
        XCTAssertFalse(output.contains { $0.text.contains("private") || $0.kind == "finished" })
        XCTAssertTrue(stream.closed)
    }

    func testLongMeetingUsesBoundedLinesAndCommitsEachWordOnce() throws {
        var stream = TerminalMeetingStream()
        var transcript = ""
        var output = ""
        var sequence = 0
        for turn in 1...720 {
            let line = "Turn \(turn) — café 🦊"
            transcript += (turn == 1 ? "" : " ") + line
            let once = stream.update(transcript, preview: "")
            XCTAssertEqual(once.count, 1)
            for item in once {
                sequence += 1
                XCTAssertEqual(item.sequence, sequence)
                output += item.text
            }
            XCTAssertEqual(stream.update(transcript, preview: ""), [])
        }
        XCTAssertEqual(output, transcript)
        XCTAssertEqual(stream.finish(transcript, interrupted: false), [Event("finished", sequence: 720)])
        XCTAssertEqual(TerminalMeetingStream.maximumSeconds, 14_400)
    }

    func testExactByteLimitAndInvalidUpdatesCannotResendTheSpeech() throws {
        var stream = TerminalMeetingStream()
        let words = String(repeating: "🦊", count: 262_144)
        let pieces = stream.update(words, preview: String(repeating: "a", count: 5000))
        XCTAssertEqual(pieces.last?.text.count, 2048)
        XCTAssertEqual(pieces.dropLast().map(\.text).joined(), words)
        for item in pieces {
            XCTAssertLessThan(try JSONEncoder().encode(item).count, 64 * 1024)
        }
        XCTAssertEqual(stream.update(words + ".", preview: "").map(\.kind), ["error"])
        XCTAssertEqual(stream.finish(words, interrupted: false), [])
        var changed = TerminalMeetingStream()
        _ = changed.update("Confirmed", preview: "")
        XCTAssertEqual(changed.update("Different", preview: "").map(\.kind), ["error"])
        XCTAssertEqual(changed.finish("Confirmed", interrupted: false), [])
    }

    func testAFullPipeMayDrainButAClosedReaderEndsEvenASilentMeeting() throws {
        let input = Pipe(), output = Pipe()
        let fd = output.fileHandleForWriting.fileDescriptor
        try input.fileHandleForWriting.write(contentsOf: TerminalMeetingStream.startLine)
        XCTAssertTrue(TerminalMeetingGate.hasReader(fd))
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            return XCTFail("Could not make test pipe nonblocking")
        }
        let bytes = [UInt8](repeating: 0, count: 4096)
        var full = false
        for _ in 0..<1024 {
            if bytes.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) < 0 {
                full = errno == EAGAIN
                break
            }
        }
        XCTAssertTrue(full)
        XCTAssertTrue(TerminalMeetingGate.hasReader(fd))
        try output.fileHandleForReading.close()
        XCTAssertFalse(TerminalMeetingGate.hasReader(fd))
        XCTAssertFalse(TerminalMeetingGate.admit(input: input.fileHandleForReading.fileDescriptor,
                                                 output: fd, foreground: true, timeout: 0))
        try output.fileHandleForWriting.close()
        XCTAssertFalse(TerminalMeetingGate.hasReader(fd))
        XCTAssertFalse(TerminalMeetingGate.hasReader(-1))
    }

    func testAFlagAloneCannotStartCapture() throws {
        func admit(_ text: String, foreground: Bool = true, closed: Bool = false) throws -> Bool {
            let input = Pipe(), output = Pipe()
            if !text.isEmpty { try input.fileHandleForWriting.write(contentsOf: Data(text.utf8)) }
            if closed { try input.fileHandleForWriting.close() }
            return TerminalMeetingGate.admit(input: input.fileHandleForReading.fileDescriptor,
                                             output: output.fileHandleForWriting.fileDescriptor,
                                             foreground: foreground, timeout: 0)
        }
        XCTAssertFalse(try admit(""))
        XCTAssertFalse(try admit("meeting-v1\n", foreground: false))
        XCTAssertFalse(try admit("meeting-v1\n", closed: true))
        XCTAssertFalse(try admit("meeting-v1\nfinish\n"))
        XCTAssertFalse(try admit("meeting-v1"))
        XCTAssertFalse(try admit("start\n"))
        XCTAssertTrue(try admit("meeting-v1\n"))
    }
}
#endif
