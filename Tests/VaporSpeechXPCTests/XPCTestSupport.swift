// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Security
import XCTest
import XPC
@testable import VaporSpeechCore
@testable import VaporSpeechXPC
@testable import VaporSpeech

// The speech service's XPC adapter over an anonymous listener in this test process: no
// launchd, no bundle, and no service launched. The peers are connections this process makes
// to the listener's endpoint, so "the app" is this test process, and the requirement it meets
// is its own designated requirement, read from its own signature.

/// A recorder that keeps a status and records what it was asked.
final class StubRecorder: SpeechServiceRecorder, @unchecked Sendable {
    var status: SpeechRecordingStatus?
    private(set) var calls: [String] = []

    func start(id: String, mode: RecordingMode) -> SpeechRefusal? {
        calls.append("start")
        status = SpeechRecordingStatus(id: id, mode: mode, phase: .listening, reason: nil, speechMs: 0)
        return nil
    }

    func pause(_ reason: RecordingPauseReason) -> SpeechRefusal? {
        calls.append("pause:\(reason.rawValue)")
        guard status?.phase == .listening else { return .notListening }
        status?.phase = .paused
        status?.reason = reason
        return nil
    }

    func resume() -> SpeechRefusal? {
        calls.append("resume")
        return .notPaused
    }

    func finish() -> SpeechRefusal? {
        calls.append("finish")
        guard status?.isOpen == true else { return .noRecording }
        status?.phase = .processing
        status?.reason = nil
        return nil
    }

    func pump() {}

    /// The departures `shutdown` was given, in order.
    private(set) var departures: [AppDeparture?] = []

    /// Lets go: a listening recording pauses as the departure says, and its lock is released.
    func shutdown(_ departure: AppDeparture?) {
        calls.append("shutdown")
        departures.append(departure)
        if status?.phase == .listening {
            status?.phase = .paused
            status?.reason = departure == .quit ? .vaporQuit : .vaporQuitUnexpectedly
        }
    }
}

final class CountingKeepAlive: SpeechServiceKeepAlive, @unchecked Sendable {
    private(set) var holds = 0
    private(set) var releases = 0
    var held: Bool { holds > releases }
    func hold() { holds += 1 }
    func release() { releases += 1 }
}

/// What a peer saw.
enum PeerEvent: Equatable {
    case reply(SpeechServiceReply, expectsReply: Bool)
    /// The connection ended.
    case ended
}

/// One side of a connection that sends lines and keeps what arrives, in order.
final class FakePeer: @unchecked Sendable {
    let connection: xpc_connection_t
    private let lock = NSLock()
    private let arrived = DispatchSemaphore(value: 0)
    private var events: [(PeerEvent, xpc_object_t?)] = []
    /// Replies to every message that expects one, as the app's client does.
    var answers = true

    init(endpoint: xpc_endpoint_t, requirement: String? = nil) {
        connection = xpc_connection_create_from_endpoint(endpoint)
        if let requirement { XCTAssertEqual(xpc_connection_set_peer_code_signing_requirement(connection, requirement), 0) }
        xpc_connection_set_event_handler(connection) { [weak self] event in self?.take(event) }
        xpc_connection_activate(connection)
    }

    private func take(_ event: xpc_object_t) {
        let seen: PeerEvent
        var answer: xpc_object_t?
        if xpc_get_type(event) == XPC_TYPE_ERROR {
            seen = .ended
        } else {
            guard let line = SpeechXPCMessage.line(of: event), let reply = SpeechWire.decodeReply(line) else { return XCTFail("not a line") }
            answer = xpc_dictionary_create_reply(event)
            seen = .reply(reply, expectsReply: answer != nil)
        }
        lock.lock()
        let answering = answers
        events.append((seen, answering ? nil : answer))
        lock.unlock()
        if answering, let answer { xpc_connection_send_message(connection, answer) }
        arrived.signal()
    }

    func send(_ request: SpeechAppRequest) {
        xpc_connection_send_message(connection, SpeechXPCMessage.make(SpeechWire.encode(request)))
    }

    /// The next event, or nil after `timeout` seconds.
    func next(timeout: Double = 2) -> PeerEvent? {
        guard arrived.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return events.removeFirst().0
    }

    /// The next event, which must be a reply that was held back unanswered; and answers it.
    func nextHeld(timeout: Double = 2) -> SpeechServiceReply? {
        guard arrived.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock()
        let (event, answer) = events.removeFirst()
        lock.unlock()
        guard case .reply(let reply, true) = event, let answer else { return nil }
        heldAnswers.append(answer)
        return reply
    }

    private var heldAnswers: [xpc_object_t] = []

    /// Sends the reply held back for the oldest unanswered message.
    func answerOldest() {
        xpc_connection_send_message(connection, heldAnswers.removeFirst())
    }

    /// No event within `timeout` seconds.
    func isQuiet(for timeout: Double = 0.3) -> Bool {
        arrived.wait(timeout: .now() + timeout) == .timedOut
    }

    func cancel() { xpc_connection_cancel(connection) }
}

/// Where the service's exits land.
final class ExitBox: @unchecked Sendable {
    private let lock = NSLock()
    private var reasons: [SpeechServiceExit] = []
    private let signal = DispatchSemaphore(value: 0)

    func record(_ reason: SpeechServiceExit) {
        lock.lock()
        reasons.append(reason)
        lock.unlock()
        signal.signal()
    }

    func first(timeout: Double) -> SpeechServiceExit? {
        guard signal.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return reasons.first
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return reasons.count
    }
}

/// An anonymous listener whose peers the adapter serves, with a stub recorder.
final class ServiceRig: @unchecked Sendable {
    let queue = DispatchQueue(label: "test.speech.service")
    let listener: xpc_connection_t
    let recorder = StubRecorder()
    let keepAlive = CountingKeepAlive()
    let exits = ExitBox()
    let service: SpeechXPCService

    init(requirement: String = ServiceRig.selfRequirement, build: String = "7",
         recognizer: SpeechServiceRecognizer = NoSpeechRecognizer(), identity: SpeechServiceIdentity? = nil) {
        listener = xpc_connection_create(nil, queue)
        let exits = exits
        service = SpeechXPCService(build: build, recorder: recorder, recognizer: recognizer, requirement: requirement, queue: queue,
                                   identity: identity, keepAlive: keepAlive) { exits.record($0) }
        let service = self.service
        xpc_connection_set_event_handler(listener) { peer in
            if xpc_get_type(peer) == XPC_TYPE_CONNECTION { service.accept(peer) }
        }
        xpc_connection_activate(listener)
    }

    var endpoint: xpc_endpoint_t { xpc_endpoint_create(listener) }

    func peer(requirement: String? = nil) -> FakePeer { FakePeer(endpoint: endpoint, requirement: requirement) }

    /// A peer that said `hello` with the service's build and got its `welcome`.
    func app(file: StaticString = #filePath, line: UInt = #line) -> (FakePeer, String) {
        let app = peer()
        app.send(.hello(version: 1, capability: nil, build: "7"))
        guard case .reply(.welcome(1, let session, nil, "7", _), false)? = app.next() else {
            XCTFail("no welcome", file: file, line: line)
            return (app, "")
        }
        return (app, session)
    }

    /// The exit, waiting up to `timeout` seconds for it.
    func exit(timeout: Double = 2) -> SpeechServiceExit? { exits.first(timeout: timeout) }

    /// Runs `body` on the service's queue, after everything queued before it.
    func onQueue<T>(_ body: () -> T) -> T { queue.sync(execute: body) }

    deinit { xpc_connection_cancel(listener) }

    /// This process's designated requirement: what "the app" of these tests satisfies.
    static let selfRequirement: String = {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code, SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode, SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess,
              let requirement, SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text
        else { return "" }
        return text as String
    }()
}

/// A recogniser that answers with fixed words, off the service's queue.
final class FixedRecognizer: SpeechServiceRecognizer, @unchecked Sendable {
    let text: String?
    private(set) var asked: [String] = []
    init(_ text: String?) { self.text = text }

    func recognize(recording: String, completion: @escaping @Sendable (String?) -> Void) {
        asked.append(recording)
        let text = text
        DispatchQueue.global().async { completion(text) }
    }
}
