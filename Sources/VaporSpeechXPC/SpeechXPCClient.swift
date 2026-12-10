// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import os
import VaporSpeechCore
import XPC

// The app's side of the speech service's connection. The app reaches the service only through
// its own bundle (`xpc_connection_create` with the service's bundle identifier), sets the
// service's code-signing requirement on the connection before activating it, says `hello` with
// its build, and replies to every `level` and `caption` once it has handled them, which is
// what lets the service send the next. A `welcome` naming another build, or the service's
// `build` refusal, ends the session: the bundle changed under the running app, which must be
// relaunched. A `welcome` whose identity is not the expected one (its data root, the real path
// of the service in the app's own bundle, the audit session) ends it too, with one log line,
// before anything but `hello` is sent.
//
// The app makes a client only through `SpeechServiceLink`, and only while the capture switch is
// on, which it is in no shipped build.

public final class SpeechXPCClient: @unchecked Sendable {
    /// The service's bundle identifier, which launchd looks up in the app's own bundle only.
    public static let serviceName = "town.vapor.mac.speech"

    public enum Event: Sendable, Equatable {
        case reply(SpeechServiceReply)
        /// The service runs another build: end the session and relaunch the app.
        case relaunchNeeded
        /// The connection ended: the service exited, crashed, or failed the requirement.
        case ended
        /// The service is not the one the app expects: nothing is recorded.
        case wrongService(SpeechServiceIdentity.Mismatch)
    }

    /// How long a quitting app waits for the service to answer its `goodbye`.
    public static let goodbyeTimeout: DispatchTimeInterval = .seconds(1)
    private static let log = Logger(subsystem: "town.vapor.speech", category: "client")

    private let connection: xpc_connection_t
    private let requirement: String
    private let build: String
    private let queue: DispatchQueue
    private let onEvent: @Sendable (Event) -> Void
    private var ended = false
    /// What the `welcome` must name, when checked; `.some(nil)` when it could not be resolved,
    /// which no service matches.
    private let expected: SpeechServiceIdentity??

    /// A client over `connection`, which is not yet activated. Events arrive on `queue`. With
    /// `expected` given, the `welcome`'s identity must equal it.
    public init(connection: xpc_connection_t, requirement: String, build: String, queue: DispatchQueue,
                expected: SpeechServiceIdentity?? = nil, onEvent: @escaping @Sendable (Event) -> Void) {
        self.connection = connection
        self.requirement = requirement
        self.build = build
        self.queue = queue
        self.expected = expected
        self.onEvent = onEvent
    }

    /// A client of the service in this app's bundle, requiring this build's service requirement
    /// and the identity the service in this bundle must name.
    public convenience init(bundledServiceWithBuild build: String, queue: DispatchQueue, onEvent: @escaping @Sendable (Event) -> Void) {
        self.init(connection: xpc_connection_create(Self.serviceName, queue), requirement: SpeechServiceRequirement.service,
                  build: build, queue: queue, expected: .some(SpeechProcessIdentity.expectedService(bundlePath: Bundle.main.bundlePath)),
                  onEvent: onEvent)
    }

    /// Says `goodbye` and waits up to `timeout` for the service's answer, on the caller's
    /// thread, which must not be `queue`. True when it answered.
    public func goodbye(request: Int, timeout: DispatchTimeInterval = SpeechXPCClient.goodbyeTimeout) -> Bool {
        let answered = DispatchSemaphore(value: 0)
        xpc_connection_send_message_with_reply(connection, SpeechXPCMessage.make(SpeechWire.encode(.goodbye(request: request))),
                                               DispatchQueue.global(qos: .userInitiated)) { reply in
            if xpc_get_type(reply) == XPC_TYPE_DICTIONARY { answered.signal() }
        }
        return answered.wait(timeout: .now() + timeout) == .success
    }

    /// Sets the requirement, activates the connection, and says `hello`. False, with the
    /// connection cancelled, when the requirement cannot be set.
    public func start() -> Bool {
        guard xpc_connection_set_peer_code_signing_requirement(connection, requirement) == 0 else {
            xpc_connection_cancel(connection)
            return false
        }
        xpc_connection_set_target_queue(connection, queue)
        xpc_connection_set_event_handler(connection) { [weak self] event in self?.handle(event) }
        xpc_connection_activate(connection)
        send(.hello(version: SpeechWire.version, capability: nil, build: build))
        return true
    }

    public func send(_ request: SpeechAppRequest) {
        xpc_connection_send_message(connection, SpeechXPCMessage.make(SpeechWire.encode(request)))
    }

    public func cancel() {
        xpc_connection_cancel(connection)
    }

    private func handle(_ event: xpc_object_t) {
        guard !ended else { return }
        if xpc_get_type(event) == XPC_TYPE_ERROR {
            end(.ended)
            return
        }
        // A message that expects a reply (`level`, `caption`) gets one before it is read, even
        // one this build cannot decode: the reply is what lets the service send the next, so
        // a message lost here never stops its stream for the rest of the session.
        if let answer = xpc_dictionary_create_reply(event) {
            xpc_connection_send_message(connection, answer)
        }
        guard let line = SpeechXPCMessage.line(of: event), let reply = SpeechWire.decodeReply(line) else { return }
        switch reply {
        case .welcome(_, _, _, let serviceBuild, _) where serviceBuild != build:
            end(.relaunchNeeded)
            return
        case .welcome(_, _, _, _, let identity):
            if case .some(let wanted) = expected {
                let mismatch = wanted.map {
                    SpeechServiceIdentity.check(identity, dataRoot: $0.dataRoot, executable: $0.executable, auditSession: $0.auditSession)
                } ?? .missing
                if let mismatch {
                    Self.log.error("speech service refused: its \(mismatch.rawValue, privacy: .public) is not this app's")
                    end(.wrongService(mismatch))
                    return
                }
            }
        case .refused(_, .build):
            end(.relaunchNeeded)
            return
        default:
            break
        }
        onEvent(.reply(reply))
    }

    private func end(_ event: Event) {
        ended = true
        xpc_connection_cancel(connection)
        onEvent(event)
    }
}
