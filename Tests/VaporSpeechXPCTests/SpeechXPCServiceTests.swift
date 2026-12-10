// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import CryptoKit
import Security
import XPC
@testable import VaporSpeechCore
@testable import VaporSpeechXPC
@testable import VaporSpeech

/// The adapter end to end over an anonymous listener in this process.
///
/// What these tests cannot show, and the checks on a real Mac do: that launchd finds the
/// service only inside the bundle of the app that asks and starts one per app instance; that
/// launch constraints refuse any other launch; that Vapor's Developer ID signature satisfies
/// the release requirements (only the refusal of a process that does not is shown here); and
/// that the system delivers `SIGTERM` and termination-imminent when the app dies (both are
/// injected here).
final class SpeechXPCServiceTests: XCTestCase {
    override func setUp() {
        super.setUp()
        XCTAssertFalse(ServiceRig.selfRequirement.isEmpty, "this process has no designated requirement to stand in for the app")
    }

    // MARK: The handshake

    func testTheAppsHelloIsWelcomedWithBothBuildsAndItsRequestsAreServed() {
        let rig = ServiceRig()
        let (app, _) = rig.app()
        app.send(.start(request: 1, recording: "rec_01JXPC", mode: .prompt))
        guard case .reply(.state(1, let status?), false)? = app.next() else { return XCTFail("no state") }
        XCTAssertEqual(status.phase, .listening)
        XCTAssertEqual(rig.onQueue { rig.recorder.calls }, ["start"])
    }

    func testAnotherBuildIsRefusedAndClosed() {
        let rig = ServiceRig()
        let app = rig.peer()
        app.send(.hello(version: 1, capability: nil, build: "8"))
        XCTAssertEqual(app.next(), .reply(.refused(request: nil, code: .build), expectsReply: false))
        XCTAssertEqual(app.next(), .ended)
        XCTAssertEqual(rig.onQueue { rig.recorder.calls }, [])
    }

    func testTheClientAsksForARelaunchWhenTheBuildsDiffer() {
        let rig = ServiceRig(build: "7")
        let events = EventBox()
        let client = SpeechXPCClient(connection: xpc_connection_create_from_endpoint(rig.endpoint), requirement: ServiceRig.selfRequirement,
                                     build: "8", queue: DispatchQueue(label: "test.client")) { events.add($0) }
        XCTAssertTrue(client.start())
        XCTAssertEqual(events.next(), .relaunchNeeded)
    }

    func testTheClientIsWelcomedAndAnswersLevels() {
        let rig = ServiceRig()
        let events = EventBox()
        let client = SpeechXPCClient(connection: xpc_connection_create_from_endpoint(rig.endpoint), requirement: ServiceRig.selfRequirement,
                                     build: "7", queue: DispatchQueue(label: "test.client")) { events.add($0) }
        XCTAssertTrue(client.start())
        guard case .reply(.welcome(_, _, _, "7", _))? = events.next() else { return XCTFail("no welcome") }
        rig.service.offer(.level(peakMilli: 100))
        XCTAssertEqual(events.next(), .reply(.level(peakMilli: 100)))
        // The client's reply frees the stream: the next level goes out after the spacing.
        rig.service.offer(.level(peakMilli: 200))
        XCTAssertEqual(events.next(), .reply(.level(peakMilli: 200)))
        client.cancel()
    }

    // MARK: A secret on every connection

    func testNoConnectionButTheAppsIsServedAndAttachIsRefused() {
        let rig = ServiceRig()
        // A command as a first message: closed with nothing sent.
        let early = rig.peer()
        early.send(.status(request: 1))
        XCTAssertEqual(early.next(), .ended)
        let (app, session) = rig.app()
        // A second hello, and an attach with the app's own session secret: both closed with
        // nothing sent. A new app instance gets a new service, so nothing may attach.
        let second = rig.peer()
        second.send(.hello(version: 1, capability: nil, build: "7"))
        XCTAssertEqual(second.next(), .ended)
        let attach = rig.peer()
        attach.send(.attach(version: 1, session: session))
        XCTAssertEqual(attach.next(), .ended)
        let command = rig.peer()
        command.send(.start(request: 9, recording: "rec_01JOTHER", mode: .meeting))
        XCTAssertEqual(command.next(), .ended)
        // A message that is not a line, as a first message: closed.
        let junk = rig.peer()
        xpc_connection_send_message(junk.connection, xpc_dictionary_create(nil, nil, 0))
        XCTAssertEqual(junk.next(), .ended)
        // The app is undisturbed, and the recorder heard only the app.
        app.send(.status(request: 2))
        XCTAssertEqual(app.next(), .reply(.state(request: 2, recording: nil), expectsReply: false))
        XCTAssertEqual(rig.onQueue { rig.recorder.calls }, [])
        XCTAssertNil(rig.exit(timeout: 0))
    }

    // MARK: The requirement

    /// Both release requirements, and the debug ones, compile with the system's requirement
    /// language, offline: so a peer refused below failed the requirement, not its parsing. That a
    /// real Developer ID signature satisfies them needs a signed build (the real-Mac script).
    func testTheRequirementsCompile() {
        for text in [SpeechServiceRequirement.appDeveloperID, SpeechServiceRequirement.serviceDeveloperID,
                     SpeechServiceRequirement.app, SpeechServiceRequirement.service] {
            var requirement: SecRequirement?
            XCTAssertEqual(SecRequirementCreateWithString(text as CFString, [], &requirement), errSecSuccess, text)
            XCTAssertNotNil(requirement)
        }
        var invalid: SecRequirement?
        XCTAssertNotEqual(SecRequirementCreateWithString("this is not a requirement" as CFString, [], &invalid), errSecSuccess)
    }

    func testAPeerThatFailsTheRequirementIsRefused() {
        // The release requirement names Vapor's Developer ID, which this test process lacks. It
        // compiles (testTheRequirementsCompile), so the refusal is the system's check of the peer.
        let rig = ServiceRig(requirement: SpeechServiceRequirement.appDeveloperID)
        let peer = rig.peer()
        peer.send(.hello(version: 1, capability: nil, build: "7"))
        XCTAssertEqual(peer.next(), .ended)
        XCTAssertEqual(rig.onQueue { rig.recorder.calls }, [])
        XCTAssertNil(rig.exit(timeout: 0))
    }

    func testTheClientRefusesAServiceThatFailsItsRequirement() {
        let rig = ServiceRig()
        let events = EventBox()
        let client = SpeechXPCClient(connection: xpc_connection_create_from_endpoint(rig.endpoint),
                                     requirement: SpeechServiceRequirement.serviceDeveloperID, build: "7",
                                     queue: DispatchQueue(label: "test.client")) { events.add($0) }
        XCTAssertTrue(client.start())
        XCTAssertEqual(events.next(), .ended)
    }

    func testAnInvalidRequirementCancelsTheConnectionUnread() {
        let rig = ServiceRig(requirement: "this is not a requirement")
        let peer = rig.peer()
        peer.send(.hello(version: 1, capability: nil, build: "7"))
        XCTAssertEqual(peer.next(), .ended)
        XCTAssertEqual(rig.onQueue { rig.recorder.calls }, [])
    }

    // MARK: Level and caption

    func testOneLevelAndOneCaptionAwaitTheirRepliesAndTheNewestReplacesTheHeld() {
        let rig = ServiceRig()
        let (app, _) = rig.app()
        app.answers = false
        rig.service.offer(.level(peakMilli: 100))
        rig.service.offer(.caption(text: "one"))
        rig.service.offer(.level(peakMilli: 200))
        rig.service.offer(.level(peakMilli: 300))
        rig.service.offer(.caption(text: "two"))
        rig.service.offer(.caption(text: "three"))
        var first: [SpeechServiceReply] = []
        for _ in 0..<2 { first += [app.nextHeld()].compactMap { $0 } }
        XCTAssertEqual(Set(first.map(\.description)), Set([SpeechServiceReply.level(peakMilli: 100), .caption(text: "one")].map(\.description)))
        XCTAssertTrue(app.isQuiet(), "a second message of a kind went out before the first was answered")
        // Answering frees each stream; only the newest held value follows.
        app.answerOldest()
        app.answerOldest()
        var second: [SpeechServiceReply] = []
        for _ in 0..<2 { second += [app.nextHeld()].compactMap { $0 } }
        XCTAssertEqual(Set(second.map(\.description)), Set([SpeechServiceReply.level(peakMilli: 300), .caption(text: "three")].map(\.description)))
        XCTAssertTrue(app.isQuiet())
    }

    // MARK: The app's end

    func testInvalidationStopsTheRecordingLetsGoAndExits() {
        let rig = ServiceRig()
        let (app, _) = rig.app()
        app.send(.start(request: 1, recording: "rec_01JEND", mode: .meeting))
        _ = app.next()
        XCTAssertTrue(rig.onQueue { rig.keepAlive.held }, "no transaction or activity while recording")
        app.cancel()
        XCTAssertEqual(rig.exit(), .appGone)
        rig.onQueue {
            XCTAssertEqual(rig.recorder.calls, ["start", "shutdown"])
            XCTAssertEqual(rig.recorder.status?.phase, .paused)
            XCTAssertEqual(rig.recorder.status?.reason, .vaporQuitUnexpectedly)
            XCTAssertEqual(rig.recorder.departures, [.lost(cause: .invalidated, host: .xpc, serviceBuild: "7")])
            XCTAssertFalse(rig.keepAlive.held)
            XCTAssertEqual(rig.service.exited, .appGone)
        }
        // Nothing more is served.
        let late = rig.peer()
        late.send(.hello(version: 1, capability: nil, build: "7"))
        XCTAssertEqual(late.next(), .ended)
    }

    func testTerminationImminentStopsTheRecordingAndExits() {
        let rig = ServiceRig()
        let (app, _) = rig.app()
        app.send(.start(request: 1, recording: "rec_01JIMMINENT", mode: .prompt))
        _ = app.next()
        rig.onQueue { rig.service.handle(XPC_ERROR_TERMINATION_IMMINENT, from: SpeechConnectionId(1)) }
        XCTAssertEqual(rig.exit(), .terminated)
        XCTAssertEqual(app.next(), .ended)
        rig.onQueue {
            XCTAssertEqual(rig.recorder.calls, ["start", "shutdown"])
            XCTAssertEqual(rig.recorder.status?.reason, .vaporQuitUnexpectedly)
            XCTAssertEqual(rig.recorder.departures, [.lost(cause: .terminationImminent, host: .xpc, serviceBuild: "7")])
            XCTAssertFalse(rig.keepAlive.held)
        }
    }

    func testSIGTERMIsHandledAndDoesTheSame() {
        let rig = ServiceRig()
        let (app, _) = rig.app()
        app.send(.start(request: 1, recording: "rec_01JSIGTERM", mode: .prompt))
        _ = app.next()
        let source = rig.service.handleSIGTERM()
        defer {
            source.cancel()
            signal(SIGTERM, SIG_DFL)
        }
        XCTAssertEqual(kill(getpid(), SIGTERM), 0)
        XCTAssertEqual(rig.exit(), .terminated)
        rig.onQueue {
            XCTAssertEqual(rig.recorder.calls, ["start", "shutdown"])
            XCTAssertEqual(rig.recorder.status?.reason, .vaporQuitUnexpectedly)
            XCTAssertEqual(rig.recorder.departures, [.lost(cause: .terminated, host: .xpc, serviceBuild: "7")])
        }
    }

    func testNoTransactionWithoutAnOpenRecording() {
        let rig = ServiceRig()
        let (app, _) = rig.app()
        app.send(.status(request: 1))
        _ = app.next()
        XCTAssertEqual(rig.onQueue { rig.keepAlive.holds }, 0)
    }

    // MARK: Push-to-talk's words

    func testAFinishedPromptRecordingsWordsComeBackToTheApp() {
        let recognizer = FixedRecognizer("hello there")
        let rig = ServiceRig(recognizer: recognizer)
        let (app, _) = rig.app()
        app.send(.start(request: 1, recording: "rec_01JWORDS", mode: .prompt))
        guard case .reply(.state(1, _), false)? = app.next() else { return XCTFail("no start") }
        app.send(.finish(request: 2))
        guard case .reply(.state(2, let status?), false)? = app.next() else { return XCTFail("no finish") }
        XCTAssertEqual(status.phase, .processing)
        XCTAssertEqual(app.next(), .reply(.words(recording: "rec_01JWORDS", text: "hello there"), expectsReply: false))
        XCTAssertEqual(rig.onQueue { recognizer.asked }, ["rec_01JWORDS"])
    }

    func testNoRecogniserMeansNoWordsNotSilence() {
        let rig = ServiceRig()
        let (app, _) = rig.app()
        app.send(.start(request: 1, recording: "rec_01JNONE", mode: .prompt))
        _ = app.next()
        app.send(.finish(request: 2))
        _ = app.next()
        XCTAssertEqual(app.next(), .reply(.words(recording: "rec_01JNONE", text: nil), expectsReply: false))
    }

    // MARK: The client always answers

    /// A message that expects a reply gets one even when this build cannot read it, so a lost
    /// message never stops its stream for the session.
    func testTheClientAnswersAMessageItCannotRead() {
        let queue = DispatchQueue(label: "test.unreadable")
        let answered = DispatchSemaphore(value: 0)
        let listener = xpc_connection_create(nil, queue)
        xpc_connection_set_event_handler(listener) { peer in
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            xpc_connection_set_event_handler(peer) { _ in }
            xpc_connection_activate(peer)
            let message = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_string(message, SpeechXPCMessage.key, "not a line this build reads")
            xpc_connection_send_message_with_reply(peer, message, queue) { reply in
                if xpc_get_type(reply) == XPC_TYPE_DICTIONARY { answered.signal() }
            }
        }
        xpc_connection_activate(listener)
        defer { xpc_connection_cancel(listener) }
        let client = SpeechXPCClient(connection: xpc_connection_create_from_endpoint(xpc_endpoint_create(listener)),
                                     requirement: ServiceRig.selfRequirement, build: "7", queue: DispatchQueue(label: "test.client")) { _ in }
        XCTAssertTrue(client.start())
        XCTAssertEqual(answered.wait(timeout: .now() + 2), .success)
        client.cancel()
    }

    // MARK: The shipped recorder

    func testTheShippedSwitchMakesTheSwitchedOffRecorder() {
        XCTAssertTrue(SpeechServiceRecorders.make(switch: .off, parts: nil) is SwitchedOffRecorder)
        let parts = SpeechServiceRecorders.Parts(keys: UnavailableKeyStore(), root: NSTemporaryDirectory(), device: "dev",
                                                 source: { _ in fatalError("no source is made with the switch off") },
                                                 sleep: { _ in fatalError("no sleep events are made with the switch off") },
                                                 console: { _ in fatalError("no console events are made with the switch off") },
                                                 power: { _ in fatalError("no assertion is made with the switch off") })
        XCTAssertTrue(SpeechServiceRecorders.make(switch: .off, parts: parts) is SwitchedOffRecorder)
        XCTAssertTrue(SpeechServiceRecorders.make(switch: .onForTesting, parts: nil) is SwitchedOffRecorder, "no key store, no capture")
    }

    func testTheSwitchOnWithItsPartsMakesTheCaptureRecorder() {
        let parts = SpeechServiceRecorders.Parts(keys: UnavailableKeyStore(), root: NSTemporaryDirectory(), device: "dev",
                                                 source: { _ in fatalError("no source until a recording starts") },
                                                 sleep: { _ in nil }, console: { _ in nil }, power: { _ in QuietPower() })
        XCTAssertTrue(SpeechServiceRecorders.make(switch: .onForTesting, parts: parts) is CaptureRecorder)
    }

    func testTheShippedRecorderRefusesEveryStart() {
        let service = SpeechXPCService(build: "7", recorder: SwitchedOffRecorder(), requirement: ServiceRig.selfRequirement,
                                       queue: DispatchQueue(label: "test.off"), keepAlive: CountingKeepAlive()) { _ in }
        let listener = xpc_connection_create(nil, service.queue)
        xpc_connection_set_event_handler(listener) { peer in
            if xpc_get_type(peer) == XPC_TYPE_CONNECTION { service.accept(peer) }
        }
        xpc_connection_activate(listener)
        defer { xpc_connection_cancel(listener) }
        let app = FakePeer(endpoint: xpc_endpoint_create(listener))
        app.send(.hello(version: 1, capability: nil, build: "7"))
        guard case .reply(.welcome, false)? = app.next() else { return XCTFail("no welcome") }
        app.send(.start(request: 1, recording: "rec_01JOFF", mode: .prompt))
        XCTAssertEqual(app.next(), .reply(.refused(request: 1, code: .switchedOff), expectsReply: false))
    }
}

/// Client events, in order.
final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private let arrived = DispatchSemaphore(value: 0)
    private var events: [SpeechXPCClient.Event] = []

    func add(_ event: SpeechXPCClient.Event) {
        lock.lock()
        events.append(event)
        lock.unlock()
        arrived.signal()
    }

    func next(timeout: Double = 2) -> SpeechXPCClient.Event? {
        guard arrived.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return events.removeFirst()
    }
}

final class QuietPower: CapturePowerAssertion {
    func hold(reason: String) {}
    func release() {}
}

/// A key store that has no keys: enough to make a recorder, which never starts here.
final class UnavailableKeyStore: AudioKeyStore, @unchecked Sendable {
    func wrappingKey(create: Bool) throws(AudioKeyStoreError) -> AudioKeyId { throw .unavailable }
    func wrap(_ recordingKey: SymmetricKey, dek: AudioKeyId, under kek: AudioKeyId, recording: String) throws(AudioKeyStoreError) -> [UInt8] {
        throw .unavailable
    }
    func unwrap(_ keyFile: [UInt8], recording: String) throws -> (key: SymmetricKey, dek: AudioKeyId, kek: AudioKeyId) {
        throw AudioKeyStoreError.unavailable
    }
}
