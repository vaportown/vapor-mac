// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit) && canImport(VideoToolbox)
import CoreGraphics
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
    /// Earliest local observation of this SRTP picture, before queueing it.
    let arrivedAt: ContinuousClock.Instant
    let timestamp: UInt32
    let metadata, annexB: Data
}

/// A trusted local adapter for one visit. All methods are nonblocking snapshots.
/// Claim removes the challenge from its original pairing, even on refusal.
/// The adapter must parse one unambiguous wire::Answer, match the negotiated
/// SDP to its exact signed payload, and correlate each SRTP picture with its
/// received timestamp and signed metadata on the same connection.
/// A relay, mutable UI label or bare Annex B buffer cannot supply that evidence.
protocol TabWatchSource: AnyObject, Sendable {
    /// Current authenticated Browser reference, including its document.
    var selected: TabWatchTarget? { get }
    func claim() -> TabWatchOffer?
    func current() -> TabWatchConnection?
    func take() throws -> TabWatchPicture
    /// Withdraw the display, fence any pending UI delivery, discard queued work
    /// and stop this connection. No replacement visit may inherit a picture.
    func end()
}

/// The panel may resolve only the latest handle. Keeping a handle retains
/// neither the watch nor its pixels. Removal and expiry end the original visit.
// spec[ref view.browser.embedded]
package struct TabWatchDisplay: Equatable, Sendable {
    package let id = UUID()
    package let watchID: UUID
    package let visit: UUID
    package let origin: String
    package let expiresAt: ContinuousClock.Instant
    fileprivate weak var owner: TabVideoWatch?

    package static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    package func resolve() async -> CGImage? { await owner?.pixels(for: self) }

    package func onWithdrawal(_ action: @escaping @MainActor @Sendable () -> Void) async -> Bool {
        await owner?.observe(self, action) ?? false
    }

    package func close() async { await owner?.close() }
}

/// One watch attempt. There is no input, retry, restart or stills fallback.
// spec[ref view.browser.embedded]
// spec[ref view.remote.biometric-presence+2]
actor TabVideoWatch {
    typealias Instant = ContinuousClock.Instant
    nonisolated let watchID = UUID()
    nonisolated let presence: Data
    nonisolated let timeMS: UInt64

    private var latest: (display: TabWatchDisplay, pixels: CGImage)?
    private var withdrawal: (@MainActor @Sendable () -> Void)?
    private let visit: TabWatchVisit
    private var target: TabWatchTarget { visit.target }
    private let offer: TabWatchOffer
    private let source: any TabWatchSource
    private let now: @Sendable () -> Instant
    private var deadline, checkedAt: Instant
    private var media: TabWatchMedia?
    private var heartbeat: Instant?
    private var outstanding: (nonce: Data, sent: Instant)?
    private var pulse: Data?
    private let decoder: TabVideoStream
    private var monitor: Task<Void, Never>?
    private var revision: UInt64 = 0
    private var receiving = false
    private var closed = false

    static func begin(_ visit: TabWatchVisit, from source: any TabWatchSource,
                      now: @escaping @Sendable () -> Instant = { .now }, date: Date = Date()) async throws -> TabVideoWatch {
        guard let offer = source.claim() else { throw TabLinkError.expired }
        let watch: TabVideoWatch
        do {
            try Task.checkCancellation()
            watch = try TabVideoWatch(visit, offer: offer, source: source, now: now, date: date)
        } catch {
            source.end()
            throw error
        }
        await watch.startMonitor()
        return watch
    }

    private init(_ visit: TabWatchVisit, offer: TabWatchOffer, source: any TabWatchSource,
                 now: @escaping @Sendable () -> Instant, date: Date) throws {
        guard offer.target == visit.target, visit.admits(source.selected) else { throw TabLinkError.unauthorized }
        let target = visit.target
        guard (1...64).contains(offer.view.count), String(data: offer.view, encoding: .utf8) != nil,
              offer.challenge.count == 32, !offer.challenge.allSatisfy({ $0 == 0 }),
              offer.fingerprint.count == 32, !offer.fingerprint.allSatisfy({ $0 == 0 }),
              (1...60_000).contains(offer.expiresInMS) else { throw TabLinkError.invalid }
        try TabWatchWire.checkKey(offer.viewerKey, for: target.peer)
        let start = now()
        let expires = offer.requestedAt + .milliseconds(Int64(offer.expiresInMS))
        guard start >= offer.requestedAt, start < expires else { throw TabLinkError.expired }
        self.visit = visit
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
        if let withdrawal { Task { @MainActor in withdrawal() } }
    }

    private func startMonitor() {
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self else { return }
                await self.revalidate()
            }
        }
    }

    @discardableResult
    func revalidate() async -> Bool {
        do {
            try check()
            return true
        } catch {
            await close()
            return false
        }
    }

    fileprivate func observe(_ display: TabWatchDisplay,
                             _ action: @escaping @MainActor @Sendable () -> Void) async -> Bool {
        guard await revalidate(), latest?.display == display else { return false }
        withdrawal = action
        return true
    }

    /// Resolve at presentation, including after a queued UI update. A display
    /// from a closed visit or superseded picture can never resolve again.
    func pixels(for display: TabWatchDisplay) async -> CGImage? {
        guard await revalidate(), latest?.display == display else { return nil }
        return latest?.pixels
    }

    private func check() throws {
        guard !closed else { throw TabLinkError.expired }
        let observation = media == nil ? nil : source.current()
        let instant = now()
        guard instant >= checkedAt, instant < deadline else { throw TabLinkError.expired }
        if let latest, instant >= latest.display.expiresAt { throw TabLinkError.expired }
        checkedAt = instant
        guard source.selected == target, visit.current() == visit.original else { throw TabLinkError.unauthorized }
        if let media {
            guard observation == media.connection else { throw TabLinkError.unauthorized }
            guard let heartbeat, instant - heartbeat < .seconds(8) else { throw TabLinkError.expired }
        }
    }

    func open(proof: Data, answer: TabWatchAnswer) async throws {
        do {
            try Task.checkCancellation()
            try check()
            guard media == nil, let observed = source.current(), observed.target == target,
                  observed.view == offer.view, observed.offerFingerprint == offer.fingerprint,
                  (1...12_288).contains(answer.payload.count), observed.payloadDigest == digest(answer.payload)
            else { throw TabLinkError.unauthorized }
            let lifetime = try TabWatchWire.check(target, offer: offer, proof: proof, at: timeMS,
                                                  fingerprint: observed.answerFingerprint, answer: answer)
            try check()
            media = try TabWatchMedia(observed, offer: offer, hostKey: answer.hostKey)
            heartbeat = checkedAt
            deadline = offer.requestedAt + lifetime
            try check()
        } catch {
            await close()
            throw error
        }
    }

    /// Permit a single outstanding challenge, including the first one after open.
    func requestPulse() async throws -> Data {
        do {
            try Task.checkCancellation()
            try check()
            guard media != nil, outstanding == nil else { throw TabLinkError.unauthorized }
            let nonce = random32()
            outstanding = (nonce, checkedAt)
            return nonce
        } catch {
            await close()
            throw error
        }
    }

    func acceptPulse(_ signature: Data) async throws {
        do {
            try Task.checkCancellation()
            try check()
            guard let media, let outstanding else { throw TabLinkError.unauthorized }
            try media.check(signature, for: outstanding.nonce)
            try check()
            // Count from our challenge. A delayed reply cannot buy another eight seconds.
            heartbeat = outstanding.sent
            pulse = outstanding.nonce
            self.outstanding = nil
        } catch {
            await close()
            throw error
        }
    }

    /// Pull one picture and verify its metadata before decoding. Never
    /// accept frame bytes or display metadata from the caller of this method.
    func receive() async throws -> TabWatchDisplay {
        guard !receiving else { throw TabLinkError.unavailable }
        receiving = true
        defer { receiving = false }
        do {
            try Task.checkCancellation()
            try check()
            guard let media, let pulse else { throw TabLinkError.unauthorized }
            let picture = try source.take()
            try check()
            guard picture.arrivedAt >= offer.requestedAt, picture.arrivedAt <= checkedAt,
                  checkedAt - picture.arrivedAt < .seconds(3) else { throw TabLinkError.expired }
            let expires = picture.arrivedAt + .seconds(3)
            let accepted = try media.verify(picture, pulse: pulse)
            guard accepted > revision else { throw TabLinkError.invalid }
            try check()
            revision = accepted
            let image = try await decoder.receive(picture.annexB, revision: revision)
            try Task.checkCancellation()
            try check()
            // A renewed pulse on this same connection can overlap decoding.
            // The next picture must use it. Neither pulse can extend this image.
            guard checkedAt < expires else { throw TabLinkError.expired }
            let display = TabWatchDisplay(watchID: watchID, visit: target.visit, origin: target.origin,
                                          expiresAt: expires, owner: self)
            latest = (display, image.pixels)
            return display
        } catch {
            await close()
            throw error
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        latest = nil
        media = nil
        outstanding = nil
        pulse = nil
        monitor?.cancel()
        monitor = nil
        source.end()
        let notify = withdrawal
        withdrawal = nil
        await notify?()
        await decoder.close()
    }
}
#endif
