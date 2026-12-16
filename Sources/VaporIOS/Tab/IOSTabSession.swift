// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporTabLink

/// One presentation of the controls for one paired Mac. The authorization closure checks the
/// originating account and screen again before dispatching a command and before using its reply.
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
    private static let origin = ContinuousClock.now
    var now: () -> Duration = { IOSTabActions.origin.duration(to: .now) }
    var sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
}

/// Keep a single outstanding request. Give input priority over an idle poll without ever
/// retrying it. A long suspension permanently ends this view, even with a changed wall clock.
struct IOSTabPacing {
    var earliest = Duration.zero
    var nextPoll = Duration.zero
    var lastReply: Duration?
    var opened: Duration?
    var lastInput: Duration?
    private var interval = Duration.milliseconds(220)

    mutating func started(at now: Duration) {
        opened = now
        lastReply = now
        lastInput = now
    }

    mutating func received(at now: Duration, same: Bool) {
        interval = same ? min(interval * 2, .seconds(1)) : .milliseconds(220)
        lastReply = now
        nextPoll = now + interval
    }

    mutating func send(at now: Duration) {
        earliest = now + .milliseconds(210)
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
            let pairing = try TabPairing(qr: qr, hostID: actions.hostID, viewerPublicKey: key.publicKey, now: Date())
            let signature = try await sign(key, bytes: pairing.statement, pairing: true)
            guard actions.now() - start < .seconds(120) else { throw IOSTabError.pairing }
            let reply = try await send(pairing.request(signature: signature))
            let hostKey = try pairing.accept(reply, now: Date())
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

    func open() {
        guard phase == .setup, linked, foreground, actions.allowed() else { return }
        phase = .opening
        message = nil
        run { [self] in
            guard let pin = try actions.load() else { throw IOSTabError.storage }
            let viewer = try TabViewer(hostID: actions.hostID, hostPublicKey: pin.hostKey, viewerPublicKey: pin.key.publicKey)
            defer { viewer.stop() }
            let start = actions.now()
            let answer = try await send(viewer.challenge())
            let statement = try viewer.prepare(answer, now: Date(), expectedRequest: actions.expectedRequest)
            let signature = try await sign(pin.key, bytes: statement, pairing: false)
            guard actions.now() - start < .seconds(60) else { throw IOSTabError.expired }
            let reply = try await send(viewer.open(signature: signature, now: Date()))
            try viewer.accept(reply, now: Date())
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
        } else if background || (!verifyingPresence && phase != .scanning && phase != .setup && phase != .unavailable) {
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

    private func nextCommand() async throws -> TabCommand {
        while true {
            try check()
            let deadline = queued == nil ? max(pacing.earliest, pacing.nextPoll) : pacing.earliest
            let remaining = deadline - actions.now()
            if remaining <= .zero {
                defer { queued = nil }
                return queued ?? .poll
            }
            let timer = Task<Void, Never> { [actions] in try? await actions.sleep(remaining) }
            pause = timer
            await timer.value
            try Task.checkCancellation()
            pause = nil
        }
    }

    private func stream(_ viewer: TabViewer) async throws {
        while true {
            let input = try await nextCommand()
            waitingForReply = input != .poll
            let reply: TabReply
            do {
                let response = try await send(viewer.request(input, now: Date()))
                reply = try viewer.receive(response, now: Date())
            } catch {
                if case .returnToAgent = input { throw IOSTabError.returnUnconfirmed }
                throw error
            }
            pacing.received(at: actions.now(), same: reply == .unchanged)
            if waitingForReply { pacing.lastInput = actions.now() }
            switch reply {
            case .ended:
                if case .returnToAgent = input { end("The agent has the tab.") }
                else { end("Sharing stopped.") }
                return
            case .unchanged:
                guard image != nil || phase == .stopping else { throw IOSTabError.invalid }
            case .frame(let frame):
                let decoded = try await Task.detached(priority: .userInitiated) { try IOSTabImage(frame) }.value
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
