// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporSpeechCore
import XPC

// The app's side of the speech service's connection. The app reaches the service only through
// its own bundle (`xpc_connection_create` with the service's bundle identifier), sets the
// service's code-signing requirement on the connection before activating it, says `hello` with
// its build, and replies to every `level` and `caption` once it has handled them, which is
// what lets the service send the next. A `welcome` naming another build, or the service's
// `build` refusal, ends the session: the bundle changed under the running app, which must be
// relaunched.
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
    }

    private let connection: xpc_connection_t
    private let requirement: String
    private let build: String
    private let queue: DispatchQueue
    private let onEvent: @Sendable (Event) -> Void
    private var ended = false

    /// A client over `connection`, which is not yet activated. Events arrive on `queue`.
    public init(connection: xpc_connection_t, requirement: String, build: String, queue: DispatchQueue,
                onEvent: @escaping @Sendable (Event) -> Void) {
        self.connection = connection
        self.requirement = requirement
        self.build = build
        self.queue = queue
        self.onEvent = onEvent
    }

    /// A client of the service in this app's bundle, requiring this build's service requirement.
    public convenience init(bundledServiceWithBuild build: String, queue: DispatchQueue, onEvent: @escaping @Sendable (Event) -> Void) {
        self.init(connection: xpc_connection_create(Self.serviceName, queue), requirement: SpeechServiceRequirement.service,
                  build: build, queue: queue, onEvent: onEvent)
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
        case .welcome(_, _, _, let serviceBuild) where serviceBuild != build:
            end(.relaunchNeeded)
            return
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
