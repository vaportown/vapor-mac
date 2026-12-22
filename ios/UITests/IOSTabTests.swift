// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG && targetEnvironment(simulator)
import UIKit
import VaporTabLink
import XCTest

private final class IOSTabStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"])
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"envelope\":".utf8))
        let payload = url.lastPathComponent == "large" ? Data(repeating: 0, count: IOSTabRelay.maxBody) : Data("\"AQ==\"}".utf8)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@available(iOS 26, *)
@MainActor final class IOSTabTests: XCTestCase {
    private let openRecovery = "Vapor couldn’t confirm it’s you. On your Mac, choose Stop sharing if you see it. "
        + "Choose iPhone, then Share tab. On this iPhone, tap Open shared tab."

    func testRelayHandlesChunkedAndOversizedReplies() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [IOSTabStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "https://relay.invalid/test"))
        let data = try await IOSTabRelay.exchange(URLRequest(url: url), in: session)
        XCTAssertEqual(data, Data([1]))
        do {
            _ = try await IOSTabRelay.exchange(URLRequest(url: url.appendingPathComponent("large")), in: session)
            XCTFail("Oversized response was accepted")
        } catch IOSTabError.invalid {}
    }

    func testCanonicalRelayResponsesAreBoundedAndNeverRedirected() throws {
        let url = try XCTUnwrap(URL(string: "https://vapor.town/api/relay/v2/browser-view"))
        func response(_ status: Int, _ cache: String = "no-store") throws -> HTTPURLResponse {
            try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                         headerFields: ["Content-Type": "application/json", "Cache-Control": cache]))
        }
        XCTAssertNoThrow(try IOSTabRelay.validate(response(200)))
        XCTAssertThrowsError(try IOSTabRelay.validate(response(200, "public")))
        for status in [401, 402, 403] {
            XCTAssertThrowsError(try IOSTabRelay.validate(response(status))) { error in
                XCTAssertEqual(error as? IOSTabError, .access)
            }
        }
        for status in [201, 301, 302, 307, 308, 400, 404, 409, 429, 503, 504] {
            XCTAssertThrowsError(try IOSTabRelay.validate(response(status)))
        }
        func body(_ bytes: Data) -> Data { Data("{\"envelope\":\"\(bytes.base64EncodedString())\"}".utf8) }
        let limit = Data(repeating: 255, count: 524_288)
        XCTAssertEqual(try IOSTabRelay.decode(body(limit)), limit)
        for invalid in [Data(), body(Data()), body(limit + Data([0])), Data("{\"envelope\":\"AQ==\",\"envelope\":\"AQ==\"}".utf8),
                        Data("{\"envelope\":\"Ab==\"}".utf8), Data("{\"envelope\":\"+/\"}".utf8)] {
            XCTAssertThrowsError(try IOSTabRelay.decode(invalid))
        }
    }

    func testViewportRejectsLetterboxesAndMapsZoomToTheVisiblePortion() throws {
        let image = CGSize(width: 960, height: 720)
        for bounds in [CGSize(width: 320, height: 620), CGSize(width: 1024, height: 440)] {
            let fit = IOSTabViewport(bounds: bounds, image: image, zoom: 1, pan: .zero)
            let center = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
            XCTAssertNil(fit.point(.zero))
            XCTAssertNil(fit.point(CGPoint(x: fit.rect.maxX, y: fit.rect.midY)))
            let mapped = try XCTUnwrap(fit.point(center))
            XCTAssertEqual(mapped.x, 0.5, accuracy: 1e-12)
            XCTAssertEqual(mapped.y, 0.5, accuracy: 1e-12)
            let zoom = IOSTabViewport(bounds: bounds, image: image, zoom: 4, pan: .zero)
            XCTAssertEqual(zoom.rect.origin, .zero)
            XCTAssertNil(zoom.point(CGPoint(x: -1, y: 100)))
            XCTAssertLessThan(zoom.point(center)?.x ?? 1, 0.5)
        }
    }

    func testZoomStartsAtTheReadingEdgeAndKeepsThePannedPosition() {
        let bounds = CGSize(width: 320, height: 620)
        let image = CGSize(width: 960, height: 720)
        let zoom = IOSTabViewport(bounds: bounds, image: image, zoom: 1.5, pan: .zero)
        XCTAssertEqual(zoom.rect.minX, 0)
        XCTAssertEqual(zoom.rect.midY, bounds.height / 2)
        let pan = zoom.panned(by: CGSize(width: -80, height: 1_000))
        let magnified = IOSTabViewport(bounds: bounds, image: image, zoom: 3, pan: pan)
        XCTAssertEqual(magnified.rect.midX, bounds.width / 2)
        XCTAssertEqual(magnified.rect.minY, 0)
        let last = magnified.panned(by: CGSize(width: -1_000, height: -1_000))
        let edge = IOSTabViewport(bounds: bounds, image: image, zoom: 2, pan: last)
        XCTAssertEqual(edge.rect.maxX, bounds.width)
        XCTAssertEqual(edge.rect.midY, bounds.height / 2)
    }

    func testPollingPaceAndSessionLimitsUseElapsedTime() throws {
        var pacing = IOSTabPacing()
        pacing.started(at: .zero)
        pacing.send(at: .zero)
        XCTAssertGreaterThanOrEqual(pacing.earliest, .milliseconds(200))
        pacing.received(at: .seconds(1), same: true)
        XCTAssertGreaterThanOrEqual(pacing.nextPoll, .milliseconds(1400))
        XCTAssertNoThrow(try pacing.check(.seconds(8)))
        XCTAssertThrowsError(try pacing.check(.seconds(9)))
        pacing.received(at: .seconds(119), same: true)
        XCTAssertThrowsError(try pacing.check(.seconds(120)))
        pacing.lastInput = .seconds(599)
        pacing.received(at: .seconds(599), same: false)
        XCTAssertThrowsError(try pacing.check(.seconds(600)))
    }

    func testForeignAndMalformedCodesNeverPromptOrReplaceTrust() async throws {
        let fixture = try TabFixture()
        let model = IOSTabSession(fixture.actions())
        for code in ["https://calendar.example", "vapor-tab-v1:abcd"] {
            model.scan()
            model.scanned(code)
            await waitUntil { model.phase == .setup }
            XCTAssertFalse(model.linked)
            XCTAssertTrue(fixture.proofs.isEmpty)
        }
        model.scan()
        model.scanned(try fixture.invitation())
        await waitUntil { model.linked }
        model.scan()
        XCTAssertEqual(model.phase, .setup)
        XCTAssertEqual(fixture.proofs, [true])
    }

    // spec[verify view.remote.biometric-presence+2]
    func testDeclinedPairingCanRescanWithoutRestartingSharing() async throws {
        let fixture = try TabFixture()
        let model = IOSTabSession(fixture.actions())
        let code = try fixture.invitation()
        fixture.authenticated = false
        model.scan()
        model.scanned(code)
        await waitUntil { model.phase == .setup }
        XCTAssertEqual(model.message,
                       "Vapor couldn’t confirm it’s you. Scan the pairing code again and use Face ID, Touch ID, or your passcode.")
        XCTAssertFalse(model.linked)
        XCTAssertNil(fixture.pin)
        fixture.authenticated = true
        model.scan()
        model.scanned(code)
        await waitUntil { model.linked }
        XCTAssertNil(model.message)
        XCTAssertEqual(fixture.proofs, [true, true])
        XCTAssertTrue(fixture.commands.isEmpty)
    }

    // spec[verify view.remote.biometric-presence+2]
    func testEnrollmentDoesNotOpenAndDeniedPresenceNeverSendsControl() async throws {
        let (fixture, model) = try await paired()
        XCTAssertEqual(fixture.proofs, [true])
        XCTAssertTrue(fixture.commands.isEmpty)
        fixture.authenticated = false
        model.open()
        await waitUntil { model.phase == .setup }
        XCTAssertEqual(fixture.proofs, [true, false])
        XCTAssertNil(model.image)
        XCTAssertTrue(fixture.commands.isEmpty)
        XCTAssertEqual(model.message, openRecovery)

        // A second challenge cannot reuse the pending offer, even with device confirmation available.
        fixture.authenticated = true
        model.open()
        await waitUntil { model.phase == .setup }
        XCTAssertEqual(fixture.proofs, [true, false])
        XCTAssertNil(model.image)
        XCTAssertTrue(fixture.commands.isEmpty)

        fixture.stopAndShareAgain()
        model.open()
        await waitUntil { model.canInteract }
        XCTAssertNil(model.message)
        XCTAssertEqual(fixture.proofs, [true, false, false])
        XCTAssertEqual(fixture.commands, [.poll])
        model.stop()
        await waitUntil { model.phase == .setup }
        model.forget()
        XCTAssertNil(fixture.pin)
        XCTAssertFalse(model.linked)
    }

    // spec[verify view.remote.biometric-presence+2]
    func testCancelledPromptNeverRestoresAKey() async {
        let attempt = Task { @MainActor in
            let empty = IOSTabKey(representation: Data(), publicKey: Data())
            return try await empty.sign(Data(), pairing: false)
        }
        // The attempt cannot run on the main actor until this method suspends.
        attempt.cancel()
        do {
            _ = try await attempt.value
            XCTFail("A cancelled request signed a statement")
        } catch is CancellationError {
            // The cancelled attempt stopped before reaching the Secure Enclave.
        } catch {
            XCTFail("A cancelled request attempted to restore a key")
        }
    }

    func testBackgroundDuringVerificationDiscardsLateProof() async throws {
        let (fixture, model) = try await paired()
        fixture.beforeSign = { [weak model] in model?.scene(active: false, background: true) }
        model.open()
        await waitUntil { model.phase == .setup }
        model.scene(active: true, background: false)
        XCTAssertNil(model.image)
        XCTAssertEqual(fixture.proofs, [true, false])
        XCTAssertTrue(fixture.commands.isEmpty)
        XCTAssertEqual(model.message, openRecovery)
        fixture.beforeSign = nil
        fixture.stopAndShareAgain()
        model.open()
        await waitUntil { model.canInteract }
        XCTAssertNil(model.message)
        XCTAssertEqual(fixture.proofs, [true, false, false])
        XCTAssertEqual(fixture.commands, [.poll])
        model.stop()
        await waitUntil { model.phase == .setup }
    }

    // spec[verify view.remote.stills-sealed]
    func testChangedRevisionRefusesOldTapAndRequiresExplicitReturn() async throws {
        let (fixture, model) = try await paired()
        model.open()
        await waitUntil { model.image?.revision == 1 && model.canInteract }
        model.tap(.init(x: 0.25, y: 0.6), revision: 1)
        await waitUntil { model.image?.revision == 2 && model.canInteract }
        model.tap(.init(x: 0.8, y: 0.7), revision: 1)
        model.scroll(0.5, revision: 2)
        await waitUntil { model.image?.revision == 3 && model.canInteract }
        XCTAssertEqual(fixture.selectedSlot, 1)
        model.returnToAgent()
        XCTAssertTrue(model.canInteract)
        model.reviewReturn()
        model.tap(.init(x: 0.5, y: 0.5), revision: 3)
        model.scroll(-0.5, revision: 3)
        XCTAssertEqual(model.confirming, 3)
        model.returnToAgent()
        await waitUntil { model.phase == .setup }
        XCTAssertEqual(fixture.commands, [.poll, .tap(x: 0.25, y: 0.6, revision: 1), .scroll(fraction: 0.5, revision: 2),
                                          .returnToAgent(revision: 3)])
        XCTAssertNil(model.image)
    }

    func testDisconnectAfterSendingAnInputNeverReplaysIt() async throws {
        let (fixture, model) = try await paired()
        model.open()
        await waitUntil { model.canInteract }
        fixture.loseNextResponse = true
        model.scroll(0.5, revision: 1)
        await waitUntil { model.phase == .setup }
        XCTAssertEqual(fixture.commands, [.poll, .scroll(fraction: 0.5, revision: 1)])
        XCTAssertNil(model.image)
    }

    func testMissingConfirmationNeverClaimsAReturnSucceeded() async throws {
        let (fixture, model) = try await paired()
        model.open()
        await waitUntil { model.canInteract }
        fixture.loseNextResponse = true
        model.reviewReturn()
        model.returnToAgent()
        await waitUntil { model.phase == .setup }
        XCTAssertEqual(fixture.commands, [.poll, .returnToAgent(revision: 1)])
        XCTAssertEqual(model.message, IOSTabError.returnUnconfirmed.recovery)
        XCTAssertNil(model.image)
    }

    func testRevocationBeforeFirstFrameDoesNotPaint() async throws {
        let (fixture, model) = try await paired()
        fixture.afterRequest = { [weak fixture] _ in fixture?.connected = false }
        model.open()
        await waitUntil { model.phase == .setup }
        XCTAssertNil(model.image)
        XCTAssertEqual(fixture.commands, [.poll])
    }

    func testStaleTapDuringPollNeverReachesAnotherRevision() async throws {
        let (fixture, model) = try await paired(allowSecondPoll: true)
        fixture.afterRequest = { [weak fixture, weak model] command in
            guard let fixture, let model, command == .poll, fixture.commands.count == 2 else { return }
            fixture.changeNextPoll = true
            model.tap(CGPoint(x: 0.5, y: 0.5), revision: 1)
        }
        model.open()
        await waitUntil { model.image?.revision == 2 && model.canInteract }
        XCTAssertNotNil(model.message)
        model.stop()
        XCTAssertNil(model.image)
        await waitUntil { model.phase == .setup }
        XCTAssertEqual(fixture.commands, [.poll, .poll, .stop])
    }

    // spec[verify view.remote.stills-sealed] spec[verify view.remote.input-confined]
    func testLocalStreamUsesTheDisplayedPatchAndRoutesAllActionsThroughTheRelay() async throws {
        let fixture = try TabFixture(streaming: true)
        fixture.patchNextUpdate = true
        let model = IOSTabSession(fixture.actions())
        model.scan()
        model.scanned(try fixture.invitation())
        await waitUntil { model.linked }
        model.open(local: true)
        await waitUntil { model.image?.revision == 2 && model.canInteract }
        XCTAssertTrue(model.localUpdates)
        XCTAssertEqual(fixture.commands.prefix(3), [.startLocal, .localUpdate, .localUpdate])
        XCTAssertEqual(model.image?.pixels.width, 960)
        XCTAssertEqual(model.image?.pixels.height, 720)
        model.tap(CGPoint(x: 0.5, y: 0.5), revision: 1)
        model.tap(CGPoint(x: 0.5, y: 0.5), revision: 2)
        await waitUntil { model.image?.revision == 3 && model.canInteract }
        XCTAssertEqual(fixture.selectedSlot, 0)
        await waitUntil { fixture.commands.contains(.heartbeat) }
        XCTAssertFalse(fixture.commands.contains(.updates))
        XCTAssertTrue(fixture.localRequests.allSatisfy { $0 == .localUpdate })
        XCTAssertFalse(fixture.localRequests.isEmpty)
        XCTAssertEqual(fixture.commands.filter { if case .tap = $0 { return true }; return false }.count, 1)
        model.scene(active: false, background: true)
        XCTAssertNil(model.image)
        XCTAssertFalse(model.localUpdates)
        XCTAssertTrue(fixture.localClosed)
        XCTAssertEqual(fixture.proofs, [true, false])
    }

    func testOlderHostAndUnavailableNetworkKeepTheRelayUsable() async throws {
        for streaming in [false, true] {
            let fixture = try TabFixture(streaming: streaming)
            fixture.localAvailable = false
            let model = IOSTabSession(fixture.actions())
            model.scan()
            model.scanned(try fixture.invitation())
            await waitUntil { model.linked }
            model.open(local: true)
            await waitUntil { model.canInteract }
            XCTAssertFalse(model.localUpdates)
            XCTAssertEqual(fixture.commands.first, streaming ? .startLocal : .poll)
            XCTAssertEqual(fixture.localClosed, streaming)
            model.stop()
            await waitUntil { model.phase == .setup }
            XCTAssertEqual(fixture.commands.last, .stop)
            XCTAssertEqual(fixture.proofs, [true, false])
        }
    }

    func testLocalRefreshWithLostReplyDoesNotRetryOrDeliverQueuedInput() async throws {
        let fixture = try TabFixture(streaming: true)
        let model = IOSTabSession(fixture.actions())
        model.scan()
        model.scanned(try fixture.invitation())
        await waitUntil { model.linked }
        fixture.afterRequest = { [weak model, weak fixture] command in
            if command == .localUpdate, fixture?.localRequests.count == 2 {
                XCTAssertTrue(model?.canInteract == true)
                model?.tap(CGPoint(x: 0.5, y: 0.5), revision: 1)
                fixture?.loseNextResponse = true
            }
        }
        model.open(local: true)
        await waitUntil { model.phase == .setup }
        XCTAssertEqual(fixture.commands, [.startLocal, .localUpdate, .localUpdate])
        XCTAssertTrue(fixture.localClosed)
        XCTAssertNil(model.image)
        XCTAssertEqual(model.message, IOSTabError.interrupted.recovery)
    }

    func testNoPixelsDuringDiscoveryOrAfterBackgrounding() async throws {
        let fixture = try TabFixture(streaming: true)
        let model = IOSTabSession(fixture.actions())
        model.scan()
        model.scanned(try fixture.invitation())
        await waitUntil { model.linked }
        fixture.duringDiscovery = { [weak model] in
            XCTAssertNil(model?.image)
            model?.scene(active: false, background: true)
        }
        model.open(local: true)
        await waitUntil { model.phase == .setup }
        model.scene(active: true, background: false)
        XCTAssertTrue(fixture.localClosed)
        XCTAssertEqual(fixture.commands, [.startLocal])
        XCTAssertNil(model.image)
    }

    func testAClosedLocalConnectionCanSwitchBetweenUpdatesWithoutRepeatingInput() async throws {
        // Keep the link idle between the first frame and the tap. A slow
        // simulator must not insert a heartbeat while the test schedules input.
        let (fixture, model) = try await paired(streaming: true)
        fixture.afterRequest = { [weak fixture] command in
            if case .tap = command { fixture?.localAvailable = false }
        }
        model.open(local: true)
        await waitUntil { model.canInteract || model.phase == .setup }
        guard model.canInteract else {
            return XCTFail("Missing local frame before tap: \(model.phase), \(model.message ?? "no message"), \(fixture.commands)")
        }
        XCTAssertEqual(model.image?.revision, 1)
        XCTAssertTrue(model.localUpdates)
        model.tap(CGPoint(x: 0.5, y: 0.5), revision: 1)
        await waitUntil { model.image?.revision == 2 && model.canInteract }
        XCTAssertEqual(fixture.selectedSlot, 0)
        XCTAssertTrue(fixture.localClosed)
        XCTAssertFalse(model.localUpdates)
        XCTAssertEqual(fixture.commands.last, .updates)
        XCTAssertEqual(fixture.commands.filter { if case .tap = $0 { return true }; return false }.count, 1)
        model.stop()
        await waitUntil { model.phase == .setup }
    }

    func testStopDuringARefreshWinsOverTheArrivingPatch() async throws {
        let fixture = try TabFixture(streaming: true)
        fixture.patchNextUpdate = true
        let model = IOSTabSession(fixture.actions())
        model.scan()
        model.scanned(try fixture.invitation())
        await waitUntil { model.linked }
        fixture.afterRequest = { [weak model, weak fixture] command in
            if command == .localUpdate, fixture?.localRequests.count == 2 {
                model?.stop()
                XCTAssertNil(model?.image)
            }
        }
        model.open(local: true)
        await waitUntil { model.phase == .setup }
        XCTAssertEqual(fixture.commands, [.startLocal, .localUpdate, .localUpdate, .stop])
        XCTAssertTrue(fixture.localClosed)
        XCTAssertNil(model.image)
        XCTAssertEqual(model.message, "Sharing stopped.")
    }

    func testALateHeartbeatLeavesTimeForLocalImagesWithoutPostponingAccessChecks() throws {
        for delay in [Duration.milliseconds(50), .milliseconds(1_100), .seconds(5)] {
            var pacing = IOSTabPacing()
            pacing.started(at: .zero)
            var sent = Duration.zero
            for _ in 0..<3 {
                pacing.send(at: sent)
                let received = sent + delay
                try pacing.check(received)
                pacing.acknowledged(at: received, refresh: false)
                let first = pacing.next(at: received, local: true, incremental: true)
                XCTAssertEqual(first.0, .localUpdate)
                XCTAssertLessThanOrEqual(first.1, received)
                pacing.sendLocal(at: received)
                pacing.received(at: received + .milliseconds(10), same: false, incremental: true)
                let second = pacing.next(at: received + .milliseconds(55), local: true, incremental: true)
                XCTAssertEqual(second.0, .localUpdate)
                sent = max(sent + .seconds(1), received + .milliseconds(300))
                XCTAssertEqual(pacing.next(at: sent, local: true, incremental: true).0, .heartbeat)
            }
        }
    }

    func testSharedTabPreviewOnlyAdvancesBetweenExchanges() async throws {
        let fixture = try TabFixture(streaming: true, previewClock: .init())
        let actions = fixture.actions()
        let start = actions.timestamp
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(actions.now(), .zero)
        XCTAssertEqual(actions.timestamp, start)

        try await actions.sleep(.milliseconds(5))
        XCTAssertEqual(actions.now(), .milliseconds(5))
        XCTAssertEqual(actions.timestamp.timeIntervalSince(start), 0.005, accuracy: 0.00001)
        let normal = try TabFixture(streaming: true).actions()
        XCTAssertNil(normal.previewTimestamp)

        var pacing = IOSTabPacing()
        pacing.started(at: actions.now())
        XCTAssertThrowsError(try pacing.check(actions.now() + .seconds(8)))
    }

    func testLocalPacingBacksOffAndReservesTheRelayHeartbeat() {
        var pacing = IOSTabPacing()
        pacing.started(at: .zero)
        pacing.send(at: .zero)
        pacing.received(at: .milliseconds(50), same: false, incremental: true)
        XCTAssertEqual(pacing.nextPoll, .milliseconds(210))
        pacing.sendLocal(at: .milliseconds(50))
        pacing.received(at: .milliseconds(65), same: false, incremental: true)
        let (command, time) = pacing.next(at: .milliseconds(65), local: true, incremental: true)
        XCTAssertEqual(command, .localUpdate)
        XCTAssertEqual(time, .milliseconds(105))
        pacing.sendLocal(at: time)
        pacing.received(at: .milliseconds(120), same: true, incremental: true)
        let idle = pacing.next(at: .milliseconds(120), local: true, incremental: true)
        XCTAssertGreaterThan(idle.1, .milliseconds(200))
        XCTAssertEqual(pacing.next(at: .seconds(1), local: true, incremental: true).0, .heartbeat)
        XCTAssertEqual(pacing.next(at: .seconds(1), local: false, incremental: false).0, .poll)
    }

    func testBackgroundBlanksTheViewAndDoesNotResume() async throws {
        let (fixture, model) = try await paired()
        model.open()
        await waitUntil { model.canInteract }
        model.scene(active: false, background: true)
        XCTAssertNil(model.image)
        model.scene(active: true, background: false)
        XCTAssertEqual(model.phase, .setup)
        XCTAssertEqual(fixture.proofs, [true, false])
    }

    private func paired(allowSecondPoll: Bool = false, streaming: Bool = false) async throws -> (TabFixture, IOSTabSession) {
        let fixture = try TabFixture(streaming: streaming)
        // Cold fonts and image codecs can outlast the real link's eight-second
        // deadline. Finish that work before either peer starts its clock.
        if streaming { try await fixture.prepareFirstFrame() }
        var actions = fixture.actions()
        // Advance elapsed time per exchange and suspend idle polls until input cancels the wait.
        var now = Duration.zero
        let send = actions.exchange
        actions.exchange = { request in now += .milliseconds(250); return try await send(request) }
        actions.now = { now }
        actions.sleep = { duration in
            if allowSecondPoll && fixture.commands == [.poll] {
                now += duration
                return
            }
            let (stream, end) = AsyncStream<Void>.makeStream()
            defer { end.finish() }
            for await _ in stream { break }
        }
        let model = IOSTabSession(actions)
        model.scan()
        model.scanned(try fixture.invitation())
        await waitUntil { model.linked }
        return (fixture, model)
    }

    private func waitUntil(_ ready: @escaping @MainActor () -> Bool, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(4)
        // Leave room for the detached decoder on a busy simulator.
        while !ready(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready(), "Timed out waiting for the tab condition on line \(line).", line: line)
    }
}

@available(iOS 26, *)
@MainActor final class IOSTabScreenTests: XCTestCase {
    func testOnlyOneLateTabLetterCanSettleInTheSameEditor() {
        var used = false
        var captures = 0
        var reads = 0
        func confirm(_ previous: String?, _ expected: String, observed: String?, fresh: String?,
                     focused: Bool = true, samePage: Bool = true) -> Bool {
            var captured = false
            return confirmLateTabLetter(expected, previous: previous, observed: observed, used: &used,
                                        editing: { focused && (!captured || samePage) },
                                        capture: { captured = true; captures += 1 },
                                        read: { reads += 1; return fresh })
        }

        XCTAssertFalse(confirm(nil, "P", observed: "", fresh: "P"))
        XCTAssertFalse(confirm("Poc", "Pock", observed: "Pox", fresh: "Pock"))
        XCTAssertFalse(confirm("Po", "Pock", observed: "Po", fresh: "Pock"))
        XCTAssertFalse(confirm("Poc", "Pock", observed: "Poc", fresh: "Pock", focused: false))
        XCTAssertFalse(used)
        XCTAssertEqual(captures, 0)
        XCTAssertEqual(reads, 0)

        XCTAssertTrue(confirm("Poc", "Pock", observed: "Poc", fresh: "Pock"))
        XCTAssertFalse(confirm("Pock", "Pocke", observed: "Pock", fresh: "Pocke"))
        XCTAssertEqual(captures, 1)
        XCTAssertEqual(reads, 1)

        for wrong: String? in ["Poc", "Pox", "Pockk", nil] {
            used = false
            XCTAssertFalse(confirm("Poc", "Pock", observed: "Poc", fresh: wrong))
        }
        used = false
        XCTAssertFalse(confirm("Poc", "Pock", observed: "Poc", fresh: "Pock", samePage: false))
    }

    func testLocalSwitchChecksASlowSnapshotWithoutRepeatingTheTap() {
        func observe(_ values: [String?], cost: TimeInterval) -> (on: Bool, reads: Int) {
            var clock: TimeInterval = 0
            var reads = 0
            let on = waitForSheetValue("1", timeout: 5, now: { clock }, pause: { clock += $0 }) {
                clock += cost
                defer { reads += 1 }
                return reads < values.count ? values[reads] : nil
            }
            return (on, reads)
        }
        let slow = observe(["1"], cost: 7)
        XCTAssertTrue(slow.on)
        XCTAssertEqual(slow.reads, 1)
        let changed = observe(["0", nil, "1"], cost: 0.2)
        XCTAssertTrue(changed.on)
        XCTAssertEqual(changed.reads, 3)
        let off = observe(["0", "1"], cost: 7)
        XCTAssertFalse(off.on)
        XCTAssertEqual(off.reads, 1)
        XCTAssertFalse(observe([nil, "unknown"], cost: 1).on)
    }

    func testLocalSwitchCanFinishDuringTheSetupCheckpoint() {
        func confirm(initial: String, after: String?) -> Bool {
            var clock: TimeInterval = 0
            var checkpoints = 0
            var readsAfterSaving = 0
            let on = confirmSheetSwitchOn(now: { clock }, pause: { clock += $0 }, checkpoint: {
                if initial == "0" { XCTAssertEqual(clock, 12) }
                checkpoints += 1
            }) {
                guard checkpoints > 0 else { return initial }
                readsAfterSaving += 1
                return after
            }
            XCTAssertEqual(checkpoints, 1)
            XCTAssertEqual(readsAfterSaving, initial == "0" ? 1 : 0)
            return on
        }
        XCTAssertTrue(confirm(initial: "1", after: nil))
        XCTAssertTrue(confirm(initial: "0", after: "1"))
        XCTAssertFalse(confirm(initial: "0", after: "0"))
        XCTAssertFalse(confirm(initial: "0", after: nil))
    }

    func testLocalSwitchCanSettleLateWithoutBusyPolling() {
        var clock: TimeInterval = 0
        var reads = 0
        var checkpoints = 0
        let on = confirmSheetSwitchOn(now: { clock }, pause: { clock += $0 }, checkpoint: {
            checkpoints += 1
        }) {
            reads += 1
            return clock >= 8 ? "1" : "0"
        }
        XCTAssertTrue(on)
        XCTAssertEqual(checkpoints, 1)
        XCTAssertLessThanOrEqual(reads, 13)
        XCTAssertLessThan(clock, 9)
    }

    func testSlowRotationLeavesTimeBetweenSnapshotsAndStillExpires() throws {
        var clock: TimeInterval = 0
        var poll = SheetTransitionPoll(deadline: 60)
        XCTAssertEqual(try XCTUnwrap(poll.nextDelay(at: clock)), 0.1)
        clock += 0.1
        for _ in 1..<55 {
            if clock >= 50 { break }
            let pause = try XCTUnwrap(poll.nextDelay(at: clock))
            XCTAssertGreaterThan(pause, 0)
            XCTAssertLessThanOrEqual(pause, 1)
            clock += pause
        }
        XCTAssertGreaterThanOrEqual(clock, 50)
        XCTAssertEqual(poll.nextDelay(at: 59.75), 0.25)
        XCTAssertNil(poll.nextDelay(at: 60))
        XCTAssertNil(poll.nextDelay(at: 61))
    }

    func testLocalSwitchNeedsAVisibleFullSizeTarget() throws {
        let bounds = CGRect(x: 30, y: 50, width: 320, height: 600)
        let row = CGRect(x: 46, y: 178, width: 288, height: 44)
        func center(_ frame: CGRect) -> CGVector? {
            sheetControlCenter(frame, in: bounds, confirming: frame)
        }
        let point = try XCTUnwrap(center(row))
        XCTAssertEqual(point.dx, 0.5)
        XCTAssertEqual(point.dy, 0.5)
        let button = CGRect(x: 60, y: 293, width: 137, height: 44)
        XCTAssertEqual(center(button), point)
        XCTAssertNil(sheetControlCenter(button, in: bounds, confirming: button.offsetBy(dx: 1, dy: 0)))
        XCTAssertNil(center(row.insetBy(dx: 0, dy: 1)))
        XCTAssertNil(center(row.offsetBy(dx: 0, dy: -129)))
        XCTAssertNil(center(row.offsetBy(dx: 17, dy: 0)))
        XCTAssertNil(center(row.offsetBy(dx: 180, dy: 0)))
        XCTAssertNil(center(.zero))
        XCTAssertNil(sheetControlCenter(row, in: .null, confirming: row))
        XCTAssertNil(sheetControlCenter(row, in: bounds, confirming: nil))
        XCTAssertNil(sheetControlCenter(row, in: bounds, confirming: row.offsetBy(dx: 0, dy: 1)))
    }

    func testSessionRowNeedsTwoCompleteReadsBeforeTheDeadline() {
        typealias Sample = SettledSessionRow.Sample
        let window = CGRect(x: 0, y: 0, width: 393, height: 852)
        let row = CGRect(x: 16, y: 269, width: 317, height: 87)
        let actions = CGRect(x: 333, y: 269, width: 44, height: 44)
        let ready: Sample = (window, row, actions)
        // Keep the touch in the first 44 points as the status card grows.
        for height: CGFloat in [44, 87, 173] {
            let card = CGRect(origin: row.origin, size: CGSize(width: row.width, height: height))
            var clock = 0.0
            let target = SettledSessionRow.measure(now: { clock }, pause: { clock += $0 }) {
                (window, card, actions)
            }
            guard let offset = target?.titleOffset else { return XCTFail("Missing title for a settled row.") }
            XCTAssertEqual(card.width * offset.dx, 158.5, accuracy: 0.001)
            XCTAssertEqual(card.height * offset.dy, 22, accuracy: 0.001)
        }
        func check(_ samples: [Sample?], line: UInt = #line) {
            var time: TimeInterval = 0
            var reads = 0
            let target = SettledSessionRow.measure(now: { time }, pause: { time += $0 }) {
                defer { reads += 1 }
                return reads < samples.count ? samples[reads] : nil
            }
            XCTAssertEqual(target?.row, row, line: line)
            XCTAssertEqual(reads, samples.count, line: line)
            if reads == 2 { XCTAssertEqual(time, 0.1, line: line) }
        }
        check([ready, ready])
        check([ready, nil, ready, ready])
        check([ready, (window.offsetBy(dx: 1, dy: 0), row, actions), ready, ready])
        check([ready, (window, CGRect(x: 16, y: 269, width: 317, height: 88), actions), ready, ready])
        check([ready, (window, row, CGRect(x: 333, y: 269, width: 45, height: 44)), ready, ready])
        let overlap: Sample = (window, row, actions.offsetBy(dx: -2, dy: 0))
        let shifted: Sample = (window, row, actions.offsetBy(dx: 0, dy: 2))
        check([overlap, overlap, shifted, shifted, ready, ready])
        let clipped: Sample = (CGRect(x: 0, y: 0, width: 375, height: 852), row, actions)
        let small: Sample = (window, row, CGRect(x: 333, y: 269, width: 43, height: 44))
        check([clipped, clipped, small, small, ready, ready])

        func slowReads(_ durations: [TimeInterval], _ samples: [Sample?],
                       expectedReads: Int, line: UInt = #line) -> SettledSessionRow? {
            var time: TimeInterval = 0
            var reads = 0
            let target = SettledSessionRow.measure(now: { time }, pause: { time += $0 }) {
                defer { reads += 1 }
                guard reads < durations.count else { return nil }
                time += durations[reads]
                return samples[reads]
            }
            XCTAssertEqual(reads, expectedReads, line: line)
            return target
        }
        let pair = [ready, ready]
        XCTAssertEqual(slowReads([15.25, 22.5], pair, expectedReads: 2)?.row, row)
        XCTAssertNil(slowReads([30, 30], pair, expectedReads: 2))
        XCTAssertEqual(slowReads([60, 0], pair, expectedReads: 2)?.row, row)
        XCTAssertEqual(slowReads([81.16, 0.5], pair, expectedReads: 2)?.row, row)
        XCTAssertNil(slowReads([90], [ready], expectedReads: 1))
        XCTAssertNil(slowReads([89.95], [ready], expectedReads: 1))
        XCTAssertNil(slowReads([81, 9], pair, expectedReads: 2))
        XCTAssertNil(slowReads([81], [nil], expectedReads: 1))
        XCTAssertNil(slowReads([81], [clipped], expectedReads: 1))
        XCTAssertNil(slowReads([1, 80], [nil, ready], expectedReads: 2))
        XCTAssertNil(slowReads([81, 1], [ready, nil], expectedReads: 2))
        let moved: Sample = (window.offsetBy(dx: 1, dy: 0), row, actions)
        XCTAssertNil(slowReads([81, 1], [ready, moved], expectedReads: 2))
    }

    func testRotationWaitsForTwoCompleteSnapshotsAndTheContent() async throws {
        let portrait = CGRect(x: 0, y: 0, width: 393, height: 852)
        let wide = CGRect(x: 0, y: 0, width: 852, height: 393)
        let moved = wide.offsetBy(dx: 1, dy: 0)
        var clock: TimeInterval = 0
        var changes = 0
        var samples = 0
        var queries = 0
        let sequence: [CGRect?] = [portrait, .zero, .infinite, wide, nil, wide, moved, moved, moved]
        let result = try await settledRotation(
            landscape: true, seconds: 20, change: { changes += 1 },
            now: { clock }, pause: { clock += $0 }, frame: {
                XCTAssertGreaterThan(clock, 0)
                defer { samples += 1 }
                return samples < sequence.count ? sequence[samples] : nil
            }, content: { queries += 1; return queries == 2 }
        )
        XCTAssertTrue(result)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(samples, sequence.count)
        XCTAssertEqual(queries, 2)

        // A delayed snapshot must not trigger a content query past the deadline.
        clock = 0
        samples = 0
        let late = try await settledRotation(
            landscape: false, seconds: 20, change: { changes += 1 },
            now: { clock }, pause: { clock += $0 }, frame: {
                samples += 1
                if samples == 2 { clock += 25 }
                return portrait
            }, content: { XCTFail("Read content after timeout"); return true }
        )
        XCTAssertFalse(late)
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(samples, 2)
    }

    func testRotationSeparatesSystemDeliveryFromAppResponse() async throws {
        let wide = CGRect(x: 0, y: 0, width: 852, height: 393)
        for (delivery, response, accepted) in [(32.3, 0.1, true), (32.3, 20.0, false),
                                              (59.0, 1.0, false), (60.0, 0.0, false)] {
            var clock: TimeInterval = 0
            var changes = 0
            var frames = 0
            var queries = 0
            let ready = try await settledRotation(
                landscape: true, seconds: 20, change: { changes += 1; clock += delivery },
                now: { clock }, pause: { clock += $0 }, frame: {
                    frames += 1
                    return wide
                }, content: {
                    queries += 1
                    clock += response
                    return true
                }
            )
            XCTAssertEqual(ready, accepted)
            XCTAssertEqual(changes, 1)
            XCTAssertEqual(frames, delivery == 60 ? 0 : 2)
            XCTAssertEqual(queries, delivery == 60 ? 0 : 1)
        }
    }

    private func rotate(_ app: XCUIApplication, landscape: Bool, line: UInt = #line) async throws {
        // One loaded simulator took 50 seconds to deliver the change.
        if try await rotateWindow(app.windows.firstMatch, landscape: landscape, seconds: 60) { return }
        XCTFail("The shared tab window did not rotate.", line: line)
    }

    private func slotCenter(_ index: Int, in page: CGRect) -> CGFloat {
        let scale = min(page.width / 960, page.height / 720)
        return page.midY + (TabFixture.slotRect(index).midY - 360) * scale
    }

    // The fixture paints unselected rows pale blue and the selection dark
    // blue. Sample away from the text and allow for JPEG compression.
    private func selectedSlots(in image: CGImage, page: CGRect, screen: CGRect) throws -> [Int] {
        guard image.width > 1, image.height > 1, !page.isEmpty, !screen.isEmpty else {
            XCTFail("Expected a full portrait frame with the shared calendar on screen.")
            return []
        }
        let pixel = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                           bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let rgba = try XCTUnwrap(pixel.data).assumingMemoryBound(to: UInt8.self)
        let x = (page.midX - screen.minX) * CGFloat(image.width) / screen.width
        return try (0..<3).filter { index in
            let center = slotCenter(index, in: page)
            let y = (center - screen.minY) * CGFloat(image.height) / screen.height
            let sample = CGRect(x: floor(x), y: floor(y), width: 1, height: 1)
            pixel.draw(try XCTUnwrap(image.cropping(to: sample)), in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let blue = Int(rgba[2]) - Int(rgba[0])
            XCTAssertGreaterThan(blue, 4, "Missing calendar row at \(index + 9) am in review.")
            return blue > 80
        }
    }

    func testSharedMacTabInPortraitAndLandscape() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "browser-tab"
        // XCTest can abort this method on the first failed UI interaction.
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        app.launch()
        @discardableResult func capture(_ name: String, landscapeLeft: Bool = false, diagnostic: Bool = false) -> Data? {
            guard diagnostic || app.state == .runningForeground else {
                XCTFail("Lost the shared tab before \(name).")
                return nil
            }
            let image: XCTAttachment
            let png: Data
            do {
                // A stalled XCUIScreen can return the same pixels through
                // several different selections. Hold each step for simctl.
                if !diagnostic, let frame = try QuestionFrame.request(name) {
                    guard app.state == .runningForeground else {
                        XCTFail("Lost the shared tab during \(name).")
                        return nil
                    }
                    png = landscapeLeft ? try QuestionFrame.landscapeLeft(frame) : frame
                    image = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                } else {
                    // Keep failure evidence outside the ordered replay.
                    let shot = XCUIScreen.main.screenshot()
                    png = shot.pngRepresentation
                    image = XCTAttachment(screenshot: shot)
                }
            } catch {
                XCTFail("Could not capture \(name). \(error)")
                return nil
            }
            image.name = name
            image.lifetime = .keepAlways
            add(image)
            return png
        }
        let open = app.buttons["ios.browser.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 12))
        capture("Shared tab on Studio")
        let local = app.switches["ios.browser.local"]
        XCTAssertTrue(local.waitForExistence(timeout: 5))
        XCTAssertEqual(local.value as? String, "0")
        guard pressSheetSwitchOn(local, in: app, "Local screen updates") else {
            capture("Shared tab switch unavailable", diagnostic: true)
            return
        }
        guard confirmSheetSwitchOn(
            now: { ProcessInfo.processInfo.systemUptime },
            pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: $0)) },
            checkpoint: { capture("Shared tab local setup") },
            read: { local.value as? String }
        ) else {
            return XCTFail("Local screen updates did not turn on after one touch.")
        }
        // The local network explanation moves Open down after the switch changes.
        tapSheetTarget(open, in: app, "Open shared tab")
        let stop = app.buttons["ios.browser.stop"]
        guard stop.waitForExistence(timeout: 8) else {
            capture("Shared tab missing first frame", diagnostic: true)
            if app.staticTexts[IOSTabError.expired.recovery].exists {
                return XCTFail("The shared tab timed out before the test could find Stop sharing.")
            }
            return XCTFail("The shared tab did not show its stop control within eight seconds of opening.")
        }
        XCTAssertTrue(app.staticTexts["ios.browser.delivery"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["ios.browser.delivery"].label, "Local screen updates")
        capture("Shared tab portrait")
        let review = app.buttons["ios.browser.reviewReturn"]
        let confirm = app.buttons["ios.browser.return"]
        let cancel = app.buttons["Cancel"]
        let page = app.images["ios.browser.page"]
        let scrollHint = app.staticTexts["Swipe to scroll"]
        func reviewAndCancel(_ name: String, expectedSlot: Int? = nil) throws {
            review.tap()
            XCTAssertTrue(confirm.waitForExistence(timeout: 5))
            XCTAssertTrue(scrollHint.waitForNonExistence(timeout: 5))
            XCTAssertFalse(app.buttons["Scroll down"].isEnabled)
            // Sample the exact frame attached to this review.
            let png = try XCTUnwrap(capture("Review handoff portrait " + name))
            let image = try XCTUnwrap(UIImage(data: png)?.cgImage)
            let slots = try selectedSlots(in: image, page: page.frame, screen: app.frame)
            XCTAssertEqual(slots, expectedSlot.map { [$0] } ?? [], "Shared calendar selection at " + name)
            if name == "initial" {
                app.buttons["Zoom in"].tap()
                XCTAssertTrue(app.staticTexts["Drag to pan"].waitForExistence(timeout: 5))
                page.swipeLeft()
                capture("Review handoff panned")
                app.buttons["Zoom out"].tap()
                XCTAssertTrue(confirm.exists)
            }
            cancel.tap()
            XCTAssertTrue(review.waitForExistence(timeout: 5))
            XCTAssertTrue(scrollHint.waitForExistence(timeout: 5))
        }
        try reviewAndCancel("initial")
        for index in [0, 2, 1] {
            let bounds = page.frame
            let y = (slotCenter(index, in: bounds) - bounds.minY) / bounds.height
            page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y)).tap()
            XCTAssertTrue(review.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            try reviewAndCancel("\(index + 9) am", expectedSlot: index)
        }
        app.buttons["Zoom in"].tap()
        XCTAssertTrue(app.staticTexts["Drag to pan"].waitForExistence(timeout: 5))
        capture("Shared tab zoomed")
        app.buttons["Zoom out"].tap()
        // Rotation asks the simulator for the active application. Complete
        // the zoom and wait for the portrait controls before that AX query.
        XCTAssertTrue(scrollHint.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Zoom out"].wait(for: \.isEnabled, toEqual: false, timeout: 5))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        try await rotate(app, landscape: true)
        XCTAssertTrue(stop.waitForExistence(timeout: 8))
        let scrollDown = app.buttons["Scroll down"]
        // After rotation, an element tap can hit Return to agent even
        // after Scroll down has settled. Use its measured window position.
        tapSheetTarget(scrollDown, in: app, "Landscape Scroll down")
        XCTAssertFalse(confirm.exists, "Scrolling should leave the handoff review closed.")
        XCTAssertTrue(review.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        capture("Shared tab landscape", landscapeLeft: true)
        review.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        capture("Review handoff landscape", landscapeLeft: true)
        XCTAssertTrue(confirm.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        try await rotate(app, landscape: false)
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        assertSheetTarget(confirm, "Portrait Return to agent")
        confirm.tap()
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["The agent has the tab."].exists)
        capture("Shared tab returned")
        // Rotation and returning the tab replaced both the canvas and the
        // setup view. Resolve the new button at tap time, once, in portrait.
        let reopen = app.buttons["ios.browser.open"]
        guard assertSheetTarget(reopen, "Reopen shared tab") != nil else { return }
        reopen.tap()
        guard stop.waitForExistence(timeout: 8) else {
            capture("Shared tab failed to reopen", diagnostic: true)
            return XCTFail("Opening the returned tab did not restore Stop sharing.")
        }
        XCTAssertTrue(app.staticTexts["ios.browser.delivery"].wait(for: \.label, toEqual: "Local screen updates", timeout: 5))
        stop.tap()
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Sharing stopped."].exists)
        capture("Shared tab stopped")
        let forget = app.buttons["Forget browser pairing"]
        // The request and the confirmation share a label, but belong to
        // different layouts inside the scroll view. Never replay either tap.
        func requestForget() {
            XCTAssertTrue(open.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertFalse(cancel.exists)
            tapSheetTarget(forget, in: app, "Request pairing removal")
            XCTAssertTrue(cancel.waitForExistence(timeout: 5))
            XCTAssertTrue(open.waitForNonExistence(timeout: 5))
        }
        requestForget()
        tapSheetTarget(cancel, in: app, "Keep pairing")
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        requestForget()
        tapSheetTarget(forget, in: app, "Confirm pairing removal")
        XCTAssertTrue(app.buttons["ios.browser.scan"].waitForExistence(timeout: 5))
        XCTAssertFalse(open.exists)
    }
}
#endif
