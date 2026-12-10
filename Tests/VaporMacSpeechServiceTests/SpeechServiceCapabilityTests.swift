// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore

/// The capability and the session secret: minting, their wire form, wiping, and printing.
final class SpeechServiceCapabilityTests: XCTestCase {
    func testMintingIsThirtyTwoRandomBytes() {
        var a = SeededGenerator(state: 1), b = SeededGenerator(state: 1), c = SeededGenerator(state: 2)
        let first = SpeechServiceCapability.mint(using: &a)
        XCTAssertEqual(first.bytes.count, 32)
        XCTAssertTrue(first.matches(SpeechServiceCapability.mint(using: &b)), "the same source gives the same bytes")
        XCTAssertFalse(first.matches(SpeechServiceCapability.mint(using: &c)))
        XCTAssertFalse(SpeechServiceCapability.mint().matches(SpeechServiceCapability.mint()), "the system source differs each time")
        XCTAssertEqual(first.description, "SpeechServiceCapability(redacted)")
        XCTAssertFalse("\(first)".contains(first.wireText))
    }

    func testTheWireFormIsCanonicalBase64() throws {
        var generator = SeededGenerator(state: 9)
        let capability = SpeechServiceCapability.mint(using: &generator)
        XCTAssertEqual(capability.wireText.utf8.count, 44)
        XCTAssertTrue(try XCTUnwrap(SpeechServiceCapability(wireText: capability.wireText)).matches(capability))
        XCTAssertNil(SpeechServiceCapability(wireText: String(capability.wireText.dropLast(2)) + "=="), "a non-canonical spelling")
        XCTAssertNil(SpeechServiceCapability(wireText: Data(count: 31).base64EncodedString()))
        XCTAssertNil(SpeechServiceCapability(wireText: Data(count: 33).base64EncodedString()))
        XCTAssertNil(SpeechServiceCapability(wireText: String(repeating: "*", count: 44)))
    }
}

extension SpeechServiceCapabilityTests {
    /// A consumed capability or secret is zeroed and matches nothing, not even itself.
    func testAWipedCapabilityMatchesNothing() {
        var generator = SeededGenerator(state: 3)
        let kept = SpeechServiceCapability.mint(using: &generator)
        var wiped = kept
        wiped.wipe()
        XCTAssertEqual(wiped.bytes, [])
        XCTAssertFalse(wiped.matches(kept))
        XCTAssertFalse(kept.matches(wiped))
        XCTAssertTrue(kept.matches(kept), "the copy that was not wiped keeps its own bytes")
    }

    /// `dump` and `Mirror` of every type that holds the capability or a session secret show
    /// neither, not even inside arrays, optionals, the service's outputs, or the service itself.
    func testDumpAndMirrorHideTheBytes() {
        var generator = SeededGenerator(state: 4)
        let capability = SpeechServiceCapability.mint(using: &generator)
        let secret = SpeechSessionSecret.mint(using: &generator)
        let core = SpeechServiceCore(capability: capability, recorder: StubRecorder(), clock: StubServiceClock()) { secret }
        let values: [Any] = [
            capability, [capability], Optional(secret) as Any, SpeechAppRequest.hello(version: 1, capability: capability.wireText),
            SpeechAppRequest.attach(version: 1, session: secret.wireText), SpeechServiceReply.welcome(version: 1, session: secret.wireText, recording: nil),
            [SpeechServiceOutput.send(SpeechConnectionId(1), .welcome(version: 1, session: secret.wireText, recording: nil))], core,
        ]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            let mirrored = Mirror(reflecting: value).children.map { "\($0.label ?? "") \($0.value)" }.joined(separator: " ")
            for text in [dumped, mirrored] {
                for hidden in [capability.wireText, secret.wireText] { XCTAssertFalse(text.contains(hidden), text) }
                XCTAssertFalse(text.contains("bytes"), text)
            }
        }
    }
}
