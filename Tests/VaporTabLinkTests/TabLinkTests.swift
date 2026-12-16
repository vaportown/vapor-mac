// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit)
import CryptoKit
import Foundation
import ImageIO
import XCTest
@testable import VaporTabLink

/// Only synthetic keys and pixels. Hardware presence and pin persistence
/// live in the apps, outside the signing closures exercised here.
@available(macOS 26, *)
@MainActor private final class Devices {
    var now = Date(timeIntervalSince1970: 1_900_000_000)
    let context: TabContext
    let target = UUID()
    let mac = P256.Signing.PrivateKey()
    let phone = P256.Signing.PrivateKey()
    var host: TabHost
    var viewer: TabViewer

    init() throws {
        context = try TabContext(ownerID: "owner", hostID: "desk", hostDeviceID: "mac", deviceID: "phone")
        let signingKey = mac
        host = try TabHost(hostPublicKey: signingKey.publicKey.x963Representation, peer: nil) {
            try signingKey.signature(for: $0).derRepresentation
        }
        viewer = try TabViewer(hostID: context.hostID, hostPublicKey: mac.publicKey.x963Representation,
                               viewerPublicKey: phone.publicKey.x963Representation)
    }

    func enrollment() throws -> (TabPairing, Data) {
        let qr = try host.beginPairing(now: now)
        let pairing = try TabPairing(qr: qr, hostID: context.hostID,
                                     viewerPublicKey: phone.publicKey.x963Representation, now: now)
        let signature = try phone.signature(for: pairing.statement).derRepresentation
        let request = try pairing.request(signature: signature)
        let decoded = try XCTUnwrap(Data(base64Encoded: String(qr.dropFirst("vapor-tab-v1:".count))))
        XCTAssertNil(request.range(of: decoded.suffix(32)))
        return (pairing, request)
    }

    func pair() throws {
        let (pairing, request) = try enrollment()
        guard case let .paired(peer, reply) = try host.receive(request, context: context, offered: nil, now: now)
        else { throw TabLinkError.invalid }
        XCTAssertEqual(peer.context, context)
        XCTAssertEqual(peer.viewerPublicKey, phone.publicKey.x963Representation)
        let ack = try pairing.accept(reply, now: now)
        XCTAssertEqual(ack, mac.publicKey.x963Representation)
        XCTAssertNil(host.activeHandoff)
        let saved = try JSONDecoder().decode(TabPeer.self, from: JSONEncoder().encode(peer))
        XCTAssertEqual(peer, saved)
        host = try TabHost(hostPublicKey: ack, peer: saved) { [mac] in
            try mac.signature(for: $0).derRepresentation
        }
        viewer = try TabViewer(hostID: context.hostID, hostPublicKey: ack,
                               viewerPublicKey: phone.publicKey.x963Representation)
    }

    func reply(to request: Data) throws -> Data {
        guard case let .reply(answer) = try host.receive(request, context: context, offered: target, now: now)
        else { throw TabLinkError.invalid }
        return answer
    }

    func openRequest() throws -> Data {
        let challenge = try reply(to: viewer.challenge())
        XCTAssertNil(challenge.range(of: withUnsafeBytes(of: target.uuid) { Data($0) }))
        let proof = try viewer.prepare(challenge, now: now)
        let signature = try phone.signature(for: proof).derRepresentation
        return try viewer.open(signature: signature, now: now)
    }

    func connect() throws {
        try pair()
        let answer = try reply(to: openRequest())
        try viewer.accept(answer, now: now)
        XCTAssertEqual(host.activeHandoff, target)
    }

    @discardableResult func exchange(_ command: TabCommand, _ reply: TabReply) throws -> Data {
        let request = try viewer.request(command, now: now)
        let action = try host.receive(request, context: context, offered: target, now: now)
        XCTAssertEqual(action, .command(target, command))
        let response = try host.respond(reply, now: now)
        if case let .frame(frame) = reply {
            XCTAssertNil(response.range(of: frame.jpeg))
            XCTAssertNil(response.range(of: Data(frame.origin.utf8)))
        }
        XCTAssertEqual(try viewer.receive(response, now: now), reply)
        return request
    }

    func sample(revision: UInt64 = 1, origin: String = "https://example.org") throws -> TabFrame {
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 8, height: 16, bitsPerComponent: 8, bytesPerRow: 32,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let pixels = try XCTUnwrap(bitmap.makeImage())
        let encoded = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(encoded, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, pixels, nil)
        guard CGImageDestinationFinalize(writer) else { throw TabLinkError.invalid }
        return try TabFrame(jpeg: encoded as Data, width: 8, height: 16, origin: origin, revision: revision)
    }
}

private func requireXWing() throws {
    if #unavailable(macOS 26) { throw XCTSkip("X-Wing requires macOS 26 or later.") }
}

@available(macOS 26, *)
@MainActor final class TabLinkTests: XCTestCase {
    override func setUpWithError() throws { try requireXWing() }

    // spec[verify view.remote.stills-sealed]
    func testPairOpenControlAndReturn() throws {
        let d = try Devices()
        try d.connect()
        let poll = try d.exchange(.poll, .frame(d.sample()))
        let tap = try d.exchange(.tap(x: 0.25, y: 0.5, revision: 1), .frame(d.sample(revision: 2)))
        let scroll = try d.exchange(.scroll(fraction: -0.5, revision: 2), .unchanged)
        let done = try d.exchange(.returnToAgent(revision: 2), .ended)
        XCTAssertTrue([tap, scroll, done].allSatisfy { $0.count == poll.count && $0 != poll })
        XCTAssertNil(d.host.activeHandoff)
        XCTAssertThrowsError(try d.viewer.request(.poll, now: d.now))
        XCTAssertThrowsError(try d.host.receive(done, context: d.context, offered: d.target, now: d.now))
    }

    // spec[verify view.remote.biometric-presence+2]
    func testSessionShortcutVerifiesOnlyTheOfferedRequestBeforePresence() throws {
        let other = try Devices()
        try other.pair()
        let wrong = try other.reply(to: other.viewer.challenge())
        XCTAssertThrowsError(try other.viewer.prepare(wrong, now: other.now,
                                                        expectedRequest: String(repeating: "0", count: 64)))
        XCTAssertThrowsError(try other.viewer.prepare(wrong, now: other.now))
        XCTAssertNil(other.host.activeHandoff)

        let same = try Devices()
        try same.pair()
        let offer = try same.reply(to: same.viewer.challenge())
        let key = Data(("vapor.browser.request.v1:" + same.target.uuidString).utf8)
        let match = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        let proof = try same.viewer.prepare(offer, now: same.now, expectedRequest: match)
        let signed = try same.phone.signature(for: proof).derRepresentation
        let open = try same.viewer.open(signature: signed, now: same.now)
        try same.viewer.accept(same.reply(to: open), now: same.now)
        XCTAssertEqual(same.host.activeHandoff, same.target)
    }

    // spec[verify view.remote.biometric-presence+2]
    func testInterruptedOpeningConsumesTheChallenge() throws {
        let d = try Devices()
        try d.pair()
        let open = try d.openRequest()
        d.host.stop()
        XCTAssertThrowsError(try d.reply(to: open))
        XCTAssertNil(d.host.activeHandoff)
        XCTAssertNotNil(d.host.peer)
    }

    func testDenyReplayedInputAndCloseOnInvalidTap() throws {
        let d = try Devices()
        try d.connect()
        let poll = try d.exchange(.poll, .frame(d.sample()))
        XCTAssertThrowsError(try d.host.receive(poll, context: d.context, offered: d.target, now: d.now))
        XCTAssertNil(d.host.activeHandoff)
        XCTAssertThrowsError(try d.viewer.request(.tap(x: 1, y: 0.1, revision: 1), now: d.now))
        XCTAssertThrowsError(try d.viewer.request(.poll, now: d.now))
    }

    func testPeerReplacementRequiresForgetAndAnotherCode() throws {
        let d = try Devices()
        let (pairing, request) = try d.enrollment()
        guard case let .paired(saved, answer) = try d.host.receive(request, context: d.context, offered: nil, now: d.now)
        else { return XCTFail("No pairing reply") }
        XCTAssertThrowsError(try d.host.beginPairing(now: d.now))
        XCTAssertThrowsError(try d.host.receive(request, context: d.context, offered: nil, now: d.now))
        XCTAssertEqual(d.host.peer, saved)
        XCTAssertThrowsError(try pairing.accept(answer.dropLast(), now: d.now))
        XCTAssertThrowsError(try pairing.accept(answer, now: d.now))
        d.host.forget()
        XCTAssertNil(d.host.peer)
        _ = try d.host.beginPairing(now: d.now)
        XCTAssertThrowsError(try d.host.receive(request, context: d.context, offered: nil, now: d.now))
        XCTAssertNil(d.host.peer)
    }

    func testEnrollmentBindsExactHostAndBothKeys() throws {
        let d = try Devices()
        let qr = try d.host.beginPairing(now: d.now)
        let key = d.phone.publicKey.x963Representation
        for invalid in ["", "vapor-tab-v1:", qr + "=", String(qr.dropLast()), String(repeating: "b", count: 257)] {
            XCTAssertThrowsError(try TabPairing(qr: invalid, hostID: "desk", viewerPublicKey: key, now: d.now))
        }
        XCTAssertThrowsError(try TabPairing(qr: qr, hostID: "desk", viewerPublicKey: key,
                                            now: d.now.addingTimeInterval(120)))
        XCTAssertThrowsError(try TabPairing(qr: qr, hostID: "desk", viewerPublicKey: Data(repeating: 4, count: 65), now: d.now))
        let other = try TabPairing(qr: qr, hostID: "Desk", viewerPublicKey: key, now: d.now)
        let request = try other.request(signature: d.phone.signature(for: other.statement).derRepresentation)
        XCTAssertThrowsError(try d.host.receive(request, context: d.context, offered: nil, now: d.now))
        XCTAssertNil(d.host.peer)

        let (pending, badKeyRequest) = try d.enrollment()
        let replacement = P256.Signing.PrivateKey()
        var mismatched = badKeyRequest
        mismatched.replaceSubrange(2..<67, with: replacement.publicKey.x963Representation)
        XCTAssertThrowsError(try d.host.receive(mismatched, context: d.context, offered: nil, now: d.now))
        XCTAssertThrowsError(try pending.accept(Data(), now: d.now))
        XCTAssertNil(d.host.peer)
    }

    func testContextIsByteBoundAcrossEveryRequest() throws {
        let composed = try TabContext(ownerID: "a", hostID: "caf\u{00E9}", hostDeviceID: "h", deviceID: "v")
        let split = try TabContext(ownerID: "a", hostID: "cafe\u{0301}", hostDeviceID: "h", deviceID: "v")
        XCTAssertNotEqual(composed, split)
        XCTAssertThrowsError(try TabContext(ownerID: "", hostID: "desk", hostDeviceID: "h", deviceID: "v"))
        XCTAssertThrowsError(try TabContext(ownerID: "a", hostID: "desk\n", hostDeviceID: "h", deviceID: "v"))
        XCTAssertThrowsError(try TabContext(ownerID: "a", hostID: "desk", hostDeviceID: "h", deviceID: "h"))
        XCTAssertThrowsError(try TabContext(ownerID: "a", hostID: "desk", hostDeviceID: "h", deviceID: "私"))
        for (owner, host, mac, phone) in [("other", "desk", "mac", "phone"), ("owner", "Desk", "mac", "phone"),
                                            ("owner", "desk", "other", "phone"), ("owner", "desk", "mac", "other")] {
            let d = try Devices()
            try d.connect()
            let other = try TabContext(ownerID: owner, hostID: host, hostDeviceID: mac, deviceID: phone)
            let poll = try d.viewer.request(.poll, now: d.now)
            XCTAssertThrowsError(try d.host.receive(poll, context: other, offered: d.target, now: d.now))
            XCTAssertNil(d.host.activeHandoff)
        }
    }

    func testStaleOrSubstitutedHandoffCannotOpen() throws {
        let d = try Devices()
        try d.pair()
        let request = try d.openRequest()
        XCTAssertThrowsError(try d.host.receive(request, context: d.context, offered: UUID(), now: d.now))
        XCTAssertNil(d.host.activeHandoff)
        XCTAssertThrowsError(try d.reply(to: request))

        let late = try Devices()
        try late.pair()
        let open = try late.openRequest()
        late.now.addTimeInterval(60)
        XCTAssertThrowsError(try late.reply(to: open))
        XCTAssertNil(late.host.activeHandoff)
    }

    func testPresenceCannotBeReusedForAnotherOpen() throws {
        let d = try Devices()
        try d.pair()
        let open = try d.openRequest()
        let first = try d.reply(to: open)
        d.host.stop()
        let second = try TabViewer(hostID: d.context.hostID, hostPublicKey: d.mac.publicKey.x963Representation,
                                   viewerPublicKey: d.phone.publicKey.x963Representation)
        let challenge = try d.reply(to: second.challenge())
        let statement = try second.prepare(challenge, now: d.now)
        let signed = try d.phone.signature(for: statement).derRepresentation
        let secondOpen = try second.open(signature: signed, now: d.now)
        XCTAssertThrowsError(try second.accept(first, now: d.now))
        XCTAssertThrowsError(try d.reply(to: open))
        XCTAssertThrowsError(try d.reply(to: secondOpen))
        XCTAssertNil(d.host.activeHandoff)
    }

    func testHostSignatureRequiredBeforePresenceAndAfterOpen() throws {
        let d = try Devices()
        try d.pair()
        var response = try d.reply(to: d.viewer.challenge())
        response[5] ^= 1
        XCTAssertThrowsError(try d.viewer.prepare(response, now: d.now))
        XCTAssertThrowsError(try d.viewer.open(signature: Data(), now: d.now))

        let bad = try Devices()
        try bad.pair()
        var confirmation = try bad.reply(to: bad.openRequest())
        confirmation[confirmation.endIndex - 1] ^= 1
        XCTAssertThrowsError(try bad.viewer.accept(confirmation, now: bad.now))
        XCTAssertThrowsError(try bad.viewer.request(.poll, now: bad.now))
    }

    func testSigningInterruptionDoesNotRestoreStoppedState() throws {
        let d = try Devices()
        try d.pair()
        let peer = try XCTUnwrap(d.host.peer)
        d.host = try TabHost(hostPublicKey: peer.hostPublicKey, peer: peer) { [unowned d] data in
            d.host.stop()
            return try d.mac.signature(for: data).derRepresentation
        }
        XCTAssertThrowsError(try d.reply(to: d.viewer.challenge()))
        XCTAssertNil(d.host.activeHandoff)
        XCTAssertFalse(d.host.expire(now: d.now.addingTimeInterval(60)))
    }

    func testTimeoutsWithNoWallClockWait() throws {
        let d = try Devices()
        _ = try d.host.beginPairing(now: d.now)
        XCTAssertFalse(d.host.expire(now: d.now.addingTimeInterval(119)))
        XCTAssertTrue(d.host.expire(now: d.now.addingTimeInterval(120)))
        try d.connect()
        XCTAssertFalse(d.host.expire(now: d.now.addingTimeInterval(7.99)))
        XCTAssertTrue(d.host.expire(now: d.now.addingTimeInterval(8)))
        XCTAssertNil(d.host.activeHandoff)
        XCTAssertThrowsError(try d.viewer.request(.poll, now: d.now.addingTimeInterval(8)))

        for interactive in [false, true] {
            let live = try Devices()
            try live.connect()
            try live.exchange(.poll, .frame(live.sample()))
            let timeout = interactive ? 600 : 120
            for seconds in stride(from: 5, to: timeout, by: 5) {
                live.now.addTimeInterval(5)
                let command: TabCommand = interactive && seconds % 60 == 0 ? .scroll(fraction: 0.3, revision: 1) : .poll
                try live.exchange(command, .unchanged)
                XCTAssertFalse(live.host.expire(now: live.now))
            }
            live.now.addTimeInterval(5)
            XCTAssertTrue(live.host.expire(now: live.now))
            XCTAssertNil(live.host.activeHandoff)
        }
    }

    func testReplayGapTamperAndUnansweredInputEndTheExchange() throws {
        for index in [2, 9, 10, 50] {
            let d = try Devices()
            try d.connect()
            var input = try d.viewer.request(.poll, now: d.now)
            XCTAssertGreaterThan(input.count, index)
            input[index] ^= 2
            XCTAssertThrowsError(try d.host.receive(input, context: d.context, offered: d.target, now: d.now))
            XCTAssertNil(d.host.activeHandoff)
        }
        let d = try Devices()
        try d.connect()
        _ = try d.viewer.request(.poll, now: d.now)
        XCTAssertThrowsError(try d.viewer.request(.stop, now: d.now))
        XCTAssertThrowsError(try d.viewer.receive(Data(), now: d.now))
        XCTAssertTrue(d.host.expire(now: d.now.addingTimeInterval(8)))
    }

    func testResponseRequiresTheExactInputAndSequence() throws {
        let d = try Devices()
        try d.connect()
        let poll = try d.viewer.request(.poll, now: d.now)
        _ = try d.host.receive(poll, context: d.context, offered: d.target, now: d.now)
        let answer = try d.host.respond(.frame(d.sample()), now: d.now)
        _ = try d.viewer.receive(answer, now: d.now)
        let next = try d.viewer.request(.poll, now: d.now)
        _ = try d.host.receive(next, context: d.context, offered: d.target, now: d.now)
        let current = try d.host.respond(.unchanged, now: d.now)
        XCTAssertThrowsError(try d.viewer.receive(answer, now: d.now))
        XCTAssertThrowsError(try d.viewer.receive(current, now: d.now))

        let key = SymmetricKey(size: .bits256)
        let binding = random32()
        let salt = random32()
        let out = RecordKey(secret: key, salt: salt, purpose: "host-frames", binding: binding)
        let h = Packet.reply.header
        let hash = digest(poll)
        let sealed = try out.seal(Data([1]), sequence: 1, header: h, requestHash: hash)
        let wrongKey = RecordKey(secret: key, salt: salt, purpose: "viewer-input", binding: binding)
        let wrongView = RecordKey(secret: key, salt: salt, purpose: "host-frames", binding: random32())
        for (testKey, request) in [(wrongKey, hash), (wrongView, hash), (out, digest(next))] {
            var reader = Reader(sealed.dropFirst(2))
            XCTAssertThrowsError(try testKey.open(&reader, sequence: 1, header: h, requestHash: request, limit: 1))
        }
    }

    func testControlUsesCurrentFrameAndNormalizedInput() throws {
        let commands: [TabCommand] = [
            .tap(x: .nan, y: 0.25, revision: 3), .tap(x: 0.25, y: -0.1, revision: 3),
            .scroll(fraction: .infinity, revision: 3), .scroll(fraction: 0, revision: 3),
            .scroll(fraction: 1.001, revision: 3), .returnToAgent(revision: 2),
            .tap(x: 0.2, y: 0.8, revision: 1), .scroll(fraction: 0.7, revision: 1),
        ]
        for command in commands {
            let d = try Devices()
            try d.connect()
            try d.exchange(.poll, .frame(d.sample()))
            try d.exchange(.poll, .frame(d.sample(revision: 3)))
            XCTAssertThrowsError(try d.viewer.request(command, now: d.now))
        }
    }

    func testFrameBoundsAndOriginContinuity() throws {
        let d = try Devices()
        let frame = try d.sample()
        for origin in ["https://user@example.org", "https://example.org/", "https://example.org?hint=abc",
                       "https://Example.org", "http://example.org", "https://example.org:443",
                       "https://example.org#example", "https://example.org:65536", "https://"] {
            XCTAssertThrowsError(try TabFrame(jpeg: frame.jpeg, width: 8, height: 16, origin: origin, revision: 1))
        }
        for (width, height) in [(1, 1), (0, 0), (4097, 1), (4096, 4096), (.max, .max)] {
            XCTAssertThrowsError(try TabFrame(jpeg: frame.jpeg, width: width, height: height,
                                              origin: frame.origin, revision: 1))
        }
        for bytes in [Data(), frame.jpeg.dropLast(), Data(repeating: 0, count: TabFrame.maxBytes + 1)] {
            XCTAssertThrowsError(try TabFrame(jpeg: bytes, width: 8, height: 16, origin: frame.origin, revision: 1))
        }
        try d.connect()
        try d.exchange(.poll, .frame(frame))
        let poll = try d.viewer.request(.poll, now: d.now)
        _ = try d.host.receive(poll, context: d.context, offered: d.target, now: d.now)
        let moved = try d.sample(revision: 2, origin: "https://other.example.org")
        XCTAssertThrowsError(try d.host.respond(.frame(moved), now: d.now))
        XCTAssertNil(d.host.activeHandoff)
    }

    func testStopAckEndsBothSidesAndHeartbeatDoesNotRevive() throws {
        let d = try Devices()
        try d.connect()
        try d.exchange(.stop, .ended)
        XCTAssertNil(d.host.activeHandoff)
        XCTAssertThrowsError(try d.viewer.request(.poll, now: d.now))
        XCTAssertThrowsError(try d.host.respond(.unchanged, now: d.now))
        let other = try Devices()
        try other.connect()
        try other.exchange(.poll, .frame(other.sample()))
        for _ in 0..<4 { try other.exchange(.poll, .unchanged) }
        XCTAssertThrowsError(try other.viewer.request(.poll, now: other.now))
    }

    func testTruncationsOversizeAndUnknownPacketsDoNotOpen() throws {
        let d = try Devices()
        try d.pair()
        let request = try d.viewer.challenge()
        for size in 0..<request.count {
            let truncated = request.prefix(size)
            XCTAssertThrowsError(try d.reply(to: truncated))
        }
        for malformed in [Data([1, 255]), Data([2, 3]), request + Data([0]), Data(repeating: 1, count: 8193)] {
            XCTAssertThrowsError(try d.reply(to: malformed))
        }
        XCTAssertThrowsError(try d.reply(to: Data([1, 3]) + Data(repeating: 0, count: 1248)))
        XCTAssertNil(d.host.activeHandoff)
        XCTAssertNotNil(d.host.peer)
    }

    func testSmallClockOffsetDoesNotExtendHostDeadlines() throws {
        let d = try Devices()
        let phoneTime = d.now.addingTimeInterval(-1)
        let qr = try d.host.beginPairing(now: d.now)
        let pairing = try TabPairing(qr: qr, hostID: d.context.hostID, viewerPublicKey: d.phone.publicKey.x963Representation,
                                     now: phoneTime)
        let request = try pairing.request(signature: d.phone.signature(for: pairing.statement).derRepresentation)
        guard case let .paired(_, reply) = try d.host.receive(request, context: d.context, offered: nil, now: d.now)
        else { return XCTFail("No pairing reply") }
        _ = try pairing.accept(reply, now: phoneTime)
        let challenge = try d.reply(to: d.viewer.challenge())
        let proof = try d.viewer.prepare(challenge, now: phoneTime)
        let signature = try d.phone.signature(for: proof).derRepresentation
        let open = try d.viewer.open(signature: signature, now: phoneTime)
        d.now.addTimeInterval(60)
        XCTAssertThrowsError(try d.reply(to: open))
        XCTAssertNil(d.host.activeHandoff)
    }

    /// Independent Node crypto fixture for the v1 transcript, HKDF, and both GCM
    /// directions. The arbitrary KEM bytes below test framing only.
    func testWireFixture() throws {
        let host = "BG/wO5SSQc4drdQ1GeaWDgqFtBppoFwygQOqK84VlMoWPE91OlW/AdxT9sCwx+7ni0DG/30lqW4igrmJzvccFEo="
        let viewer = "BFUPRxAD89+Xw99QaseX9nIfsaH7e49vg9IkSYplyI4kE2CT1wEuUJpzcVy9CwCjzA/0tcAbP/oZarH7MnA2uOY="
        let pins = try Pins(hostID: "desk", host: XCTUnwrap(Data(base64Encoded: host)),
                            viewer: XCTUnwrap(Data(base64Encoded: viewer)))
        let transport = Challenge.transportDigest(pins: pins, offer: Data(repeating: 3, count: 1216),
                                                  encapsulated: Data(repeating: 4, count: 1120))
        XCTAssertEqual(transport.base64EncodedString(), "QB1ZHE5Kjb+tptpvSGb+QwYeiZNQCKlHF5srFhlgkvE=")
        let fields = Data(repeating: 5, count: 32) + Data(repeating: 6, count: 32)
            + Data(repeating: 7, count: 16) + bytes(UInt64(1_900_000_060_000))
        let challenge = try Challenge(fields, secret: SymmetricKey(data: Data(repeating: 8, count: 32)),
                                      pins: pins, transport: transport)
        XCTAssertEqual(digest(challenge.presence).base64EncodedString(), "lskrF5t57OGpcErbRA3O+BsfRv5FiOXV4dQ54hsNTWY=")
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        var exchange = Exchange(challenge: challenge, now: now)
        let request = try exchange.request(.poll, now: now)
        XCTAssertEqual(request.base64EncodedString(), "AQcAAAAAAAAAAcwYJSVoDiI3kpBxChWBfKf8DLWwKXcPKfREwHQcnMJ2yzaPLJO7IhFW")
        let ended = try XCTUnwrap(Data(base64Encoded: "AQgAAAAAAAAAAfc4qy0mO9BYqn8wGq023/Lk"))
        XCTAssertEqual(try exchange.receive(ended, now: now), .ended)
    }
}
#endif
