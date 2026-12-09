import XCTest
@testable import VaporMacCore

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
        let state = recording([.pieceClosed(samples: second), .finish, .processed(failedSteps: ["speakers"])])
        XCTAssertEqual(state.phase, .done)
        XCTAssertEqual(state.failedSteps, ["speakers"])
    }

    func testCaptureFailureFailsOnlyWithoutSpeech() {
        XCTAssertEqual(recording([.captureFailed]).phase, .failed)
        let kept = recording([.pieceClosed(samples: second), .captureFailed])
        XCTAssertEqual(kept.phase, .paused, "captured speech is never failed as a whole")
        XCTAssertEqual(kept.pauseReason, .captureLost)
    }

    func testInterruptionsPauseAndNeverResumeThemselves() {
        for reason in RecordingPauseReason.allCases where reason.isInterruption {
            var state = recording([.pause(reason)])
            XCTAssertEqual(state.phase, .paused)
            XCTAssertEqual(state.pauseReason, reason)
            // Every event other than the person's resume leaves it not listening.
            for event in [RecordingEvent.routeChanged, .pieceClosed(samples: 1), .captureFailed, .recovered] {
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
                case 6: event = .processed(failedSteps: rng.chance(0.5) ? [] : ["speakers"])
                case 7: event = .discard(confirmed: rng.chance(0.5))
                case 8: event = .ownerGone
                case 9: event = .recover(sameDevice: rng.chance(0.7))
                case 10: event = .recovered
                default: event = .captureFailed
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
                if state.phase == .failed { XCTAssertEqual(state.speechSamples, 0) }
                if state.speechSamples != before.speechSamples {
                    guard case .pieceClosed(let samples) = event else { return XCTFail("speech time moved on \(event)") }
                    XCTAssertEqual(before.phase, .listening)
                    XCTAssertEqual(state.speechSamples, before.speechSamples + samples)
                }
                XCTAssertGreaterThanOrEqual(state.speechSamples, before.speechSamples)
                if state.phase == .interrupted, before.phase != .interrupted { XCTAssertEqual(event, .ownerGone) }
                if state.phase == .discarded, state.speechSamples > RecordingState.discardConfirmSamples {
                    XCTAssertEqual(event, .discard(confirmed: true))
                }
            }
        }
    }
}
