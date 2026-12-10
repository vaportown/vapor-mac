// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporSpeechCore

/// The service's rules with a stub recorder and a stub clock: the handshake, the requests,
/// the orphan pause and exit, and reattaching.
final class SpeechServiceCoreTests: XCTestCase {
    private var clock: StubServiceClock!
    private var recorder: StubRecorder!
    private var capability: SpeechServiceCapability!
    private var core: SpeechServiceCore!
    /// Every session secret the service issued, oldest first.
    private var issued: [SpeechSessionSecret] = []

    override func setUp() {
        clock = StubServiceClock()
        recorder = StubRecorder()
        var generator = SeededGenerator(state: 11)
        capability = SpeechServiceCapability.mint(using: &generator)
        issued = []
        var secrets = SeededGenerator(state: 12)
        core = SpeechServiceCore(capability: capability, recorder: recorder, clock: clock) { [unowned self] in
            let secret = SpeechSessionSecret.mint(using: &secrets)
            self.issued.append(secret)
            return secret
        }
    }

    /// The `welcome` the service just sent, with the newest secret.
    private func welcome(_ recording: SpeechRecordingStatus?) -> SpeechServiceReply {
        .welcome(version: 1, session: issued.last!.wireText, recording: recording)
    }

    private let a = SpeechConnectionId(1), b = SpeechConnectionId(2), c = SpeechConnectionId(3)

    private func say(_ id: SpeechConnectionId, _ request: SpeechAppRequest) -> [SpeechServiceOutput] {
        core.received(id, line: Array(SpeechWire.encode(request).dropLast()))
    }

    /// Connects `id` as the app that started the service.
    private func attachApp(_ id: SpeechConnectionId) {
        XCTAssertEqual(core.connected(id), [])
        XCTAssertEqual(say(id, .hello(version: 1, capability: capability.wireText)), [.send(id, welcome(nil))])
        XCTAssertEqual(core.phase, .attached)
    }

    // MARK: Push-to-talk's words

    /// A finished prompt recording is recognised, and its words go to the app that asked.
    func testAFinishedPromptIsRecognisedForTheAppThatAsked() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JWORDS", mode: .prompt))
        XCTAssertTrue(say(a, .finish(request: 2)).contains(.recognize(recording: "rec_01JWORDS")))
        XCTAssertEqual(core.recognized(recording: "rec_01JOTHER", text: "no"), [])
        XCTAssertEqual(core.recognized(recording: "rec_01JWORDS", text: "hi"), [.send(a, .words(recording: "rec_01JWORDS", text: "hi"))])
        XCTAssertEqual(core.recognized(recording: "rec_01JWORDS", text: "hi"), [], "once")
    }

    // MARK: The handshake

    func testHelloWithTheCapabilityAttachesTheApp() {
        attachApp(a)
        XCTAssertTrue(core.capabilityConsumed)
        XCTAssertEqual(core.appConnection, a)
    }

    func testNoHelloInTenSecondsExits() {
        clock.advance(SpeechServiceCapability.presentationMs - 1)
        XCTAssertEqual(core.tick(), [])
        clock.advance(1)
        XCTAssertEqual(core.tick(), [.exit(.noApp)])
        XCTAssertEqual(core.phase, .exited(.noApp))
        XCTAssertEqual(recorder.starts, 0)
        XCTAssertEqual(core.connected(a), [.close(a)], "an exited service serves no one")
    }

    /// A connection that closes before its handshake leaves nothing behind.
    func testAClosedConnectionsLinesGoNowhere() {
        _ = core.connected(a)
        XCTAssertEqual(core.disconnected(a), [])
        XCTAssertEqual(core.connectionCount, 0)
        XCTAssertEqual(say(a, .hello(version: 1, capability: capability.wireText)), [], "a closed connection's lines go nowhere")
        XCTAssertFalse(core.capabilityConsumed)
    }

    func testAWrongCapabilityIsClosed() {
        _ = core.connected(a)
        var other = SeededGenerator(state: 12)
        XCTAssertEqual(say(a, .hello(version: 1, capability: SpeechServiceCapability.mint(using: &other).wireText)), [.close(a)])
        _ = core.connected(b)
        XCTAssertEqual(say(b, .hello(version: 1, capability: "not base64")), [.close(b)])
        XCTAssertEqual(core.refusedHellos, 2)
        XCTAssertFalse(core.capabilityConsumed)
        attachApp(c)
    }

    func testAReplayedHelloIsRefused() {
        attachApp(a)
        _ = core.connected(b)
        XCTAssertEqual(say(b, .hello(version: 1, capability: capability.wireText)), [.close(b)])
        XCTAssertEqual(core.appConnection, a)
        // After the app has gone, too.
        _ = core.disconnected(a)
        _ = core.connected(c)
        XCTAssertEqual(say(c, .hello(version: 1, capability: capability.wireText)), [.close(c)])
        XCTAssertEqual(core.refusedHellos, 2)
    }

    func testAttachBeforeTheHelloIsRefused() {
        _ = core.connected(a)
        XCTAssertEqual(say(a, .attach(version: 1, session: nil)), [.close(a)])
        XCTAssertEqual(core.phase, .awaitingApp)
    }

    func testRequestsBeforeTheHandshakeCloseTheConnection() {
        let requests: [SpeechAppRequest] = [.start(request: 1, recording: "rec_01J", mode: .prompt), .pause(request: 1, reason: .toggle),
                                            .resume(request: 1), .finish(request: 1), .status(request: 1), .unknown(kind: "terminal")]
        for (offset, request) in requests.enumerated() {
            let id = SpeechConnectionId(10 + offset)
            _ = core.connected(id)
            XCTAssertEqual(say(id, request), [.close(id)], "\(request)")
        }
        _ = core.connected(a)
        XCTAssertEqual(core.received(a, line: Array("garbage".utf8)), [.close(a)])
        XCTAssertEqual(recorder.calls, [])
    }

    func testAnotherProtocolIsRefused() {
        _ = core.connected(a)
        XCTAssertEqual(say(a, .hello(version: 2, capability: capability.wireText)), [.send(a, .refused(request: nil, code: .version)), .close(a)])
        XCTAssertFalse(core.capabilityConsumed)
    }

    func testAnUnansweredHandshakeIsClosedAfterTwoSeconds() {
        _ = core.connected(a)
        clock.advance(SpeechServiceCore.handshakeMs - 1)
        XCTAssertEqual(core.tick(), [])
        clock.advance(1)
        XCTAssertEqual(core.tick(), [.close(a)])
    }

    func testConnectionsAreBounded() {
        for value in 1...SpeechServiceCore.maxConnections { XCTAssertEqual(core.connected(SpeechConnectionId(value)), []) }
        let extra = SpeechConnectionId(99)
        XCTAssertEqual(core.connected(extra), [.close(extra)])
    }

    // MARK: Requests

    func testStartPauseResumeFinish() {
        attachApp(a)
        let id = "rec_01JTEST"
        XCTAssertEqual(say(a, .start(request: 1, recording: id, mode: .meeting)),
                       [.send(a, .state(request: 1, recording: SpeechRecordingStatus(id: id, mode: .meeting, phase: .listening, reason: nil, speechMs: 0)))])
        XCTAssertEqual(say(a, .start(request: 2, recording: "rec_01JOTHER", mode: .prompt)), [.send(a, .refused(request: 2, code: .busy))])
        XCTAssertEqual(say(a, .pause(request: 3, reason: .toggle)),
                       [.send(a, .state(request: 3, recording: SpeechRecordingStatus(id: id, mode: .meeting, phase: .paused, reason: .toggle, speechMs: 0)))])
        XCTAssertEqual(say(a, .resume(request: 4)),
                       [.send(a, .state(request: 4, recording: SpeechRecordingStatus(id: id, mode: .meeting, phase: .listening, reason: nil, speechMs: 0)))])
        XCTAssertEqual(say(a, .finish(request: 5)),
                       [.send(a, .state(request: 5, recording: SpeechRecordingStatus(id: id, mode: .meeting, phase: .processing, reason: nil, speechMs: 0)))])
        XCTAssertEqual(say(a, .resume(request: 6)), [.send(a, .refused(request: 6, code: .noRecording))])
        XCTAssertEqual(say(a, .status(request: 7)),
                       [.send(a, .state(request: 7, recording: SpeechRecordingStatus(id: id, mode: .meeting, phase: .processing, reason: nil, speechMs: 0)))])
        XCTAssertEqual(recorder.calls, ["start", "pause:toggle", "resume", "finish"])
    }

    /// The app may pause only for the person's reasons; the system's are the service's own.
    func testTheAppCannotGiveASystemPauseReason() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JTEST", mode: .prompt))
        // A user switch is the one interruption the app may also report.
        for reason in RecordingPauseReason.allCases where (reason.isInterruption && reason != .sessionSwitched) || reason == .recovered {
            XCTAssertEqual(say(a, .pause(request: 2, reason: reason)), [.send(a, .refused(request: 2, code: .reason))], reason.rawValue)
        }
        XCTAssertEqual(recorder.calls, ["start"])
    }

    func testARefusedStartIsReported() {
        attachApp(a)
        recorder.refuseStart = .diskLow
        XCTAssertEqual(say(a, .start(request: 1, recording: "rec_01JTEST", mode: .meeting)), [.send(a, .refused(request: 1, code: .diskLow))])
    }

    func testTheAppHearsOfChangesItDidNotAskFor() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JTEST", mode: .prompt))
        XCTAssertEqual(core.tick(), [])
        recorder.interrupt(.sleep)
        XCTAssertEqual(core.tick(), [.send(a, .state(request: nil, recording: recorder.status))])
        XCTAssertEqual(core.tick(), [], "once")
    }

    func testUnknownAndMalformedLinesFromTheApp() {
        attachApp(a)
        XCTAssertEqual(say(a, .unknown(kind: "level-please")), [])
        XCTAssertEqual(core.received(a, line: Array("{".utf8)), [.send(a, .refused(request: nil, code: .malformed))])
        XCTAssertEqual(say(a, .hello(version: 1, capability: capability.wireText)), [.send(a, .refused(request: nil, code: .malformed))])
        XCTAssertEqual(core.appConnection, a)
    }

    // MARK: The app going away

    func testAnOrphanedRecordingPausesAtTenSecondsAndTheServiceExitsSixtyLater() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JTEST", mode: .meeting))
        _ = core.disconnected(a)
        XCTAssertEqual(core.phase, .orphaned(paused: false))
        clock.advance(SpeechServiceCore.orphanPauseMs - 1)
        XCTAssertEqual(core.nextDeadline, clock.now + 1)
        XCTAssertEqual(core.tick(), [])
        XCTAssertEqual(recorder.status?.phase, .listening, "still listening at 9.999 s")
        clock.advance(1)
        XCTAssertEqual(core.tick(), [])
        XCTAssertEqual(recorder.status?.phase, .paused)
        XCTAssertEqual(recorder.status?.reason, .vaporQuitUnexpectedly)
        XCTAssertEqual(core.phase, .orphaned(paused: true))
        clock.advance(SpeechServiceCore.orphanExitMs - 1)
        XCTAssertEqual(core.tick(), [])
        clock.advance(1)
        XCTAssertEqual(core.tick(), [.exit(.orphaned)])
        XCTAssertEqual(recorder.calls.last, "shutdown")
    }

    func testAnOrphanWithNothingRecordingExitsAfterSeventySeconds() {
        attachApp(a)
        _ = core.disconnected(a)
        clock.advance(SpeechServiceCore.orphanPauseMs)
        XCTAssertEqual(core.tick(), [])
        clock.advance(SpeechServiceCore.orphanExitMs)
        XCTAssertEqual(core.tick(), [.exit(.orphaned)])
        XCTAssertEqual(recorder.calls, ["shutdown"])
    }

    /// The same app instance, back on a new connection within 10 s with its secret, finds its
    /// recording still listening.
    func testTheSameAppBackWithinTenSecondsWithItsSecretKeepsListening() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JTEST", mode: .prompt))
        let secret = issued.last!.wireText
        _ = core.disconnected(a)
        clock.advance(9_000)
        XCTAssertEqual(core.tick(), [])
        _ = core.connected(b)
        XCTAssertEqual(say(b, .attach(version: 1, session: secret)), [.send(b, welcome(recorder.status))])
        XCTAssertEqual(recorder.status?.phase, .listening)
        clock.advance(120_000)
        XCTAssertEqual(core.tick(), [])
        XCTAssertEqual(core.phase, .attached)
    }

    /// Back later with its secret, the app finds the recording paused, and it stays paused.
    func testTheSameAppBackLaterWithItsSecretFindsItPaused() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JTEST", mode: .meeting))
        let secret = issued.last!.wireText
        _ = core.disconnected(a)
        clock.advance(30_000)
        _ = core.tick()
        _ = core.connected(b)
        let paused = SpeechRecordingStatus(id: "rec_01JTEST", mode: .meeting, phase: .paused, reason: .vaporQuitUnexpectedly, speechMs: 0)
        XCTAssertEqual(say(b, .attach(version: 1, session: secret)), [.send(b, welcome(paused))])
        XCTAssertEqual(core.tick(), [])
        XCTAssertEqual(recorder.calls, ["start", "pause:vaporQuitUnexpectedly"], "nothing resumes by itself")
        XCTAssertEqual(say(b, .resume(request: 2)).count, 1)
        XCTAssertEqual(recorder.status?.phase, .listening)
    }

    /// An orphaned recording gives a connection that lacks the secret (a
    /// relaunched app included, which holds none) nothing: no status, no finish, no new
    /// recording. The recording is paused at 10 s and the service exits on time.
    func testAPeerWithoutTheSecretGetsNothingFromAnOrphanedRecording() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JTEST", mode: .meeting))
        let secret = issued.last!.wireText
        _ = core.disconnected(a)
        var other = SeededGenerator(state: 98)
        let wrong = SpeechSessionSecret.mint(using: &other).wireText
        for paused in [false, true] {
            if paused {
                clock.advance(SpeechServiceCore.orphanPauseMs)
                XCTAssertEqual(core.tick(), [])
            }
            let callsBefore = recorder.calls, statusBefore = recorder.status
            for (offset, session) in [nil, wrong, capability.wireText, String(secret.dropLast(2)) + "A=", "not base64"].enumerated() {
                let id = SpeechConnectionId(30 + offset + (paused ? 10 : 0))
                XCTAssertEqual(core.connected(id), [])
                XCTAssertEqual(say(id, .attach(version: 1, session: session)), [.send(id, .refused(request: nil, code: .noSecret)), .close(id)])
                for request in [SpeechAppRequest.status(request: 2), .finish(request: 3), .start(request: 4, recording: "rec_01JNEW", mode: .prompt)] {
                    XCTAssertEqual(say(id, request), [], "\(request)")
                }
            }
            for request in [SpeechAppRequest.status(request: 2), .finish(request: 3), .start(request: 4, recording: "rec_01JNEW", mode: .prompt), .resume(request: 5)] {
                let id = SpeechConnectionId(60 + (paused ? 1 : 0))
                _ = core.connected(id)
                XCTAssertEqual(say(id, request), [.close(id)], "a request before any secret")
            }
            XCTAssertEqual(recorder.calls, callsBefore)
            XCTAssertEqual(recorder.status, statusBefore)
            XCTAssertEqual(core.phase, .orphaned(paused: paused))
        }
        XCTAssertEqual(recorder.status?.reason, .vaporQuitUnexpectedly)
        clock.advance(SpeechServiceCore.orphanExitMs)
        XCTAssertEqual(core.tick(), [.exit(.orphaned)])
    }

    /// If the pause does not take, the recorder is shut down at once and the service still
    /// exits at its deadline, whatever the recorder reports.
    func testAnOrphanWhosePauseFailsIsShutDownAndTheServiceStillExits() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JTEST", mode: .meeting))
        recorder.stuck = true
        _ = core.disconnected(a)
        clock.advance(SpeechServiceCore.orphanPauseMs)
        XCTAssertEqual(core.tick(), [])
        XCTAssertEqual(recorder.calls, ["start", "pause:vaporQuitUnexpectedly", "shutdown"])
        XCTAssertEqual(recorder.status?.phase, .listening, "the stub still says listening")
        clock.advance(SpeechServiceCore.orphanExitMs)
        XCTAssertEqual(core.tick(), [.exit(.orphaned)])
        XCTAssertEqual(core.phase, .exited(.orphaned))
    }

    // MARK: Who may take over a live recording

    /// The attached app reconnecting with the secret of its newest `welcome` takes over; the
    /// secret is new at every `welcome`, so the old one opens nothing.
    func testTheSameAppReconnectingWithItsSecretWins() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JTEST", mode: .prompt))
        let first = issued.last!.wireText
        _ = core.connected(b)
        XCTAssertEqual(say(b, .attach(version: 1, session: first)), [.close(a), .send(b, welcome(recorder.status))])
        XCTAssertEqual(core.appConnection, b)
        XCTAssertNotEqual(issued.last!.wireText, first)
        XCTAssertEqual(say(a, .status(request: 1)), [], "the old connection is gone")
        _ = core.connected(c)
        XCTAssertEqual(say(c, .attach(version: 1, session: first)), [.send(c, .refused(request: nil, code: .noSecret)), .close(c)])
        XCTAssertEqual(core.appConnection, b)
    }

    /// A second connection (a second signed copy of the app) without the
    /// secret is refused with `noSecret`, and the attached app is not disturbed.
    func testASecondSignedCopyWithoutTheSecretIsRefused() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JTEST", mode: .prompt))
        var other = SeededGenerator(state: 99)
        for (offset, session) in [nil, SpeechSessionSecret.mint(using: &other).wireText, capability.wireText, "not base64"].enumerated() {
            let id = SpeechConnectionId(20 + offset)
            _ = core.connected(id)
            XCTAssertEqual(say(id, .attach(version: 1, session: session)), [.send(id, .refused(request: nil, code: .noSecret)), .close(id)])
            XCTAssertEqual(say(id, .pause(request: 2, reason: .toggle)), [])
        }
        XCTAssertEqual(core.refusedAttaches, 4)
        XCTAssertEqual(core.appConnection, a)
        XCTAssertEqual(recorder.calls, ["start"])
        XCTAssertEqual(say(a, .status(request: 3)), [.send(a, .state(request: 3, recording: recorder.status))])
    }

    /// No sequence of requests from connections without the newest secret changes a recording
    /// or reads its status, live or orphaned: the recorder
    /// ends each step exactly as a twin service's does, which saw the same clock, the same
    /// requests from the app interleaved with the peers', and no peers at all; the app gets the
    /// same replies from both, and the peers get only refusals.
    func testNoPeerWithoutTheSecretChangesOrReadsARecording() {
        var random = SeededGenerator(state: 2_024)
        var refusedAttaches = 0
        defer { XCTAssertGreaterThan(refusedAttaches, 500, "the runs tried many attaches") }
        // Every run starts from `setUp`, which mints the same capability and the same secrets,
        // so the lines that carry them are encoded once. The core still reads every line off the
        // wire, and each run checks that its secrets are the ones these lines were built from.
        func line(_ request: SpeechAppRequest) -> [UInt8] { Array(SpeechWire.encode(request).dropLast()) }
        setUp()
        var firstSecrets = SeededGenerator(state: 12), twinFirstSecrets = SeededGenerator(state: 13)
        let old = SpeechSessionSecret.mint(using: &firstSecrets).wireText
        let twinSecret = SpeechSessionSecret.mint(using: &twinFirstSecrets).wireText
        let hello = line(.hello(version: 1, capability: capability.wireText))
        let start = line(.start(request: 1, recording: "rec_01JLIVE", mode: .meeting))
        let appAttach = line(.attach(version: 1, session: old)), twinAttach = line(.attach(version: 1, session: twinSecret))
        let appPause = line(.pause(request: 2, reason: .toggle))
        // What the app does between the peers' lines.
        let appActs: [[UInt8]] = [
            .pause(request: 10, reason: .toggle), .resume(request: 11), .status(request: 12), .finish(request: 13),
            .start(request: 14, recording: "rec_01JNEXT", mode: .prompt), .pause(request: 15, reason: .typing),
        ].map(line)
        // A peer's lines; the two with a wrong secret are filled in each run.
        var lines: [[UInt8]] = [
            .attach(version: 1, session: nil), .attach(version: 1, session: old), .attach(version: 1, session: nil),
            .attach(version: 1, session: twinSecret), .attach(version: 2, session: nil),
            .hello(version: 1, capability: capability.wireText), .hello(version: 1, capability: ""),
            .start(request: 3, recording: "rec_01JOTHER", mode: .prompt), .pause(request: 4, reason: .toggle),
            .pause(request: 5, reason: .appClosed), .resume(request: 6), .finish(request: 7), .status(request: 8),
        ].map(line)
        // 150 runs: 25 of each of the six shapes (orphaned or not, by `run % 3`; the app's pause
        // or not, by `run % 2`), each with its own wrong secrets and 40 random steps.
        for run in 0..<150 {
            defer { refusedAttaches += core.refusedAttaches }
            setUp()
            let orphaned = run % 3 == 2
            // The twin: the same start, the same app history, the same clock, and no peers.
            let twinRecorder = StubRecorder()
            var twinSecrets = SeededGenerator(state: 13)
            let twin = SpeechServiceCore(capability: capability, recorder: twinRecorder, clock: clock) { SpeechSessionSecret.mint(using: &twinSecrets) }
            func both(_ body: (SpeechServiceCore, StubRecorder) -> Void) {
                body(core, recorder)
                body(twin, twinRecorder)
            }
            guard core.connected(a).isEmpty, twin.connected(a).isEmpty,
                  core.received(a, line: hello) == [.send(a, .welcome(version: 1, session: old, recording: nil))],
                  twin.received(a, line: hello) == [.send(a, .welcome(version: 1, session: twinSecret, recording: nil))],
                  core.phase == .attached
            else { return XCTFail("run \(run): the app did not attach with the secrets the lines carry") }
            both { core, _ in _ = core.received(a, line: start) }
            // The app reconnects once with its secret, so an old secret exists to replay.
            _ = core.connected(b)
            _ = core.received(b, line: appAttach)
            _ = twin.connected(b)
            _ = twin.received(b, line: twinAttach)
            if run % 2 == 1 { both { core, _ in _ = core.received(b, line: appPause) } }
            if orphaned { both { core, _ in _ = core.disconnected(b) } }
            let app = core.appConnection
            var wrong = SeededGenerator(state: UInt64(run) + 5_000)
            let wrongSecret = SpeechSessionSecret.mint(using: &wrong).wireText
            lines[2] = line(.attach(version: 1, session: wrongSecret))
            lines[6] = line(.hello(version: 1, capability: wrongSecret))
            var peers: [SpeechConnectionId] = []
            for step in 0..<40 {
                let roll = Int(random.next() % 16)
                if roll < 3 || peers.isEmpty {
                    let id = SpeechConnectionId(100 + run * 100 + step)
                    if core.connected(id).isEmpty { peers.append(id) }
                    continue
                }
                let peer = peers[Int(random.next() % UInt64(peers.count))]
                var outputs: [SpeechServiceOutput]
                switch roll {
                case 14, 15:
                    // The app acts, on both services, while it is still connected.
                    guard let app, !orphaned else { continue }
                    let act = appActs[Int(random.next() % UInt64(appActs.count))]
                    outputs = core.received(app, line: act)
                    let twinOutputs = twin.received(app, line: act)
                    if outputs != twinOutputs {
                        XCTFail("run \(run) step \(step): the app got \(outputs), its twin \(twinOutputs)")
                        return
                    }
                case 13: outputs = core.disconnected(peer); peers.removeAll { $0 == peer }
                case 12:
                    clock.advance(Int64(random.next() % 9_000))
                    outputs = core.tick()
                    let twinOutputs = twin.tick()
                    XCTAssertEqual(outputs.contains { if case .exit = $0 { return true } else { return false } },
                                   twinOutputs.contains { if case .exit = $0 { return true } else { return false } }, "run \(run) step \(step)")
                default:
                    // Half the lines are handshakes, the first line a peer must send.
                    let pick = random.next() % 2 == 0 ? Int(random.next() % 7) : Int(random.next() % UInt64(lines.count))
                    outputs = core.received(peer, line: lines[pick])
                }
                for output in outputs {
                    switch output {
                    case .send(let id, let reply):
                        if id == app || reply == .refused(request: nil, code: .noSecret) || reply == .refused(request: nil, code: .version) { continue }
                        XCTFail("run \(run) step \(step): \(reply)")
                    case .close(let id):
                        if id == app, case .exited = core.phase { continue }
                        if id == app { XCTFail("run \(run) step \(step): the app was closed") }
                        peers.removeAll { $0 == id }
                    case .exit, .recognize, .departed: break
                    }
                }
                // One comparison a step, asserted only when it fails: the suite has a time limit.
                if recorder.calls != twinRecorder.calls || recorder.status != twinRecorder.status || core.phase != twin.phase || core.appConnection != app {
                    XCTFail("run \(run) step \(step): \(recorder.calls) \(twinRecorder.calls) \(core.phase) \(twin.phase) \(String(describing: core.appConnection))")
                    return
                }
                if case .exited = core.phase { break }
            }
        }
    }
}
