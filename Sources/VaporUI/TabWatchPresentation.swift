// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(VideoToolbox) && canImport(CryptoKit)
import CoreGraphics
import Foundation
import Observation
import VaporTabLink

/// The panel receives a handle to an authenticated picture, never a buffer
/// from the relay or a screenshot. The protocol allows an offscreen test to
/// suspend resolution between two MainActor updates.
protocol WatchPicture: Sendable {
    var visit: UUID { get }
    var watchID: UUID { get }
    var origin: String { get }
    var expiresAt: ContinuousClock.Instant { get }
    func onWithdrawal(_ action: @escaping @MainActor @Sendable () -> Void) async -> Bool
    func resolve() async -> CGImage?
    func close() async
}

extension TabWatchDisplay: WatchPicture {}

/// A single foreground visit. The owner calls withdraw() on loss of focus,
/// selection or access, even if the same row is about to reappear.
// spec[ref view.browser.embedded] spec[ref session.live.revocation]
@MainActor @Observable
package final class TabWatchPresentation {
    private let visit: UUID
    private let origin: String
    private let watchID: UUID
    private let current: @MainActor () -> Bool
    private var shown: (image: CGImage, expires: ContinuousClock.Instant)?
    package private(set) var ended = false
    @ObservationIgnored private var connection: (any WatchPicture)?
    @ObservationIgnored private var request: UInt64 = 0
    @ObservationIgnored private var timer: Task<Void, Never>?

    package init(visit: UUID, origin: String, watchID: UUID, current: @escaping @MainActor () -> Bool) {
        self.visit = visit
        self.origin = origin
        self.watchID = watchID
        self.current = current
    }

    deinit {
        timer?.cancel()
        if let connection { Task { await connection.close() } }
    }

    package var image: CGImage? {
        guard let shown, !ended, current(), ContinuousClock.now < shown.expires else { return nil }
        return shown.image
    }

    package func present(_ display: TabWatchDisplay) async {
        await accept(display)
    }

    func accept(_ picture: any WatchPicture) async {
        // A late delivery to a replacement panel does not own its connection.
        guard picture.watchID == watchID, picture.visit == visit,
              picture.origin.utf8.elementsEqual(origin.utf8) else { return }
        guard !ended else { await picture.close(); return }
        if connection == nil { connection = picture }
        guard current() else { withdraw(); return }
        guard !Task.isCancelled, .now < picture.expiresAt else { return }
        request &+= 1
        let ticket = request
        guard await picture.onWithdrawal({ [weak self] in self?.retire() }),
              accepts(ticket), let pixels = await picture.resolve(), accepts(ticket),
              .now < picture.expiresAt else { return }
        shown = (pixels, picture.expiresAt)
        scheduleExpiry()
    }

    private func accepts(_ ticket: UInt64) -> Bool {
        guard !ended, ticket == request, !Task.isCancelled else { return false }
        guard current() else { withdraw(); return false }
        return true
    }

    /// The decoder may advance while presentation is delayed. Expire the
    /// displayed picture on its own deadline. Reuse one timer across frames.
    private func scheduleExpiry() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while let deadline = self?.shown?.expires {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard !Task.isCancelled else { return }
                if self?.shown?.expires == deadline { self?.shown = nil }
            }
            self?.timer = nil
        }
    }

    package func withdraw() {
        let prior = connection
        retire()
        if let prior { Task { await prior.close() } }
    }

    private func retire() {
        guard !ended else { return }
        ended = true
        shown = nil
        connection = nil
        timer?.cancel()
        timer = nil
    }
}
#endif
