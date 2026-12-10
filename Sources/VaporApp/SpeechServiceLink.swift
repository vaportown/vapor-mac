// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore
import VaporSpeechXPC

/// Where push-to-talk captures.
///
/// Two capture paths exist in the source until chunked capture is switched on:
/// - `inApp`, the live one in every shipped build: `EngineSpeechCapture` in the app's own
///   process, exactly as before the speech service existed. The service is never reached, so
///   launchd starts nothing.
/// - `service`, reached only when the switch is on: the speech service
///   (`Contents/XPCServices/VaporSpeech.xpc`). The change that switches capture on removes the
///   in-app path, together with the symbol rule that the app's executable imports no capture
///   symbol.
enum SpeechCaptureRoute: Equatable {
    case inApp
    case service

    static func route(_ captureSwitch: ChunkedCaptureSwitch) -> Self {
        captureSwitch.isOn ? .service : .inApp
    }
}

/// What the link needs of a connection to the service; `SpeechXPCClient` in the app, a fake in
/// tests.
protocol SpeechServiceConnection: AnyObject {
    /// Sets the requirement, activates, and says `hello`. False when the connection cannot start.
    func start() -> Bool
    func send(_ request: SpeechAppRequest)
    func cancel()
    /// Says `goodbye` and waits briefly for the answer. True when it came.
    func sayGoodbye(request: Int) -> Bool
}

extension SpeechXPCClient: SpeechServiceConnection {
    func sayGoodbye(request: Int) -> Bool { goodbye(request: request) }
}

/// The app's one connection to its speech service, opened on first use and only while the
/// switch is on. With the switch off, `connect` returns false and makes nothing: no
/// connection, no lookup, no launch.
@MainActor
final class SpeechServiceLink {
    enum Status: Equatable {
        case idle
        /// `hello` sent, no `welcome` yet.
        case connecting
        /// Welcomed with this session's secret.
        case connected(session: String)
        /// The service in the bundle is another build than the running app: the bundle changed
        /// under it. Nothing connects again until the app is relaunched. The link only shows
        /// this; it never relaunches anything itself.
        case needsRelaunch
        /// The last connect failed, visibly. The next press tries again, except with `noBuild`.
        case failed(Failure)
    }

    enum Failure: Equatable {
        /// This app has no valid build (an unbundled run has an empty `CFBundleVersion`), so its
        /// `hello` would be refused. Nothing is made: a development run says so at once.
        case noBuild
        /// No `welcome` came within `handshakeTimeout`; the connection was cancelled.
        case handshakeTimedOut
        /// The `welcome` named another data root, executable, or login session than this
        /// app's: the connection was closed and nothing is recorded until a relaunch.
        case wrongService
    }

    /// The request number of what the link itself sends (`goodbye`, the user-switch pause),
    /// apart from a capture's own requests, which start at 1.
    static let linkRequest = 0

    /// How long `hello` may wait for `welcome`.
    static let handshakeTimeout: Duration = .seconds(3)

    typealias Schedule = @MainActor (_ after: Duration, _ action: @escaping @MainActor () -> Void) -> Void

    typealias MakeConnection = @MainActor (_ build: String, _ onEvent: @escaping @Sendable (SpeechXPCClient.Event) -> Void)
        -> SpeechServiceConnection

    let schedule: Schedule
    private(set) var status: Status = .idle
    /// The recording the service reported open in its `welcome`: one the app left when its
    /// last connection ended. It is offered for recovery and never restarted by a connect.
    private(set) var openRecording: SpeechRecordingStatus?
    /// Every reply but `welcome`, for the recording that the service path drives.
    var onReply: ((SpeechServiceReply) -> Void)?
    /// The status changed.
    var onStatusChange: ((Status) -> Void)?

    /// Where push-to-talk records: fixed by the switch when the link is made.
    let route: SpeechCaptureRoute
    private let build: String
    private let makeConnection: MakeConnection
    private var connection: SpeechServiceConnection?
    /// Counts connections, so an event from an ended one is ignored.
    private var generation = 0

    init(switch captureSwitch: ChunkedCaptureSwitch, build: String, schedule: @escaping Schedule = SpeechServiceLink.afterDelay,
         makeConnection: @escaping MakeConnection) {
        route = .route(captureSwitch)
        self.build = build
        self.schedule = schedule
        self.makeConnection = makeConnection
    }

    static let afterDelay: Schedule = { delay, action in
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            action()
        }
    }

    /// The link the app uses: the switch of every shipped build, this bundle's build, and a
    /// client of the service in this bundle, whose events arrive on the main queue.
    /// Tests pass their own `makeConnection` to see that nothing is made.
    static func live(build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
                     makeConnection: @escaping MakeConnection = bundledService) -> SpeechServiceLink {
        SpeechServiceLink(switch: .off, build: build, makeConnection: makeConnection)
    }

    static let bundledService: MakeConnection = { build, onEvent in
        SpeechXPCClient(bundledServiceWithBuild: build, queue: .main, onEvent: onEvent)
    }

    /// Opens the connection if the switch is on and none is open. True when one is open or
    /// opening.
    @discardableResult
    func connect() -> Bool {
        guard route == .service else { return false }
        switch status {
        case .connecting, .connected: return true
        case .needsRelaunch, .failed(.noBuild), .failed(.wrongService): return false
        case .idle, .failed(.handshakeTimedOut): break
        }
        guard SpeechWire.isBuild(build) else {
            set(.failed(.noBuild))
            return false
        }
        generation += 1
        let current = generation
        let connection = makeConnection(build) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event, generation: current) }
        }
        self.connection = connection
        set(.connecting)
        guard connection.start() else {
            self.connection = nil
            set(.idle)
            return false
        }
        schedule(Self.handshakeTimeout) { [weak self] in
            guard let self, self.generation == current, self.status == .connecting else { return }
            self.connection?.cancel()
            self.connection = nil
            self.generation += 1
            self.set(.failed(.handshakeTimedOut))
        }
        return true
    }

    func send(_ request: SpeechAppRequest) {
        guard case .connected = status else { return }
        connection?.send(request)
    }

    /// The app is quitting and can no longer cancel: tells the service, so an open recording is
    /// a quit, not a loss, and waits up to a second for its answer. Called only from
    /// `applicationWillTerminate`. False when nothing was connected or no answer came.
    @discardableResult
    func sayGoodbye() -> Bool {
        guard case .connected = status, let connection else { return false }
        return connection.sayGoodbye(request: Self.linkRequest)
    }

    /// This user's session left the console (a fast user switch): an open recording pauses
    /// with `sessionSwitched`. The service watches the console too; whichever comes second
    /// finds it paused. Nothing resumes on return.
    func sessionResigned() {
        guard case .connected = status else { return }
        connection?.send(.pause(request: Self.linkRequest, reason: .sessionSwitched))
    }

    /// Ends the connection; the service then pauses any recording and exits.
    func disconnect() {
        connection?.cancel()
        connection = nil
        generation += 1
        if status != .needsRelaunch, status != .failed(.noBuild) { set(.idle) }
    }

    private func handle(_ event: SpeechXPCClient.Event, generation: Int) {
        guard generation == self.generation else { return }
        switch event {
        case .reply(.welcome(_, let session, let open, _, _)):
            openRecording = open?.isOpen == true ? open : nil
            set(.connected(session: session))
        case .reply(let reply):
            onReply?(reply)
        case .relaunchNeeded:
            connection = nil
            set(.needsRelaunch)
        case .ended:
            connection = nil
            set(.idle)
        case .wrongService:
            connection = nil
            set(.failed(.wrongService))
        }
    }

    private func set(_ status: Status) {
        guard status != self.status else { return }
        self.status = status
        onStatusChange?(status)
    }
}

/// Push-to-talk recorded by the speech service, as a prompt recording: the store drives it
/// exactly as it drives the in-app engine. Made only when the link's route is `service`, which
/// needs the capture switch on, so no shipped build makes one.
///
/// - One path per press: nothing here falls back to the in-app engine. A start that cannot
///   reach the service fails visibly.
/// - A connection that ends mid-recording loses the capture. What was recorded is on disk, but
///   a service that crashed or was killed wrote no pause, so the message does not say paused. A later connect never
///   restarts it, and a `welcome` that reports an open recording refuses the next start. The
///   messages promise nothing more: no screen offers the recording back yet.
/// - After `finish`, the words must come within `wordsTimeout`, or the press fails visibly.
@MainActor
final class ServiceSpeechCapture: SpeechCapture {
    /// Why a press failed or a capture was lost, in words for the person.
    struct Failure: Error, Equatable {
        let message: String

        static let noBuild = Failure(message: "This copy of Vapor has no build number, so dictation cannot reach its speech service.")
        static let timedOut = Failure(message: "The speech service did not answer.")
        static let relaunch = Failure(message: "Vapor was updated. Quit and reopen it to dictate.")
        static let unreachable = Failure(message: "The speech service could not be reached.")
        static let ended = Failure(message: "The speech service stopped. What was recorded is kept on this Mac.")
        static let leftOpen = Failure(message: "A recording from before is still open, so dictation cannot start.")
        static let noWords = Failure(message: "The speech service returned no words.")
        static let wordsTimedOut = Failure(message: "The speech service did not return the words in time.")
        static let wrongService = Failure(message: "This copy of Vapor could not confirm its speech service, so dictation is off. Quit and reopen Vapor.")
        static let sessionSwitched = Failure(message: "Paused: you switched to another user")

        /// The capture paused by itself for `reason`.
        static func paused(_ reason: RecordingPauseReason) -> Failure {
            reason == .sessionSwitched ? .sessionSwitched : Failure(message: "The recording paused (\(reason.rawValue)).")
        }

        static func refused(_ code: SpeechRefusal) -> Failure {
            Failure(message: "The speech service refused (\(code.rawValue)).")
        }

        static func of(_ status: SpeechServiceLink.Status) -> Failure {
            switch status {
            case .failed(.noBuild): .noBuild
            case .failed(.handshakeTimedOut): .timedOut
            case .failed(.wrongService): .wrongService
            case .needsRelaunch: .relaunch
            case .idle, .connecting, .connected: .unreachable
            }
        }
    }

    /// The newest levels kept, like the engine's 50 ms peaks.
    static let levelsKept = 64
    /// How long the words may take after `finish`.
    static let wordsTimeout: Duration = .seconds(30)

    let recording: String
    private let link: SpeechServiceLink
    private(set) var isCapturing = false {
        didSet { if oldValue != isCapturing { onCapturingChange?() } }
    }
    private(set) var levels: [Float] = []
    var onTranscript: ((String, String) -> Void)?
    var onCaptureLost: (() -> Void)?
    var onCapturingChange: (() -> Void)?

    private var nextRequest = 1
    /// The `start` was sent: a `finish` follows on stop.
    private var started = false
    /// Waiting for the `welcome` before sending `start`.
    private var startWaits = false
    private var words = ""
    private var result: (text: String, error: String?)?
    private var waiting: [CheckedContinuation<(text: String, error: String?), Never>] = []

    init(link: SpeechServiceLink, recording: String = ServiceSpeechCapture.newRecordingId()) {
        self.link = link
        self.recording = recording
    }

    /// `rec_` and 32 letters and digits.
    static func newRecordingId() -> String {
        "rec_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    func start() throws {
        link.onReply = { [weak self] reply in self?.handle(reply) }
        link.onStatusChange = { [weak self] status in self?.statusChanged(status) }
        guard link.connect() else { throw Failure.of(link.status) }
        if case .connected = link.status {
            guard link.openRecording == nil else { throw Failure.leftOpen }
            sendStart()
        } else {
            startWaits = true
        }
        isCapturing = true
    }

    func stop() {
        guard isCapturing else { return }
        isCapturing = false
        startWaits = false
        if started {
            link.send(.finish(request: take()))
            link.schedule(Self.wordsTimeout) { [weak self] in
                guard let self, self.result == nil else { return }
                self.lose(.wordsTimedOut)
            }
        } else {
            settle(text: "", error: nil)
        }
    }

    func finish(keepRecoveryFile: Bool) async -> (text: String, error: String?) {
        stop()
        if let result { return result }
        return await withCheckedContinuation { waiting.append($0) }
    }

    private func take() -> Int {
        defer { nextRequest += 1 }
        return nextRequest
    }

    private func sendStart() {
        started = true
        link.send(.start(request: take(), recording: recording, mode: .prompt))
    }

    private func handle(_ reply: SpeechServiceReply) {
        guard result == nil else { return }
        switch reply {
        case .refused(let request?, let code) where (1..<nextRequest).contains(request):
            lose(.refused(code))
        case .state(_, let status?) where status.id == recording && status.phase == .paused && isCapturing:
            if let reason = status.reason, reason.isInterruption { lose(.paused(reason)) }
        case .level(let peakMilli) where isCapturing:
            levels.append(Float(peakMilli) / 1000)
            if levels.count > Self.levelsKept { levels.removeFirst(levels.count - Self.levelsKept) }
        case .caption(let text) where isCapturing:
            onTranscript?("", text)
        case .words(recording, let text, let more):
            words += text ?? ""
            if !more { settle(text: words, error: text == nil && words.isEmpty ? Failure.noWords.message : nil) }
        default:
            break
        }
    }

    private func statusChanged(_ status: SpeechServiceLink.Status) {
        guard result == nil else { return }
        switch status {
        case .connected:
            guard startWaits else { return }
            startWaits = false
            // Never restart what the last connection left open; it waits for recovery.
            if link.openRecording != nil { return lose(.leftOpen) }
            sendStart()
        case .connecting:
            break
        case .idle, .failed, .needsRelaunch:
            lose(started ? .ended : .of(status))
        }
    }

    /// The capture ends with `failure`; the store hears it as a lost input if it was held.
    private func lose(_ failure: Failure) {
        let wasCapturing = isCapturing
        isCapturing = false
        startWaits = false
        settle(text: words, error: failure.message)
        if wasCapturing { onCaptureLost?() }
    }

    private func settle(text: String, error: String?) {
        guard result == nil else { return }
        let result = (text: text, error: error)
        self.result = result
        let waiting = waiting
        self.waiting = []
        for continuation in waiting { continuation.resume(returning: result) }
    }
}

#if DEBUG
extension SpeechServiceLink {
    struct JourneyFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// CI only: says `hello` to the service in this bundle, checks its `welcome` names this
    /// build, and checks that a prompt start is refused as switched off. The connection is
    /// then cancelled, after which the service exits.
    static func checkBundledService(build: String, timeout: Duration = .seconds(10)) async throws -> String {
        guard SpeechWire.isBuild(build) else { throw JourneyFailure(description: "no valid build: \"\(build)\"") }
        let (events, sink) = AsyncStream<SpeechXPCClient.Event>.makeStream()
        let client = SpeechXPCClient(bundledServiceWithBuild: build, queue: .main) { sink.yield($0) }
        defer {
            client.cancel()
            sink.finish()
        }
        let timer = Task { @MainActor in
            try? await Task.sleep(for: timeout)
            sink.finish()
        }
        defer { timer.cancel() }
        guard client.start() else { throw JourneyFailure(description: "the client could not start") }
        var iterator = events.makeAsyncIterator()
        let next = await iterator.next()
        if case .wrongService(let mismatch)? = next { throw JourneyFailure(description: "the service's identity did not match: \(mismatch.rawValue)") }
        guard case .reply(.welcome(_, _, nil, build, let identity?))? = next, identity.host == .xpc else {
            throw JourneyFailure(description: "no welcome naming build \(build), its identity, and no open recording")
        }
        client.send(.start(request: 1, recording: ServiceSpeechCapture.newRecordingId(), mode: .prompt))
        guard case .reply(.refused(1, .switchedOff))? = await iterator.next() else {
            throw JourneyFailure(description: "the start was not refused as switched off")
        }
        return "welcome build=\(build) host=\(identity.host.rawValue) identity checked; start refused: switchedOff"
    }
}
#endif
