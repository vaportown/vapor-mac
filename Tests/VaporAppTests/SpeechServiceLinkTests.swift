// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporApp
@testable import VaporSpeechCore
import VaporSpeechXPC

/// The app's connection to its speech service: none while the switch is off, which it is in
/// every shipped build; with it on, one connection, the relaunch request, and reconnecting
/// after the service ends.
@MainActor
final class SpeechServiceLinkTests: XCTestCase {
    private final class FakeConnection: SpeechServiceConnection {
        let onEvent: @Sendable (SpeechXPCClient.Event) -> Void
        var starts = 0, cancels = 0, startResult = true
        var sent: [SpeechAppRequest] = []
        init(onEvent: @escaping @Sendable (SpeechXPCClient.Event) -> Void) { self.onEvent = onEvent }
        func start() -> Bool { starts += 1; return startResult }
        func send(_ request: SpeechAppRequest) { sent.append(request) }
        func cancel() { cancels += 1 }
        var goodbyes: [Int] = [], goodbyeAnswered = true
        func sayGoodbye(request: Int) -> Bool { goodbyes.append(request); return goodbyeAnswered }
    }

    private var made: [FakeConnection] = []
    private var startResult = true
    /// Scheduled actions, run by the test: no timer runs.
    private var timers: [(Duration, @MainActor () -> Void)] = []

    private func link(_ captureSwitch: ChunkedCaptureSwitch, build: String = "7") -> SpeechServiceLink {
        SpeechServiceLink(switch: captureSwitch, build: build, schedule: { [unowned self] in timers.append(($0, $1)) }) {
            [unowned self] build, onEvent in
            XCTAssertEqual(build, "7")
            let connection = FakeConnection(onEvent: onEvent)
            connection.startResult = self.startResult
            self.made.append(connection)
            return connection
        }
    }

    private let session = String(repeating: "B", count: 43) + "="

    func testTheShippedSwitchKeepsPushToTalkInTheAppAndConnectsNothing() {
        XCTAssertEqual(SpeechCaptureRoute.route(.off), .inApp)
        let link = link(.off)
        XCTAssertFalse(link.connect())
        link.send(.status(request: 1))
        XCTAssertEqual(made.count, 0, "no connection is made, so launchd starts no service")
        XCTAssertEqual(link.status, .idle)
    }

    func testWithTheSwitchOnTheLinkConnectsOnceAndForwardsReplies() {
        XCTAssertEqual(SpeechCaptureRoute.route(.onForTesting), .service)
        let link = link(.onForTesting)
        var replies: [SpeechServiceReply] = []
        link.onReply = { replies.append($0) }
        XCTAssertTrue(link.connect())
        XCTAssertTrue(link.connect(), "one connection at a time")
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(made[0].starts, 1)
        XCTAssertEqual(link.status, .connecting)
        link.send(.status(request: 1))
        XCTAssertEqual(made[0].sent, [], "nothing goes out before the welcome")
        made[0].onEvent(.reply(.welcome(version: 1, session: session, recording: nil, build: "7")))
        XCTAssertEqual(link.status, .connected(session: session))
        made[0].onEvent(.reply(.level(peakMilli: 5)))
        XCTAssertEqual(replies, [.level(peakMilli: 5)])
        link.send(.status(request: 2))
        XCTAssertEqual(made[0].sent, [.status(request: 2)])
    }

    func testAnotherBuildNeedsARelaunchAndNothingConnectsAgain() {
        let link = link(.onForTesting)
        var statuses: [SpeechServiceLink.Status] = []
        link.onStatusChange = { statuses.append($0) }
        link.connect()
        made[0].onEvent(.relaunchNeeded)
        XCTAssertEqual(link.status, .needsRelaunch)
        XCTAssertFalse(link.connect())
        XCTAssertEqual(made.count, 1)
        link.disconnect()
        XCTAssertEqual(link.status, .needsRelaunch, "only a relaunch clears it")
        XCTAssertEqual(statuses, [.connecting, .needsRelaunch])
    }

    func testAnEndedServiceIsReconnectedOnNextUseAndItsLateEventsIgnored() {
        let link = link(.onForTesting)
        link.connect()
        made[0].onEvent(.reply(.welcome(version: 1, session: session, recording: nil, build: "7")))
        made[0].onEvent(.ended)
        XCTAssertEqual(link.status, .idle)
        XCTAssertTrue(link.connect())
        XCTAssertEqual(made.count, 2)
        made[0].onEvent(.reply(.welcome(version: 1, session: session, recording: nil, build: "7")))
        XCTAssertEqual(link.status, .connecting, "an event of the ended connection changes nothing")
        link.disconnect()
        XCTAssertEqual(made[1].cancels, 1)
        XCTAssertEqual(link.status, .idle)
    }

    func testAConnectionThatCannotStartLeavesTheLinkIdle() {
        startResult = false
        let link = link(.onForTesting)
        XCTAssertFalse(link.connect())
        XCTAssertEqual(link.status, .idle)
    }

    /// The link the app makes holds the shipped switch: it routes push-to-talk in the app and
    /// never makes a connection, however often it is asked to connect.
    func testTheLiveLinkRoutesInTheAppAndMakesNothing() {
        XCTAssertEqual(SpeechServiceLink.live(build: "7").route, .inApp)
        var made = 0
        let link = SpeechServiceLink.live(build: "7") { _, onEvent in
            made += 1
            return FakeConnection(onEvent: onEvent)
        }
        XCTAssertEqual(link.route, .inApp)
        XCTAssertFalse(link.connect())
        XCTAssertFalse(link.connect())
        link.send(.status(request: 1))
        XCTAssertEqual(made, 0)
        XCTAssertEqual(link.status, .idle)
    }

    // MARK: Failing visibly

    func testAnEmptyBuildFailsAtOnceAndMakesNothing() {
        for build in ["", String(repeating: "9", count: 33)] {
            let link = link(.onForTesting, build: build)
            XCTAssertFalse(link.connect())
            XCTAssertEqual(link.status, .failed(.noBuild))
            XCTAssertFalse(link.connect())
            link.disconnect()
            XCTAssertEqual(link.status, .failed(.noBuild), "a development run keeps saying why")
        }
        XCTAssertEqual(made.count, 0)
    }

    func testNoWelcomeInTimeFailsAndTheNextPressTriesAgain() {
        let link = link(.onForTesting)
        link.connect()
        XCTAssertEqual(timers.map(\.0), [SpeechServiceLink.handshakeTimeout])
        timers[0].1()
        XCTAssertEqual(link.status, .failed(.handshakeTimedOut))
        XCTAssertEqual(made[0].cancels, 1)
        made[0].onEvent(.reply(.welcome(version: 1, session: session, recording: nil, build: "7")))
        XCTAssertEqual(link.status, .failed(.handshakeTimedOut), "a late welcome of the cancelled connection is ignored")
        XCTAssertTrue(link.connect())
        XCTAssertEqual(made.count, 2)
        made[1].onEvent(.reply(.welcome(version: 1, session: session, recording: nil, build: "7")))
        timers[1].1()
        XCTAssertEqual(link.status, .connected(session: session), "the timer of a welcomed connection does nothing")
    }

    // MARK: Push-to-talk through the service

    private func welcome(_ connection: FakeConnection, open: SpeechRecordingStatus? = nil) {
        connection.onEvent(.reply(.welcome(version: 1, session: session, recording: open, build: "7")))
    }

    func testAPressRecordsAPromptAndItsWordsComeBack() async {
        let link = link(.onForTesting)
        let capture = ServiceSpeechCapture(link: link, recording: "rec_01JPRESS")
        var captions: [String] = []
        capture.onTranscript = { captions.append($1) }
        try? capture.start()
        XCTAssertTrue(capture.isCapturing)
        XCTAssertEqual(made[0].sent, [], "the start waits for the welcome")
        welcome(made[0])
        XCTAssertEqual(made[0].sent, [.start(request: 1, recording: "rec_01JPRESS", mode: .prompt)])
        made[0].onEvent(.reply(.level(peakMilli: 500)))
        made[0].onEvent(.reply(.caption(text: "hel")))
        XCTAssertEqual(capture.levels, [0.5])
        XCTAssertEqual(captions, ["hel"])
        capture.stop()
        XCTAssertEqual(made[0].sent.last, .finish(request: 2))
        for part in SpeechWire.words(recording: "rec_01JPRESS", text: "hello there") { made[0].onEvent(.reply(part)) }
        let result = await capture.finish(keepRecoveryFile: false)
        XCTAssertEqual(result.text, "hello there")
        XCTAssertNil(result.error)
    }

    func testARefusedStartFailsVisibly() async {
        let link = link(.onForTesting)
        let capture = ServiceSpeechCapture(link: link, recording: "rec_01JREFUSE")
        var lost = 0
        capture.onCaptureLost = { lost += 1 }
        try? capture.start()
        welcome(made[0])
        made[0].onEvent(.reply(.refused(request: 1, code: .switchedOff)))
        XCTAssertEqual(lost, 1)
        let result = await capture.finish(keepRecoveryFile: false)
        XCTAssertEqual(result.error, ServiceSpeechCapture.Failure.refused(.switchedOff).message)
    }

    /// The connection ends mid-recording: the capture is lost, and the recording the service
    /// paused is never restarted by the next connect; the next press is refused until it is
    /// recovered.
    func testALostConnectionIsNeverSilentlyRestarted() async {
        let link = link(.onForTesting)
        let capture = ServiceSpeechCapture(link: link, recording: "rec_01JLOST")
        var lost = 0
        capture.onCaptureLost = { lost += 1 }
        try? capture.start()
        welcome(made[0])
        made[0].onEvent(.ended)
        XCTAssertEqual(lost, 1)
        XCTAssertFalse(capture.isCapturing)
        let result = await capture.finish(keepRecoveryFile: true)
        XCTAssertEqual(result.error, ServiceSpeechCapture.Failure.ended.message)
        XCTAssertEqual(made[0].sent, [.start(request: 1, recording: "rec_01JLOST", mode: .prompt)], "no finish on a gone connection")

        let next = ServiceSpeechCapture(link: link, recording: "rec_01JNEXT")
        try? next.start()
        let paused = SpeechRecordingStatus(id: "rec_01JLOST", mode: .prompt, phase: .paused, reason: .appClosed, speechMs: 10)
        welcome(made[1], open: paused)
        XCTAssertEqual(link.openRecording, paused)
        XCTAssertEqual(made[1].sent, [], "nothing is started or resumed")
        let refused = await next.finish(keepRecoveryFile: false)
        XCTAssertEqual(refused.error, ServiceSpeechCapture.Failure.leftOpen.message)
        XCTAssertThrowsError(try ServiceSpeechCapture(link: link).start()) {
            XCTAssertEqual($0 as? ServiceSpeechCapture.Failure, .leftOpen)
        }
    }

    /// Another build is shown to the person; nothing relaunches or reconnects.
    func testARelaunchIsShownAndNeverActedOn() async {
        let link = link(.onForTesting)
        let capture = ServiceSpeechCapture(link: link, recording: "rec_01JRELAUNCH")
        try? capture.start()
        made[0].onEvent(.relaunchNeeded)
        let result = await capture.finish(keepRecoveryFile: false)
        XCTAssertEqual(result.error, ServiceSpeechCapture.Failure.relaunch.message)
        XCTAssertThrowsError(try ServiceSpeechCapture(link: link).start()) {
            XCTAssertEqual($0 as? ServiceSpeechCapture.Failure, .relaunch)
        }
        XCTAssertEqual(made.count, 1)
    }

    // MARK: Goodbye, the user switch, the service's identity, and the words' time limit

    func testGoodbyeGoesOnlyOverAConnectedLinkWithTheLinksRequest() {
        let off = link(.off)
        XCTAssertFalse(off.sayGoodbye())
        let link = link(.onForTesting)
        XCTAssertFalse(link.sayGoodbye(), "nothing connected")
        link.connect()
        XCTAssertFalse(link.sayGoodbye(), "no welcome yet")
        welcome(made[0])
        XCTAssertTrue(link.sayGoodbye())
        made[0].goodbyeAnswered = false
        XCTAssertFalse(link.sayGoodbye())
        XCTAssertEqual(made[0].goodbyes, [SpeechServiceLink.linkRequest, SpeechServiceLink.linkRequest])
        XCTAssertEqual(made.count, 1)
    }

    func testAUserSwitchSendsThePauseOnlyOverAConnectedLink() {
        let off = link(.off)
        off.sessionResigned()
        XCTAssertEqual(made.count, 0, "with the switch off nothing is made")
        let link = link(.onForTesting)
        link.sessionResigned()
        XCTAssertEqual(made.count, 0, "a switch never connects")
        link.connect()
        welcome(made[0])
        link.sessionResigned()
        XCTAssertEqual(made[0].sent, [.pause(request: 0, reason: .sessionSwitched)])
    }

    /// The service paused the press for a user switch: the bar says so. A refusal of the
    /// link's own request (the second switch pause) never ends a press.
    func testAPressPausedForAUserSwitchSaysSo() async {
        let link = link(.onForTesting)
        let capture = ServiceSpeechCapture(link: link, recording: "rec_01JSWITCH")
        try? capture.start()
        welcome(made[0])
        made[0].onEvent(.reply(.refused(request: SpeechServiceLink.linkRequest, code: .notListening)))
        XCTAssertTrue(capture.isCapturing)
        let paused = SpeechRecordingStatus(id: "rec_01JSWITCH", mode: .prompt, phase: .paused, reason: .sessionSwitched, speechMs: 10)
        made[0].onEvent(.reply(.state(request: nil, recording: paused)))
        XCTAssertFalse(capture.isCapturing)
        let result = await capture.finish(keepRecoveryFile: true)
        XCTAssertEqual(result.error, "Paused: you switched to another user")
    }

    func testAServiceThatIsNotThisAppsIsRefusedAndNeverRetried() async {
        let link = link(.onForTesting)
        let capture = ServiceSpeechCapture(link: link, recording: "rec_01JWRONG")
        try? capture.start()
        made[0].onEvent(.wrongService(.executable))
        XCTAssertEqual(link.status, .failed(.wrongService))
        XCTAssertFalse(link.connect())
        XCTAssertEqual(made.count, 1)
        let result = await capture.finish(keepRecoveryFile: false)
        XCTAssertEqual(result.error, ServiceSpeechCapture.Failure.wrongService.message)
    }

    func testWordsThatNeverComeFailVisiblyAndLateOnesChangeNothing() async {
        let link = link(.onForTesting)
        let capture = ServiceSpeechCapture(link: link, recording: "rec_01JSLOW")
        try? capture.start()
        welcome(made[0])
        let before = timers.count
        capture.stop()
        XCTAssertEqual(timers.count, before + 1)
        XCTAssertEqual(timers.last?.0, ServiceSpeechCapture.wordsTimeout)
        timers.last?.1()
        for part in SpeechWire.words(recording: "rec_01JSLOW", text: "too late") { made[0].onEvent(.reply(part)) }
        let result = await capture.finish(keepRecoveryFile: false)
        XCTAssertEqual(result.text, "")
        XCTAssertEqual(result.error, ServiceSpeechCapture.Failure.wordsTimedOut.message)

        let quick = ServiceSpeechCapture(link: link, recording: "rec_01JQUICK")
        try? quick.start()
        quick.stop()
        for part in SpeechWire.words(recording: "rec_01JQUICK", text: "in time") { made[0].onEvent(.reply(part)) }
        timers.last?.1()
        let done = await quick.finish(keepRecoveryFile: false)
        XCTAssertEqual(done.text, "in time")
        XCTAssertNil(done.error)
    }

    /// The loss and left-open messages promise only what exists: no screen offers a recording
    /// back yet, so neither says it will be recovered.
    func testTheMessagesPromiseNoRecovery() {
        for failure in [ServiceSpeechCapture.Failure.ended, .leftOpen] {
            XCTAssertFalse(failure.message.lowercased().contains("recover"), failure.message)
        }
        XCTAssertEqual(ServiceSpeechCapture.Failure.ended.message, "The speech service stopped. What was recorded is kept on this Mac.")
        XCTAssertFalse(ServiceSpeechCapture.Failure.ended.message.contains("paused"), "a crashed service wrote no pause")
        XCTAssertEqual(ServiceSpeechCapture.Failure.leftOpen.message, "A recording from before is still open, so dictation cannot start.")
    }

    /// The delegate says goodbye in `applicationWillTerminate` only, once the quit is certain,
    /// and sends the user-switch pause from the session's resign notification only.
    func testTheDelegateSaysGoodbyeOnlyWhenTheQuitIsCertain() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VaporApp/AppDelegate.swift")
        let source = try String(contentsOf: path, encoding: .utf8)
        XCTAssertEqual(source.components(separatedBy: "sayGoodbye()").count, 2, "one call")
        let terminate = try XCTUnwrap(source.range(of: "func applicationWillTerminate(_ notification: Notification) {"))
        let call = try XCTUnwrap(source.range(of: "sayGoodbye()"))
        let next = try XCTUnwrap(source.range(of: "\n    }\n", options: [.regularExpression], range: terminate.upperBound..<source.endIndex))
        XCTAssertTrue(terminate.upperBound < call.lowerBound && call.upperBound <= next.lowerBound, "inside applicationWillTerminate")
        let should = try XCTUnwrap(source.range(of: "func applicationShouldTerminate(_"))
        let preparation = source[should.lowerBound..<terminate.lowerBound]
        XCTAssertTrue(preparation.contains("store.finishSpeechForQuit()"))
        XCTAssertTrue(preparation.contains(".terminateLater"))
        XCTAssertFalse(preparation.contains("speechServiceLink"), "a cancellable quit must not end the speech service")
        XCTAssertEqual(source.components(separatedBy: "sessionResigned()").count, 2)
        let resign = try XCTUnwrap(source.range(of: "NSWorkspace.sessionDidResignActiveNotification"))
        let switchCall = try XCTUnwrap(source.range(of: "sessionResigned()"))
        XCTAssertTrue(resign.upperBound < switchCall.lowerBound)
        XCTAssertLessThan(source.distance(from: resign.upperBound, to: switchCall.lowerBound), 200)
    }

    func testANewRecordingIdIsValid() {
        XCTAssertTrue(AudioSealLayout.isRecordingId(ServiceSpeechCapture.newRecordingId()))
    }
}
