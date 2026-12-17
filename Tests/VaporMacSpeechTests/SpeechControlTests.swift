// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore

final class SpeechControlTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func at(_ seconds: TimeInterval) -> Date {
        t0.addingTimeInterval(seconds)
    }

    private func listening(at seconds: TimeInterval = 0) -> SpeechControl {
        var control = SpeechControl()
        XCTAssertEqual(control.press(at: at(seconds)), .startEngine)
        control.started(at: at(seconds))
        return control
    }

    func testBackgroundCaptureRequiresAnExplicitChoiceOnEachOpenMicrophone() {
        var control = SpeechControl()
        _ = control.press(at: at(0))
        control.setBackgroundRecording(true)
        XCTAssertFalse(control.continuesInBackground)
        control.started(at: at(1))
        control.setBackgroundRecording(true)
        XCTAssertTrue(control.continuesInBackground)
        XCTAssertEqual(control.typed(at: at(2)), .none)
        XCTAssertEqual(control.teardown(.focusLost, awaitingPermission: false, at: at(3)), .none)
        XCTAssertTrue(control.isMicrophoneOpen)
        XCTAssertEqual(control.teardown(.ownerGone, awaitingPermission: false, at: at(5)), .stopEngine)
        XCTAssertFalse(control.continuesInBackground)
        _ = control.transcribed("first", error: nil)
        _ = control.press(at: at(6))
        control.started(at: at(7))
        XCTAssertFalse(control.continuesInBackground)
        XCTAssertEqual(control.teardown(.focusLost, awaitingPermission: false, at: at(8)), .stopEngine)
    }

    func testAPressAndHoldCanNeverBeLocked() {
        var control = SpeechControl()
        _ = control.holdBegan()
        control.started(at: at(1))
        control.setBackgroundRecording(true)
        XCTAssertFalse(control.continuesInBackground)
        XCTAssertEqual(control.teardown(.focusLost, awaitingPermission: false, at: at(3)), .stopEngine)
    }

    func testShortcutStartsPausesAndResumes() {
        var control = SpeechControl()
        XCTAssertEqual(control.phase, .idle)
        XCTAssertFalse(control.isMicrophoneOpen)

        XCTAssertEqual(control.press(at: at(0)), .startEngine)
        XCTAssertEqual(control.phase, .arming)
        XCTAssertFalse(control.isMicrophoneOpen, "the microphone is not open until the engine says so")
        control.started(at: at(0))
        XCTAssertEqual(control.phase, .listening)
        XCTAssertTrue(control.isMicrophoneOpen)

        XCTAssertEqual(control.press(at: at(10)), .stopEngine)
        XCTAssertEqual(control.phase, .processing)
        XCTAssertEqual(control.transcribed("hello there", error: nil), .insert("hello there"))
        XCTAssertEqual(control.phase, .paused)
        XCTAssertFalse(control.isMicrophoneOpen)

        XCTAssertEqual(control.press(at: at(30)), .startEngine, "a press while paused resumes")
        control.started(at: at(30))
        XCTAssertEqual(control.phase, .listening)
        XCTAssertEqual(control.press(at: at(35)), .stopEngine)
        XCTAssertEqual(control.transcribed("again", error: nil), .insert("again"))
        XCTAssertEqual(control.phase, .paused)
        XCTAssertTrue(control.isRecordingOpen)
    }

    func testElapsedTimeStopsWhilePaused() {
        var control = listening()
        XCTAssertEqual(control.elapsed(at: at(42)), 42)
        _ = control.press(at: at(42))
        XCTAssertEqual(control.elapsed(at: at(100)), 42, "processing does not count")
        _ = control.transcribed("one", error: nil)
        XCTAssertEqual(control.elapsed(at: at(500)), 42, "paused does not count")
        _ = control.press(at: at(500))
        XCTAssertEqual(control.elapsed(at: at(500)), 42, "arming does not count")
        control.started(at: at(501))
        XCTAssertEqual(control.elapsed(at: at(511)), 52)
    }

    func testEscapePausesOnlyWhileListening() {
        var idle = SpeechControl()
        XCTAssertFalse(idle.escape(at: at(0)).consumed, "Escape keeps its usual meaning when idle")

        var control = listening()
        let escape = control.escape(at: at(3))
        XCTAssertTrue(escape.consumed)
        XCTAssertEqual(escape.effect, .stopEngine)
        XCTAssertEqual(control.lastPauseReason, .escape)
        _ = control.transcribed("kept", error: nil)
        XCTAssertEqual(control.phase, .paused)
        XCTAssertFalse(control.escape(at: at(4)).consumed, "Escape while paused closes as before and never discards")
        XCTAssertEqual(control.phase, .paused)
    }

    func testTypingPausesListeningAndNothingElse() {
        var control = listening()
        XCTAssertEqual(control.typed(at: at(2)), .stopEngine)
        XCTAssertEqual(control.lastPauseReason, .typing)
        XCTAssertEqual(control.typed(at: at(3)), .none, "typing while processing changes nothing")
        _ = control.transcribed("words", error: nil)
        XCTAssertEqual(control.typed(at: at(4)), .none, "typing while paused does not resume")
        XCTAssertEqual(control.phase, .paused)
    }

    func testFailureWithNoTextFailsAndInsertsNothing() {
        var control = listening()
        _ = control.press(at: at(5))
        XCTAssertEqual(control.transcribed("", error: "The microphone stopped."), .none)
        XCTAssertEqual(control.phase, .failed)
        XCTAssertEqual(control.failure, "The microphone stopped.")
        XCTAssertEqual(control.press(at: at(6)), .startEngine, "a press after a failure tries again")
    }

    func testStartFailureBeforeAnyTextFails() {
        var control = SpeechControl()
        _ = control.press(at: at(0))
        control.startFailed(SpeechControlWords.microphoneOff)
        XCTAssertEqual(control.phase, .failed)
        control.dismiss()
        XCTAssertEqual(control.phase, .idle)
    }

    func testFailureAfterTextKeepsTheRecordingPaused() {
        var control = listening()
        _ = control.press(at: at(5))
        _ = control.transcribed("first part", error: nil)
        _ = control.press(at: at(6))
        control.startFailed("The microphone could not start.")
        XCTAssertEqual(control.phase, .paused, "a recording with text never fails as a whole")
        control.started(at: at(7))
        XCTAssertEqual(control.phase, .paused, "a late start after a failure is ignored")
        control.dismiss()
        XCTAssertNil(control.failure)
        XCTAssertEqual(control.phase, .paused)
        XCTAssertEqual(control.elapsed(at: at(8)), 5)

        var later = listening()
        _ = later.press(at: at(1))
        _ = later.transcribed("text", error: nil)
        _ = later.press(at: at(2))
        later.started(at: at(2))
        _ = later.press(at: at(3))
        XCTAssertEqual(later.transcribed("", error: "Recognition failed."), .none)
        XCTAssertEqual(later.phase, .paused)
        XCTAssertEqual(later.failure, "Recognition failed.")
    }

    func testSecondPressWhileArmingCancels() {
        var control = SpeechControl()
        _ = control.press(at: at(0))
        XCTAssertEqual(control.press(at: at(0.1)), .cancelStart)
        XCTAssertEqual(control.phase, .idle)
    }

    func testReleaseEndsAHold() {
        var short = SpeechControl()
        XCTAssertEqual(short.holdBegan(), .startEngine)
        short.started(at: at(0))
        XCTAssertTrue(short.isHold)
        XCTAssertEqual(short.holdEnded(send: false, at: at(5)), .stopEngine)
        XCTAssertEqual(short.transcribed("quick note", error: nil), .insert("quick note"))
        XCTAssertEqual(short.phase, .idle, "release ends the hold, as before")
        XCTAssertTrue(short.isHold, "the app knows the words went in as they were spoken")

        var long = SpeechControl()
        _ = long.holdBegan()
        long.started(at: at(0))
        _ = long.holdEnded(send: false, at: at(3600))
        _ = long.transcribed("long dictation", error: nil)
        XCTAssertEqual(long.phase, .idle)
    }

    func testHoldDoesNothingWhileAToggledRecordingIsOpen() {
        var control = listening()
        _ = control.press(at: at(1))
        _ = control.transcribed("paused", error: nil)
        XCTAssertEqual(control.holdBegan(), .none)
        XCTAssertEqual(control.phase, .paused)
    }

    func testRemovingTheOwnerPausesOrCancels() {
        var listeningControl = listening()
        XCTAssertEqual(listeningControl.teardown(.ownerGone, awaitingPermission: false, at: at(2)), .stopEngine)
        XCTAssertFalse(listeningControl.isMicrophoneOpen)

        var arming = SpeechControl()
        _ = arming.press(at: at(0))
        XCTAssertEqual(arming.teardown(.ownerGone, awaitingPermission: true, at: at(1)), .cancelStart,
                       "removal cancels even while the system asks for access")
        XCTAssertEqual(arming.phase, .idle)

        var focus = SpeechControl()
        _ = focus.press(at: at(0))
        XCTAssertEqual(focus.teardown(.focusLost, awaitingPermission: false, at: at(1)), .cancelStart)
        XCTAssertEqual(focus.phase, .idle)
    }

    func testThePermissionAlertDoesNotCancelTheStart() {
        var control = SpeechControl()
        _ = control.press(at: at(0))
        XCTAssertEqual(control.teardown(.focusLost, awaitingPermission: true, at: at(1)), .none)
        XCTAssertEqual(control.phase, .arming)
        XCTAssertEqual(SpeechControlWords.value(control, at: at(1)), "Starting")
    }

    func testCancellingAResumeKeepsTheRecordingPaused() {
        var control = listening()
        _ = control.press(at: at(1))
        _ = control.transcribed("first", error: nil)
        _ = control.press(at: at(2))
        XCTAssertEqual(control.teardown(.ownerGone, awaitingPermission: false, at: at(2)), .cancelStart)
        XCTAssertEqual(control.phase, .paused)
    }

    func testLostCaptureEndsInFailureWithoutText() {
        var control = listening()
        XCTAssertEqual(control.captureLost(at: at(2)), .stopEngine)
        XCTAssertEqual(control.lastPauseReason, .captureLost)
        _ = control.transcribed("", error: SpeechControlWords.microphoneStopped)
        XCTAssertEqual(control.phase, .failed)
        XCTAssertFalse(control.isMicrophoneOpen)
    }

    func testLostCaptureEndsAHoldAndIgnoresLateReleaseWithoutSending() {
        for send in [false, true] {
            var control = SpeechControl()
            XCTAssertEqual(control.holdBegan(), .startEngine)
            control.started(at: at(0))
            XCTAssertEqual(control.captureLost(at: at(1)), .stopEngine)
            XCTAssertEqual(control.lastPauseReason, .captureLost)
            XCTAssertEqual(control.holdEnded(send: send, at: at(2)), .none)
            XCTAssertEqual(control.transcribed("kept", error: SpeechControlWords.microphoneStopped), .insert("kept"))
            XCTAssertTrue(control.isHold, "The composer must insert only words it has not already received.")
            XCTAssertEqual(control.phase, .idle)
            XCTAssertFalse(control.sendsAfterInsert)
            XCTAssertEqual(control.holdBegan(), .startEngine)
        }
    }

    func testLostCaptureKeepsAToggledRecordingResumableWithText() {
        var control = listening()
        XCTAssertEqual(control.captureLost(at: at(1)), .stopEngine)
        XCTAssertEqual(control.transcribed("kept", error: SpeechControlWords.microphoneStopped), .insert("kept"))
        XCTAssertEqual(control.phase, .paused)
        XCTAssertFalse(control.sendsAfterInsert)
        XCTAssertEqual(control.holdBegan(), .none)
        XCTAssertEqual(control.press(at: at(2)), .startEngine)
    }

    func testSendWhileFinishingSendsWithTheLastWords() {
        var control = listening()
        _ = control.press(at: at(1))
        let send = control.send(at: at(1))
        XCTAssertFalse(send.sendsNow)
        XCTAssertEqual(send.effect, .none)
        XCTAssertEqual(control.transcribed("last words", error: nil), .insert("last words"))
        XCTAssertTrue(control.sendsAfterInsert)
        XCTAssertEqual(control.phase, .idle)
    }

    func testASendRequestSurvivesAnEmptyOrFailedTranscript() {
        var empty = listening()
        _ = empty.send(at: at(1))
        XCTAssertEqual(empty.transcribed("", error: nil), .none)
        XCTAssertTrue(empty.sendsAfterInsert, "the app sends what is there or says why not")

        var failed = listening()
        _ = failed.send(at: at(1))
        _ = failed.transcribed("", error: "Recognition failed.")
        XCTAssertEqual(failed.phase, .failed)
        XCTAssertTrue(failed.sendsAfterInsert)
    }

    func testHoldWithReturnSendsAfterInsert() {
        var control = SpeechControl()
        _ = control.holdBegan()
        control.started(at: at(0))
        _ = control.holdEnded(send: true, at: at(3))
        _ = control.transcribed("ship it", error: nil)
        XCTAssertTrue(control.sendsAfterInsert)
        control.sendHandled()
        XCTAssertFalse(control.sendsAfterInsert)
    }

    func testHoldReleaseIgnoresAToggleRecording() {
        var control = listening()
        XCTAssertEqual(control.holdEnded(send: false, at: at(1)), .none)
        XCTAssertEqual(control.phase, .listening)
    }

    func testSendWhileListeningPausesThenSends() {
        var control = listening()
        let send = control.send(at: at(4))
        XCTAssertFalse(send.sendsNow)
        XCTAssertEqual(send.effect, .stopEngine)
        _ = control.transcribed("final words", error: nil)
        XCTAssertTrue(control.sendsAfterInsert)
        XCTAssertEqual(control.phase, .idle)

        var paused = listening()
        _ = paused.press(at: at(1))
        _ = paused.transcribed("x", error: nil)
        XCTAssertTrue(paused.send(at: at(2)).sendsNow)
        XCTAssertEqual(paused.phase, .idle)
    }

    func testFocusLossPausesSoListeningNeverContinuesOutOfSight() {
        var control = listening()
        XCTAssertEqual(control.teardown(.focusLost, awaitingPermission: false, at: at(1)), .stopEngine)
        XCTAssertFalse(control.isMicrophoneOpen)
    }

    func testFinishEndsTheRecording() {
        var control = listening()
        _ = control.press(at: at(1))
        _ = control.transcribed("done", error: nil)
        _ = control.finish(at: at(2))
        XCTAssertEqual(control.phase, .idle)
        XCTAssertEqual(control.elapsed(at: at(9)), 0)
    }

    func testEveryPhaseIsReachable() {
        var seen: Set<SpeechPhase> = [.idle]
        var control = SpeechControl()
        _ = control.press(at: at(0)); seen.insert(control.phase)
        control.started(at: at(0)); seen.insert(control.phase)
        _ = control.press(at: at(1)); seen.insert(control.phase)
        _ = control.transcribed("a", error: nil); seen.insert(control.phase)
        var failing = SpeechControl()
        _ = failing.press(at: at(0))
        failing.startFailed("x"); seen.insert(failing.phase)
        XCTAssertEqual(seen, Set(SpeechPhase.allCases))
    }

    func testEscapeOrTypingBeforeTheMicrophoneOpensCancelsTheStart() {
        var control = SpeechControl()
        _ = control.press(at: at(0))
        let escape = control.escape(at: at(0))
        XCTAssertTrue(escape.consumed)
        XCTAssertEqual(escape.effect, .cancelStart)
        XCTAssertEqual(control.phase, .idle)
        _ = control.press(at: at(1))
        XCTAssertEqual(control.typed(at: at(1)), .cancelStart)
        XCTAssertEqual(control.phase, .idle)
    }
}

final class SpeechControlWordsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 0)

    func testClock() {
        XCTAssertEqual(SpeechControlWords.clock(0), "0:00")
        XCTAssertEqual(SpeechControlWords.clock(42.9), "0:42")
        XCTAssertEqual(SpeechControlWords.clock(62), "1:02")
        XCTAssertEqual(SpeechControlWords.clock(3733), "1:02:13")
    }

    func testLabelAndValueSayTheState() {
        var control = SpeechControl()
        XCTAssertEqual(SpeechControlWords.label(control), "Dictate")
        XCTAssertEqual(SpeechControlWords.value(control, at: t0), "Not listening")
        _ = control.press(at: t0)
        control.started(at: t0)
        XCTAssertEqual(SpeechControlWords.label(control), "Pause dictation")
        XCTAssertEqual(
            SpeechControlWords.value(control, at: t0.addingTimeInterval(42)),
            "Listening, 42 seconds"
        )
        _ = control.press(at: t0.addingTimeInterval(65))
        _ = control.transcribed("one two three", error: nil)
        XCTAssertEqual(SpeechControlWords.label(control), "Resume dictation")
        XCTAssertEqual(SpeechControlWords.value(control, at: t0), "Paused, 1 minute 5 seconds")
        XCTAssertEqual(SpeechControlWords.menuTitle(control), "Resume Dictation")
    }

    func testStateChangesAreAnnouncedExceptIntoTheOpenMicrophone() {
        var control = SpeechControl()
        var before = control
        _ = control.press(at: t0)
        control.started(at: t0)
        XCTAssertNil(SpeechControlWords.announcement(from: before, to: control),
                     "VoiceOver would speak into the microphone; the value says Listening")
        XCTAssertEqual(SpeechControlWords.value(control, at: t0), "Listening, 0 seconds")
        _ = control.press(at: t0)
        before = control
        _ = control.transcribed("one two three", error: nil)
        XCTAssertEqual(SpeechControlWords.announcement(from: before, to: control), "Paused, 3 words inserted")
        before = control
        _ = control.finish(at: t0)
        XCTAssertEqual(SpeechControlWords.announcement(from: before, to: control), "Finished")

        var failing = SpeechControl()
        _ = failing.press(at: t0)
        before = failing
        failing.startFailed(SpeechControlWords.microphoneOff)
        XCTAssertEqual(
            SpeechControlWords.announcement(from: before, to: failing),
            "Recording failed: microphone access is off"
        )

        var download = SpeechControl()
        _ = download.press(at: t0)
        before = download
        download.startFailed(SpeechControlWords.downloadNotice)
        XCTAssertEqual(
            SpeechControlWords.announcement(from: before, to: download),
            "Recording failed: speech recognition needs a one-time 632 MB download.",
            "units keep their case"
        )
    }

    /// The interface names no speech model or publisher, and follows the writing rules.
    func testWordsNameNoModel() {
        var lines = [
            SpeechControlWords.idleTooltip, SpeechControlWords.microphoneOff, SpeechControlWords.downloadNotice,
            SpeechControlWords.downloadAction, SpeechControlWords.downloading, SpeechControlWords.ready,
            SpeechControlWords.microphoneUnavailable, SpeechControlWords.microphoneStopped,
            SpeechControlWords.nothingToSend, SpeechControlWords.starting,
        ]
        var control = SpeechControl()
        lines.append(SpeechControlWords.value(control, at: t0))
        _ = control.press(at: t0)
        control.startFailed("x")
        lines.append(SpeechControlWords.value(control, at: t0))
        for line in lines {
            for banned in ["Parakeet", "Whistle", "ANE", "Neural Engine", "NVIDIA", "Cactus", "local model", "model"] {
                XCTAssertFalse(line.localizedCaseInsensitiveContains(banned), "\(line) names \(banned)")
            }
            XCTAssertFalse(line.contains("\u{2014}"), line)
            XCTAssertFalse(line.contains("!"), line)
        }
    }

    func testVoiceOverGetsASoundBeforeTheMicrophoneOpens() {
        XCTAssertEqual(SpeechStartCue.plan(voiceOverRunning: true), .soundThenOpen)
        XCTAssertEqual(SpeechStartCue.plan(voiceOverRunning: false), .open)
    }
}
