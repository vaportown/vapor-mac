// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore

/// The wire's lines for the app's goodbye, the later reattach's `attach`, the `welcome`'s
/// identity, and the input device's name: round trips, refusals, and mutated lines.
final class SpeechWireAdditionsTests: XCTestCase {
    private static let session = String(repeating: "S", count: 43) + "="
    private static let identity = SpeechServiceIdentity(host: .xpc, dataRoot: "/Users/a/Library/Application Support/Vapor/Recordings",
                                                        executable: "/Applications/Vapor.app/Contents/XPCServices/VaporSpeech.xpc/Contents/MacOS/VaporSpeech",
                                                        auditSession: 100_008)
    private static let requests: [SpeechAppRequest] = [
        .goodbye(request: 12),
        .attach(version: 1, session: session, recording: "rec_01JAGENT", agentInstance: String(repeating: "0f", count: 16), build: "48"),
        .pause(request: 0, reason: .sessionSwitched),
    ]
    private static let replies: [SpeechServiceReply] = [
        .welcome(version: 1, session: session, recording: nil, build: "48", identity: identity),
        .welcome(version: 1, session: session, recording: nil, build: "48",
                 identity: SpeechServiceIdentity(host: .agent, agentInstance: String(repeating: "a", count: 32), dataRoot: "/d", executable: "/e",
                                                 auditSession: 0)),
        .state(request: 3, recording: SpeechRecordingStatus(id: "rec_01JNAME", mode: .prompt, phase: .listening, reason: nil, speechMs: 9,
                                                            inputName: "MacBook Pro Microphone")),
        .state(request: 4, recording: SpeechRecordingStatus(id: "rec_01JNAME", mode: .prompt, phase: .paused, reason: .vaporQuitUnexpectedly,
                                                            speechMs: 9)),
        .refused(request: nil, code: .appAttached), .refused(request: nil, code: .outliveUnavailable),
    ]

    func testTheNewLinesRoundTripInTheirOrder() {
        for request in Self.requests { XCTAssertEqual(SpeechWire.decodeRequest(SpeechWire.encode(request).dropLast()), request, "\(request)") }
        for reply in Self.replies { XCTAssertEqual(SpeechWire.decodeReply(SpeechWire.encode(reply).dropLast()), reply, "\(reply)") }
        XCTAssertEqual(String(decoding: SpeechWire.encode(Self.replies[0]), as: UTF8.self),
                       #"{"kind":"welcome","protocol":1,"session":"\#(Self.session)","recording":null,"build":"48","host":"xpc","agent_instance":null,"#
                       + #""data_root":"/Users/a/Library/Application Support/Vapor/Recordings","#
                       + #""executable":"/Applications/Vapor.app/Contents/XPCServices/VaporSpeech.xpc/Contents/MacOS/VaporSpeech","audit_session":100008}"#
                       + "\n")
        XCTAssertEqual(String(decoding: SpeechWire.encode(SpeechAppRequest.goodbye(request: 12)), as: UTF8.self), #"{"kind":"goodbye","request":12}"# + "\n")
    }

    func testAWelcomeWithoutAHostStillReadsAndUnknownKeysAreSkipped() {
        let line = #"{"kind":"welcome","protocol":1,"session":"\#(Self.session)","recording":null,"build":"48","later":{"x":1}}"#
        XCTAssertEqual(SpeechWire.decodeReply(Array(line.utf8)), .welcome(version: 1, session: Self.session, recording: nil, build: "48"))
        let attach = #"{"kind":"attach","protocol":1,"later":"x"}"#
        XCTAssertEqual(SpeechWire.decodeRequest(Array(attach.utf8)), .attach(version: 1, session: nil))
    }

    func testABadNewFieldRefusesTheLine() {
        let base = #""kind":"welcome","protocol":1,"session":"\#(Self.session)","recording":null"#
        for tail in [#","host":"daemon","agent_instance":null,"data_root":"/d","executable":"/e","audit_session":1"#,
                     #","host":"xpc","agent_instance":null,"data_root":"relative","executable":"/e","audit_session":1"#,
                     #","host":"xpc","agent_instance":null,"data_root":"/d","executable":"/e","audit_session":-1"#,
                     #","host":"xpc","agent_instance":null,"data_root":"/d","executable":"/e","audit_session":4294967296"#,
                     #","host":"xpc","agent_instance":"ABC","data_root":"/d","executable":"/e","audit_session":1"#,
                     #","host":"xpc","agent_instance":null,"data_root":"/d\n","executable":"/e","audit_session":1"#,
                     #","host":"xpc","agent_instance":null,"executable":"/e","audit_session":1"#] {
            XCTAssertNil(SpeechWire.decodeReply(Array(("{" + base + tail + "}").utf8)), tail)
        }
        for line in [#"{"kind":"attach","protocol":1,"recording":"nope"}"#, #"{"kind":"attach","protocol":1,"agent_instance":"0"}"#,
                     #"{"kind":"attach","protocol":1,"build":"4 8"}"#, #"{"kind":"goodbye"}"#, #"{"kind":"goodbye","request":-1}"#] {
            XCTAssertNil(SpeechWire.decodeRequest(Array(line.utf8)), line)
        }
        let status = #"{"kind":"state","request":1,"recording":{"id":"rec_01JNAME","mode":"prompt","phase":"listening","reason":null,"speech_ms":1,"input_name":"#
        for name in [#""""#, #""tab\tname""#, "\"" + String(repeating: "n", count: 129) + "\""] {
            XCTAssertNil(SpeechWire.decodeReply(Array((status + name + "}}").utf8)), name)
        }
    }

    /// An escape JSON does not have is refused before decoding (the Linux decoder traps on some).
    func testAnInvalidEscapeIsRefused() {
        for text in [#"\o"#, #"\u12"#, #"\uZZZZ"#, #"\x41"#, "\\"] {
            XCTAssertNil(SpeechWire.decodeRequest(Array((#"{"kind":"pause","request":1,"reason":"tog"# + text + #"gle"}"#).utf8)), text)
        }
        XCTAssertNil(SpeechWire.decodeRequest(Array(#"{"kind":"status","request":1}\"#.utf8)))
        let escaped = #"{"kind":"caption","text":"a\"b\\c\/d\n\u00e9"}"#
        XCTAssertEqual(SpeechWire.decodeReply(Array(escaped.utf8)), .caption(text: "a\"b\\c/d\né"))
    }

    /// Lines with bytes changed, dropped, or repeated never crash the codec, and whatever it
    /// reads writes back to a line it reads the same.
    func testMutatedLinesNeverBreakTheCodec() {
        var random = SeededGenerator(state: 2_026)
        let lines = Self.requests.map { Array(SpeechWire.encode($0).dropLast()) } + Self.replies.map { Array(SpeechWire.encode($0).dropLast()) }
        let bytes = Array(#"{}[]":,0123456789-.a\"#.utf8)
        for _ in 0..<600 {
            var line = lines[Int(random.next() % UInt64(lines.count))]
            for _ in 0..<(1 + random.next() % 3) {
                let at = Int(random.next() % UInt64(line.count))
                switch random.next() % 3 {
                case 0: line[at] = bytes[Int(random.next() % UInt64(bytes.count))]
                case 1: line.remove(at: at)
                default: line.insert(line[at], at: at)
                }
            }
            if let request = SpeechWire.decodeRequest(line) {
                XCTAssertEqual(SpeechWire.decodeRequest(SpeechWire.encode(request).dropLast()), request)
            }
            if let reply = SpeechWire.decodeReply(line) {
                XCTAssertEqual(SpeechWire.decodeReply(SpeechWire.encode(reply).dropLast()), reply)
            }
        }
    }

    func testDescriptionsStillHideTheSecret() {
        for text in ["\(Self.requests[1])", "\(Self.replies[0])"] {
            XCTAssertFalse(text.contains(Self.session), text)
        }
    }
}
