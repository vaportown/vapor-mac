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
    }

    private var made: [FakeConnection] = []
    private var startResult = true

    private func link(_ captureSwitch: ChunkedCaptureSwitch) -> SpeechServiceLink {
        SpeechServiceLink(switch: captureSwitch, build: "7") { [unowned self] build, onEvent in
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
}
