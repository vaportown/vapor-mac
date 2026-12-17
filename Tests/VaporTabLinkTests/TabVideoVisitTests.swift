// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit) && canImport(VideoToolbox)
import Foundation
import XCTest
@testable import VaporTabLink

private extension TabWatchFixture {
    func selection(owner: String = "sample", hostID: String = "studio", account: UUID? = nil,
                   visit: UUID? = nil, peer: TabPeer? = nil, task: String = "task7", session: String = "s7",
                   createdAt: UInt64 = 42, tab: String = "t7", request: String = TabWatchFixture.request)
    throws -> TabWatchVisit.Selection {
        try TabWatchVisit.Selection(accountVisit: account ?? original.accountVisit, visit: visit ?? original.visit,
                                    peer: peer ?? original.peer, owner: owner, host: hostID,
                                    session: session, task: task, createdAt: createdAt, tab: tab, request: request)
    }

    func page(document: String = "doc7", profile: String = "café", task: String = "task7") throws -> TabWatchTarget {
        try TabWatchTarget(peer: target.peer, visit: target.visit, session: "s7", tab: "t7",
                           handoff: Self.handoff, page: TabWatchPage(task: task, document: document, profile: profile),
                           origin: target.origin)
    }

    func opened() async throws -> TabVideoWatch {
        let watch = try await begin()
        try await watch.open(proof: proof(watch), answer: answer())
        return watch
    }
}

// spec[ref view.browser.pin]
// spec[ref view.browser.embedded]
extension TabVideoTests {
    func testWatchDoesNotHandAnInteractiveTabImageToThePanel() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.opened()
        try source.queue(key, revision: 1)
        let display = try await watch.receive()
        let picture: Any = display
        XCTAssertFalse(picture is TabImage)
        XCTAssertEqual(display.visit, source.original.visit)
        let first = await watch.pixels(for: display)
        XCTAssertLessThan(try intensity(XCTUnwrap(first)), 30)
        try source.queue(delta, revision: 2)
        let second = try await watch.receive()
        let superseded = await watch.pixels(for: display)
        XCTAssertNil(superseded)
        let last = await watch.pixels(for: second)
        XCTAssertGreaterThan(try intensity(XCTUnwrap(last)), 225)
        await watch.close()
        let withdrawn = await watch.pixels(for: second)
        XCTAssertNil(withdrawn)
    }

    func testWatchRejectsAnotherAccountHostPinOrRequestBeforePresence() async throws {
        let pair = try TabWatchFixture()
        XCTAssertThrowsError(try pair.selection(owner: "other"))
        XCTAssertThrowsError(try pair.selection(hostID: "other"))
        XCTAssertThrowsError(try pair.page(document: ""))
        XCTAssertThrowsError(try pair.page(profile: "sample\n"))
        for change in 0..<6 {
            let source = try TabWatchFixture(handoff: change == 0 ? TabWatchFixture.handoff.lowercased() :
                                                TabWatchFixture.handoff)
            let selection: TabWatchVisit.Selection
            switch change {
            case 1: selection = try source.selection(peer: pair.original.peer)
            case 2: selection = try source.selection(request: "188d922a1d1c879be9a98c0b8570421138b4dbc6d146d67f6ce71f0c17607642")
            case 3: selection = try source.selection(task: "task8")
            case 4: selection = try source.selection(tab: "t8")
            case 5: selection = try source.selection(session: "s8")
            default: selection = source.original
            }
            source.state.withLock { $0.live = selection }
            do {
                _ = try await source.begin(selection)
                XCTFail("Mismatched selection reached presence")
            } catch TabLinkError.unauthorized {}
            XCTAssertNil(source.state.withLock { $0.offer })
            XCTAssertEqual(source.state.withLock { $0.closes }, 1)
        }
    }

    func testWatchDoesNotMoveAChallengeToANewDocument() async throws {
        let source = try TabWatchFixture()
        let stale = try source.page(document: "doc6")
        let offer = source.offer
        source.state.withLock {
            $0.offer = TabWatchOffer(target: stale, view: offer.view, challenge: offer.challenge,
                                     fingerprint: offer.fingerprint, viewerKey: offer.viewerKey,
                                     requestedAt: offer.requestedAt, expiresInMS: offer.expiresInMS)
        }
        do {
            _ = try await source.begin()
            XCTFail("A replacement document inherited an offer")
        } catch TabLinkError.unauthorized {}
        XCTAssertNil(source.state.withLock { $0.offer })
        XCTAssertNil(source.selected)
    }

    func testWatchDropsPendingDisplayAfterSameOriginPageReplacement() async throws {
        for change in 0..<3 {
            let source = try TabWatchFixture()
            let watch = try await source.opened()
            try source.queue(key, revision: 1)
            let display = try await watch.receive()
            let changed = try source.page(document: change == 0 ? "doc8" : "doc7",
                                          profile: change == 1 ? "cafe\u{301}" : "café",
                                          task: change == 2 ? "task8" : "task7")
            XCTAssertNotEqual(changed, source.target)
            XCTAssertEqual(changed.origin, display.origin)
            source.state.withLock { $0.selected = changed }
            let pixels = await watch.pixels(for: display)
            XCTAssertNil(pixels)
            XCTAssertEqual(source.state.withLock { $0.closes }, 1)
        }
    }

    func testWatchRejectsAStalePictureWithTheSameConnectionAndOrigin() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.opened()
        let active = try XCTUnwrap(source.current()?.0)
        let stale = TabWatchConnection(id: active.id, target: try source.page(document: "doc6"),
                                       view: active.view, offerFingerprint: active.offerFingerprint,
                                       answerFingerprint: active.answerFingerprint, payloadDigest: active.payloadDigest)
        try source.queue(key, revision: 1, on: stale)
        do {
            _ = try await watch.receive()
            XCTFail("A stale picture reached the new document")
        } catch TabLinkError.unauthorized {}
        XCTAssertEqual(source.state.withLock { $0.reads }, 1)
        XCTAssertNil(source.current())
    }

    func testWatchChecksTheLocalSelectionAfterPresenceBeforeOpening() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.begin()
        let proof = try source.proof(watch)
        let answer = try source.answer()
        source.state.withLock { $0.live = nil }
        do {
            try await watch.open(proof: proof, answer: answer)
            XCTFail("A reply to a withdrawn request opened a view")
        } catch TabLinkError.unauthorized, TabLinkError.expired {}
        source.state.withLock { $0.live = source.original }
        let restored = await watch.revalidate()
        XCTAssertFalse(restored)
        XCTAssertEqual(source.state.withLock { $0.reads }, 0)
        XCTAssertNil(source.current())
    }

    func testWatchRevalidatesOneOriginalSelectionAndCannotResumeAfterItsLoss() async throws {
        for change in 0..<7 {
            let source = try TabWatchFixture()
            let watch = try await source.opened()
            try source.queue(key, revision: 1)
            let display = try await watch.receive()
            let refreshed = try source.selection()
            source.state.withLock { $0.live = refreshed }
            let valid = await watch.revalidate()
            XCTAssertTrue(valid)
            let next: TabWatchVisit.Selection?
            switch change {
            case 0: next = try source.selection(account: UUID())
            case 1: next = try source.selection(visit: UUID())
            case 2: next = try source.selection(createdAt: 43)
            case 3: next = try source.selection(session: "s8")
            case 4: next = try source.selection(request: String(repeating: "0", count: 64))
            case 5: next = try source.selection(tab: "t8")
            default: next = nil
            }
            source.state.withLock { $0.live = next }
            let retained = await watch.revalidate()
            XCTAssertFalse(retained)
            source.state.withLock { $0.live = refreshed }
            let pixels = await watch.pixels(for: display)
            XCTAssertNil(pixels)
            XCTAssertNil(source.current())
            XCTAssertEqual(source.state.withLock { $0.closes }, 1)
        }
    }

    func testWatchRejectsAnInFlightPictureAfterLocalDeselection() async throws {
        let source = try TabWatchFixture()
        let watch = try await source.opened()
        try source.queue(key, revision: 1)
        let display = try await watch.receive()
        try source.queue(delta, revision: 2)
        source.state.withLock { $0.deselectOnTake = true }
        do {
            _ = try await watch.receive()
            XCTFail("The row disappeared during decode")
        } catch TabLinkError.unauthorized {}
        let pixels = await watch.pixels(for: display)
        XCTAssertNil(pixels)
        XCTAssertEqual(source.state.withLock { $0.reads }, 2)
        XCTAssertEqual(source.state.withLock { $0.closes }, 1)
    }
}
#endif
