// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit) && canImport(VideoToolbox)
import Foundation

/// One authenticated DTLS connection and the signed open answer it accepted.
/// A restart or an origin change needs a fresh opening.
struct TabWatchConnection: Equatable, Sendable {
    let id: UUID
    let target: TabWatchTarget
    let view, offerFingerprint, answerFingerprint, payloadDigest: Data
}

struct TabWatchPicture: Sendable {
    let connection: TabWatchConnection
    let revision: UInt64
    let annexB: Data
}

/// A trusted local adapter for one visit. All methods are nonblocking snapshots.
/// Claim removes the challenge from its original pairing, even on refusal.
/// The adapter must parse one unambiguous wire::Answer, match the negotiated
/// SDP to its exact signed payload, and correlate each SRTP picture with its
/// authenticated origin and revision. Liveness comes from the host, never media.
/// A relay, mutable UI label or bare Annex B buffer cannot supply that evidence.
protocol TabWatchSource: AnyObject, Sendable {
    var selected: TabWatchTarget? { get }
    func claim() -> TabWatchOffer?
    func current() -> (TabWatchConnection, heartbeat: ContinuousClock.Instant)?
    func take() throws -> TabWatchPicture
    /// Withdraw the display, fence any pending UI delivery, discard queued work
    /// and stop this connection. No replacement visit may inherit a picture.
    func end()
}

/// One watch attempt. There is no input, retry, restart or stills fallback.
// spec[ref view.browser.embedded]
// spec[ref view.remote.biometric-presence+2]
actor TabVideoWatch {
    typealias Instant = ContinuousClock.Instant
    nonisolated let presence: Data
    nonisolated let timeMS: UInt64

    private let target: TabWatchTarget
    private let offer: TabWatchOffer
    private let source: any TabWatchSource
    private let now: @Sendable () -> Instant
    private var deadline, checkedAt: Instant
    private var heartbeat: Instant?
    private var connection: TabWatchConnection?
    private let decoder: TabVideoStream
    private var monitor: Task<Void, Never>?
    private var revision: UInt64 = 0
    private var receiving = false
    private var closed = false

    static func begin(_ target: TabWatchTarget, from source: any TabWatchSource,
                      now: @escaping @Sendable () -> Instant = { .now }, date: Date = Date()) async throws -> TabVideoWatch {
        guard let offer = source.claim() else { throw TabLinkError.expired }
        let watch: TabVideoWatch
        do {
            try Task.checkCancellation()
            watch = try TabVideoWatch(target, offer: offer, source: source, now: now, date: date)
        } catch {
            source.end()
            throw error
        }
        await watch.startMonitor()
        return watch
    }

    private init(_ target: TabWatchTarget, offer: TabWatchOffer, source: any TabWatchSource,
                 now: @escaping @Sendable () -> Instant, date: Date) throws {
        guard source.selected == target else { throw TabLinkError.unauthorized }
        guard (1...64).contains(offer.view.count), String(data: offer.view, encoding: .utf8) != nil,
              offer.challenge.count == 32, !offer.challenge.allSatisfy({ $0 == 0 }),
              offer.fingerprint.count == 32, !offer.fingerprint.allSatisfy({ $0 == 0 }),
              (1...60_000).contains(offer.expiresInMS) else { throw TabLinkError.invalid }
        try TabWatchWire.checkKey(offer.viewerKey, for: target.peer)
        let start = now()
        let expires = offer.requestedAt + .milliseconds(Int64(offer.expiresInMS))
        guard start >= offer.requestedAt, start < expires else { throw TabLinkError.expired }
        self.target = target
        self.offer = offer
        self.source = source
        self.now = now
        deadline = expires
        checkedAt = start
        decoder = try TabVideoStream(origin: target.origin)
        timeMS = try milliseconds(date)
        presence = try TabWatchWire.presence(target, offer, at: timeMS)
    }

    deinit {
        monitor?.cancel()
        if !closed { source.end() }
    }

    private func startMonitor() {
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self else { return }
                await self.recheck()
            }
        }
    }

    private func recheck() async {
        do { try check() } catch { await close() }
    }

    private func check() throws {
        guard !closed else { throw TabLinkError.expired }
        let observation = connection == nil ? nil : source.current()
        let instant = now()
        guard instant >= checkedAt, instant < deadline else { throw TabLinkError.expired }
        checkedAt = instant
        guard source.selected == target else { throw TabLinkError.unauthorized }
        if let connection {
            guard let (observed, pulse) = observation, observed == connection else {
                throw TabLinkError.unauthorized
            }
            // Sample the clock after the pulse. After suspension even a new
            // pulse cannot revive an already expired connection.
            guard pulse >= (heartbeat ?? offer.requestedAt), pulse <= instant,
                  instant - (heartbeat ?? pulse) < .seconds(8)
            else { throw TabLinkError.expired }
            heartbeat = pulse
        }
    }

    func open(proof: Data, answer: TabWatchAnswer) async throws {
        do {
            try Task.checkCancellation()
            try check()
            guard connection == nil, let (observed, _) = source.current(), observed.target == target,
                  observed.view == offer.view, observed.offerFingerprint == offer.fingerprint,
                  (1...12_288).contains(answer.payload.count), observed.payloadDigest == digest(answer.payload)
            else { throw TabLinkError.unauthorized }
            let lifetime = try TabWatchWire.check(target, offer: offer, proof: proof, at: timeMS,
                                                  fingerprint: observed.answerFingerprint, answer: answer)
            try check()
            connection = observed
            deadline = offer.requestedAt + lifetime
            try check()
        } catch {
            await close()
            throw error
        }
    }

    /// Pull one already authenticated picture from the same connection. Never
    /// accept frame bytes or display metadata from the caller of this method.
    func receive() async throws -> TabImage {
        guard !receiving else { throw TabLinkError.unavailable }
        receiving = true
        defer { receiving = false }
        do {
            try Task.checkCancellation()
            try check()
            guard let connection else { throw TabLinkError.unauthorized }
            let picture = try source.take()
            guard picture.connection == connection else { throw TabLinkError.unauthorized }
            guard picture.revision > revision else { throw TabLinkError.invalid }
            revision = picture.revision
            let image = try await decoder.receive(picture.annexB, revision: revision)
            try Task.checkCancellation()
            try check()
            return image
        } catch {
            await close()
            throw error
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        monitor?.cancel()
        monitor = nil
        source.end()
        await decoder.close()
    }
}
#endif
