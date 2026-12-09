import Foundation
import XCTest
@testable import VaporMacCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The ways to start a recording, listed, and each refused unless it comes from the app the
/// person is using. The scans are tripwires for review, not proofs. The service's own entries are run here. The rest of the repository is
/// read by `scripts/check-capture-entries.py` (every source language, vendored code
/// included, and the Info.plist keys) and the built app's imports by its `--binary` mode in
/// CI; `Self.entries` names, for each way in, what stops it and which check holds it.
///
/// Out of this repository's reach, and enumerated by the slices that add them: the daemon's
/// routes (`PUT /v2/recordings` included), the command line's verbs, trigger actions, plugin
/// hooks, the terminal's key and socket, and today's callers of `ml.sock`.
final class SpeechEntryTests: XCTestCase {
    private func pipeEnds() throws -> (read: Int32, write: Int32) {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw XCTSkip("no pipe") }
        return (ends[0], ends[1])
    }

    // MARK: The service's own entries

    func testEveryServiceEntryIsRefusedWithoutTheApp() throws {
        let folder = try TemporaryFolder(self)
        let configuration = SpeechServiceConfiguration(paths: SpeechServicePaths(stateFolder: folder.sub("state")))
        let clock = StubServiceClock()
        let recorder = StubRecorder()

        // 1. `Vapor --speech-service` started by anything but the app: no descriptor 3.
        let (closed, closedWrite) = try pipeEnds()
        _ = closeDescriptor(closed)
        _ = closeDescriptor(closedWrite)
        XCTAssertThrowsError(try SpeechServiceBoot.start(.onForTesting, configuration: configuration, descriptor: closed, verifier: StubVerifier(),
                                                         recorder: recorder, clock: clock)) {
            XCTAssertEqual($0 as? SpeechServiceStartFailure, .capability(.noDescriptor))
        }
        // 2. Started with a descriptor that carries no capability: a file, or an empty pipe.
        let (empty, emptyWrite) = try pipeEnds()
        _ = closeDescriptor(emptyWrite)
        XCTAssertThrowsError(try SpeechServiceBoot.start(.onForTesting, configuration: configuration, descriptor: empty, verifier: StubVerifier(),
                                                         recorder: recorder, clock: clock)) {
            XCTAssertEqual($0 as? SpeechServiceStartFailure, .capability(.short(0)))
        }
        XCTAssertEqual(folder.names(), [], "nothing was made: no folder, no socket")

        // 3. Started with a capability that no app presents: exits at 10 s, having served nothing.
        let (readEnd, writeEnd) = try pipeEnds()
        let capability = SpeechServiceCapability.mint()
        _ = capability.bytes.withUnsafeBytes { Glue.write(writeEnd, $0.baseAddress!, $0.count) }
        _ = closeDescriptor(writeEnd)
        let verifier = StubVerifier()
        let service = try SpeechServiceBoot.start(.onForTesting, configuration: configuration, descriptor: readEnd, verifier: verifier,
                                                  recorder: recorder, clock: clock)

        // 4. Peers that fail the code-signature check: another program, an unsigned one, a
        //    process signed by another team, one whose token cannot be read, another user.
        //    Each is closed with nothing sent.
        for refusal in [PeerRefusal.notTheApp(-67050), .notTheApp(-67062), .noCode(-67065), .noCredentials(22), .otherUser] {
            verifier.queue = [.refused(refusal)]
            let (peer, end) = try StubPeer.pair()
            service.adopt(descriptor: end)
            peer.send(.hello(version: 1, capability: capability.wireText))
            peer.send(.start(request: 1, recording: "rec_01JAGENT", mode: .meeting))
            service.step(timeoutMs: 0)
            XCTAssertEqual(peer.replies(), [], "\(refusal)")
            XCTAssertTrue(peer.closed)
            XCTAssertEqual(peer.bytesReceived, 0)
        }

        // 5. Peers that pass the check but do not present the capability: a command first, a
        //    wrong capability, `attach` before the app's `hello`.
        var other = SeededGenerator(state: 77)
        let attempts: [[SpeechAppRequest]] = [
            [.start(request: 1, recording: "rec_01JAGENT", mode: .meeting)],
            [.hello(version: 1, capability: SpeechServiceCapability.mint(using: &other).wireText), .start(request: 1, recording: "rec_01JAGENT", mode: .prompt)],
            [.attach(version: 1, session: nil), .resume(request: 1)],
        ]
        for attempt in attempts {
            let (peer, end) = try StubPeer.pair()
            service.adopt(descriptor: end)
            for request in attempt { peer.send(request) }
            service.step(timeoutMs: 0)
            XCTAssertEqual(peer.replies(), [], "\(attempt)")
            XCTAssertTrue(peer.closed)
        }
        XCTAssertEqual(recorder.calls, [])

        clock.advance(SpeechServiceCapability.presentationMs)
        XCTAssertEqual(service.step(timeoutMs: 0), .noApp)
        XCTAssertEqual(recorder.starts, 0)

        // 6. The app's own `hello`, replayed by another peer after the app used it.
        let replayFolder = try TemporaryFolder(self)
        let (replayRead, replayWrite) = try pipeEnds()
        _ = capability.bytes.withUnsafeBytes { Glue.write(replayWrite, $0.baseAddress!, $0.count) }
        _ = closeDescriptor(replayWrite)
        let replayService = try SpeechServiceBoot.start(.onForTesting, configuration: SpeechServiceConfiguration(paths: SpeechServicePaths(stateFolder: replayFolder.sub("s"))),
                                                        descriptor: replayRead, verifier: StubVerifier(), recorder: recorder, clock: clock)
        let (app, appEnd) = try StubPeer.pair()
        replayService.adopt(descriptor: appEnd)
        app.send(.hello(version: 1, capability: capability.wireText))
        replayService.step(timeoutMs: 0)
        XCTAssertEqual(app.replies().count, 1)
        let (replay, replayEnd) = try StubPeer.pair()
        replayService.adopt(descriptor: replayEnd)
        replay.send(.hello(version: 1, capability: capability.wireText))
        replay.send(.start(request: 1, recording: "rec_01JAGENT", mode: .meeting))
        replayService.step(timeoutMs: 0)
        XCTAssertEqual(replay.replies(), [])
        XCTAssertTrue(replay.closed)
        XCTAssertEqual(recorder.starts, 0)

        // 7. Another copy of the same signed binary: `--dictate-prompt` from a terminal, a
        //    render, or a second launch. It passes the signature check, but it holds neither
        //    the capability nor the session secret: refused with `noSecret`, and the app keeps
        //    its connection. Orphaned recordings refuse it the same way
        //    (`SpeechServiceCoreTests.testAPeerWithoutTheSecretGetsNothingFromAnOrphanedRecording`).
        recorder.status = SpeechRecordingStatus(id: "rec_01JLIVE", mode: .prompt, phase: .listening, reason: nil, speechMs: 0)
        let callsBefore = recorder.calls
        var guesser = SeededGenerator(state: 78)
        for session in [nil, SpeechSessionSecret.mint(using: &guesser).wireText] {
            let (copy, copyEnd) = try StubPeer.pair()
            replayService.adopt(descriptor: copyEnd)
            copy.send(.attach(version: 1, session: session))
            copy.send(.pause(request: 1, reason: .toggle))
            replayService.step(timeoutMs: 0)
            XCTAssertEqual(copy.replies(), [.refused(request: nil, code: .noSecret)])
            XCTAssertTrue(copy.closed)
        }
        XCTAssertFalse(app.closed)
        XCTAssertEqual(replayService.core.phase, .attached)
        XCTAssertEqual(recorder.calls, callsBefore)

        // 8. The service serves one socket. The terminal's socket comes with terminal voice
        //    through the app, and passes requests to the app; it starts nothing itself.
        XCTAssertEqual(replayService.socketNames, [SpeechServicePaths.socketName])

        // 9. In the shipped build, nothing runs at all.
        XCTAssertThrowsError(try SpeechServiceBoot.start(.off, configuration: configuration, descriptor: readEnd, verifier: StubVerifier(),
                                                         recorder: recorder, clock: clock)) {
            XCTAssertEqual($0 as? SpeechServiceStartFailure, .service(.switchedOff))
        }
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
        ("`Vapor --speech-service` without the capability", "no descriptor 3, or not 32 bytes and end in 2 s: refuses to run", .runHere),
        ("A peer that is not the signed app", "a second barrier: the code-signature check on the socket's audit token, closed with nothing sent;"
            + " the token names a process associated with the socket, not necessarily the sender, so the secrets below are what hold", .runHere),
        ("Every entry of the same signed binary (a second launch, `--dictate-prompt`, a render, a run with any variable or `-key value`)",
         "passes the signature check, which proves the binary and not the entry; it reaches no recording without the one-time capability"
            + " (consumed by the app's first `hello`) or the session secret of the newest `welcome`", .runHere),
        ("A signed copy of the app, or a relaunched app, while a recording is live or orphaned",
         "no capability and no session secret: `noSecret`, nothing read or changed, the app undisturbed", .runHere),
        ("A replayed `hello`", "the capability is consumed by the first", .runHere),
        ("An audio capture API in any source language or vendored code", "pinned to today's files, each started by the person", .family("audio capture")),
        ("A new caller of the app's capture wrappers or permission prompts", "pinned callers", .family("capture wrappers")),
        ("A web page asking for the microphone in a web view", "pinned web view files; their pages are not read", .family("web views")),
        ("The audio capture symbols every Mach-O file of the built app imports", "pinned lists on the CI-built debug app", .pinned("capture symbols")),
        ("App Intents, Shortcuts, scripting, Services, user activities", "none exist", .family("intents, scripting, and services")),
        ("Class or symbol names built at run time", "pinned to test detection and the core's loader", .family("names built at run time")),
        ("Launch arguments, read anywhere in the app", "pinned readers; the flags are pinned", .family("launch arguments")),
        ("The app's launch flags", "`--launch-check`, `--dictate-prompt`, the two renders, `--speech-service`", .pinned("launch flags")),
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
        XCTAssertEqual(families.count, 10)
        for case .pinned(let label) in Self.entries.map(\.check) {
            XCTAssertTrue(script.contains("\(label)\""), label)
        }
        XCTAssertTrue(try String(contentsOf: Self.repository.appendingPathComponent("scripts/verify-repo.sh"), encoding: .utf8)
            .contains("python3 scripts/check-capture-entries.py\n"))
    }

    static var repository: URL {
        URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
}
