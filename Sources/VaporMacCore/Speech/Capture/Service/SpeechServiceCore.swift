// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// The speech service's rules, apart from any transport: who becomes the app, what the app may
// ask, and what happens when the app goes away. Every input is a call with the time read
// from an injected clock, and every output is a list of things to send, connections to close,
// or the service's exit, so tests drive it with a stub clock and no waiting.
//
// - Until the app that started the service says `hello` with the one-time capability, the
//   service serves nothing. No `hello` within 10 s of the start: the service exits.
// - The transport decides which connections reach these rules and gives each an id; this
//   code trusts none of them for that. A connection must say `hello` or `attach` within 2 s,
//   as its first message, or it is closed.
// - The capability is consumed by the first `hello` that matches. A later `hello` is a
//   replay: closed. A wrong one: closed.
// - No connection is served on its identity alone. Every connection presents a secret before
//   any request but `hello` is honoured: the capability for the first `hello`, and afterwards
//   the session secret of the newest `welcome`.
// - Each `welcome` carries a new session secret. The app keeps it in memory only.
// - `attach` carries that secret, and is accepted only with it, whether the app is attached
//   (the same app's new connection takes over) or gone (the same app instance returns within
//   the orphan window). Any connection without it, even one from a copy of the app, is refused with
//   `noSecret` and closed, learns nothing of the recording, and changes nothing; the attached
//   app is not disturbed. The recording keeps its state: a paused recording stays paused.
// - A relaunched app holds no secret, so it does not reattach: its recording is paused and
//   closed here, and the new app continues it from disk through a new service. Reattaching
//   across a relaunch comes back when the app can keep the secret in its keychain item.
// - The orphan rules below apply where the service can outlive the app's connection. When the
//   app's connection goes and no app returns: after 10 s a listening recording is
//   paused with `vaporQuitUnexpectedly`; if that pause does not take,
//   the recorder is shut down at once. 60 s after the pause the service exits, whatever the
//   recorder reports, and shuts the recorder down.
//
// The XPC service (`SpeechServiceCore(xpcBuild:…)`) is started by launchd for the one app
// instance whose bundle holds it, and the system checks a code-signing requirement on every
// message in both directions; that, the per-instance service, and the launch constraints are
// the gate. Its rules differ from the above in four ways:
// - There is no capability: launchd passes nothing. The first `hello` names the app's build
//   and carries no capability; a build other than the service's is refused with `build` and
//   closed, and so is a `hello` with none. The `welcome` names the service's build.
// - The session secret is still issued, and no request but `hello` is honoured on a
//   connection that has not become the app. It is bookkeeping and a second barrier only: the
//   app's process is the only one that holds it and the only one that can connect.
// - `attach` is refused whatever it carries: a new app instance gets a new service.
// - When the app's connection goes, the service does not wait for it: the recorder lets go (its
//   lock included), and the service exits. A termination (`SIGTERM`, or the system's
//   termination-imminent) does the same. How the app went decides what the recording says:
//   after the app's `goodbye` (unexpired, with no request since), a listening recording pauses
//   with `vaporQuit`; otherwise an open recording gets an `app_gone` line with the cause, then a
//   listening one pauses with `vaporQuitUnexpectedly`, or with `serviceStopped` after a
//   termination, which says nothing of whether the app was quitting (a logout sends one). The first of the three events decides;
//   the service has exited by the second.
// - The `welcome` names the service's identity (`SpeechServiceIdentity`): its host, its data
//   root, its executable's real path, and its audit session, which the app checks.
//
// Push-to-talk is a prompt recording. Once one finishes, the core asks for its words
// (`recognize`); the transport runs the recogniser off this code's queue and hands the result
// back (`recognized`), which goes to the app attached then as `words`, never to a later one.

/// One connection of the service.
public struct SpeechConnectionId: Sendable, Hashable, CustomStringConvertible {
    public let value: Int
    public init(_ value: Int) { self.value = value }
    public var description: String { "connection \(value)" }
}

/// Why the service ended.
public enum SpeechServiceExit: Sendable, Equatable {
    /// No app said `hello` in time.
    case noApp
    /// The app went away and did not return.
    case orphaned
    /// The XPC service's app went away: its connection was invalidated.
    case appGone
    /// The system ended the service: `SIGTERM`, or termination-imminent.
    case terminated
}

/// How the service was started.
public enum SpeechServiceLaunch: Sendable {
    /// By the app, with a one-time capability out of band.
    case capability(SpeechServiceCapability)
    /// By launchd, as the XPC service in the app's bundle, whose build is `build`.
    case xpc(build: String)
}

/// What the service does next.
public enum SpeechServiceOutput: Sendable, Equatable {
    case send(SpeechConnectionId, SpeechServiceReply)
    case close(SpeechConnectionId)
    case exit(SpeechServiceExit)
    /// Recognise the finished prompt recording `recording`, then call `recognized`.
    case recognize(recording: String)
    /// The app went, as `departure` says, while `recording` was the newest recording (nil for
    /// none): for the service's one log line. Comes before the exit.
    case departed(AppDeparture, recording: String?)
}

/// Where the service is.
public enum SpeechServicePhase: Sendable, Equatable {
    /// Waiting for the app's `hello`.
    case awaitingApp
    case attached
    /// The app went away; `paused` once the orphan pause has happened.
    case orphaned(paused: Bool)
    case exited(SpeechServiceExit)
}

/// A recorder the service drives: chunked capture on the Mac, a stub in tests.
public protocol SpeechServiceRecorder: AnyObject {
    /// The newest recording this recorder holds, open or just finished; nil before any.
    var status: SpeechRecordingStatus? { get }
    func start(id: String, mode: RecordingMode) -> SpeechRefusal?
    func pause(_ reason: RecordingPauseReason) -> SpeechRefusal?
    func resume() -> SpeechRefusal?
    func finish() -> SpeechRefusal?
    /// Writes what was captured; called at least every 250 ms.
    func pump()
    /// Everything is let go after the app went as `departure` says (nil when the service ends
    /// with no app): see `ChunkedCapture.shutdown`.
    func shutdown(_ departure: AppDeparture?)
}

extension SpeechRecordingStatus {
    /// Listening or paused: a recording the person can still add to.
    public var isOpen: Bool { phase == .listening || phase == .paused }
}

public final class SpeechServiceCore {
    /// A connection must say `hello` or `attach` within this.
    public static let handshakeMs: Int64 = 2_000
    /// A listening recording pauses this long after the app went.
    public static let orphanPauseMs: Int64 = 10_000
    /// With nothing listening, the service exits this long after the orphan pause.
    public static let orphanExitMs: Int64 = 60_000
    /// The most connections held at once; more are closed at once.
    public static let maxConnections = 4
    /// A `goodbye` counts for this long, unless a request follows it on its connection.
    public static let goodbyeMs: Int64 = 5_000

    private enum Phase: Equatable {
        case awaitingApp(deadline: Int64)
        case attached(SpeechConnectionId)
        case orphaned(since: Int64, pausedAt: Int64?)
        case exited(SpeechServiceExit)
    }

    private struct Connection {
        var openedAt: Int64
        var isApp = false
        /// When this connection said `goodbye`; cleared by any later request on it.
        var goodbyeAt: Int64?
    }

    private let recorder: SpeechServiceRecorder
    private let clock: SpeechServiceClock
    private let makeSecret: () -> SpeechSessionSecret
    /// The service's build, in the XPC arrangement; nil where a capability was given.
    public let xpcBuild: String?
    /// What the XPC service's `welcome` says it is.
    private let identity: SpeechServiceIdentity?
    private let sessionStore: SessionSecretStore
    private var capability: SpeechServiceCapability?
    /// The secret of the newest `welcome`, kept until the service exits.
    private var session: SpeechSessionSecret?
    private var phaseValue: Phase
    private var connections: [SpeechConnectionId: Connection] = [:]
    private var lastReported: SpeechRecordingStatus?
    /// The prompt recording whose words are being recognised, and the app that asked.
    private var recognizing: (recording: String, app: SpeechConnectionId)?

    /// Counts, for tests and diagnostics; no audio or text is kept.
    public private(set) var refusedHellos = 0
    public private(set) var refusedAttaches = 0

    /// A service that received `capability` now. Session secrets come from the system's
    /// secure random source.
    public convenience init(capability: SpeechServiceCapability, recorder: SpeechServiceRecorder, clock: SpeechServiceClock) {
        self.init(launch: .capability(capability), recorder: recorder, clock: clock, makeSecret: { SpeechSessionSecret.mint() })
    }

    /// The XPC service of build `xpcBuild` (its `CFBundleVersion`), started by launchd, whose
    /// `welcome` names `identity`. The session item is kept in `sessionStore`.
    public convenience init(xpcBuild: String, recorder: SpeechServiceRecorder, clock: SpeechServiceClock,
                            identity: SpeechServiceIdentity? = nil, sessionStore: SessionSecretStore = InMemorySessionSecretStore()) {
        self.init(launch: .xpc(build: xpcBuild), recorder: recorder, clock: clock, makeSecret: { SpeechSessionSecret.mint() },
                  identity: identity, sessionStore: sessionStore)
    }

    /// Any source of session secrets, for tests.
    convenience init(capability: SpeechServiceCapability, recorder: SpeechServiceRecorder, clock: SpeechServiceClock,
                     makeSecret: @escaping () -> SpeechSessionSecret) {
        self.init(launch: .capability(capability), recorder: recorder, clock: clock, makeSecret: makeSecret)
    }

    init(launch: SpeechServiceLaunch, recorder: SpeechServiceRecorder, clock: SpeechServiceClock,
         makeSecret: @escaping () -> SpeechSessionSecret, identity: SpeechServiceIdentity? = nil,
         sessionStore: SessionSecretStore = InMemorySessionSecretStore()) {
        self.identity = identity
        self.sessionStore = sessionStore
        switch launch {
        case .capability(let given):
            capability = given
            xpcBuild = nil
        case .xpc(let build):
            capability = nil
            xpcBuild = build
        }
        self.recorder = recorder
        self.clock = clock
        self.makeSecret = makeSecret
        phaseValue = .awaitingApp(deadline: clock.monotonicMs() + SpeechServiceCapability.presentationMs)
    }

    public var phase: SpeechServicePhase {
        switch phaseValue {
        case .awaitingApp: return .awaitingApp
        case .attached: return .attached
        case .orphaned(_, let pausedAt): return .orphaned(paused: pausedAt != nil)
        case .exited(let reason): return .exited(reason)
        }
    }

    /// The app's connection, if one is attached.
    public var appConnection: SpeechConnectionId? {
        if case .attached(let id) = phaseValue { return id } else { return nil }
    }

    /// Whether the capability is still waiting for its `hello`.
    public private(set) var capabilityConsumed = false

    public var connectionCount: Int { connections.count }

    /// The next time `tick` has something to do.
    public var nextDeadline: Int64? {
        var deadlines = connections.values.filter { !$0.isApp }.map { $0.openedAt + Self.handshakeMs }
        switch phaseValue {
        case .awaitingApp(let deadline): deadlines.append(deadline)
        case .orphaned(let since, nil): deadlines.append(since + Self.orphanPauseMs)
        case .orphaned(_, let pausedAt?): deadlines.append(pausedAt + Self.orphanExitMs)
        case .attached, .exited: break
        }
        return deadlines.min()
    }

    // MARK: Inputs

    /// A connection opened. It is served nothing until it presents a secret.
    public func connected(_ id: SpeechConnectionId) -> [SpeechServiceOutput] {
        if case .exited = phaseValue { return [.close(id)] }
        guard connections.count < Self.maxConnections, connections[id] == nil else { return [.close(id)] }
        connections[id] = Connection(openedAt: clock.monotonicMs())
        return []
    }

    /// One line from a connection, without its newline.
    public func received(_ id: SpeechConnectionId, line: [UInt8]) -> [SpeechServiceOutput] {
        guard let connection = connections[id] else { return [] }
        if case .exited = phaseValue { return drop(id) }
        let request = SpeechWire.decodeRequest(line)
        guard connection.isApp else { return handshake(id, request) }
        guard let request else { return [.send(id, .refused(request: nil, code: .malformed))] }
        return serve(id, request)
    }

    /// A connection ended from the other side. The XPC service's app leaving ends the service.
    public func disconnected(_ id: SpeechConnectionId) -> [SpeechServiceOutput] {
        guard let gone = connections.removeValue(forKey: id) else { return [] }
        if case .attached(id) = phaseValue, xpcBuild != nil { return depart(.invalidated, goodbyeAt: gone.goodbyeAt, exit: .appGone) }
        if case .attached(id) = phaseValue {
            phaseValue = .orphaned(since: clock.monotonicMs(), pausedAt: nil)
        }
        return []
    }

    /// The recogniser's words for `recording`, nil when it found none. They go to the app that
    /// finished the recording, if it is still attached; otherwise nowhere.
    public func recognized(recording: String, text: String?) -> [SpeechServiceOutput] {
        guard let asked = recognizing, asked.recording == recording else { return [] }
        recognizing = nil
        guard case .attached(asked.app) = phaseValue else { return [] }
        return SpeechWire.words(recording: recording, text: text).map { .send(asked.app, $0) }
    }

    /// The system is ending the service: `SIGTERM` (`terminated`) or termination-imminent. The
    /// recording says how the app went, the recorder lets go, and the service exits.
    public func terminate(_ cause: AppGoneCause = .terminated) -> [SpeechServiceOutput] {
        if case .exited = phaseValue { return [] }
        var said: Int64?
        if case .attached(let app) = phaseValue { said = connections[app]?.goodbyeAt }
        return depart(cause, goodbyeAt: said, exit: .terminated)
    }

    /// How the app went, by the first of the three events: a quit after an unexpired `goodbye`
    /// on the app's connection (said at `goodbyeAt`), else a loss with `cause`.
    private func depart(_ cause: AppGoneCause, goodbyeAt: Int64?, exit reason: SpeechServiceExit) -> [SpeechServiceOutput] {
        var departure = AppDeparture.lost(cause: cause, host: .xpc, serviceBuild: xpcBuild ?? "0")
        if let said = goodbyeAt, clock.monotonicMs() - said < Self.goodbyeMs { departure = .quit }
        let recording = recorder.status?.id
        return [.departed(departure, recording: recording)] + exit(reason, departure: departure)
    }

    /// Acts on the time: handshakes that took too long, the app's absence, and a change in
    /// the recording's state to tell the app.
    public func tick() -> [SpeechServiceOutput] {
        let now = clock.monotonicMs()
        var out: [SpeechServiceOutput] = []
        for (id, connection) in connections where !connection.isApp && now - connection.openedAt >= Self.handshakeMs {
            out += drop(id)
        }
        switch phaseValue {
        case .exited:
            return out
        case .awaitingApp(let deadline):
            if now >= deadline { return out + exit(.noApp) }
        case .orphaned(let since, nil):
            if now - since >= Self.orphanPauseMs {
                if recorder.status?.phase == .listening {
                    // A pause that does not take must not leave the microphone open.
                    if recorder.pause(.vaporQuitUnexpectedly) != nil || recorder.status?.phase == .listening { recorder.shutdown(nil) }
                }
                phaseValue = .orphaned(since: since, pausedAt: now)
            }
        case .orphaned(_, let pausedAt?):
            if now - pausedAt >= Self.orphanExitMs { return out + exit(.orphaned) }
        case .attached(let app):
            let status = recorder.status
            if status != lastReported {
                lastReported = status
                out.append(.send(app, .state(request: nil, recording: status)))
            }
        }
        return out
    }

    // MARK: The handshake

    private func handshake(_ id: SpeechConnectionId, _ request: SpeechAppRequest?) -> [SpeechServiceOutput] {
        if let build = xpcBuild { return xpcHandshake(id, request, build: build) }
        switch request {
        case .hello(let version, let text, _)?:
            guard version == SpeechWire.version else { return [.send(id, .refused(request: nil, code: .version))] + drop(id) }
            // The presented bytes are zeroed whether or not they match.
            var presented = text.flatMap { SpeechServiceCapability(wireText: $0) }
            var awaiting = false
            if case .awaitingApp = phaseValue { awaiting = true }
            let matched = awaiting && capability != nil && presented.map { capability!.matches($0) } == true
            presented?.wipe()
            guard matched else {
                refusedHellos += 1
                return drop(id)
            }
            capability?.wipe()
            capability = nil
            capabilityConsumed = true
            return becomeApp(id)
        case .attach(let version, let text, _, _, _)?:
            guard version == SpeechWire.version else { return [.send(id, .refused(request: nil, code: .version))] + drop(id) }
            guard capabilityConsumed else { return drop(id) }
            switch phaseValue {
            case .attached, .orphaned:
                // Only the app that holds the secret of the newest `welcome`, live or orphaned.
                // The refusal is the same in both, so it tells nothing of the recording.
                var presented = text.flatMap { SpeechSessionSecret(wireText: $0) }
                let matched = session != nil && presented.map { session!.matches($0) } == true
                presented?.wipe()
                guard matched else {
                    refusedAttaches += 1
                    return [.send(id, .refused(request: nil, code: .noSecret))] + drop(id)
                }
                return becomeApp(id)
            case .awaitingApp, .exited:
                return drop(id)
            }
        default:
            return drop(id)
        }
    }

    /// The XPC service's first message on a connection: the app's `hello` with its build, once
    /// in the service's life. `attach` is refused whatever it carries.
    private func xpcHandshake(_ id: SpeechConnectionId, _ request: SpeechAppRequest?, build: String) -> [SpeechServiceOutput] {
        switch request {
        case .hello(let version, let capability, let appBuild)?:
            guard version == SpeechWire.version else { return [.send(id, .refused(request: nil, code: .version))] + drop(id) }
            guard case .awaitingApp = phaseValue, capability == nil else {
                refusedHellos += 1
                return drop(id)
            }
            guard appBuild == build else {
                refusedHellos += 1
                return [.send(id, .refused(request: nil, code: .build))] + drop(id)
            }
            return becomeApp(id)
        case .attach?:
            refusedAttaches += 1
            return drop(id)
        default:
            return drop(id)
        }
    }

    private func becomeApp(_ id: SpeechConnectionId) -> [SpeechServiceOutput] {
        var out: [SpeechServiceOutput] = []
        if case .attached(let old) = phaseValue, old != id { out += drop(old) }
        connections[id]?.isApp = true
        phaseValue = .attached(id)
        session?.wipe()
        let secret = makeSecret()
        session = secret
        let status = recorder.status
        lastReported = status
        keepSession()
        out.append(.send(id, .welcome(version: SpeechWire.version, session: secret.wireText, recording: status, build: xpcBuild,
                                      identity: xpcBuild == nil ? nil : identity)))
        return out
    }

    /// Writes the session item: the secret, the newest recording, and the build. When no item can
    /// be made, the old one is deleted rather than left holding an older secret.
    private func keepSession() {
        guard let session, let item = SessionItem(secret: session, recording: recorder.status?.id ?? "", build: xpcBuild ?? "0") else {
            try? sessionStore.delete()
            return
        }
        try? sessionStore.write(item)
    }

    // MARK: The app's requests

    private func serve(_ id: SpeechConnectionId, _ request: SpeechAppRequest) -> [SpeechServiceOutput] {
        // A goodbye stands only until the app asks for anything else.
        if case .goodbye = request {
            connections[id]?.goodbyeAt = clock.monotonicMs()
        } else {
            connections[id]?.goodbyeAt = nil
        }
        let refusal: SpeechRefusal?
        switch request {
        case .hello, .attach:
            return [.send(id, .refused(request: nil, code: .malformed))]
        case .unknown:
            return []
        case .goodbye:
            refusal = nil
        case .start(_, let recording, let mode):
            refusal = recorder.status?.isOpen == true ? .busy : recorder.start(id: recording, mode: mode)
        case .pause(_, let reason):
            // The app may also say the person switched users; no other interruption.
            if (reason.isInterruption && reason != .sessionSwitched) || reason == .recovered {
                refusal = .reason
            } else {
                refusal = recorder.status?.isOpen == true ? recorder.pause(reason) : .noRecording
            }
        case .resume:
            refusal = recorder.status?.isOpen == true ? recorder.resume() : .noRecording
        case .finish:
            refusal = recorder.status?.isOpen == true ? recorder.finish() : .noRecording
        case .status:
            refusal = nil
        }
        if let refusal { return [.send(id, .refused(request: request.request, code: refusal))] }
        if case .start = request { keepSession() }
        let status = recorder.status
        lastReported = status
        var out: [SpeechServiceOutput] = [.send(id, .state(request: request.request, recording: status))]
        if case .finish = request, let status, status.mode == .prompt, !status.isOpen {
            recognizing = (status.id, id)
            out.append(.recognize(recording: status.id))
        }
        return out
    }

    // MARK: Ending

    private func drop(_ id: SpeechConnectionId) -> [SpeechServiceOutput] {
        guard connections.removeValue(forKey: id) != nil else { return [] }
        return [.close(id)]
    }

    private func exit(_ reason: SpeechServiceExit, departure: AppDeparture? = nil) -> [SpeechServiceOutput] {
        recorder.shutdown(departure)
        recognizing = nil
        session?.wipe()
        session = nil
        try? sessionStore.delete()
        capability?.wipe()
        capability = nil
        let out = connections.keys.sorted { $0.value < $1.value }.map { SpeechServiceOutput.close($0) }
        connections.removeAll()
        phaseValue = .exited(reason)
        return out + [.exit(reason)]
    }
}
