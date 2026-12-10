// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporSpeechCore

final class RecordingStateTests: XCTestCase {
    private let second: Int64 = 16_000

    private func recording(_ events: [RecordingEvent]) -> RecordingState {
        var state = RecordingState()
        for event in events {
            XCTAssertNil(state.apply(event), "\(event) in \(state.phase)")
        }
        return state
    }

    func testListenPauseResumeFinish() {
        var state = recording([.pieceClosed(samples: 25 * second), .pause(.toggle)])
        XCTAssertEqual(state.phase, .paused)
        XCTAssertEqual(state.pauseReason, .toggle)
        XCTAssertNil(state.apply(.resume))
        XCTAssertEqual(state.phase, .listening)
        XCTAssertNil(state.pauseReason)
        XCTAssertNil(state.apply(.pieceClosed(samples: 4 * second)))
        XCTAssertNil(state.apply(.finish))
        XCTAssertEqual(state.phase, .processing)
        XCTAssertNil(state.apply(.processed(failedSteps: [])))
        XCTAssertEqual(state.phase, .done)
        XCTAssertEqual(state.speechSamples, 29 * second)
    }

    func testAFailedStepStillEndsDone() {
        let state = recording([.pieceClosed(samples: second), .finish, .processed(failedSteps: [.speakers])])
        XCTAssertEqual(state.phase, .done)
        XCTAssertEqual(state.failedSteps, [.speakers])
    }

    func testCaptureFailureFailsOnlyWhenNothingWasKept() {
        XCTAssertEqual(recording([.captureFailed(flushedSamples: 0)]).phase, .failed)
        let kept = recording([.pieceClosed(samples: second), .captureFailed(flushedSamples: 0)])
        XCTAssertEqual(kept.phase, .paused, "captured speech is never failed as a whole")
        XCTAssertEqual(kept.pauseReason, .captureLost)
    }

    /// A failure before the first cut with audio already flushed leaves a recording to recover.
    func testCaptureFailureBeforeTheFirstCutWithFlushedAudioIsRecoverable() {
        var state = recording([.captureFailed(flushedSamples: 5 * second)])
        XCTAssertEqual(state.phase, .interrupted)
        XCTAssertEqual(state.interruptedFrom, .listening)
        XCTAssertNil(state.apply(.recover(sameDevice: true)))
        XCTAssertNil(state.apply(.recovered))
        XCTAssertEqual(state.phase, .paused)
    }

    func testInterruptionsPauseAndNeverResumeThemselves() {
        for reason in RecordingPauseReason.allCases where reason.isInterruption {
            var state = recording([.pause(reason)])
            XCTAssertEqual(state.phase, .paused)
            XCTAssertEqual(state.pauseReason, reason)
            // Every event other than the person's resume leaves it not listening.
            for event in [RecordingEvent.routeChanged, .pieceClosed(samples: 1), .captureFailed(flushedSamples: 1), .recovered] {
                _ = state.apply(event)
                XCTAssertNotEqual(state.phase, .listening, "\(event) after \(reason)")
            }
        }
    }

    func testRouteChangeKeepsListening() {
        let state = recording([.routeChanged])
        XCTAssertEqual(state.phase, .listening)
        XCTAssertEqual(state.routeChanges, 1)
    }

    func testCrashRecoveryContinuesPaused() {
        var state = recording([.pieceClosed(samples: 40 * second), .ownerGone])
        XCTAssertEqual(state.phase, .interrupted)
        XCTAssertEqual(state.interruptedFrom, .listening)
        XCTAssertEqual(state.apply(.recover(sameDevice: false)), .otherDevice)
        XCTAssertEqual(state.phase, .interrupted)
        XCTAssertNil(state.apply(.recover(sameDevice: true)))
        XCTAssertEqual(state.phase, .recovering)
        XCTAssertNil(state.apply(.ownerGone), "a crash during recovery interrupts it again")
        XCTAssertEqual(state.interruptedFrom, .listening, "the phase before the first crash is kept")
        XCTAssertNil(state.apply(.recover(sameDevice: true)))
        XCTAssertNil(state.apply(.recovered))
        XCTAssertEqual(state.phase, .paused)
        XCTAssertEqual(state.pauseReason, .recovered)
    }

    /// The audio flushed before a capture failure may close as one piece afterwards, while
    /// interrupted, recovering, or paused, up to what was flushed.
    func testFlushedAudioClosesOnePieceAfterAFailure() {
        var state = recording([.pieceClosed(samples: second), .captureFailed(flushedSamples: 3 * second)])
        XCTAssertEqual(state.flushedUnrecorded, 3 * second)
        XCTAssertEqual(state.apply(.pieceClosed(samples: 3 * second + 1)), .notInPhase(.interrupted))
        XCTAssertNil(state.apply(.recover(sameDevice: true)))
        XCTAssertNil(state.apply(.pieceClosed(samples: 3 * second)), "while recovering")
        XCTAssertEqual(state.speechSamples, 4 * second)
        XCTAssertEqual(state.apply(.pieceClosed(samples: 1)), .notInPhase(.recovering), "only one")
        var paused = recording([.captureFailed(flushedSamples: second)])
        XCTAssertNil(paused.apply(.recover(sameDevice: true)))
        XCTAssertNil(paused.apply(.recovered))
        XCTAssertNil(paused.apply(.pieceClosed(samples: second)), "while paused after recovery")
        var plain = recording([.pause(.toggle)])
        XCTAssertEqual(plain.apply(.pieceClosed(samples: 1)), .notInPhase(.paused), "no failure, no piece while paused")
    }

    /// A crash while processing recovers to processing: a sent prompt is never resumed.
    func testACrashWhileProcessingRecoversToProcessing() {
        var state = recording([.pieceClosed(samples: 10 * second), .finish, .ownerGone])
        XCTAssertEqual(state.interruptedFrom, .processing)
        XCTAssertNil(state.apply(.recover(sameDevice: true)))
        XCTAssertNil(state.apply(.recovered))
        XCTAssertEqual(state.phase, .processing)
        XCTAssertEqual(state.apply(.resume), .notInPhase(.processing))
        XCTAssertNil(state.apply(.processed(failedSteps: [])))
        XCTAssertEqual(state.phase, .done)
    }

    func testTheDiscardThresholdFollowsTheRate() {
        var state = RecordingState(rate: 48_000)
        XCTAssertEqual(state.discardConfirmSamples, 30 * 48_000)
        XCTAssertNil(state.apply(.pieceClosed(samples: 30 * 16_000 + 1)))
        XCTAssertNil(state.apply(.pause(.toggle)))
        XCTAssertNil(state.apply(.discard(confirmed: false)), "11 s at 48 kHz is under 30 s")
    }

    func testDiscardPastThirtySecondsNeedsConfirmation() {
        var short = recording([.pieceClosed(samples: 30 * second), .pause(.toggle)])
        XCTAssertNil(short.apply(.discard(confirmed: false)))
        XCTAssertEqual(short.phase, .discarded)

        var long = recording([.pieceClosed(samples: 30 * second + 1), .pause(.toggle)])
        XCTAssertEqual(long.apply(.discard(confirmed: false)), .needsConfirmation)
        XCTAssertEqual(long.phase, .paused)
        XCTAssertNil(long.apply(.discard(confirmed: true)))
        XCTAssertEqual(long.phase, .discarded)
    }

    func testListeningCannotBeDiscarded() {
        var state = RecordingState()
        XCTAssertEqual(state.apply(.discard(confirmed: true)), .notInPhase(.listening))
    }

    /// Random events: a refused event changes nothing, final phases take no event, listening is
    /// entered only by the person's resume, failure needs no speech, speech time only grows by
    /// closed pieces, and interrupted is reached only when the owner went away.
    func testInvariantsOverRandomEvents() {
        let reasons = RecordingPauseReason.allCases
        property("recording-state-invariants") { rng in
            var state = RecordingState()
            for _ in 0..<rng.int(1...60) {
                let event: RecordingEvent
                switch rng.int(0...11) {
                case 0, 1: event = .pieceClosed(samples: rng.int64(0...(31 * second)))
                case 2: event = .pause(rng.pick(reasons))
                case 3: event = .resume
                case 4: event = .routeChanged
                case 5: event = .finish
                case 6: event = .processed(failedSteps: rng.chance(0.5) ? [] : [rng.pick(ProcessingStep.allCases)])
                case 7: event = .discard(confirmed: rng.chance(0.5))
                case 8: event = .ownerGone
                case 9: event = .recover(sameDevice: rng.chance(0.7))
                case 10: event = .recovered
                default: event = .captureFailed(flushedSamples: rng.chance(0.5) ? 0 : rng.int64(1...second))
                }
                let before = state
                let rejection = state.apply(event)
                if rejection != nil {
                    XCTAssertEqual(state, before, "a refused \(event) changed the state")
                    continue
                }
                XCTAssertFalse(before.phase.isFinal, "\(event) changed a final \(before.phase)")
                if state.phase == .listening, before.phase != .listening {
                    XCTAssertEqual(event, .resume)
                    XCTAssertEqual(before.phase, .paused)
                }
                if state.phase == .failed {
                    XCTAssertEqual(state.speechSamples, 0)
                    XCTAssertEqual(event, .captureFailed(flushedSamples: 0), "failed means nothing was kept")
                }
                if before.phase == .processing || before.interruptedFrom == .processing, before.phase != .listening {
                    XCTAssertNotEqual(state.phase, .listening, "a recording that was finishing is never resumed")
                    XCTAssertNotEqual(state.phase, .paused)
                }
                if state.speechSamples != before.speechSamples {
                    guard case .pieceClosed(let samples) = event else { return XCTFail("speech time moved on \(event)") }
                    // Outside listening, only audio flushed before a capture failure.
                    if before.phase != .listening { XCTAssertLessThanOrEqual(samples, before.flushedUnrecorded) }
                    XCTAssertEqual(state.speechSamples, before.speechSamples + samples)
                }
                XCTAssertGreaterThanOrEqual(state.speechSamples, before.speechSamples)
                if state.phase == .interrupted, before.phase != .interrupted {
                    switch event {
                    case .ownerGone: break
                    case .captureFailed(let flushed): XCTAssertGreaterThan(flushed, 0)
                    default: XCTFail("interrupted by \(event)")
                    }
                }
                if state.phase == .discarded, state.speechSamples > state.discardConfirmSamples {
                    XCTAssertEqual(event, .discard(confirmed: true))
                }
            }
        }
    }
}
