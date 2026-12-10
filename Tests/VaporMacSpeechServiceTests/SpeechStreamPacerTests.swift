// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporSpeechCore

/// `level` and `caption` with one message awaiting its reply each, the newest held value
/// replacing older ones, `level` at most every 100 ms, and nothing paced while the app is not
/// reading.
final class SpeechStreamPacerTests: XCTestCase {
    func testOneAwaitingPerKindAndTheNewestReplacesTheHeld() {
        var pacer = SpeechStreamPacer()
        XCTAssertEqual(pacer.offer(.level(peakMilli: 1), now: 0), .level(peakMilli: 1))
        XCTAssertEqual(pacer.offer(.caption(text: "a"), now: 0), .caption(text: "a"), "the kinds are independent")
        XCTAssertNil(pacer.offer(.level(peakMilli: 2), now: 150))
        XCTAssertNil(pacer.offer(.level(peakMilli: 3), now: 160))
        XCTAssertNil(pacer.offer(.caption(text: "b"), now: 160))
        XCTAssertNil(pacer.offer(.caption(text: "c"), now: 170))
        XCTAssertTrue(pacer.isAwaiting(.level) && pacer.isAwaiting(.caption))
        XCTAssertEqual(pacer.tick(now: 200), [], "nothing goes out while a reply is awaited")
        XCTAssertEqual(pacer.replied(.level, now: 210), .level(peakMilli: 3))
        XCTAssertEqual(pacer.replied(.caption, now: 220), .caption(text: "c"))
        XCTAssertNil(pacer.replied(.caption, now: 230), "a reply with nothing awaiting changes nothing")
        XCTAssertNil(pacer.replied(.caption, now: 240))
    }

    func testLevelIsSpacedByAHundredMilliseconds() {
        var pacer = SpeechStreamPacer()
        XCTAssertEqual(pacer.offer(.level(peakMilli: 1), now: 1_000), .level(peakMilli: 1))
        XCTAssertNil(pacer.replied(.level, now: 1_010))
        XCTAssertNil(pacer.offer(.level(peakMilli: 2), now: 1_050))
        XCTAssertEqual(pacer.nextDeadline(), 1_100)
        XCTAssertEqual(pacer.tick(now: 1_099), [])
        XCTAssertEqual(pacer.tick(now: 1_100), [.level(peakMilli: 2)])
        // Captions are not spaced.
        XCTAssertEqual(pacer.offer(.caption(text: "a"), now: 1_100), .caption(text: "a"))
        XCTAssertNil(pacer.replied(.caption, now: 1_101))
        XCTAssertEqual(pacer.offer(.caption(text: "b"), now: 1_102), .caption(text: "b"))
    }

    func testAnOverdueReplyStopsTheStreamsUntilAReplyArrives() {
        var pacer = SpeechStreamPacer()
        XCTAssertEqual(pacer.offer(.caption(text: "a"), now: 0), .caption(text: "a"))
        XCTAssertNil(pacer.offer(.caption(text: "b"), now: 10))
        XCTAssertEqual(pacer.nextDeadline(), SpeechStreamPacer.replyTimeoutMs)
        XCTAssertEqual(pacer.tick(now: SpeechStreamPacer.replyTimeoutMs - 1), [])
        XCTAssertTrue(pacer.appIsReading)
        XCTAssertEqual(pacer.tick(now: SpeechStreamPacer.replyTimeoutMs), [])
        XCTAssertFalse(pacer.appIsReading)
        XCTAssertNil(pacer.offer(.level(peakMilli: 5), now: 2_100), "dropped while the app is not reading")
        XCTAssertNil(pacer.offer(.caption(text: "c"), now: 2_100))
        XCTAssertNil(pacer.nextDeadline())
        // The late reply: the app reads again; what was offered meanwhile is gone.
        XCTAssertNil(pacer.replied(.caption, now: 3_000))
        XCTAssertTrue(pacer.appIsReading)
        XCTAssertEqual(pacer.offer(.level(peakMilli: 6), now: 3_000), .level(peakMilli: 6))
    }

    /// A level whose reply never comes (an error in its place) does not hold its stream: after
    /// the timeout it counts as lost, a caption's reply makes the app read again, and levels
    /// flow again.
    func testALostReplyDoesNotHoldItsStream() {
        var pacer = SpeechStreamPacer()
        XCTAssertEqual(pacer.offer(.level(peakMilli: 1), now: 0), .level(peakMilli: 1))
        XCTAssertEqual(pacer.offer(.caption(text: "a"), now: 0), .caption(text: "a"))
        XCTAssertNil(pacer.replied(.caption, now: 10))
        XCTAssertEqual(pacer.tick(now: SpeechStreamPacer.replyTimeoutMs), [])
        XCTAssertFalse(pacer.appIsReading)
        XCTAssertFalse(pacer.isAwaiting(.level), "the overdue level counts as lost")
        XCTAssertNil(pacer.nextDeadline())
        XCTAssertEqual(pacer.offer(.caption(text: "b"), now: 2_100), nil, "dropped while the app is not reading")
        // The caption stream answers nothing awaited, so only a reply for the lost level can
        // tell the service the app reads again; it comes late.
        XCTAssertNil(pacer.replied(.level, now: 2_500))
        XCTAssertTrue(pacer.appIsReading)
        XCTAssertEqual(pacer.offer(.level(peakMilli: 2), now: 2_600), .level(peakMilli: 2))
        XCTAssertEqual(pacer.offer(.caption(text: "c"), now: 2_600), .caption(text: "c"))
        // A second level lost while the caption keeps answering: the caption's next reply
        // restores reading, and the level stream is free again.
        XCTAssertNil(pacer.replied(.caption, now: 2_610))
        XCTAssertEqual(pacer.tick(now: 2_600 + SpeechStreamPacer.replyTimeoutMs), [])
        XCTAssertFalse(pacer.appIsReading)
        XCTAssertNil(pacer.replied(.caption, now: 5_000), "nothing of the caption awaits")
        XCTAssertFalse(pacer.appIsReading)
        XCTAssertNil(pacer.replied(.level, now: 5_100))
        XCTAssertTrue(pacer.appIsReading)
        XCTAssertFalse(pacer.isAwaiting(.level))
        XCTAssertEqual(pacer.offer(.level(peakMilli: 3), now: 5_200), .level(peakMilli: 3))
    }

    func testOtherRepliesAreNotPaced() {
        var pacer = SpeechStreamPacer()
        let state = SpeechServiceReply.state(request: nil, recording: nil)
        XCTAssertEqual(pacer.offer(state, now: 0), state)
        XCTAssertEqual(pacer.offer(state, now: 0), state)
        XCTAssertNil(SpeechStreamPacer.kind(of: .refused(request: nil, code: .busy)))
    }
}
