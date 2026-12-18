// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit) && canImport(VideoToolbox)
import Foundation
import XCTest
import os
@testable import VaporTabLink

// spec[ref view.browser.embedded]
extension TabVideoTests {
    func testDisplayIdentifiesTheOriginalWatchEvenInsideOneVisit() async throws {
        let visit = UUID()
        let first = try TabWatchFixture(visit: visit)
        let second = try TabWatchFixture(visit: visit)
        let one = try await first.opened()
        let two = try await second.opened()
        try first.queue(key, revision: 1)
        try second.queue(key, revision: 1)
        let a = try await one.receive()
        let b = try await two.receive()
        XCTAssertEqual(a.visit, b.visit)
        XCTAssertEqual(a.origin, b.origin)
        XCTAssertEqual(a.watchID, one.watchID)
        XCTAssertEqual(b.watchID, two.watchID)
        XCTAssertNotEqual(a.watchID, b.watchID)
        await a.close()
        let active = await b.resolve()
        XCTAssertNotNil(active)
        await b.close()
    }

    func testWatchDisplayKeepsItsOriginalExpiryAcrossQueueingAndReplacement() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.opened()
        let start = source.state.withLock { $0.now }
        try source.queue(key, revision: 1)
        source.state.withLock { $0.now += .milliseconds(750) }
        let first = try await watch.receive()
        XCTAssertEqual(first.expiresAt, start + .seconds(3))
        try source.queue(delta, revision: 2)
        let second = try await watch.receive()
        XCTAssertEqual(second.expiresAt, start + .milliseconds(3_750))
        source.state.withLock { $0.now = first.expiresAt }
        let active = await second.resolve()
        XCTAssertNotNil(active)
        XCTAssertEqual(first.expiresAt, start + .seconds(3))
        await second.close()
    }

    func testWatchDisplayRejectsLateObserversAndWithdrawsExactlyOnce() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.opened()
        try source.queue(key, revision: 1)
        let first = try await watch.receive()
        try source.queue(delta, revision: 2)
        let next = try await watch.receive()
        XCTAssertNotEqual(first.id, next.id)
        XCTAssertEqual(first.watchID, next.watchID)
        XCTAssertEqual(next.visit, source.original.visit)
        let events = OSAllocatedUnfairLock<[UUID]>(initialState: [])
        let accepted = await next.onWithdrawal { events.withLock { $0.append(next.id) } }
        XCTAssertTrue(accepted)
        let stale = await first.onWithdrawal { events.withLock { $0.append(first.id) } }
        XCTAssertFalse(stale)
        let previous = await first.resolve()
        XCTAssertNil(previous)
        let live = await next.resolve()
        XCTAssertGreaterThan(try intensity(XCTUnwrap(live)), 200)
        source.state.withLock { $0.selected = nil }
        let withdrawn = await next.resolve()
        XCTAssertNil(withdrawn)
        let restored = await next.onWithdrawal { XCTFail("Registration after withdrawal") }
        XCTAssertFalse(restored)
        await next.close()
        XCTAssertEqual(events.withLock { $0 }, [next.id])
        XCTAssertEqual(source.state.withLock { $0.closes }, 1)
    }

    func testWatchDisplayCannotKeepTheVisitOrAnImageAlive() async throws {
        let source = try TabWatchFixture()
        var watch: TabVideoWatch? = try await source.opened()
        try source.queue(key, revision: 1)
        let handle = try await watch?.receive()
        let display = try XCTUnwrap(handle)
        let closed = OSAllocatedUnfairLock(initialState: false)
        let accepted = await display.onWithdrawal { closed.withLock { $0 = true } }
        XCTAssertTrue(accepted)
        watch = nil
        let until = ContinuousClock.now + .seconds(2)
        while !closed.withLock({ $0 }), ContinuousClock.now < until {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(closed.withLock { $0 })
        let image = await display.resolve()
        XCTAssertNil(image)
        XCTAssertEqual(source.state.withLock { $0.closes }, 1)
    }
}
#endif
