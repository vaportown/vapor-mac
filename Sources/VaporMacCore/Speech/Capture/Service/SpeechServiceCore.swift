// The speech service's rules, apart from its sockets: who becomes the app, what the app may
// ask, and what happens when the app goes away. Every input is a call with the time read
// from an injected clock, and every output is a list of things to send, connections to close,
// or the service's exit, so tests drive it with a stub clock and no waiting.
//
// - Until the app that started the service says `hello` with the one-time capability, the
//   service serves nothing. No `hello` within 10 s of the start: the service exits.
// - A peer that fails the code-signature check is closed with nothing sent. A peer that
//   passes must say `hello` or `attach` within 2 s, as its first line, or it is closed.
// - The capability is consumed by the first `hello` that matches. A later `hello` is a
//   replay: closed. A wrong one: closed.
// - No connection is served on the peer check alone: the check is a second barrier, not
//   proof of who sends the lines (see `SpeechPeerCheck.swift`). Every connection presents a
//   secret before any request but `hello` is honoured: the capability for the first `hello`,
//   and afterwards the session secret of the newest `welcome`.
// - Each `welcome` carries a new session secret. The app keeps it in memory only.
// - `attach` carries that secret, and is accepted only with it, whether the app is attached
//   (the same app's new connection takes over) or gone (the same app instance returns within
//   the orphan window). Any peer without it, even one signed like the app, is refused with
//   `noSecret` and closed, learns nothing of the recording, and changes nothing; the attached
//   app is not disturbed. The recording keeps its state: a paused recording stays paused.
// - A relaunched app holds no secret, so it does not reattach: its recording is paused and
//   closed here, and the new app continues it from disk through a new service. Reattaching
//   across a relaunch comes back when the app can keep the secret in its keychain item.
// - When the app's connection goes and no app returns: after 10 s a listening recording is
//   paused with `appClosed` ("Paused while Vapor was closed"); if that pause does not take,
//   the recorder is shut down at once. 60 s after the pause the service exits, whatever the
//   recorder reports, and shuts the recorder down.

/// One connection of the service.
public struct SpeechConnectionId: Sendable, Hashable, CustomStringConvertible {
    public let value: Int
    public init(_ value: Int) { self.value = value }
    public var description: String { "connection \(value)" }
}

/// Why the service ended.
public enum SpeechServiceExit: Sendable, Equatable {
    /// The capability did not arrive: the service never served.
    case refusedAtStart(CapabilityRefusal)
    /// No app said `hello` in time.
    case noApp
    /// The app went away and did not return.
    case orphaned
}

/// What the service does next.
public enum SpeechServiceOutput: Sendable, Equatable {
    case send(SpeechConnectionId, SpeechServiceReply)
    case close(SpeechConnectionId)
    case exit(SpeechServiceExit)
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
    /// A listening recording pauses with `appClosed`, and everything is let go.
    func shutdown()
}

extension SpeechRecordingStatus {
    /// Listening or paused: a recording the person can still add to.
    public var isOpen: Bool { phase == .listening || phase == .paused }
}

public final class SpeechServiceCore {
    /// A checked peer must say `hello` or `attach` within this.
    public static let handshakeMs: Int64 = 2_000
    /// A listening recording pauses this long after the app went.
    public static let orphanPauseMs: Int64 = 10_000
    /// With nothing listening, the service exits this long after the orphan pause.
    public static let orphanExitMs: Int64 = 60_000
    /// The most connections held at once; more are closed at once.
    public static let maxConnections = 4

    private enum Phase: Equatable {
        case awaitingApp(deadline: Int64)
        case attached(SpeechConnectionId)
        case orphaned(since: Int64, pausedAt: Int64?)
        case exited(SpeechServiceExit)
    }

    private struct Connection {
        var openedAt: Int64
        var isApp = false
    }

    private let recorder: SpeechServiceRecorder
    private let clock: SpeechServiceClock
    private let makeSecret: () -> SpeechSessionSecret
    private var capability: SpeechServiceCapability?
    /// The secret of the newest `welcome`, kept until the service exits.
    private var session: SpeechSessionSecret?
    private var phaseValue: Phase
    private var connections: [SpeechConnectionId: Connection] = [:]
    private var lastReported: SpeechRecordingStatus?

    /// Counts, for tests and diagnostics; no audio or text is kept.
    public private(set) var refusedPeers = 0
    public private(set) var refusedHellos = 0
    public private(set) var refusedAttaches = 0

    /// A service that received `capability` now. Session secrets come from the system's
    /// secure random source.
    public convenience init(capability: SpeechServiceCapability, recorder: SpeechServiceRecorder, clock: SpeechServiceClock) {
        self.init(capability: capability, recorder: recorder, clock: clock, makeSecret: { SpeechSessionSecret.mint() })
    }

    /// Any source of session secrets, for tests.
    init(capability: SpeechServiceCapability, recorder: SpeechServiceRecorder, clock: SpeechServiceClock,
         makeSecret: @escaping () -> SpeechSessionSecret) {
        self.capability = capability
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

    /// A peer connected, and the code-signature check gave `verdict`.
    public func connected(_ id: SpeechConnectionId, verdict: PeerVerdict) -> [SpeechServiceOutput] {
        guard case .app = verdict else {
            refusedPeers += 1
            return [.close(id)]
        }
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

    /// A connection ended from the other side.
    public func disconnected(_ id: SpeechConnectionId) -> [SpeechServiceOutput] {
        guard connections.removeValue(forKey: id) != nil else { return [] }
        if case .attached(id) = phaseValue {
            phaseValue = .orphaned(since: clock.monotonicMs(), pausedAt: nil)
        }
        return []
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
                    if recorder.pause(.appClosed) != nil || recorder.status?.phase == .listening { recorder.shutdown() }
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
        switch request {
        case .hello(let version, let text)?:
            guard version == SpeechWire.version else { return [.send(id, .refused(request: nil, code: .version))] + drop(id) }
            // The presented bytes are zeroed whether or not they match.
            var presented = SpeechServiceCapability(wireText: text)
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
        case .attach(let version, let text)?:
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
        out.append(.send(id, .welcome(version: SpeechWire.version, session: secret.wireText, recording: status)))
        return out
    }

    // MARK: The app's requests

    private func serve(_ id: SpeechConnectionId, _ request: SpeechAppRequest) -> [SpeechServiceOutput] {
        let refusal: SpeechRefusal?
        switch request {
        case .hello, .attach:
            return [.send(id, .refused(request: nil, code: .malformed))]
        case .unknown:
            return []
        case .start(_, let recording, let mode):
            refusal = recorder.status?.isOpen == true ? .busy : recorder.start(id: recording, mode: mode)
        case .pause(_, let reason):
            if reason.isInterruption || reason == .recovered {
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
        let status = recorder.status
        lastReported = status
        return [.send(id, .state(request: request.request, recording: status))]
    }

    // MARK: Ending

    private func drop(_ id: SpeechConnectionId) -> [SpeechServiceOutput] {
        guard connections.removeValue(forKey: id) != nil else { return [] }
        return [.close(id)]
    }

    private func exit(_ reason: SpeechServiceExit) -> [SpeechServiceOutput] {
        recorder.shutdown()
        session?.wipe()
        session = nil
        capability?.wipe()
        capability = nil
        let out = connections.keys.sorted { $0.value < $1.value }.map { SpeechServiceOutput.close($0) }
        connections.removeAll()
        phaseValue = .exited(reason)
        return out + [.exit(reason)]
    }
}
