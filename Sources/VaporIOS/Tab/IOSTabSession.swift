// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporTabLink

@available(iOS 26, *)
@MainActor protocol IOSTabLocalPath: AnyObject {
    var connected: Bool { get }
    func waitForConnection() async throws -> Bool
    func update(_ request: Data) async throws -> Data
    func close()
}

@available(iOS 26, *)
extension TabLocalViewer: IOSTabLocalPath {}

/// One presentation of the controls for one paired Mac. The authorization closure checks the
/// originating account and screen again before dispatching a command and before using its reply.
@available(iOS 26, *)
@MainActor
struct IOSTabActions {
    let hostID: String
    let allowed: () -> Bool
    let load: () throws -> IOSTabPin?
    let save: (IOSTabPin) throws -> Void
    let forget: () throws -> Void
    let generate: () throws -> IOSTabKey
    let sign: @MainActor (IOSTabKey, Data, Bool) async throws -> Data
    var exchange: @MainActor (Data) async throws -> Data
    var expectedRequest: String? = nil
    var localPath: @MainActor (TabStream) throws -> any IOSTabLocalPath = { try TabLocalViewer(stream: $0) }
    private static let origin = ContinuousClock.now
    var now: () -> Duration = { IOSTabActions.origin.duration(to: .now) }
    var sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    #if DEBUG && targetEnvironment(simulator)
    var previewTimestamp: (() -> Date)?
    #endif

    var timestamp: Date {
        #if DEBUG && targetEnvironment(simulator)
        if let previewTimestamp { return previewTimestamp() }
        #endif
        return Date()
    }
}

/// Keep a single outstanding request. Give input priority over an idle poll without ever
/// retrying it. A long suspension permanently ends this view, even with a changed wall clock.
struct IOSTabPacing {
    var earliest = Duration.zero
    var nextPoll = Duration.zero
    var lastReply: Duration?
    private var relayDue = Duration.zero
    private var nextLocal = Duration.zero
    private var earliestLocal = Duration.zero
    private static let idleInterval = Duration.milliseconds(300)
    private var localInterval = Duration.milliseconds(55)
    var opened: Duration?
    var lastInput: Duration?
    private var interval = Duration.milliseconds(220)

    mutating func started(at now: Duration) {
        opened = now
        lastReply = now
        lastInput = now
    }

    mutating func received(at now: Duration, same: Bool, incremental: Bool = false) {
        interval = same ? min(interval * 2, .seconds(1)) : .milliseconds(220)
        lastReply = now
        // Count network and capture time toward the refresh interval.
        nextPoll = incremental && !same ? earliest : now + interval
        localInterval = same ? min(localInterval * 2, Self.idleInterval) : .milliseconds(55)
        nextLocal = max(earliestLocal, now + (same ? localInterval : .zero))
    }

    func next(at now: Duration, local: Bool, incremental: Bool) -> (TabCommand, Duration) {
        if local {
            // The paired relay checks access at least once a second on a
            // healthy link. A local refresh cannot extend the host deadline.
            if now >= relayDue { return (.heartbeat, earliest) }
            if nextLocal < relayDue { return (.localUpdate, nextLocal) }
            return (.heartbeat, max(relayDue, earliest))
        }
        return (incremental ? .updates : .poll, max(earliest, nextPoll))
    }

    mutating func acknowledged(at now: Duration, refresh: Bool) {
        lastReply = now
        if refresh {
            nextLocal = earliestLocal
            nextPoll = earliest
        } else {
            // Slow heartbeats can consume the entire one-second period.
            // Leave a refresh interval after the reply. Only another
            // relay request can extend the host's eight-second deadline.
            relayDue = max(relayDue, now + Self.idleInterval)
        }
    }

    mutating func sendLocal(at now: Duration) {
        earliestLocal = now + .milliseconds(55)
    }

    mutating func send(at now: Duration) {
        earliest = now + .milliseconds(210)
        relayDue = now + .seconds(1)
    }

    func check(_ now: Duration) throws {
        if let opened, let lastInput, let lastReply {
            guard now - opened < .seconds(600), now - lastInput < .seconds(120),
                  now - lastReply < .seconds(8) else { throw IOSTabError.expired }
        }
    }
}

// spec[impl view.remote.stills-sealed]
@available(iOS 26, *)
@MainActor @Observable
final class IOSTabSession {
    enum Phase: Equatable { case setup, scanning, pairing, opening, sharing, stopping, unavailable }
    private(set) var phase = Phase.setup
    private(set) var linked = false
    private(set) var message: String?
    private(set) var image: IOSTabImage?
    private(set) var waitingForReply = false
    private(set) var localUpdates = false
    private(set) var requestedLocal = false
    @ObservationIgnored private var local: (any IOSTabLocalPath)?
    @ObservationIgnored private var connecting = false
    private(set) var confirming: UInt64?
    private var queued: TabCommand?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var pause: Task<Void, Never>?
    @ObservationIgnored private var pacing = IOSTabPacing()
    @ObservationIgnored private var foreground = true
    @ObservationIgnored private var verifyingPresence = false
    @ObservationIgnored private var resume: CheckedContinuation<Void, Never>?
    @ObservationIgnored private let actions: IOSTabActions

    var canInteract: Bool { phase == .sharing && image != nil && !waitingForReply && queued == nil && confirming == nil }

    init(_ actions: IOSTabActions) {
        self.actions = actions
        do { linked = try actions.load() != nil }
        catch { phase = .unavailable; message = IOSTabError.storage.recovery }
    }

    func scan() {
        guard phase == .setup, !linked, actions.allowed(), foreground else { return }
        message = nil
        phase = .scanning
    }

    func cameraFailed() {
        guard phase == .scanning else { return }
        end(IOSTabError.camera.recovery)
    }

    func scanned(_ qr: String) {
        guard phase == .scanning, foreground, !linked, actions.allowed() else { return }
        phase = .pairing
        run { [self] in
            let start = actions.now()
            guard qr.utf8.count <= 256, qr.hasPrefix("vapor-tab-v1:") else { throw IOSTabError.pairing }
            let key = try actions.generate()
            let pairing = try TabPairing(qr: qr, hostID: actions.hostID, viewerPublicKey: key.publicKey, now: actions.timestamp)
            let signature = try await sign(key, bytes: pairing.statement, pairing: true)
            guard actions.now() - start < .seconds(120) else { throw IOSTabError.pairing }
            let reply = try await send(pairing.request(signature: signature))
            let hostKey = try pairing.accept(reply, now: actions.timestamp)
            try actions.save(IOSTabPin(hostKey: hostKey, key: key))
            linked = true
            end(nil)
        }
    }

    func forget() {
        guard phase == .setup || phase == .unavailable else { return }
        do {
            try actions.forget()
            linked = false
            end("To pair again, forget this iPhone in Vapor Browser on your Mac.")
        } catch { message = IOSTabError.storage.recovery }
    }

    func open(local: Bool = false) {
        guard phase == .setup, linked, foreground, actions.allowed() else { return }
        phase = .opening
        requestedLocal = local
        message = nil
        run { [self] in
            guard let pin = try actions.load() else { throw IOSTabError.storage }
            let viewer = try TabViewer(hostID: actions.hostID, hostPublicKey: pin.hostKey, viewerPublicKey: pin.key.publicKey)
            defer { viewer.stop() }
            let start = actions.now()
            let answer = try await send(viewer.challenge())
            let statement = try viewer.prepare(answer, now: actions.timestamp, expectedRequest: actions.expectedRequest)
            let signature = try await sign(pin.key, bytes: statement, pairing: false)
            guard actions.now() - start < .seconds(60) else { throw IOSTabError.expired }
            let reply = try await send(viewer.open(signature: signature, now: actions.timestamp))
            try viewer.accept(reply, now: actions.timestamp)
            pacing.started(at: actions.now())
            try await stream(viewer)
        }
    }

    func tap(_ point: CGPoint, revision: UInt64) {
        guard canInteract, image?.revision == revision,
              (0..<1).contains(point.x), (0..<1).contains(point.y) else { return }
        enqueue(.tap(x: point.x, y: point.y, revision: revision))
    }

    func scroll(_ fraction: Double, revision: UInt64) {
        guard canInteract, image?.revision == revision, fraction.isFinite, fraction != 0 else { return }
        enqueue(.scroll(fraction: min(1, max(-1, fraction)), revision: revision))
    }

    func reviewReturn() {
        guard canInteract else { return }
        confirming = image?.revision
    }

    func cancelReturn() { confirming = nil }

    func returnToAgent() {
        guard let revision = confirming, revision == image?.revision else { return }
        confirming = nil
        guard canInteract else { return }
        enqueue(.returnToAgent(revision: revision))
    }

    func stop() {
        guard phase == .sharing else { return }
        phase = .stopping
        image = nil
        confirming = nil
        enqueue(.stop)
    }

    private func enqueue(_ command: TabCommand) {
        message = nil
        queued = command
        pause?.cancel()
    }

    /// A geometry change invalidates any intent entered against the previous mapping.
    func geometryChanged() {
        switch queued {
        case .tap, .scroll: queued = nil
        default: break
        }
    }

    func scene(active: Bool, background: Bool) {
        foreground = active
        if active {
            resume?.resume()
            resume = nil
        } else if background || (!verifyingPresence && !connecting && phase != .scanning && phase != .setup && phase != .unavailable) {
            cancel()
        }
    }

    func cancel() {
        let notice = verifyingPresence ? unconfirmed.recovery : nil
        task?.cancel()
        pause?.cancel()
        resume?.resume()
        resume = nil
        verifyingPresence = false
        end(notice)
    }

    private func end(_ notice: String?) {
        local?.close()
        local = nil
        localUpdates = false
        requestedLocal = false
        connecting = false
        let earliest = pacing.earliest
        pacing = IOSTabPacing()
        pacing.earliest = earliest
        image = nil
        confirming = nil
        queued = nil
        waitingForReply = false
        task = nil
        phase = .setup
        message = notice
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        task = Task {
            do {
                try check()
                try await work()
            } catch {
                guard !Task.isCancelled else { return }
                let fallback: IOSTabError = phase == .pairing ? .pairing : .invalid
                let failure = (error as? IOSTabError) ?? (error is URLError ? .interrupted : fallback)
                end(failure.recovery)
            }
        }
    }

    private func check() throws {
        try Task.checkCancellation()
        guard foreground, actions.allowed() else { throw IOSTabError.interrupted }
        try pacing.check(actions.now())
    }

    // Pairing signs before contacting the Mac. Opening signs a challenge the Mac has already issued.
    private var unconfirmed: IOSTabError { phase == .pairing ? .pairingUnconfirmed : .openUnconfirmed }

    private func sign(_ key: IOSTabKey, bytes: Data, pairing: Bool) async throws -> Data {
        verifyingPresence = true
        do {
            let signature = try await actions.sign(key, bytes, pairing)
            try Task.checkCancellation()
            // The OS prompt can briefly make the scene inactive. Backgrounding always cancels.
            if !foreground { await withCheckedContinuation { resume = $0 } }
            try check()
            verifyingPresence = false
            return signature
        } catch {
            try Task.checkCancellation()
            verifyingPresence = false
            throw unconfirmed
        }
    }

    private func send(_ request: Data) async throws -> Data {
        try check()
        let remaining = pacing.earliest - actions.now()
        if remaining > .zero { try await actions.sleep(remaining) }
        try check()
        pacing.send(at: actions.now())
        let reply = try await actions.exchange(request)
        try check()
        return reply
    }

    private func nextCommand(incremental: Bool) async throws -> TabCommand {
        while true {
            try check()
            if let local, !local.connected {
                local.close()
                self.local = nil
                localUpdates = false
            }
            let now = actions.now()
            let (poll, time) = pacing.next(at: now, local: local?.connected == true, incremental: incremental)
            let remaining = (queued == nil ? time : pacing.earliest) - now
            if remaining <= .zero {
                defer { queued = nil }
                return queued ?? poll
            }
            let timer = Task<Void, Never> { [actions] in try? await actions.sleep(remaining) }
            pause = timer
            await timer.value
            try Task.checkCancellation()
            pause = nil
        }
    }

    /// Discovery starts only after an explicit choice, a verified opening,
    /// and the first authenticated reply. Request the first frame only
    /// after iOS settles any permission prompt. Backgrounding always cancels.
    private func connect(_ stream: TabStream) async throws {
        connecting = true
        defer { if !Task.isCancelled { connecting = false } }
        guard let candidate = try? actions.localPath(stream) else { return }
        local = candidate
        let connected = try await candidate.waitForConnection()
        try Task.checkCancellation()
        if !foreground { await withCheckedContinuation { resume = $0 } }
        try check()
        if !connected { candidate.close(); local = nil }
    }

    private func request(_ input: TabCommand, viewer: TabViewer) async throws -> TabReply {
        let request = try viewer.request(input, now: actions.timestamp)
        let response: Data
        if input == .localUpdate {
            guard let local else { throw IOSTabError.interrupted }
            pacing.sendLocal(at: actions.now())
            response = try await local.update(request)
            try check()
        } else {
            response = try await send(request)
        }
        return try viewer.receive(response, now: actions.timestamp)
    }

    private func stream(_ viewer: TabViewer) async throws {
        let incremental = viewer.stream != nil
        var startLocal = requestedLocal && incremental
        while true {
            let input = try await nextCommand(incremental: incremental)
            let command: TabCommand = startLocal && input == .updates ? .startLocal : input
            startLocal = false
            switch command {
            case .poll, .updates, .startLocal, .heartbeat, .localUpdate: break
            default: waitingForReply = true
            }
            let reply: TabReply
            do {
                reply = try await request(command, viewer: viewer)
                if command == .startLocal, let stream = viewer.stream { try await connect(stream) }
                localUpdates = local?.connected == true
            } catch {
                if case .returnToAgent = command { throw IOSTabError.returnUnconfirmed }
                if command == .localUpdate { throw IOSTabError.interrupted }
                throw error
            }
            let now = actions.now()
            switch command {
            case .tap, .scroll: pacing.lastInput = now
            default: break
            }
            switch reply {
            case .acknowledged:
                // Never enable controls on a receipt. Wait until the viewer
                // has checked the page again, even if it did not change.
                pacing.acknowledged(at: now, refresh: command != .heartbeat)
                continue
            case .ended:
                if case .returnToAgent = command { end("The agent has the tab.") }
                else { end("Sharing stopped.") }
                return
            case .unchanged:
                pacing.received(at: now, same: true, incremental: incremental)
                guard image != nil || phase == .stopping else { throw IOSTabError.invalid }
            case .frame(let frame):
                pacing.received(at: now, same: false, incremental: incremental)
                let previous = image
                if phase == .stopping { continue }
                let decoded = try await Task.detached(priority: .userInitiated) { try IOSTabImage(frame, over: previous) }.value
                try check()
                guard phase != .stopping else { continue }
                if queued != nil || confirming != nil { message = "The page changed. Review it before trying again." }
                queued = nil
                confirming = nil
                image = decoded
                phase = .sharing
            }
            waitingForReply = false
        }
    }
}
