import XCTest
@testable import VaporMacCore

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
        XCTAssertEqual(core.connected(id, verdict: .app), [])
        XCTAssertEqual(say(id, .hello(version: 1, capability: capability.wireText)), [.send(id, welcome(nil))])
        XCTAssertEqual(core.phase, .attached)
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
        XCTAssertEqual(core.connected(a, verdict: .app), [.close(a)], "an exited service serves no one")
    }

    func testAPeerThatFailsTheCheckIsClosedWithNothingSent() {
        for refusal in [PeerRefusal.notTheApp(-67050), .noCode(-67065), .noCredentials(9), .otherUser, .unsupported, .requirementInvalid(-67052)] {
            XCTAssertEqual(core.connected(a, verdict: .refused(refusal)), [.close(a)])
        }
        XCTAssertEqual(core.refusedPeers, 6)
        XCTAssertEqual(core.connectionCount, 0)
        XCTAssertEqual(say(a, .hello(version: 1, capability: capability.wireText)), [], "a closed connection's lines go nowhere")
        XCTAssertFalse(core.capabilityConsumed)
    }

    func testAWrongCapabilityIsClosed() {
        _ = core.connected(a, verdict: .app)
        var other = SeededGenerator(state: 12)
        XCTAssertEqual(say(a, .hello(version: 1, capability: SpeechServiceCapability.mint(using: &other).wireText)), [.close(a)])
        _ = core.connected(b, verdict: .app)
        XCTAssertEqual(say(b, .hello(version: 1, capability: "not base64")), [.close(b)])
        XCTAssertEqual(core.refusedHellos, 2)
        XCTAssertFalse(core.capabilityConsumed)
        attachApp(c)
    }

    func testAReplayedHelloIsRefused() {
        attachApp(a)
        _ = core.connected(b, verdict: .app)
        XCTAssertEqual(say(b, .hello(version: 1, capability: capability.wireText)), [.close(b)])
        XCTAssertEqual(core.appConnection, a)
        // After the app has gone, too.
        _ = core.disconnected(a)
        _ = core.connected(c, verdict: .app)
        XCTAssertEqual(say(c, .hello(version: 1, capability: capability.wireText)), [.close(c)])
        XCTAssertEqual(core.refusedHellos, 2)
    }

    func testAttachBeforeTheHelloIsRefused() {
        _ = core.connected(a, verdict: .app)
        XCTAssertEqual(say(a, .attach(version: 1, session: nil)), [.close(a)])
        XCTAssertEqual(core.phase, .awaitingApp)
    }

    func testRequestsBeforeTheHandshakeCloseTheConnection() {
        let requests: [SpeechAppRequest] = [.start(request: 1, recording: "rec_01J", mode: .prompt), .pause(request: 1, reason: .toggle),
                                            .resume(request: 1), .finish(request: 1), .status(request: 1), .unknown(kind: "terminal")]
        for (offset, request) in requests.enumerated() {
            let id = SpeechConnectionId(10 + offset)
            _ = core.connected(id, verdict: .app)
            XCTAssertEqual(say(id, request), [.close(id)], "\(request)")
        }
        _ = core.connected(a, verdict: .app)
        XCTAssertEqual(core.received(a, line: Array("garbage".utf8)), [.close(a)])
        XCTAssertEqual(recorder.calls, [])
    }

    func testAnotherProtocolIsRefused() {
        _ = core.connected(a, verdict: .app)
        XCTAssertEqual(say(a, .hello(version: 2, capability: capability.wireText)), [.send(a, .refused(request: nil, code: .version)), .close(a)])
        XCTAssertFalse(core.capabilityConsumed)
    }

    func testAnUnansweredHandshakeIsClosedAfterTwoSeconds() {
        _ = core.connected(a, verdict: .app)
        clock.advance(SpeechServiceCore.handshakeMs - 1)
        XCTAssertEqual(core.tick(), [])
        clock.advance(1)
        XCTAssertEqual(core.tick(), [.close(a)])
    }

    func testConnectionsAreBounded() {
        for value in 1...SpeechServiceCore.maxConnections { XCTAssertEqual(core.connected(SpeechConnectionId(value), verdict: .app), []) }
        let extra = SpeechConnectionId(99)
        XCTAssertEqual(core.connected(extra, verdict: .app), [.close(extra)])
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
        for reason in RecordingPauseReason.allCases where reason.isInterruption || reason == .recovered {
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
        XCTAssertEqual(recorder.status?.reason, .appClosed)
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

    /// An app that restarts within 10 s finds its recording still listening.
    func testAnAppBackWithinTenSecondsKeepsListening() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JTEST", mode: .prompt))
        _ = core.disconnected(a)
        clock.advance(9_000)
        XCTAssertEqual(core.tick(), [])
        _ = core.connected(b, verdict: .app)
        XCTAssertEqual(say(b, .attach(version: 1, session: nil)), [.send(b, welcome(recorder.status))])
        XCTAssertEqual(recorder.status?.phase, .listening)
        clock.advance(120_000)
        XCTAssertEqual(core.tick(), [])
        XCTAssertEqual(core.phase, .attached)
    }

    /// An app that comes back later finds the recording paused, and it stays paused.
    func testAReturningAppReattachesToAPausedRecording() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JTEST", mode: .meeting))
        _ = core.disconnected(a)
        clock.advance(30_000)
        _ = core.tick()
        _ = core.connected(b, verdict: .app)
        let paused = SpeechRecordingStatus(id: "rec_01JTEST", mode: .meeting, phase: .paused, reason: .appClosed, speechMs: 0)
        XCTAssertEqual(say(b, .attach(version: 1, session: nil)), [.send(b, welcome(paused))])
        XCTAssertEqual(core.tick(), [])
        XCTAssertEqual(recorder.calls, ["start", "pause:appClosed"], "nothing resumes by itself")
        XCTAssertEqual(say(b, .resume(request: 2)).count, 1)
        XCTAssertEqual(recorder.status?.phase, .listening)
    }

    /// A returning app must still pass the check; a refused one leaves the orphan timer going.
    func testAReturningPeerThatFailsTheCheckChangesNothing() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JTEST", mode: .prompt))
        _ = core.disconnected(a)
        XCTAssertEqual(core.connected(b, verdict: .refused(.notTheApp(-67050))), [.close(b)])
        clock.advance(SpeechServiceCore.orphanPauseMs)
        _ = core.tick()
        XCTAssertEqual(recorder.status?.reason, .appClosed)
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
        XCTAssertEqual(recorder.calls, ["start", "pause:appClosed", "shutdown"])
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
        _ = core.connected(b, verdict: .app)
        XCTAssertEqual(say(b, .attach(version: 1, session: first)), [.close(a), .send(b, welcome(recorder.status))])
        XCTAssertEqual(core.appConnection, b)
        XCTAssertNotEqual(issued.last!.wireText, first)
        XCTAssertEqual(say(a, .status(request: 1)), [], "the old connection is gone")
        _ = core.connected(c, verdict: .app)
        XCTAssertEqual(say(c, .attach(version: 1, session: first)), [.send(c, .refused(request: nil, code: .appAttached)), .close(c)])
        XCTAssertEqual(core.appConnection, b)
    }

    /// A second peer that passes the check (a second signed copy of the app) without the
    /// secret is refused with `appAttached`, and the attached app is not disturbed.
    func testASecondSignedCopyWithoutTheSecretIsRefused() {
        attachApp(a)
        _ = say(a, .start(request: 1, recording: "rec_01JTEST", mode: .prompt))
        var other = SeededGenerator(state: 99)
        for (offset, session) in [nil, SpeechSessionSecret.mint(using: &other).wireText, capability.wireText, "not base64"].enumerated() {
            let id = SpeechConnectionId(20 + offset)
            _ = core.connected(id, verdict: .app)
            XCTAssertEqual(say(id, .attach(version: 1, session: session)), [.send(id, .refused(request: nil, code: .appAttached)), .close(id)])
            XCTAssertEqual(say(id, .pause(request: 2, reason: .toggle)), [])
        }
        XCTAssertEqual(core.refusedAttaches, 4)
        XCTAssertEqual(core.appConnection, a)
        XCTAssertEqual(recorder.calls, ["start"])
        XCTAssertEqual(say(a, .status(request: 3)), [.send(a, .state(request: 3, recording: recorder.status))])
    }

    /// No sequence of requests from peers that pass the check but lack the attached app's
    /// secret changes a live recording, keeps a connection, or gets anything but a refusal.
    func testNoPeerWithoutTheSecretChangesALiveRecording() {
        var random = SeededGenerator(state: 2_024)
        var refusedAttaches = 0
        defer { XCTAssertGreaterThan(refusedAttaches, 1_000, "the runs tried many takeovers") }
        for run in 0..<300 {
            defer { refusedAttaches += core.refusedAttaches }
            setUp()
            attachApp(a)
            _ = say(a, .start(request: 1, recording: "rec_01JLIVE", mode: .meeting))
            // The app reconnects once with its secret, so an old secret exists to replay.
            let old = issued.last!.wireText
            _ = core.connected(b, verdict: .app)
            _ = say(b, .attach(version: 1, session: old))
            if run % 2 == 1 { _ = say(b, .pause(request: 2, reason: .toggle)) }
            let baseline = (recorder.calls, recorder.status, core.appConnection)
            var wrong = SeededGenerator(state: UInt64(run) + 5_000)
            let wrongSecret = SpeechSessionSecret.mint(using: &wrong).wireText
            var peers: [SpeechConnectionId] = []
            for step in 0..<40 {
                let roll = Int(random.next() % 14)
                if roll < 3 || peers.isEmpty {
                    let id = SpeechConnectionId(100 + run * 100 + step)
                    if core.connected(id, verdict: random.next() % 4 == 0 ? .refused(.notTheApp(-67050)) : .app).isEmpty { peers.append(id) }
                    continue
                }
                let peer = peers[Int(random.next() % UInt64(peers.count))]
                let requests: [SpeechAppRequest] = [
                    .attach(version: 1, session: nil), .attach(version: 1, session: old), .attach(version: 1, session: wrongSecret),
                    .attach(version: 2, session: nil), .hello(version: 1, capability: capability.wireText), .hello(version: 1, capability: wrongSecret),
                    .start(request: 3, recording: "rec_01JOTHER", mode: .prompt), .pause(request: 4, reason: .toggle),
                    .pause(request: 5, reason: .appClosed), .resume(request: 6), .finish(request: 7), .status(request: 8),
                ]
                var outputs: [SpeechServiceOutput]
                switch roll {
                case 13: outputs = core.disconnected(peer); peers.removeAll { $0 == peer }
                case 12: clock.advance(Int64(random.next() % 3_000)); outputs = core.tick()
                default:
                    // Half the lines are handshakes, the first line a peer must send.
                    let pick = random.next() % 2 == 0 ? Int(random.next() % 6) : Int(random.next() % UInt64(requests.count))
                    outputs = say(peer, requests[pick])
                }
                for output in outputs {
                    switch output {
                    case .send(let id, let reply):
                        if id == b { continue }
                        XCTAssertTrue(reply == .refused(request: nil, code: .appAttached) || reply == .refused(request: nil, code: .version),
                                      "run \(run) step \(step): \(reply)")
                    case .close(let id):
                        XCTAssertNotEqual(id, b, "run \(run) step \(step)")
                        peers.removeAll { $0 == id }
                    case .exit: XCTFail("run \(run) step \(step): exit")
                    }
                }
                XCTAssertEqual(recorder.calls, baseline.0, "run \(run) step \(step)")
                XCTAssertEqual(recorder.status, baseline.1, "run \(run) step \(step)")
                XCTAssertEqual(core.appConnection, baseline.2, "run \(run) step \(step)")
                if recorder.calls != baseline.0 || core.appConnection != baseline.2 { return }
            }
        }
    }
}
