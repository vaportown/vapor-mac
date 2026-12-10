// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporSpeechCore

/// The speech service's messages and the ML socket's request head, against fixed fixtures.
final class SpeechWireTests: XCTestCase {
    static let capability = String(repeating: "A", count: 43) + "="
    static let session = String(repeating: "B", count: 43) + "="

    /// Each request and its exact line.
    static let requestFixtures: [(SpeechAppRequest, String)] = [
        (.hello(version: 1, capability: capability), #"{"kind":"hello","protocol":1,"capability":"\#(capability)"}"#),
        (.hello(version: 1, capability: nil, build: "42"), #"{"kind":"hello","protocol":1,"build":"42"}"#),
        (.attach(version: 1, session: nil), #"{"kind":"attach","protocol":1}"#),
        (.attach(version: 1, session: session), #"{"kind":"attach","protocol":1,"session":"\#(session)"}"#),
        (.start(request: 7, recording: "rec_01JEXAMPLE", mode: .prompt), #"{"kind":"start","request":7,"recording":"rec_01JEXAMPLE","mode":"prompt"}"#),
        (.start(request: 8, recording: "rec_01JMEET", mode: .meeting), #"{"kind":"start","request":8,"recording":"rec_01JMEET","mode":"meeting"}"#),
        (.pause(request: 9, reason: .toggle), #"{"kind":"pause","request":9,"reason":"toggle"}"#),
        (.resume(request: 10), #"{"kind":"resume","request":10}"#),
        (.finish(request: 11), #"{"kind":"finish","request":11}"#),
        (.status(request: 0), #"{"kind":"status","request":0}"#),
    ]

    static let paused = SpeechRecordingStatus(id: "rec_01JEXAMPLE", mode: .prompt, phase: .paused, reason: .appClosed, speechMs: 42_000)
    static let listening = SpeechRecordingStatus(id: "rec_01JEXAMPLE", mode: .meeting, phase: .listening, reason: nil, speechMs: 1_250)

    /// Each reply and its exact line.
    static let replyFixtures: [(SpeechServiceReply, String)] = [
        (.welcome(version: 1, session: session, recording: nil), #"{"kind":"welcome","protocol":1,"session":"\#(session)","recording":null}"#),
        (.welcome(version: 1, session: session, recording: nil, build: "1.2.3"),
         #"{"kind":"welcome","protocol":1,"session":"\#(session)","recording":null,"build":"1.2.3"}"#),
        (.refused(request: nil, code: .build), #"{"kind":"refused","request":null,"code":"build"}"#),
        (.welcome(version: 1, session: session, recording: paused),
         #"{"kind":"welcome","protocol":1,"session":"\#(session)","recording":{"id":"rec_01JEXAMPLE","mode":"prompt","phase":"paused","reason":"appClosed","speech_ms":42000}}"#),
        (.state(request: 7, recording: listening),
         #"{"kind":"state","request":7,"recording":{"id":"rec_01JEXAMPLE","mode":"meeting","phase":"listening","reason":null,"speech_ms":1250}}"#),
        (.state(request: nil, recording: nil), #"{"kind":"state","request":null,"recording":null}"#),
        (.refused(request: 8, code: .busy), #"{"kind":"refused","request":8,"code":"busy"}"#),
        (.refused(request: nil, code: .version), #"{"kind":"refused","request":null,"code":"version"}"#),
        (.level(peakMilli: 420), #"{"kind":"level","peak_milli":420}"#),
        (.caption(text: "say \"hi\"\n"), #"{"kind":"caption","text":"say \"hi\"\n"}"#),
        (.words(recording: "rec_01JEXAMPLE", text: "hello"), #"{"kind":"words","recording":"rec_01JEXAMPLE","text":"hello"}"#),
        (.words(recording: "rec_01JEXAMPLE", text: "he", more: true), #"{"kind":"words","recording":"rec_01JEXAMPLE","text":"he","more":true}"#),
        (.words(recording: "rec_01JEXAMPLE", text: nil), #"{"kind":"words","recording":"rec_01JEXAMPLE"}"#),
    ]

    /// Long words go in parts of at most 2 KiB, split after a space, and join back exactly.
    func testWordsAreSplitIntoBoundedParts() {
        let text = String(repeating: "word ", count: 1_000) + "é"
        let parts = SpeechWire.words(recording: "rec_01JEXAMPLE", text: text)
        var joined = ""
        for (index, part) in parts.enumerated() {
            guard case .words(_, let piece?, let more) = part else { return XCTFail("\(part)") }
            XCTAssertLessThanOrEqual(piece.utf8.count, SpeechWire.maxWordsBytes)
            XCTAssertEqual(more, index < parts.count - 1)
            if more { XCTAssertTrue(piece.hasSuffix(" ")) }
            joined += piece
        }
        XCTAssertEqual(joined, text)
        XCTAssertNil(SpeechWire.decodeReply(Array(#"{"kind":"words","recording":"rec_01JEXAMPLE","more":true}"#.utf8)))
    }

    func testRequestsMatchTheirFixtures() {
        for (request, line) in Self.requestFixtures {
            XCTAssertEqual(String(decoding: SpeechWire.encode(request), as: UTF8.self), line + "\n")
            XCTAssertEqual(SpeechWire.decodeRequest(Array(line.utf8)), request, line)
        }
    }

    func testRepliesMatchTheirFixtures() {
        for (reply, line) in Self.replyFixtures {
            XCTAssertEqual(String(decoding: SpeechWire.encode(reply), as: UTF8.self), line + "\n")
            XCTAssertEqual(SpeechWire.decodeReply(Array(line.utf8)), reply, line)
        }
    }

    /// Neither the capability, the session secret, nor caption text appears in a description.
    func testDescriptionsHideSecretsAndText() {
        let printed = [SpeechAppRequest.hello(version: 1, capability: Self.capability), .attach(version: 1, session: Self.session)].map { "\($0)" }
            + [SpeechServiceReply.welcome(version: 1, session: Self.session, recording: nil), .caption(text: "private words")].map { "\($0)" }
            + ["\(SpeechServiceCapability.mint())"]
        for text in printed {
            XCTAssertFalse(text.contains(Self.capability) || text.contains(Self.session) || text.contains("private words"), text)
        }
        XCTAssertTrue(printed[0].contains("<redacted>"))
        XCTAssertEqual("\(SpeechAppRequest.attach(version: 1, session: nil))", "attach(version: 1, session: none, recording: none, agent_instance: none, build: none)")
    }

    func testEveryRefusalCodeRoundTrips() {
        for code in SpeechRefusal.allCases {
            let reply = SpeechServiceReply.refused(request: 3, code: code)
            XCTAssertEqual(SpeechWire.decodeReply(SpeechWire.encode(reply).dropLast()), reply)
        }
    }

    /// A reader takes keys in any order, skips keys it does not know, and passes an unknown
    /// kind through as unknown, so a newer peer never breaks it.
    func testReadersAreTolerantOfAdditions() {
        XCTAssertEqual(SpeechWire.decodeRequest(Array(#"{"request":4,"extra":[1,2],"kind":"finish"}"#.utf8)), .finish(request: 4))
        XCTAssertEqual(SpeechWire.decodeRequest(Array(#"{"kind":"terminal","op":"start"}"#.utf8)), .unknown(kind: "terminal"))
        XCTAssertEqual(SpeechWire.decodeReply(Array(#"{"kind":"speakers","n":2}"#.utf8)), .unknown(kind: "speakers"))
    }

    func testInvalidLinesAreRefused() {
        let invalid = [
            "", "[]", "not json", #"{"kind":""}"#, #"{"no":"kind"}"#,
            #"{"kind":"start","request":1,"recording":"../etc","mode":"prompt"}"#,
            #"{"kind":"start","request":1,"recording":"rec_01J","mode":"podcast"}"#,
            #"{"kind":"start","request":-1,"recording":"rec_01J","mode":"prompt"}"#,
            #"{"kind":"start","request":4294967296,"recording":"rec_01J","mode":"prompt"}"#,
            #"{"kind":"start","recording":"rec_01J","mode":"prompt"}"#,
            #"{"kind":"pause","request":1,"reason":"whenever"}"#,
            #"{"kind":"hello","protocol":1}"#,
            #"{"kind":"hello","protocol":1,"build":""}"#,
            #"{"kind":"hello","protocol":1,"build":"4 2"}"#,
            #"{"kind":"hello","protocol":1,"build":"\#(String(repeating: "9", count: 33))"}"#,
            #"{"kind":"attach"}"#,
            #"{"kind":"resume"}"#,
            #"{"kind":"\#(String(repeating: "k", count: 33))"}"#,
            "{\"kind\":\"status\",\"request\":1,\"pad\":\"\(String(repeating: "x", count: SpeechWire.maxLineBytes))\"}",
        ]
        for line in invalid { XCTAssertNil(SpeechWire.decodeRequest(Array(line.utf8)), line) }
        let invalidReplies = [
            #"{"kind":"state","request":1,"recording":{"id":"rec_01J","mode":"prompt","phase":"asleep","reason":null,"speech_ms":0}}"#,
            #"{"kind":"state","request":1,"recording":{"id":"rec_01J","mode":"prompt","phase":"paused","reason":"bored","speech_ms":0}}"#,
            #"{"kind":"state","request":1,"recording":{"id":"rec_01J","mode":"prompt","phase":"paused","reason":null,"speech_ms":-1}}"#,
            #"{"kind":"state","request":1}"#,
            #"{"kind":"welcome","protocol":1,"session":"x","recording":"rec_01J"}"#,
            #"{"kind":"welcome","protocol":1,"recording":null}"#,
            #"{"kind":"refused","request":1,"code":"nope"}"#,
            #"{"kind":"level","peak_milli":1001}"#,
        ]
        for line in invalidReplies { XCTAssertNil(SpeechWire.decodeReply(Array(line.utf8)), line) }
    }

    func testLinesAreSplitAndBounded() {
        var buffer = SpeechLineBuffer()
        XCTAssertEqual(buffer.append(Array("{\"a\":1}\n{\"b\"".utf8)), [Array("{\"a\":1}".utf8)])
        XCTAssertEqual(buffer.append(Array(":2}\n".utf8)), [Array("{\"b\":2}".utf8)])
        XCTAssertFalse(buffer.overflowed)
        XCTAssertEqual(buffer.append([UInt8](repeating: 0x61, count: SpeechWire.maxLineBytes)), [])
        XCTAssertTrue(buffer.overflowed, "a line as long as the limit with no newline is too long")
        XCTAssertEqual(buffer.append(Array("\n{}\n".utf8)), [], "nothing more is read after an overflow")
    }

    func testControlCharactersAreEscaped() {
        let line = SpeechWire.encode(.caption(text: "a\u{1}b\t"))
        XCTAssertEqual(String(decoding: line, as: UTF8.self), #"{"kind":"caption","text":"a\u0001b\t"}"# + "\n")
        XCTAssertEqual(SpeechWire.decodeReply(line.dropLast()), .caption(text: "a\u{1}b\t"))
    }

    // MARK: The retired terminal entry

    func testTheRetiredEntryLineIsFixed() {
        XCTAssertEqual(String(decoding: RetiredDictationEntry.line, as: UTF8.self),
                       #"{"kind":"error","text":"Update the vapor command to dictate here."}"# + "\n")
        XCTAssertEqual(RetiredDictationEntry.flag, "--dictate-prompt")
    }

    // MARK: ml.sock

    func testTheMLSocketHeadMatchesTodaysRules() {
        let post = Array("POST /v1/ml/transcribe?x=1 HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: 12\r\n\r\n{\"pcm\":\"\"}..".utf8)
        guard case .head(let head) = MLSocketWire.parseHead(post) else { return XCTFail("not parsed") }
        XCTAssertEqual(head.method, "POST")
        XCTAssertEqual(head.path, "/v1/ml/transcribe")
        XCTAssertEqual(head.contentLength, 12)
        XCTAssertEqual(Array(post[head.bodyOffset...]).count, 12)
        XCTAssertEqual(MLSocketWire.route(method: head.method, path: head.path), .transcribe)

        guard case .head(let health) = MLSocketWire.parseHead(Array("GET /v1/health HTTP/1.0\r\n\r\n".utf8)) else { return XCTFail("not parsed") }
        XCTAssertEqual(health.contentLength, 0)
        XCTAssertEqual(MLSocketWire.route(method: health.method, path: health.path), .health)

        XCTAssertEqual(MLSocketWire.parseHead(Array("POST /v1/ml/embed HTTP/1.1\r\nContent-Length: 3".utf8)), .needMore)
        let invalid = [
            "POST /v1/ml/embed HTTP/2\r\n\r\n",
            "POST /v1/ml/embed\r\n\r\n",
            "POST v1/ml/embed HTTP/1.1\r\n\r\n",
            "POST /v1/ml/embed HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n",
            "POST /v1/ml/embed HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\n",
            "POST /v1/ml/embed HTTP/1.1\r\nContent-Length: 16777217\r\n\r\n",
            "POST /v1/ml/embed HTTP/1.1\r\nContent-Length: -1\r\n\r\n",
            "POST /v1/ml/embed HTTP/1.1\r\nContent-Length: 1e3\r\n\r\n",
            "POST /v1/ml/embed HTTP/1.1\r\nno colon\r\n\r\n",
        ]
        for text in invalid { XCTAssertEqual(MLSocketWire.parseHead(Array(text.utf8)), .invalid, text) }
        XCTAssertEqual(MLSocketWire.parseHead([UInt8](repeating: 0x41, count: MLSocketWire.maxHeadBytes)), .invalid)
    }

    func testTheMLSocketRoutes() {
        let sha = String(repeating: "ab", count: 32)
        XCTAssertEqual(MLSocketWire.route(method: "GET", path: "/v1/blobs/" + sha), .blob(sha256: sha))
        XCTAssertNil(MLSocketWire.route(method: "GET", path: "/v1/blobs/" + sha.uppercased()))
        XCTAssertNil(MLSocketWire.route(method: "GET", path: "/v1/blobs/../../etc"))
        XCTAssertNil(MLSocketWire.route(method: "GET", path: "/v1/ml/transcribe"))
        for (path, route) in [("embed", MLSocketWire.Route.embed), ("decide", .decide), ("complete", .complete), ("icon", .icon)] {
            XCTAssertEqual(MLSocketWire.route(method: "POST", path: "/v1/ml/" + path), route)
        }
        XCTAssertEqual(String(decoding: MLSocketWire.responseHead(status: 200, reason: "OK", contentType: "application/json", contentLength: 2), as: UTF8.self),
                       "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n")
    }
}
