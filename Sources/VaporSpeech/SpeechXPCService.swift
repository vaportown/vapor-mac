// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import os
import VaporSpeechCore
import VaporSpeechXPC
import XPC

// The speech service's side of its XPC connection: it carries the codec's lines between the
// app and `SpeechServiceCore` and does what the core's outputs say.
//
// - Every peer connection gets the app's code-signing requirement before it is activated, so
//   the system checks the sender of every message on it; a connection whose requirement cannot
//   be set is cancelled unread. Nothing here reads a peer's process id or audit token.
// - Requests are handled one at a time on the service's queue. Capture never runs on it.
// - `state` and `refused` go out in order as plain messages and are never dropped. `level` and
//   `caption` go out as messages that expect a reply, paced by `SpeechStreamPacer`.
// - When the app's connection is invalidated, on `XPC_ERROR_TERMINATION_IMMINENT`, and on
//   `terminate()` (the process's `SIGTERM` source), the core records how the app went (a quit
//   after its `goodbye`, else a loss with that cause), the recorder lets go of everything (the
//   recording's lock included), and the service exits. One log line, subsystem
//   `town.vapor.speech`, category `outlive`, names the departure, the recording id, and the
//   build; nothing derived from speech.
// - A `goodbye` that expects a reply is answered with its `state` as the XPC reply, so the
//   quitting app can wait for it.
// - While a recording is open the service holds an XPC transaction and the activity
//   assertion (`SpeechServiceKeepAlive`), so launchd does not take it for idle.
// - A finished prompt recording is recognised by the `SpeechServiceRecognizer` off this
//   queue; its words come back here and go to the app as `words`.

/// What keeps the service alive while a recording is open.
public protocol SpeechServiceKeepAlive: AnyObject {
    /// A recording opened.
    func hold()
    /// No recording is open, or the service is exiting.
    func release()
}

/// An XPC transaction and `beginActivity(options: [.userInitiated, .idleSystemSleepDisabled])`.
public final class SystemSpeechServiceKeepAlive: SpeechServiceKeepAlive {
    private var activity: NSObjectProtocol?

    public init() {}

    public func hold() {
        guard activity == nil else { return }
        xpc_transaction_begin()
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Vapor is recording")
    }

    public func release() {
        guard let activity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        self.activity = nil
        xpc_transaction_end()
    }
}

/// A connection passed to the queue that owns it.
private struct HandedConnection: @unchecked Sendable {
    let connection: xpc_connection_t
}

public final class SpeechXPCService: @unchecked Sendable {
    /// While a recording is open, the recorder is pumped at least this often.
    public static let pumpMs: Int64 = 250

    /// Every connection's events and every core call run here.
    public let queue: DispatchQueue
    private let core: SpeechServiceCore
    private let recorder: SpeechServiceRecorder
    private let recognizer: SpeechServiceRecognizer
    private let requirement: String
    private let clock: SpeechServiceClock
    private let keepAlive: SpeechServiceKeepAlive
    private let onExit: @Sendable (SpeechServiceExit) -> Void
    private var peers: [SpeechConnectionId: xpc_connection_t] = [:]
    private var nextId = 0
    private var pacer = SpeechStreamPacer()
    private var timer: DispatchSourceTimer?
    private var holding = false
    private var exitReason: SpeechServiceExit?
    /// The `goodbye` being handled and its connection: answered as its XPC reply when it awaits one.
    private var replyTarget: (id: SpeechConnectionId, message: xpc_object_t)?
    private let build: String
    private static let log = Logger(subsystem: "town.vapor.speech", category: "outlive")

    /// A service of build `build` whose peers must satisfy `requirement`, whose `welcome` names
    /// `identity`. `onExit` is called once, on `queue`, after every connection is cancelled and
    /// the recorder has let go.
    public init(build: String, recorder: SpeechServiceRecorder, recognizer: SpeechServiceRecognizer = NoSpeechRecognizer(),
                requirement: String, queue: DispatchQueue, identity: SpeechServiceIdentity? = nil,
                clock: SpeechServiceClock = SystemSpeechServiceClock(), keepAlive: SpeechServiceKeepAlive = SystemSpeechServiceKeepAlive(),
                onExit: @escaping @Sendable (SpeechServiceExit) -> Void) {
        self.queue = queue
        self.recorder = recorder
        self.recognizer = recognizer
        self.requirement = requirement
        self.clock = clock
        self.keepAlive = keepAlive
        self.onExit = onExit
        self.build = build
        core = SpeechServiceCore(xpcBuild: build, recorder: recorder, clock: clock, identity: identity)
        queue.async { self.reschedule() }
    }

    /// Why the service exited, once it has.
    public var exited: SpeechServiceExit? {
        dispatchPrecondition(condition: .onQueue(queue))
        return exitReason
    }

    /// A new peer connection from the listener. It is activated on the service's queue, after
    /// its requirement is set.
    public func accept(_ peer: xpc_connection_t) {
        // The connection is touched only on the service's queue from here on.
        let handed = HandedConnection(connection: peer)
        queue.async { self.register(handed.connection) }
    }

    /// The system is ending the process: `SIGTERM`.
    public func terminate() {
        queue.async { self.apply(self.core.terminate()) }
    }

    /// Ignores `SIGTERM`'s default disposition and handles the signal on the service's queue
    /// as `terminate()`. Keep the returned source for the life of the process.
    public func handleSIGTERM() -> DispatchSourceSignal {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        source.setEventHandler { [weak self] in self.map { $0.apply($0.core.terminate()) } }
        source.resume()
        return source
    }

    /// A new level or caption for the app; held, replaced, or dropped as the pacer says.
    public func offer(_ reply: SpeechServiceReply) {
        queue.async {
            guard self.exitReason == nil, SpeechStreamPacer.kind(of: reply) != nil, let app = self.core.appConnection else { return }
            if let now = self.pacer.offer(reply, now: self.clock.monotonicMs()) { self.sendPaced(now, to: app) }
            self.reschedule()
        }
    }

    // MARK: Connections

    private func register(_ peer: xpc_connection_t) {
        guard exitReason == nil, xpc_connection_set_peer_code_signing_requirement(peer, requirement) == 0 else {
            // Activated with a handler that reads nothing, so the cancel reaches the peer.
            xpc_connection_set_event_handler(peer) { _ in }
            xpc_connection_activate(peer)
            xpc_connection_cancel(peer)
            return
        }
        nextId += 1
        let id = SpeechConnectionId(nextId)
        peers[id] = peer
        xpc_connection_set_target_queue(peer, queue)
        xpc_connection_set_event_handler(peer) { [weak self] event in self?.handle(event, from: id) }
        xpc_connection_activate(peer)
        apply(core.connected(id))
    }

    /// One event of a peer connection, on the service's queue.
    func handle(_ event: xpc_object_t, from id: SpeechConnectionId) {
        guard exitReason == nil else { return }
        if xpc_get_type(event) == XPC_TYPE_ERROR {
            if event === XPC_ERROR_TERMINATION_IMMINENT {
                apply(core.terminate(.terminationImminent))
            } else {
                // Invalidated, interrupted, or a message that failed the requirement: the
                // connection is gone for this service.
                if let peer = peers.removeValue(forKey: id) { xpc_connection_cancel(peer) }
                apply(core.disconnected(id))
            }
            return
        }
        // A message that is not one line reaches the core as an empty line, which it refuses.
        let line = SpeechXPCMessage.line(of: event) ?? []
        if case .goodbye? = SpeechWire.decodeRequest(line) { replyTarget = (id, event) }
        defer { replyTarget = nil }
        apply(core.received(id, line: line))
    }

    // MARK: Outputs

    private func apply(_ outputs: [SpeechServiceOutput]) {
        for output in outputs {
            switch output {
            case .send(let id, let reply):
                guard let peer = peers[id] else { continue }
                if let target = replyTarget, target.id == id, Self.answers(reply),
                   let answer = SpeechXPCMessage.reply(to: target.message, SpeechWire.encode(reply)) {
                    replyTarget = nil
                    xpc_connection_send_message(peer, answer)
                } else {
                    xpc_connection_send_message(peer, SpeechXPCMessage.make(SpeechWire.encode(reply)))
                }
            case .departed(let departure, let recording):
                switch departure {
                case .quit:
                    Self.log.notice("app quit; recording \(recording ?? "none", privacy: .public); build \(self.build, privacy: .public)")
                case .lost(let cause, _, _):
                    Self.log.error("app lost: \(cause.rawValue, privacy: .public); recording \(recording ?? "none", privacy: .public); build \(self.build, privacy: .public)")
                }
            case .close(let id):
                if let peer = peers.removeValue(forKey: id) { xpc_connection_cancel(peer) }
            case .exit(let reason):
                finish(reason)
                return
            case .recognize(let recording):
                recognizer.recognize(recording: recording) { [weak self] text in
                    guard let self else { return }
                    self.queue.async {
                        guard self.exitReason == nil else { return }
                        self.apply(self.core.recognized(recording: recording, text: text))
                    }
                }
            }
        }
        updateKeepAlive()
        reschedule()
    }

    /// Whether `reply` is the answer to a request: `state` or `refused`.
    private static func answers(_ reply: SpeechServiceReply) -> Bool {
        switch reply {
        case .state, .refused: return true
        default: return false
        }
    }

    private func sendPaced(_ reply: SpeechServiceReply, to app: SpeechConnectionId) {
        guard let peer = peers[app], let kind = SpeechStreamPacer.kind(of: reply) else { return }
        xpc_connection_send_message_with_reply(peer, SpeechXPCMessage.make(SpeechWire.encode(reply)), queue) { [weak self] answer in
            // Only a reply counts; an error (the connection ended, or the peer failed the
            // requirement) leaves the message awaiting until the pacer's timeout.
            guard let self, xpc_get_type(answer) == XPC_TYPE_DICTIONARY, self.exitReason == nil else { return }
            if let next = self.pacer.replied(kind, now: self.clock.monotonicMs()), let app = self.core.appConnection { self.sendPaced(next, to: app) }
            self.reschedule()
        }
    }

    private func finish(_ reason: SpeechServiceExit) {
        exitReason = reason
        timer?.cancel()
        timer = nil
        for peer in peers.values { xpc_connection_cancel(peer) }
        peers.removeAll()
        if holding {
            holding = false
            keepAlive.release()
        }
        onExit(reason)
    }

    private func updateKeepAlive() {
        let open = recorder.status?.isOpen == true
        if open, !holding {
            holding = true
            keepAlive.hold()
        } else if !open, holding {
            holding = false
            keepAlive.release()
        }
    }

    // MARK: Time

    private func reschedule() {
        guard exitReason == nil else { return }
        let now = clock.monotonicMs()
        var deadlines = [core.nextDeadline, pacer.nextDeadline()].compactMap { $0 }
        if recorder.status?.isOpen == true { deadlines.append(now + Self.pumpMs) }
        guard let next = deadlines.min() else {
            timer?.cancel()
            timer = nil
            return
        }
        if timer == nil {
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.setEventHandler { [weak self] in self?.fire() }
            source.resume()
            timer = source
        }
        timer?.schedule(deadline: .now() + .milliseconds(Int(max(0, next - now))), leeway: .milliseconds(10))
    }

    private func fire() {
        guard exitReason == nil else { return }
        if recorder.status?.isOpen == true { recorder.pump() }
        let outputs = core.tick()
        let now = clock.monotonicMs()
        if let app = core.appConnection {
            for reply in pacer.tick(now: now) { sendPaced(reply, to: app) }
        }
        apply(outputs)
    }
}
