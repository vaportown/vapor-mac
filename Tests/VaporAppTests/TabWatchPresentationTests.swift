// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(VideoToolbox) && canImport(CryptoKit)
import CoreGraphics
import Foundation
@testable import VaporUI
import XCTest

@MainActor
final class TabWatchPresentationTests: XCTestCase {
    /// No screen, window, capture device or network connection.
    @MainActor private final class Picture: WatchPicture {
        let visit: UUID
        let origin: String
        let watchID: UUID
        let expiresAt: ContinuousClock.Instant
        let pixels: CGImage
        var observed = false
        var resolving = false
        var holdObserver = false
        var holdPixels = false
        var withdrawn: (@MainActor @Sendable () -> Void)?
        var closes = 0

        init(_ selection: Selection, visit: UUID? = nil, watchID: UUID? = nil,
             origin: String = "https://example.test", lifetime: Duration = .seconds(3)) throws {
            self.visit = visit ?? selection.visit
            self.watchID = watchID ?? selection.watchID
            self.origin = origin
            self.expiresAt = .now + lifetime
            let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
                                                 bytesPerRow: 2, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            pixels = try XCTUnwrap(context.makeImage())
        }

        func onWithdrawal(_ action: @escaping @MainActor @Sendable () -> Void) async -> Bool {
            observed = true
            withdrawn = action
            return await waitForWatchCondition { !self.holdObserver }
        }

        func resolve() async -> CGImage? {
            resolving = true
            guard await waitForWatchCondition({ !self.holdPixels }) else { return nil }
            return pixels
        }

        func close() async { closes += 1 }
    }

    @MainActor private final class Selection {
        var current = true
        let visit = UUID()
        let watchID = UUID()
        func open() -> TabWatchPresentation {
            TabWatchPresentation(visit: visit, origin: "https://example.test", watchID: watchID) { self.current }
        }
    }

    // spec[ref view.browser.embedded] spec[ref session.live.revocation]
    func testLosingForegroundOrSelectionClearsPixelsAndRejectsPendingDelivery() async throws {
        for registering in [false, true] {
            let choice = Selection()
            let panel = choice.open()
            let one = try Picture(choice)
            await panel.accept(one)
            XCTAssertTrue(panel.image === one.pixels)
            let two = try Picture(choice)
            two.holdObserver = registering
            two.holdPixels = !registering
            let late = Task { await panel.accept(two) }
            let waiting = await waitForWatchCondition { registering ? two.observed : two.resolving }
            XCTAssertTrue(waiting)
            choice.current = false
            XCTAssertNil(panel.image)
            panel.withdraw()
            panel.withdraw()
            XCTAssertTrue(panel.ended)
            choice.current = true
            two.holdObserver = false
            two.holdPixels = false
            await late.value
            XCTAssertNil(panel.image)
            XCTAssertEqual(two.resolving, !registering)
            let closed = await waitForWatchCondition { one.closes == 1 }
            XCTAssertTrue(closed)
        }
    }

    func testWithdrawalFromTheHostWinsAgainstAQueuedResolution() async throws {
        let choice = Selection()
        let panel = choice.open()
        let one = try Picture(choice)
        await panel.accept(one)
        let two = try Picture(choice)
        two.holdPixels = true
        let late = Task { await panel.accept(two) }
        let waiting = await waitForWatchCondition { two.resolving }
        XCTAssertTrue(waiting)
        try XCTUnwrap(two.withdrawn)()
        XCTAssertNil(panel.image)
        XCTAssertTrue(panel.ended)
        two.holdPixels = false
        await late.value
        XCTAssertNil(panel.image)
        XCTAssertEqual(one.closes, 0)
    }

    func testOlderResolutionCannotReplaceANewerPictureOrAnotherVisit() async throws {
        let choice = Selection()
        let panel = choice.open()
        let one = try Picture(choice)
        one.holdPixels = true
        let late = Task { await panel.accept(one) }
        let waiting = await waitForWatchCondition { one.resolving }
        XCTAssertTrue(waiting)
        let two = try Picture(choice)
        await panel.accept(two)
        one.holdPixels = false
        await late.value
        XCTAssertTrue(panel.image === two.pixels)
        for other in [try Picture(choice, visit: UUID()), try Picture(choice, origin: "https://other.test")] {
            await panel.accept(other)
            XCTAssertFalse(other.observed)
            XCTAssertFalse(other.resolving)
            XCTAssertEqual(other.closes, 0)
            XCTAssertTrue(panel.image === two.pixels)
        }
        panel.withdraw()
    }

    func testAnotherWatchOfTheSameOriginAndVisitCannotDisplayOrReceiveClose() async throws {
        let choice = Selection()
        let panel = choice.open()
        let unrelated = try Picture(choice, watchID: UUID())
        await panel.accept(unrelated)
        XCTAssertNil(panel.image)
        let original = try Picture(choice)
        await panel.accept(original)
        await panel.accept(unrelated)
        XCTAssertTrue(panel.image === original.pixels)
        XCTAssertFalse(unrelated.observed)
        XCTAssertFalse(unrelated.resolving)
        panel.withdraw()
        let closed = await waitForWatchCondition { original.closes == 1 }
        XCTAssertTrue(closed)
        XCTAssertEqual(unrelated.closes, 0)
    }

    func testDelayedPictureExpiresSeparatelyFromTheNewerOne() async throws {
        let choice = Selection()
        let panel = choice.open()
        let one = try Picture(choice, lifetime: .milliseconds(90))
        await panel.accept(one)
        XCTAssertTrue(panel.image === one.pixels)
        let two = try Picture(choice)
        two.holdPixels = true
        let queued = Task { await panel.accept(two) }
        let waiting = await waitForWatchCondition { two.resolving && panel.image == nil }
        XCTAssertTrue(waiting)
        two.holdPixels = false
        await queued.value
        XCTAssertTrue(panel.image === two.pixels)
        let expired = try Picture(choice, lifetime: .zero)
        await panel.accept(expired)
        XCTAssertFalse(expired.observed)
        XCTAssertTrue(panel.image === two.pixels)
        panel.withdraw()
    }

    func testCurrentRowIsCheckedAgainAfterDecodeBeforePublishing() async throws {
        let choice = Selection()
        let panel = choice.open()
        let one = try Picture(choice)
        one.holdPixels = true
        let late = Task { await panel.accept(one) }
        let waiting = await waitForWatchCondition { one.resolving }
        XCTAssertTrue(waiting)
        choice.current = false
        one.holdPixels = false
        await late.value
        choice.current = true
        XCTAssertTrue(panel.ended)
        XCTAssertNil(panel.image)
    }
}

@MainActor private func waitForWatchCondition(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(2)
    while !condition() {
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return true
}
#endif
