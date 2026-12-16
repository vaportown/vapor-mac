// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG && targetEnvironment(simulator)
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

    private func paired(allowSecondPoll: Bool = false) async throws -> (TabFixture, IOSTabSession) {
        let fixture = try TabFixture()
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
        while !ready(), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(ready(), line: line)
    }
}

@available(iOS 26, *)
@MainActor final class IOSTabScreenTests: XCTestCase {
    func testSharedMacTabInPortraitAndLandscape() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "browser-tab"
        app.launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        func capture(_ name: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        let open = app.buttons["ios.browser.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 12))
        capture("Shared tab on Studio")
        open.tap()
        let stop = app.buttons["ios.browser.stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 8))
        capture("Shared tab portrait")
        let review = app.buttons["ios.browser.reviewReturn"]
        let confirm = app.buttons["ios.browser.return"]
        let cancel = app.buttons["Cancel"]
        let page = app.images["ios.browser.page"]
        let scrollHint = app.staticTexts["Swipe to scroll"]
        func reviewAndCancel(_ name: String) {
            review.tap()
            XCTAssertTrue(confirm.waitForExistence(timeout: 5))
            XCTAssertTrue(scrollHint.waitForNonExistence(timeout: 5))
            XCTAssertFalse(app.buttons["Scroll down"].isEnabled)
            capture("Review handoff portrait " + name)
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
        reviewAndCancel("initial")
        let bounds = page.frame.size
        let scale = min(bounds.width / 960, bounds.height / 720)
        for index in [0, 2, 1] {
            let slot = TabFixture.slotRect(index)
            let y = 0.5 + (slot.midY - 360) * scale / bounds.height
            page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y)).tap()
            XCTAssertTrue(review.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            capture("Shared tab selected \(index + 9) am")
            reviewAndCancel("\(index + 9) am")
        }
        app.buttons["Zoom in"].tap()
        capture("Shared tab zoomed")
        app.buttons["Zoom out"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(stop.waitForExistence(timeout: 8))
        app.buttons["Scroll down"].tap()
        XCTAssertTrue(review.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        capture("Shared tab landscape")
        review.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        capture("Review handoff landscape")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["The agent has the tab."].exists)
        capture("Shared tab returned")
        open.tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 8))
        stop.tap()
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Sharing stopped."].exists)
        capture("Shared tab stopped")
        let forget = app.buttons["Forget browser pairing"]
        forget.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        forget.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        forget.tap()
        XCTAssertTrue(app.buttons["ios.browser.scan"].waitForExistence(timeout: 5))
        XCTAssertFalse(open.exists)
    }
}
#endif
