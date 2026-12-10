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
}

extension SpeechXPCClient: SpeechServiceConnection {}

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
        /// under it. Nothing connects again until the app is relaunched.
        case needsRelaunch
    }

    typealias MakeConnection = @MainActor (_ build: String, _ onEvent: @escaping @Sendable (SpeechXPCClient.Event) -> Void)
        -> SpeechServiceConnection

    private(set) var status: Status = .idle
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

    init(switch captureSwitch: ChunkedCaptureSwitch, build: String, makeConnection: @escaping MakeConnection) {
        route = .route(captureSwitch)
        self.build = build
        self.makeConnection = makeConnection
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
        case .needsRelaunch: return false
        case .idle: break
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
        return true
    }

    func send(_ request: SpeechAppRequest) {
        guard case .connected = status else { return }
        connection?.send(request)
    }

    /// Ends the connection; the service then pauses any recording and exits.
    func disconnect() {
        connection?.cancel()
        connection = nil
        generation += 1
        if status != .needsRelaunch { set(.idle) }
    }

    private func handle(_ event: SpeechXPCClient.Event, generation: Int) {
        guard generation == self.generation else { return }
        switch event {
        case .reply(.welcome(_, let session, _, _)):
            set(.connected(session: session))
        case .reply(let reply):
            onReply?(reply)
        case .relaunchNeeded:
            connection = nil
            set(.needsRelaunch)
        case .ended:
            connection = nil
            set(.idle)
        }
    }

    private func set(_ status: Status) {
        guard status != self.status else { return }
        self.status = status
        onStatusChange?(status)
    }
}
