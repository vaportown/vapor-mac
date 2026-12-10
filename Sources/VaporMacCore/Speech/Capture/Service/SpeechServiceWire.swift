// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

// The speech service's control messages: JSON, one object per message, UTF-8, at most
// `SpeechWire.maxLineBytes` a message. On a byte stream they are newline-delimited
// (`SpeechLineBuffer`); over XPC each message is a dictionary whose one string, `line`, holds
// exactly one such line (`VaporSpeechXPC`). What lets a connection act is a secret, the
// capability in the first `hello` and the session secret in every `attach`, where the service
// was started with a capability; the XPC service has none (see `SpeechServiceCore`).
//
// The app sends, each line with a `kind`:
//
//     {"kind":"hello","protocol":1,"capability":"<base64 of 32 bytes>"}   the app that started the service
//     {"kind":"hello","protocol":1,"build":"42"}                          the app, to its XPC service
//     {"kind":"attach","protocol":1,"session":"<base64 of 32 bytes>"}     the same app on a new connection
//     {"kind":"attach","protocol":1,"session":"…","recording":"rec_…","agent_instance":"<32 hex>","build":"42"}
//                                                                         a later reattach; refused today
//     {"kind":"start","request":7,"recording":"rec_…","mode":"prompt"}
//     {"kind":"pause","request":8,"reason":"toggle"}
//     {"kind":"resume","request":9}
//     {"kind":"finish","request":10}
//     {"kind":"status","request":11}
//     {"kind":"goodbye","request":12}   the app is quitting, once that is certain
//
// The service answers:
//
//     {"kind":"welcome","protocol":1,"session":"<base64 of 32 bytes>","recording":{…}|null}
//     {"kind":"welcome","protocol":1,"session":"…","recording":null,"build":"42",
//      "host":"xpc","agent_instance":null,"data_root":"/…/Recordings","executable":"/…/VaporSpeech","audit_session":100008}
//                                                                         from the XPC service
//     {"kind":"state","request":7|null,"recording":{…}|null}
//     {"kind":"refused","request":7|null,"code":"busy"}
//     {"kind":"words","recording":"rec_…","text":"…","more":true}   a finished prompt recording's words, in parts
//     {"kind":"words","recording":"rec_…","text":"…"}               the last part
//     {"kind":"words","recording":"rec_…"}                          none could be recognised
//
// and, for the recording bar and the terminal: `level` (`peak_milli`, 0 to 1000) and `caption`
// (`text`), which the XPC service paces with `SpeechStreamPacer`; nothing produces them yet. A recording's status is
// `{"id":"rec_…","mode":"prompt","phase":"paused","reason":"vaporQuit"|null,"speech_ms":42000}`, with
// `"input_name":"…"`, the input device's name for the bar, when the service knows it. The name
// is on the wire only, never in the manifest.
//
// The capability and the session secret are never logged: the descriptions and the reflection
// (`dump`, `Mirror`) of the types that carry them print a placeholder.
//
// Lines are written with their keys in the order above. A reader takes keys in any order,
// skips keys it does not know, and skips a line whose `kind` it does not know, so a later
// kind never breaks an older reader. A line that is not valid for its kind is refused.

/// The speech service's message format.
public enum SpeechWire {
    /// The protocol this code speaks.
    public static let version = 1
    /// The longest line read or written, newline included. A longer line closes the connection.
    public static let maxLineBytes = 16_384
    /// The largest request number.
    public static let maxRequest = Int(Int32.max)
    /// The most UTF-8 bytes of text one `words` part carries: escaped at worst six bytes to
    /// one, a part's line stays under `maxLineBytes`.
    public static let maxWordsBytes = 2_048

    /// A recording's words as `words` replies: parts of at most `maxWordsBytes`, cut after a
    /// space where one is near the end and never inside a character, `more` on all but the last.
    public static func words(recording: String, text: String?) -> [SpeechServiceReply] {
        guard let text else { return [.words(recording: recording, text: nil)] }
        var parts: [String] = []
        var rest = Substring(text)
        while rest.utf8.count > maxWordsBytes {
            var end = rest.startIndex
            var bytes = 0
            for index in rest.indices {
                let size = rest[index].utf8.count
                if bytes + size > maxWordsBytes { break }
                bytes += size
                end = rest.index(after: index)
            }
            if end == rest.startIndex { end = rest.index(after: end) }
            if let space = rest[..<end].lastIndex(where: \.isWhitespace), rest.distance(from: rest.startIndex, to: space) > 0 {
                end = rest.index(after: space)
            }
            parts.append(String(rest[..<end]))
            rest = rest[end...]
        }
        parts.append(String(rest))
        return parts.enumerated().map { .words(recording: recording, text: $1, more: $0 < parts.count - 1) }
    }

    /// The longest build (`CFBundleVersion`) a `hello` or `welcome` carries.
    public static let maxBuildBytes = 32

    /// Whether `text` is a build as a bundle writes it: 1 to 32 letters, digits, and dots.
    public static func isBuild(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maxBuildBytes
            && text.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 46 }
    }
}

/// What the app asks of the service.
public enum SpeechAppRequest: Sendable, Equatable {
    /// The app that started the service: with the one-time capability it handed over where
    /// there is one, and the app's own build (`CFBundleVersion`) to its XPC service.
    case hello(version: Int, capability: String?, build: String? = nil)
    /// The same app on a new connection. `session` is the secret of the newest `welcome`;
    /// without it, or with another, the service refuses with `noSecret`.
    case attach(version: Int, session: String?, recording: String? = nil, agentInstance: String? = nil, build: String? = nil)
    case start(request: Int, recording: String, mode: RecordingMode)
    /// Only the person's own pause reasons are accepted from the app.
    case pause(request: Int, reason: RecordingPauseReason)
    case resume(request: Int)
    case finish(request: Int)
    case status(request: Int)
    /// The app is quitting, and the quit can no longer be cancelled: a recording left open is
    /// a quit, not a loss. Answered with `state`, as an XPC reply where there is one.
    case goodbye(request: Int)
    /// A kind this code does not know: skipped.
    case unknown(kind: String)

    public var request: Int? {
        switch self {
        case .start(let request, _, _), .pause(let request, _), .resume(let request), .finish(let request), .status(let request),
             .goodbye(let request):
            return request
        case .hello, .attach, .unknown:
            return nil
        }
    }
}

extension SpeechAppRequest: CustomStringConvertible {
    /// The request with its capability or session secret replaced by a placeholder.
    public var description: String {
        switch self {
        case .hello(let version, let capability, let build):
            return "hello(version: \(version), capability: \(capability == nil ? "none" : "<redacted>"), build: \(build ?? "none"))"
        case .attach(let version, let session, let recording, let instance, let build):
            return "attach(version: \(version), session: \(session == nil ? "none" : "<redacted>"), recording: \(recording ?? "none"), "
                + "agent_instance: \(instance ?? "none"), build: \(build ?? "none"))"
        case .start(let request, let recording, let mode): return "start(request: \(request), recording: \(recording), mode: \(mode.rawValue))"
        case .pause(let request, let reason): return "pause(request: \(request), reason: \(reason.rawValue))"
        case .resume(let request): return "resume(request: \(request))"
        case .finish(let request): return "finish(request: \(request))"
        case .status(let request): return "status(request: \(request))"
        case .goodbye(let request): return "goodbye(request: \(request))"
        case .unknown(let kind): return "unknown(kind: \(kind))"
        }
    }
}

/// A recording as the service reports it.
public struct SpeechRecordingStatus: Sendable, Equatable, CustomStringConvertible, CustomReflectable {
    public var id: String
    public var mode: RecordingMode
    public var phase: RecordingPhase
    public var reason: RecordingPauseReason?
    /// Captured speech, in milliseconds of sample time.
    public var speechMs: Int64
    /// The input device's name, for the bar: 1 to 128 bytes with no control characters. On the
    /// wire only, never in the manifest.
    public var inputName: String?

    public static let maxInputNameBytes = 128

    public init(id: String, mode: RecordingMode, phase: RecordingPhase, reason: RecordingPauseReason?, speechMs: Int64,
                inputName: String? = nil) {
        self.id = id
        self.mode = mode
        self.phase = phase
        self.reason = reason
        self.speechMs = speechMs
        self.inputName = inputName
    }

    /// Whether `name` may be sent as an input name.
    public static func isInputName(_ name: String) -> Bool {
        (1...maxInputNameBytes).contains(name.utf8.count) && name.unicodeScalars.allSatisfy { !$0.properties.generalCategory.isControl }
    }

    /// The status with the input device's name left out: a device name can name its owner.
    public var description: String {
        "SpeechRecordingStatus(id: \(id), mode: \(mode.rawValue), phase: \(phase), reason: \(reason?.rawValue ?? "nil"), "
            + "speechMs: \(speechMs), inputName: \(inputName == nil ? "nil" : "<redacted>"))"
    }

    /// No children: `dump` and `Mirror` show the description only.
    public var customMirror: Mirror { Mirror(self, children: [Mirror.Child]()) }
}

extension Unicode.GeneralCategory {
    var isControl: Bool { self == .control || self == .format || self == .lineSeparator || self == .paragraphSeparator }
}

/// Who the process holding a recording is, as its `welcome` says, so the app can tell it is
/// talking to its own service, in its own login session, over its own data.
public struct SpeechServiceIdentity: Sendable, Equatable {
    public var host: RecordingHost
    /// A login-item agent's instance id (32 lower-case hex digits); nil for the XPC service.
    public var agentInstance: String?
    /// The absolute path of the recordings' data root.
    public var dataRoot: String
    /// The real path of the holding process's running image.
    public var executable: String
    /// The holding process's audit session id.
    public var auditSession: Int64

    /// The longest path carried.
    public static let maxPathBytes = 1_024

    public init(host: RecordingHost, agentInstance: String? = nil, dataRoot: String, executable: String, auditSession: Int64) {
        self.host = host
        self.agentInstance = agentInstance
        self.dataRoot = dataRoot
        self.executable = executable
        self.auditSession = auditSession
    }

    /// Why a `welcome`'s identity is not the one the app expects, or nil when it is.
    public enum Mismatch: String, Sendable, Equatable {
        case missing
        case host
        case dataRoot
        case executable
        case auditSession
        /// The connection's other end, as the kernel reports it, is in another audit session.
        case peerAuditSession
        /// The connection's other end runs as another effective user.
        case peerUser
    }

    /// Checks `welcome` against what the app resolved for itself, the same way: its data root,
    /// the real path of the service executable in its own bundle, and its audit session.
    public static func check(_ welcome: SpeechServiceIdentity?, dataRoot: String, executable: String, auditSession: Int64) -> Mismatch? {
        guard let welcome else { return .missing }
        if welcome.host != .xpc || welcome.agentInstance != nil { return .host }
        if welcome.dataRoot != dataRoot { return .dataRoot }
        if welcome.executable != executable { return .executable }
        if welcome.auditSession != auditSession { return .auditSession }
        return nil
    }

    static func isPath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count <= maxPathBytes && path.unicodeScalars.allSatisfy { !$0.properties.generalCategory.isControl }
    }

    static func isInstance(_ text: String) -> Bool {
        text.utf8.count == 32 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
}

/// Why the service refused a request.
public enum SpeechRefusal: String, Sendable, Equatable, CaseIterable {
    /// The protocol version is not one this service speaks.
    case version
    /// The line is not valid for its kind.
    case malformed
    /// A recording is already open.
    case busy
    /// No recording is open.
    case noRecording
    case notListening
    case notPaused
    /// The pause reason is one only the system gives.
    case reason
    case diskLow
    /// The recording could not start or continue.
    case failed
    /// Speech capture is switched off in this build.
    case switchedOff
    /// `attach` did not carry the session secret of the newest `welcome`. Sent alike whether the
    /// app is attached or gone; before the first `hello` the connection is closed without a reply.
    case noSecret
    /// The app's build is not the service's: the bundle changed under a running app. The app
    /// ends the session and asks for a relaunch.
    case build
    /// Another app is attached to the recording. For a later login-item agent; the XPC service
    /// never sends it.
    case appAttached
    /// The recording cannot outlive the app here. For a later login-item agent; the XPC
    /// service never sends it.
    case outliveUnavailable
}

/// What the service says to the app.
public enum SpeechServiceReply: Sendable, Equatable {
    /// The app is attached. `session` is a new secret for this attachment, which the same app
    /// presents in `attach` on any later connection. The XPC service names its own build, which
    /// the app compares with its own.
    case welcome(version: Int, session: String, recording: SpeechRecordingStatus?, build: String? = nil, identity: SpeechServiceIdentity? = nil)
    /// The open recording, or nil when none is open; `request` names the request it answers.
    case state(request: Int?, recording: SpeechRecordingStatus?)
    case refused(request: Int?, code: SpeechRefusal)
    /// The newest level, 0 to 1000. For the recording bar; nothing produces it yet.
    case level(peakMilli: Int)
    /// The newest words. For the recording bar; nothing produces them yet.
    case caption(text: String)
    /// A finished prompt recording's words, after its `finish`, in parts of at most
    /// `SpeechWire.maxWordsBytes` with `more` on every part but the last; nil when none could
    /// be recognised. Sent only to the app that is attached when recognition ends.
    case words(recording: String, text: String?, more: Bool = false)
    /// A kind this code does not know: skipped.
    case unknown(kind: String)
}

extension SpeechAppRequest: CustomReflectable {
    /// No children: `dump` and `Mirror` show the redacted description only.
    public var customMirror: Mirror { Mirror(self, children: [Mirror.Child]()) }
}

extension SpeechServiceReply: CustomReflectable {
    /// No children: `dump` and `Mirror` show the redacted description only.
    public var customMirror: Mirror { Mirror(self, children: [Mirror.Child]()) }
}

extension SpeechServiceReply: CustomStringConvertible {
    /// The reply with its session secret and caption text replaced by placeholders.
    public var description: String {
        switch self {
        case .welcome(let version, _, let recording, let build, let identity):
            return "welcome(version: \(version), session: <redacted>, recording: \(recording.map { "\($0)" } ?? "nil"), build: \(build ?? "none"), "
                + "host: \(identity?.host.rawValue ?? "none"))"
        case .state(let request, let recording): return "state(request: \(request.map(String.init) ?? "nil"), recording: \(recording.map { "\($0)" } ?? "nil"))"
        case .refused(let request, let code): return "refused(request: \(request.map(String.init) ?? "nil"), code: \(code.rawValue))"
        case .level(let peak): return "level(peakMilli: \(peak))"
        case .caption(let text): return "caption(<\(text.count) characters>)"
        case .words(let recording, let text, let more):
            return "words(recording: \(recording), text: \(text.map { "<\($0.count) characters>" } ?? "none"), more: \(more))"
        case .unknown(let kind): return "unknown(kind: \(kind))"
        }
    }
}

extension SpeechWire {
    // MARK: Encoding

    public static func encode(_ request: SpeechAppRequest) -> [UInt8] {
        var line = JSONLine()
        switch request {
        case .hello(let version, let capability, let build):
            line.string("kind", "hello"); line.int("protocol", version)
            if let capability { line.string("capability", capability) }
            if let build { line.string("build", build) }
        case .attach(let version, let session, let recording, let instance, let build):
            line.string("kind", "attach"); line.int("protocol", version)
            if let session { line.string("session", session) }
            if let recording { line.string("recording", recording) }
            if let instance { line.string("agent_instance", instance) }
            if let build { line.string("build", build) }
        case .start(let request, let recording, let mode):
            line.string("kind", "start"); line.int("request", request); line.string("recording", recording); line.string("mode", mode.rawValue)
        case .pause(let request, let reason):
            line.string("kind", "pause"); line.int("request", request); line.string("reason", reason.rawValue)
        case .resume(let request):
            line.string("kind", "resume"); line.int("request", request)
        case .finish(let request):
            line.string("kind", "finish"); line.int("request", request)
        case .status(let request):
            line.string("kind", "status"); line.int("request", request)
        case .goodbye(let request):
            line.string("kind", "goodbye"); line.int("request", request)
        case .unknown(let kind):
            line.string("kind", kind)
        }
        return line.finish()
    }

    public static func encode(_ reply: SpeechServiceReply) -> [UInt8] {
        var line = JSONLine()
        switch reply {
        case .welcome(let version, let session, let recording, let build, let identity):
            line.string("kind", "welcome"); line.int("protocol", version); line.string("session", session); line.status("recording", recording)
            if let build { line.string("build", build) }
            if let identity {
                line.string("host", identity.host.rawValue)
                if let instance = identity.agentInstance { line.string("agent_instance", instance) } else { line.null("agent_instance") }
                line.string("data_root", identity.dataRoot); line.string("executable", identity.executable)
                line.int("audit_session", identity.auditSession)
            }
        case .state(let request, let recording):
            line.string("kind", "state"); line.optionalInt("request", request); line.status("recording", recording)
        case .refused(let request, let code):
            line.string("kind", "refused"); line.optionalInt("request", request); line.string("code", code.rawValue)
        case .level(let peak):
            line.string("kind", "level"); line.int("peak_milli", peak)
        case .caption(let text):
            line.string("kind", "caption"); line.string("text", text)
        case .words(let recording, let text, let more):
            line.string("kind", "words"); line.string("recording", recording)
            if let text { line.string("text", text) }
            if more { line.bool("more", true) }
        case .unknown(let kind):
            line.string("kind", kind)
        }
        return line.finish()
    }

    // MARK: Decoding

    /// The request on one line (without its newline), or nil when the line is not valid.
    public static func decodeRequest(_ line: some Collection<UInt8>) -> SpeechAppRequest? {
        guard let frame = Frame.decode(line) else { return nil }
        switch frame.kind {
        case "hello":
            guard let version = frame.version, frame.capability != nil || frame.build != nil, frame.buildIsValidOrAbsent else { return nil }
            return .hello(version: version, capability: frame.capability, build: frame.build)
        case "attach":
            guard let version = frame.version, frame.buildIsValidOrAbsent,
                  frame.recording == nil || frame.recordingId.map(RecordingFolder.isRecordingId) == true,
                  frame.agent_instance.map(SpeechServiceIdentity.isInstance) ?? true
            else { return nil }
            return .attach(version: version, session: frame.session, recording: frame.recordingId, agentInstance: frame.agent_instance,
                           build: frame.build)
        case "start":
            guard let request = frame.validRequest, let id = frame.recordingId, RecordingFolder.isRecordingId(id),
                  let mode = frame.mode.flatMap(RecordingMode.init(rawValue:))
            else { return nil }
            return .start(request: request, recording: id, mode: mode)
        case "pause":
            guard let request = frame.validRequest, let reason = frame.reason.flatMap(RecordingPauseReason.init(rawValue:)) else { return nil }
            return .pause(request: request, reason: reason)
        case "resume":
            return frame.validRequest.map { .resume(request: $0) }
        case "finish":
            return frame.validRequest.map { .finish(request: $0) }
        case "status":
            return frame.validRequest.map { .status(request: $0) }
        case "goodbye":
            return frame.validRequest.map { .goodbye(request: $0) }
        default:
            return .unknown(kind: frame.kind)
        }
    }

    /// The reply on one line (without its newline), or nil when the line is not valid.
    public static func decodeReply(_ line: some Collection<UInt8>) -> SpeechServiceReply? {
        guard let frame = Frame.decode(line) else { return nil }
        switch frame.kind {
        case "welcome":
            guard let version = frame.version, let session = frame.session, let recording = frame.recordingStatus,
                  frame.buildIsValidOrAbsent, let identity = frame.identity
            else { return nil }
            return .welcome(version: version, session: session, recording: recording.value, build: frame.build, identity: identity.value)
        case "state":
            guard frame.requestIsValidOrAbsent, let recording = frame.recordingStatus else { return nil }
            return .state(request: frame.request, recording: recording.value)
        case "refused":
            guard frame.requestIsValidOrAbsent, let code = frame.code.flatMap(SpeechRefusal.init(rawValue:)) else { return nil }
            return .refused(request: frame.request, code: code)
        case "level":
            guard let peak = frame.peakMilli, (0...1000).contains(peak) else { return nil }
            return .level(peakMilli: peak)
        case "caption":
            return frame.text.map { .caption(text: $0) }
        case "words":
            guard let id = frame.recordingId, RecordingFolder.isRecordingId(id) else { return nil }
            guard frame.more != true || frame.text != nil else { return nil }
            return .words(recording: id, text: frame.text, more: frame.more == true)
        default:
            return .unknown(kind: frame.kind)
        }
    }

    /// Every field either direction may carry. Unknown keys are skipped.
    private struct Frame: Decodable {
        struct Status: Decodable {
            var id: String
            var mode: String
            var phase: String
            var reason: String?
            var speech_ms: Int64
            var input_name: String?
        }

        /// A `recording` key that is present: null, or a valid status.
        struct RecordingField {
            var value: SpeechRecordingStatus?
        }

        /// A `welcome`'s identity fields: none, or all of them, valid.
        struct IdentityField {
            var value: SpeechServiceIdentity?
        }

        var kind: String
        var version: Int?
        var capability: String?
        var session: String?
        var request: Int?
        var recording: RecordingValue?
        var mode: String?
        var reason: String?
        var code: String?
        var peak_milli: Int?
        var text: String?
        var more: Bool?
        var build: String?
        var host: String?
        var agent_instance: String?
        var data_root: String?
        var executable: String?
        var audit_session: Int64?

        enum RecordingValue: Decodable {
            case id(String)
            case status(Status)
            case null

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if container.decodeNil() {
                    self = .null
                } else if let id = try? container.decode(String.self) {
                    self = .id(id)
                } else {
                    self = .status(try container.decode(Status.self))
                }
            }
        }

        enum CodingKeys: String, CodingKey {
            case kind
            case version = "protocol"
            case capability, session, request, recording, mode, reason, code, peak_milli, text, more, build
            case host, agent_instance, data_root, executable, audit_session
        }

        /// As synthesised, except that a `recording` of null is kept apart from no `recording`.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            kind = try container.decode(String.self, forKey: .kind)
            version = try container.decodeIfPresent(Int.self, forKey: .version)
            capability = try container.decodeIfPresent(String.self, forKey: .capability)
            session = try container.decodeIfPresent(String.self, forKey: .session)
            request = try container.decodeIfPresent(Int.self, forKey: .request)
            if container.contains(.recording) {
                recording = try container.decodeNil(forKey: .recording) ? .null : container.decode(RecordingValue.self, forKey: .recording)
            }
            mode = try container.decodeIfPresent(String.self, forKey: .mode)
            reason = try container.decodeIfPresent(String.self, forKey: .reason)
            code = try container.decodeIfPresent(String.self, forKey: .code)
            peak_milli = try container.decodeIfPresent(Int.self, forKey: .peak_milli)
            text = try container.decodeIfPresent(String.self, forKey: .text)
            more = try container.decodeIfPresent(Bool.self, forKey: .more)
            build = try container.decodeIfPresent(String.self, forKey: .build)
            host = try container.decodeIfPresent(String.self, forKey: .host)
            agent_instance = try container.decodeIfPresent(String.self, forKey: .agent_instance)
            data_root = try container.decodeIfPresent(String.self, forKey: .data_root)
            executable = try container.decodeIfPresent(String.self, forKey: .executable)
            audit_session = try container.decodeIfPresent(Int64.self, forKey: .audit_session)
        }

        /// A `welcome`'s identity: absent (`value` nil) when it names no host, else all of it,
        /// valid; nil when it names a host but a field is missing or not valid.
        var identity: IdentityField? {
            guard let host else { return IdentityField(value: nil) }
            guard let parsed = RecordingHost(rawValue: host), agent_instance.map(SpeechServiceIdentity.isInstance) ?? true,
                  let data_root, SpeechServiceIdentity.isPath(data_root), let executable, SpeechServiceIdentity.isPath(executable),
                  let audit_session, (0...Int64(UInt32.max)).contains(audit_session)
            else { return nil }
            return IdentityField(value: SpeechServiceIdentity(host: parsed, agentInstance: agent_instance, dataRoot: data_root,
                                                              executable: executable, auditSession: audit_session))
        }

        var peakMilli: Int? { peak_milli }
        var validRequest: Int? { request.flatMap { (0...SpeechWire.maxRequest).contains($0) ? $0 : nil } }
        var requestIsValidOrAbsent: Bool { request == nil || validRequest != nil }
        var buildIsValidOrAbsent: Bool { build.map(SpeechWire.isBuild) ?? true }
        var recordingId: String? { if case .id(let id)? = recording { return id } else { return nil } }

        /// Nil when the key is absent or not a valid status; `.init(value: nil)` for null.
        var recordingStatus: RecordingField? {
            switch recording {
            case .null?: return RecordingField(value: nil)
            case .status(let status)?:
                guard RecordingFolder.isRecordingId(status.id), let mode = RecordingMode(rawValue: status.mode),
                      let phase = RecordingPhase(rawValue: status.phase), status.speech_ms >= 0
                else { return nil }
                var reason: RecordingPauseReason?
                if let text = status.reason {
                    guard let parsed = RecordingPauseReason(rawValue: text) else { return nil }
                    reason = parsed
                }
                if let name = status.input_name, !SpeechRecordingStatus.isInputName(name) { return nil }
                return RecordingField(value: SpeechRecordingStatus(id: status.id, mode: mode, phase: phase, reason: reason,
                                                                   speechMs: status.speech_ms, inputName: status.input_name))
            case .id?, nil: return nil
            }
        }

        /// Whether every backslash starts a JSON escape: one of `"\/bfnrt`, or `u` and four hex
        /// digits. The Linux decoder traps on some invalid escapes instead of throwing, so a line
        /// with one is refused here first.
        static func escapesAreValid(_ line: some Collection<UInt8>) -> Bool {
            guard line.contains(UInt8(ascii: "\\")) else { return true }
            let bytes = Array(line)
            var index = 0
            while index < bytes.count {
                guard bytes[index] == UInt8(ascii: "\\") else {
                    index += 1
                    continue
                }
                guard index + 1 < bytes.count else { return false }
                switch bytes[index + 1] {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "b"), UInt8(ascii: "f"), UInt8(ascii: "n"),
                     UInt8(ascii: "r"), UInt8(ascii: "t"):
                    index += 2
                case UInt8(ascii: "u"):
                    guard index + 5 < bytes.count, bytes[(index + 2)...(index + 5)].allSatisfy({
                        (0x30...0x39).contains($0) || (0x41...0x46).contains($0) || (0x61...0x66).contains($0)
                    }) else { return false }
                    index += 6
                default:
                    return false
                }
            }
            return true
        }

        static func decode(_ line: some Collection<UInt8>) -> Frame? {
            guard line.count < SpeechWire.maxLineBytes, line.first == UInt8(ascii: "{"), escapesAreValid(line) else { return nil }
            guard let frame = try? JSONDecoder().decode(Frame.self, from: Data(line)), !frame.kind.isEmpty,
                  frame.kind.utf8.count <= 32
            else { return nil }
            return frame
        }
    }
}

/// One JSON object written key by key, in the order given, ending in a newline.
struct JSONLine {
    private var bytes: [UInt8] = [UInt8(ascii: "{")]
    private var first = true

    private mutating func key(_ name: String) {
        if !first { bytes.append(UInt8(ascii: ",")) }
        first = false
        Self.appendString(name, to: &bytes)
        bytes.append(UInt8(ascii: ":"))
    }

    mutating func string(_ name: String, _ value: String) {
        key(name)
        Self.appendString(value, to: &bytes)
    }

    mutating func bool(_ name: String, _ value: Bool) {
        key(name)
        bytes += Array((value ? "true" : "false").utf8)
    }

    mutating func int(_ name: String, _ value: some BinaryInteger) {
        key(name)
        bytes += Array(String(value).utf8)
    }

    mutating func optionalInt(_ name: String, _ value: Int?) {
        if let value { int(name, value) } else { null(name) }
    }

    mutating func null(_ name: String) {
        key(name)
        bytes += Array("null".utf8)
    }

    mutating func status(_ name: String, _ status: SpeechRecordingStatus?) {
        guard let status else { return null(name) }
        key(name)
        var inner = JSONLine()
        inner.string("id", status.id)
        inner.string("mode", status.mode.rawValue)
        inner.string("phase", status.phase.rawValue)
        if let reason = status.reason { inner.string("reason", reason.rawValue) } else { inner.null("reason") }
        inner.int("speech_ms", status.speechMs)
        if let name = status.inputName { inner.string("input_name", name) }
        inner.bytes.append(UInt8(ascii: "}"))
        bytes += inner.bytes
    }

    func finish() -> [UInt8] {
        bytes + [UInt8(ascii: "}"), UInt8(ascii: "\n")]
    }

    /// A JSON string: quotes, backslashes, and control characters escaped; everything else as
    /// UTF-8.
    static func appendString(_ value: String, to out: inout [UInt8]) {
        out.append(UInt8(ascii: "\""))
        for byte in value.utf8 {
            switch byte {
            case UInt8(ascii: "\""): out += [UInt8(ascii: "\\"), UInt8(ascii: "\"")]
            case UInt8(ascii: "\\"): out += [UInt8(ascii: "\\"), UInt8(ascii: "\\")]
            case UInt8(ascii: "\n"): out += [UInt8(ascii: "\\"), UInt8(ascii: "n")]
            case UInt8(ascii: "\r"): out += [UInt8(ascii: "\\"), UInt8(ascii: "r")]
            case UInt8(ascii: "\t"): out += [UInt8(ascii: "\\"), UInt8(ascii: "t")]
            case 0..<0x20:
                let hex = Array("0123456789abcdef".utf8)
                out += Array("\\u00".utf8) + [hex[Int(byte >> 4)], hex[Int(byte & 0xF)]]
            default: out.append(byte)
            }
        }
        out.append(UInt8(ascii: "\""))
    }
}

/// Splits a byte stream into lines of at most `SpeechWire.maxLineBytes`, newline included.
public struct SpeechLineBuffer: Sendable {
    private var pending: [UInt8] = []
    /// A line ran past the limit: the connection is closed, and nothing more is read.
    public private(set) var overflowed = false

    public init() {}

    /// Adds `bytes` and returns every whole line, without its newline.
    public mutating func append(_ bytes: some Collection<UInt8>) -> [[UInt8]] {
        guard !overflowed else { return [] }
        var lines: [[UInt8]] = []
        for byte in bytes {
            if byte == UInt8(ascii: "\n") {
                // The line takes the bytes; nothing of it stays behind in this buffer.
                lines.append(pending)
                pending = []
            } else {
                pending.append(byte)
                if pending.count >= SpeechWire.maxLineBytes {
                    overflowed = true
                    wipe()
                    return lines
                }
            }
        }
        return lines
    }

    /// Zeroes and drops a partial line.
    public mutating func wipe() {
        zeroBytes(&pending)
        pending = []
    }
}

/// Zeroes `bytes` in place and empties it; for buffers that held a secret.
func zeroBytes(_ bytes: inout [UInt8]) {
    bytes.withUnsafeMutableBufferPointer { buffer in
        for index in buffer.indices { buffer[index] = 0 }
    }
    bytes.removeAll()
}

// MARK: - ml.sock

// The ML socket, `ml.sock`, keeps its HTTP/1.1 wire: one request per connection,
// `Connection: close`. These types are its request head, its routes, and its response head,
// with the limits today's server applies. The speech service never serves it; where it is
// served when its callers move is decided with them.

public enum MLSocketWire {
    /// The most bytes before the end of the head.
    public static let maxHeadBytes = 16_384
    /// The largest body.
    public static let maxBodyBytes = 16 * 1_024 * 1_024

    public enum Route: Sendable, Equatable {
        case health
        case transcribe
        case embed
        case decide
        case complete
        case icon
        /// A stored blob by its SHA-256, as 64 lower-case hex digits.
        case blob(sha256: String)
    }

    public struct RequestHead: Sendable, Equatable {
        public var method: String
        /// The path without its query.
        public var path: String
        public var contentLength: Int
        /// Where the body starts in the bytes read.
        public var bodyOffset: Int
    }

    public enum HeadResult: Sendable, Equatable {
        /// The head is not complete yet.
        case needMore
        case head(RequestHead)
        case invalid
    }

    /// The request head at the start of `bytes`.
    public static func parseHead(_ bytes: [UInt8]) -> HeadResult {
        let delimiter: [UInt8] = [13, 10, 13, 10]
        var end: Int?
        if bytes.count >= 4 {
            for index in 0...(bytes.count - 4) where Array(bytes[index..<(index + 4)]) == delimiter {
                end = index
                break
            }
        }
        guard let end else { return bytes.count >= maxHeadBytes ? .invalid : .needMore }
        guard end <= maxHeadBytes, let text = String(bytes: bytes[0..<end], encoding: .utf8) else { return .invalid }
        let lines = text.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0", !parts[0].isEmpty, parts[1].hasPrefix("/") else {
            return .invalid
        }
        var length: Int?
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return .invalid }
            switch pair[0].lowercased() {
            case "content-length":
                let digits = pair[1].trimmingCharacters(in: .whitespaces)
                guard length == nil, !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }), digits.utf8.count <= 9,
                      let size = Int(digits), (0...maxBodyBytes).contains(size)
                else { return .invalid }
                length = size
            case "transfer-encoding":
                return .invalid
            default:
                break
            }
        }
        let path = parts[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return .head(RequestHead(method: String(parts[0]).uppercased(), path: path, contentLength: length ?? 0, bodyOffset: end + 4))
    }

    /// The route of a method and path, or nil for none.
    public static func route(method: String, path: String) -> Route? {
        switch (method, path) {
        case ("GET", "/v1/health"): return .health
        case ("POST", "/v1/ml/transcribe"): return .transcribe
        case ("POST", "/v1/ml/embed"): return .embed
        case ("POST", "/v1/ml/decide"): return .decide
        case ("POST", "/v1/ml/complete"): return .complete
        case ("POST", "/v1/ml/icon"): return .icon
        default:
            let prefix = "/v1/blobs/"
            guard method == "GET", path.hasPrefix(prefix) else { return nil }
            let sha = String(path.dropFirst(prefix.count))
            guard sha.utf8.count == 64, sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            return .blob(sha256: sha)
        }
    }

    /// A response head with `Connection: close`.
    public static func responseHead(status: Int, reason: String, contentType: String, contentLength: Int) -> [UInt8] {
        Array("HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(contentLength)\r\nConnection: close\r\n\r\n".utf8)
    }
}

// MARK: - The retired terminal entry

/// What `Vapor --dictate-prompt` says once the speech service is in use: one `error` line in
/// the terminal's line-event format, telling an older terminal to update, and nothing starts.
/// Today's entry still records for the terminal; this is its replacement, unused until the
/// service is turned on.
public enum RetiredDictationEntry {
    public static let flag = "--dictate-prompt"
    public static let message = "Update the vapor command to dictate here."

    /// `{"kind":"error","text":"Update the vapor command to dictate here."}` and a newline.
    public static var line: [UInt8] {
        var line = JSONLine()
        line.string("kind", "error")
        line.string("text", message)
        return line.finish()
    }
}
