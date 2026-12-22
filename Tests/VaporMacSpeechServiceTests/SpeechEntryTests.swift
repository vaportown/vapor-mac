// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore

/// The ways to start a recording, listed, and each refused unless it comes from the app the
/// person is using. The scans are tripwires for review, not proofs. The service's own entries
/// are run here against its rules (`SpeechServiceCore`); the XPC transport that carries them
/// is tested in VaporSpeechXPCTests on macOS, and the built service by
/// `scripts/check-speech-service-bundle.py`. The rest of the repository is read by `scripts/check-capture-entries.py`
/// (every source language, vendored code included, and the Info.plist keys) and the built
/// app's imports by its `--binary` mode in CI; `Self.entries` names, for each way in, what
/// stops it and which check holds it.
///
/// Out of this repository's reach, and enumerated by the slices that add them: the daemon's
/// routes (`PUT /v2/recordings` included), the command line's verbs, trigger actions, plugin
/// hooks, the terminal's key and socket, and today's callers of `ml.sock`.
final class SpeechEntryTests: XCTestCase {
    // MARK: The service's own entries

    func testEveryServiceEntryIsRefusedWithoutTheApp() {
        let clock = StubServiceClock()
        let recorder = StubRecorder()
        var generator = SeededGenerator(state: 76)
        let capability = SpeechServiceCapability.mint(using: &generator)
        let core = SpeechServiceCore(capability: capability, recorder: recorder, clock: clock)
        var next = 0
        func connection() -> SpeechConnectionId {
            next += 1
            let id = SpeechConnectionId(next)
            XCTAssertEqual(core.connected(id), [])
            return id
        }
        func say(_ id: SpeechConnectionId, _ request: SpeechAppRequest) -> [SpeechServiceOutput] {
            core.received(id, line: Array(SpeechWire.encode(request).dropLast()))
        }

        // 1. Connections without the capability: a command first, a wrong capability,
        //    `attach` before the app's `hello`. Each is closed with nothing sent.
        var other = SeededGenerator(state: 77)
        let attempts: [SpeechAppRequest] = [
            .start(request: 1, recording: "rec_01JAGENT", mode: .meeting),
            .hello(version: 1, capability: SpeechServiceCapability.mint(using: &other).wireText),
            .attach(version: 1, session: nil), .status(request: 1),
        ]
        for attempt in attempts {
            let id = connection()
            XCTAssertEqual(say(id, attempt), [.close(id)], "\(attempt)")
        }
        XCTAssertEqual(recorder.calls, [])

        // 2. The app's own `hello`, then the same `hello` replayed on another connection.
        let app = connection()
        guard case .send(_, .welcome)? = say(app, .hello(version: 1, capability: capability.wireText)).first else { return XCTFail("no welcome") }
        let replay = connection()
        XCTAssertEqual(say(replay, .hello(version: 1, capability: capability.wireText)), [.close(replay)])

        // 3. Another copy of the same signed binary (`--dictate-prompt` from a terminal, a
        //    render, a second launch) holds neither the capability nor the session secret:
        //    refused with `noSecret`, and the app keeps its connection. Orphaned recordings
        //    refuse it the same way
        //    (`SpeechServiceCoreTests.testAPeerWithoutTheSecretGetsNothingFromAnOrphanedRecording`).
        _ = say(app, .start(request: 1, recording: "rec_01JLIVE", mode: .prompt))
        let callsBefore = recorder.calls
        var guesser = SeededGenerator(state: 78)
        for session in [nil, SpeechSessionSecret.mint(using: &guesser).wireText] {
            let copy = connection()
            XCTAssertEqual(say(copy, .attach(version: 1, session: session)), [.send(copy, .refused(request: nil, code: .noSecret)), .close(copy)])
            XCTAssertEqual(say(copy, .pause(request: 2, reason: .toggle)), [])
        }
        XCTAssertEqual(core.appConnection, app)
        XCTAssertEqual(recorder.calls, callsBefore)

        // 4. A service whose app never says `hello` exits at 10 s, having served nothing.
        let idle = SpeechServiceCore(capability: capability, recorder: StubRecorder(), clock: clock)
        clock.advance(SpeechServiceCapability.presentationMs)
        XCTAssertEqual(idle.tick(), [.exit(.noApp)])
    }

    /// The retired terminal entry prints one line and starts nothing. Today's entry still
    /// records for the terminal; the source scan pins where it is.
    func testTheRetiredTerminalEntrySaysToUpdate() {
        XCTAssertEqual(SpeechWire.decodeReply(RetiredDictationEntry.line.dropLast()), .unknown(kind: "error"))
        XCTAssertTrue(String(decoding: RetiredDictationEntry.line, as: UTF8.self).contains(RetiredDictationEntry.message))
    }

    // MARK: Every way in

    /// How a way in is held.
    enum Check: Equatable {
        /// Run in this file.
        case runHere
        /// A family of `scripts/check-capture-entries.py`, with its pinned files.
        case family(String)
        /// Pinned by the script outside its families (flags, names, Info.plist keys, symbols).
        case pinned(String)
    }

    /// Every way into a recording, what stops it without the person, and which check holds it.
    static let entries: [(entry: String, guardedBy: String, check: Check)] = [
        ("A connection without the capability", "served nothing; a service whose app never says `hello` exits at 10 s", .runHere),
        ("Every entry of the same signed binary (a second launch, `--dictate-prompt`, a render, a run with any variable or `-key value`)",
         "a check of the code at the other end proves the binary, not the entry; it reaches no recording without the one-time capability"
            + " (consumed by the app's first `hello`) or the session secret of the newest `welcome`", .runHere),
        ("A signed copy of the app, or a relaunched app, while a recording is live or orphaned",
         "no capability and no session secret: `noSecret`, nothing read or changed, the app undisturbed", .runHere),
        ("A replayed `hello`", "the capability is consumed by the first", .runHere),
        ("The XPC speech service (`Contents/XPCServices/VaporSpeech.xpc`)",
         "only this app instance can look it up; launch constraints admit launchd as its parent and Vapor as its responsible process;"
            + " both ends check the other's code signature; `attach` is always refused; it cannot record in this build",
         .family("XPC connections")),
        ("The speech service's Info.plist entries", "pinned keys: no URL or document types", .pinned("speech service Info.plist keys")),
        ("An audio capture API in any source language or vendored code", "pinned to today's files, each started by the person", .family("audio capture")),
        ("A new caller of the app's capture wrappers or permission prompts", "pinned callers", .family("capture wrappers")),
        ("A web page asking for the microphone in a web view", "pinned web view files; their pages are not read", .family("web views")),
        ("The audio capture symbols every Mach-O file of the built app imports", "pinned lists on the CI-built debug app", .pinned("capture symbols")),
        ("App Intents, Shortcuts, scripting, Services, user activities", "none exist", .family("intents, scripting, and services")),
        ("Class or symbol names built at run time", "pinned to test detection and the core's loader", .family("names built at run time")),
        ("Launch arguments, read anywhere in the app", "pinned readers; the flags are pinned", .family("launch arguments")),
        ("The app's launch flags", "`--launch-check`, `--dictate-prompt`, and the two renders. A foreground person terminal must also send the start line for `--transcribe-meeting`.", .pinned("launch flags")),
        ("Environment variables (`VAPOR_MAC_*`, `VAPOR_DAEMON_URL`, `VAPOR_LOCAL_MLX_URL`, others)",
         "pinned readers and names: file locations, test windows, server addresses; none starts a recording", .family("environment")),
        ("Environment variable names", "pinned", .pinned("environment names")),
        ("Defaults, which `-key value` arguments set for one run", "pinned readers: window, onboarding, shortcut, permission, and model settings",
         .family("defaults")),
        ("The defaults keys each reader reads", "pinned", .pinned("defaults keys")),
        ("The `vapor:` URL handler", "opens a workspace page only (`application(_:open:)` in the delegate)", .pinned("URL handler")),
        ("Other URL handlers (the phone's `onOpenURL`)", "pinned", .family("URL handler")),
        ("Info.plist entries (URL schemes, services, scripting, document types)", "pinned keys and the `vapor` scheme",
         .pinned("Info.plist keys")),
        ("The global hot key and key monitors", "the person's own key press", .family("key monitors")),
    ]

    /// Each family of the script is in the list, and each family the list names is in the
    /// script, so neither grows alone.
    func testTheListAndTheScanAgree() throws {
        let script = try String(contentsOf: Self.repository.appendingPathComponent("scripts/check-capture-entries.py"), encoding: .utf8)
        let block = try XCTUnwrap(script.range(of: "FAMILIES = {").map { script[$0.upperBound...] })
        let end = try XCTUnwrap(block.range(of: "\n}\n"))
        var families: Set<String> = []
        for line in block[..<end.lowerBound].split(separator: "\n") where line.hasPrefix("    \"") {
            families.insert(String(line.dropFirst(5).prefix { $0 != "\"" }))
        }
        let listed = Set(Self.entries.compactMap { if case .family(let name) = $0.check { return name } else { return nil } })
        XCTAssertEqual(listed, families)
        XCTAssertEqual(families.count, 11)
        for case .pinned(let label) in Self.entries.map(\.check) {
            XCTAssertTrue(script.contains("\(label)\""), label)
        }
        // The combined runner must check the repository before its mutation tests.
        let verify = try String(contentsOf: Self.repository.appendingPathComponent("scripts/verify-repo.sh"), encoding: .utf8)
        XCTAssertTrue(verify.split(separator: "\n").contains("python3 scripts/test-check-capture-entries.py --check"))
    }

    static var repository: URL {
        URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
}
