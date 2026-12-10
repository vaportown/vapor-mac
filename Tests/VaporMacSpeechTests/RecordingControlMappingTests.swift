// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporSpeechCore

/// The one mapping from a recording to the composer's control, over every recording state
/// reachable in a few events and every transition between them.
final class RecordingControlMappingTests: XCTestCase {
    private let engines = [SpeechEngineActivity(), SpeechEngineActivity(arming: true), SpeechEngineActivity(recognising: true),
                           SpeechEngineActivity(arming: true, recognising: true)]

    private var events: [RecordingEvent] {
        RecordingPauseReason.allCases.map { .pause($0) } + ProcessingStep.allCases.map { .processed(failedSteps: [$0]) } + [
            .pieceClosed(samples: 16_000), .resume, .routeChanged, .finish, .processed(failedSteps: []), .discard(confirmed: false),
            .discard(confirmed: true), .ownerGone, .recover(sameDevice: true), .recover(sameDevice: false), .recovered,
            .captureFailed(flushedSamples: 0), .captureFailed(flushedSamples: 8_000),
        ]
    }

    /// Every state reachable in `depth` events, with the transitions between them.
    private func reachable(depth: Int) -> (states: [RecordingState], transitions: [(RecordingState, RecordingEvent, RecordingState)]) {
        var seen: Set<String> = []
        var states: [RecordingState] = []
        var transitions: [(RecordingState, RecordingEvent, RecordingState)] = []
        var frontier = [RecordingState()]
        for _ in 0...depth {
            var next: [RecordingState] = []
            for state in frontier where seen.insert(String(describing: state)).inserted {
                states.append(state)
                for event in events {
                    var after = state
                    if after.apply(event) == nil {
                        transitions.append((state, event, after))
                        next.append(after)
                    }
                }
            }
            frontier = next
        }
        return (states, transitions)
    }

    func testEveryStateMapsToOneControlPhase() {
        let (states, _) = reachable(depth: 7)
        XCTAssertEqual(Set(states.map(\.phase)), Set(RecordingPhase.allCases), "every phase is reached")
        for engine in engines {
            XCTAssertEqual(RecordingControlMapping.phase(nil, engine: engine), engine.arming ? .arming : .idle)
        }
        for state in states {
            for engine in engines {
                let control = RecordingControlMapping.phase(state, engine: engine)
                // The control listens exactly when the recording does: never shows a live
                // microphone that is closed, or a closed one that is live.
                XCTAssertEqual(control == .listening, state.phase == .listening, "\(state.phase) shows \(control)")
                XCTAssertEqual(control == .failed, state.phase == .failed)
                // Arming shows only for a paused recording whose engine starts again for a resume.
                if control == .arming { XCTAssertTrue(state.phase == .paused && engine.arming) }
                if state.phase.isFinal || state.phase == .interrupted { XCTAssertTrue(control == .idle || control == .failed) }
                if state.phase == .processing || state.phase == .recovering { XCTAssertEqual(control, .processing) }
                if state.phase == .paused {
                    XCTAssertEqual(control, engine.arming ? .arming : engine.recognising ? .processing : .paused)
                }
            }
            XCTAssertEqual(RecordingControlMapping.elapsedSeconds(state), state.speechSamples / state.rate)
        }
    }

    func testEveryTransitionMovesTheControlTheSameWay() {
        let (_, transitions) = reachable(depth: 7)
        XCTAssertGreaterThan(transitions.count, 100)
        let engine = SpeechEngineActivity()
        for (before, event, after) in transitions {
            let from = RecordingControlMapping.phase(before, engine: engine)
            let to = RecordingControlMapping.phase(after, engine: engine)
            // Elapsed time never runs backwards and moves only when a piece closes.
            XCTAssertGreaterThanOrEqual(RecordingControlMapping.elapsedSeconds(after), RecordingControlMapping.elapsedSeconds(before))
            if case .pieceClosed = event {} else {
                XCTAssertEqual(after.speechSamples, before.speechSamples, "\(event)")
            }
            // Only the person's resume turns the control back to listening.
            if to == .listening, from != .listening { XCTAssertEqual(event, .resume) }
            if event == .finish { XCTAssertEqual(to, .processing) }
        }
    }
}
