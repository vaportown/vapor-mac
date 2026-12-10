// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore

/// What a capture writes when the app goes (an `app_gone` line before the open piece closes,
/// then the pause its going causes), the input device's `input` lines, the pause for a user
/// switch, and a sleep held until the pause is on disk.
final class CaptureDepartureTests: XCTestCase {
    private let id = "rec_01JDEPART"

    /// A stub microphone that says which device it records from.
    private final class DeviceSource: CaptureAudioSource, CaptureInputDevice {
        let inner = StubSource()
        var inputUID: String? = "BuiltInMicrophoneDevice"
        var inputName: String? = "MacBook Pro Microphone"
        var rate: Int64 { inner.rate }
        func start(deliver: @escaping @Sendable (UnsafeBufferPointer<Float>) -> Void) throws { try inner.start(deliver: deliver) }
        func stop() { inner.stop() }
    }

    /// Events that note what the manifest held each time the capture said listening ended.
    private final class SleepEvents: CaptureSystemEvents {
        private var handler: (@Sendable (CaptureSystemEvent) -> Void)?
        var onEnded: (() -> Void)?
        private(set) var ended = 0
        func observe(_ handler: @escaping @Sendable (CaptureSystemEvent) -> Void) { self.handler = handler }
        func stopObserving() { handler = nil }
        func listeningEnded() {
            ended += 1
            onEnded?()
        }
        func send(_ event: CaptureSystemEvent) { handler?(event) }
    }

    private func entries(_ files: CaptureFileSystem) throws -> [ManifestEntry] {
        try RecordingConversion.entries(try files.readAll(RecordingFolder.manifestPath(id)!), identity: ManifestIdentity(id)).map(\.1)
    }

    private func capture(_ files: CaptureFileSystem, source: CaptureAudioSource, events: CaptureSystemEvents) -> ChunkedCapture {
        ChunkedCapture(switch: CaptureRig.on, files: files, source: source, clock: StubClock(), disk: StubDisk(), power: StubPower(),
                       events: events, settings: CaptureSettings(device: CaptureRig.device))
    }

    // MARK: The app's going

    func testALostAppIsWrittenBeforeTheOpenPieceClosesThenThePause() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: id)
        rig.feed(TestAudio.loud(TestAudio.seconds(2)))
        rig.capture.shutdown(.lost(cause: .invalidated, host: .xpc, serviceBuild: "48"))
        let lines = try entries(files)
        let gone = try XCTUnwrap(lines.firstIndex {
            if case .event(.appGone(.invalidated, .xpc, 32_000, "48"), _) = $0 { return true } else { return false }
        })
        let lastPiece = try XCTUnwrap(lines.lastIndex { if case .piece = $0 { return true } else { return false } })
        let pause = try XCTUnwrap(lines.firstIndex { $0.isPause(.vaporQuitUnexpectedly) })
        XCTAssertLessThan(gone, lastPiece, "app_gone comes before the open piece is closed")
        XCTAssertLessThan(lastPiece, pause)
        let state = try FolderReading(files, id: id).state
        XCTAssertEqual(state.recording.phase, .paused)
        XCTAssertEqual(state.recording.speechSamples, 32_000, "every sample delivered is kept")
        XCTAssertEqual(files.heldLocks, 0)
    }

    func testAQuitPausesWithItsOwnReasonAndNoAppGoneLine() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: id)
        rig.feed(TestAudio.loud(TestAudio.seconds(1)))
        rig.capture.shutdown(.quit)
        let lines = try entries(files)
        XCTAssertFalse(lines.contains { if case .event(.appGone, _) = $0 { return true } else { return false } })
        XCTAssertEqual(try FolderReading(files, id: id).state.recording.pauseReason, .vaporQuit)
    }

    /// A logout or shutdown stops the service before any goodbye: the recording says the
    /// service was stopped, not that Vapor quit unexpectedly.
    func testATerminationPausesAsTheServiceStopped() throws {
        for cause in [AppGoneCause.terminated, .terminationImminent] {
            let files = MemoryFileSystem()
            let rig = CaptureRig(files: files)
            try rig.capture.start(id: id)
            rig.feed(TestAudio.loud(TestAudio.seconds(1)))
            rig.capture.shutdown(.lost(cause: cause, host: .xpc, serviceBuild: "48"))
            XCTAssertEqual(try FolderReading(files, id: id).state.recording.pauseReason, .serviceStopped, cause.rawValue)
            XCTAssertEqual(TranscriptNote.notes(in: try entries(files)).map(\.reason), [.serviceStopped])
        }
    }

    /// A paused recording keeps its own pause; the loss is still written.
    func testALossWhilePausedIsWrittenAndThePauseKept() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: id)
        rig.feed(TestAudio.loud(TestAudio.seconds(1)))
        rig.capture.pause(.toggle)
        rig.capture.shutdown(.lost(cause: .terminationImminent, host: .xpc, serviceBuild: "48"))
        let lines = try entries(files)
        XCTAssertTrue(lines.contains { if case .event(.appGone(.terminationImminent, _, _, _), _) = $0 { return true } else { return false } })
        XCTAssertEqual(try FolderReading(files, id: id).state.recording.pauseReason, .toggle)
    }

    /// The scan's offer says what happened, at the speech time the recording stopped, and the
    /// manifest's notes for the transcript say when.
    func testTheOfferAndTheTranscriptNoteSayTheAppQuitUnexpectedly() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: id)
        rig.feed(TestAudio.loud(TestAudio.seconds(2)))
        rig.capture.shutdown(.lost(cause: .invalidated, host: .xpc, serviceBuild: "48"))
        let offer = try XCTUnwrap(try RecordingRecovery.scan(CaptureRig.on, files: files, device: CaptureRig.device).first)
        XCTAssertEqual(offer.pauseReason, .vaporQuitUnexpectedly)
        XCTAssertEqual(offer.notice, "A recording was interrupted at 0:02 when Vapor quit unexpectedly. Recover it?")
        let notes = TranscriptNote.notes(in: try entries(files))
        XCTAssertEqual(notes.map(\.atMs), [2_000])
        XCTAssertEqual(notes.map(\.reason), [.vaporQuitUnexpectedly])

        var quit = offer
        quit.pauseReason = .vaporQuit
        XCTAssertEqual(quit.notice, "A recording was paused at 0:02 when Vapor quit. Recover it?")
        quit.pauseReason = .serviceStopped
        XCTAssertEqual(quit.notice, "A recording was interrupted at 0:02 when Vapor's speech service was stopped. Recover it?")
        quit.pauseReason = .toggle
        XCTAssertNil(quit.notice, "only the app's going gets a notice")
        quit.pauseReason = .vaporQuitUnexpectedly
        quit.offer = .fromAnotherDevice
        XCTAssertNil(quit.notice, "nothing to recover here")
    }

    // MARK: The input device

    func testEachListeningRunNamesItsDeviceBeforeItsFirstPieceAndAfterAChange() throws {
        let files = MemoryFileSystem()
        let source = DeviceSource(), events = StubEvents()
        let capture = capture(files, source: source, events: events)
        try capture.start(id: id)
        XCTAssertEqual(capture.inputName, "MacBook Pro Microphone")
        source.inner.emit(TestAudio.loud(TestAudio.seconds(1)))
        capture.pump()
        source.inputUID = "AppleUSBAudioEngine:Vendor:Mic:1"
        events.send(.inputChanged)
        source.inner.emit(TestAudio.loud(TestAudio.seconds(1)))
        capture.pump()
        capture.pause(.toggle)
        XCTAssertNil(capture.inputName, "no name while not listening")
        try capture.resume()
        source.inner.emit(TestAudio.loud(TestAudio.seconds(1)))
        capture.finish()
        let lines = try entries(files)
        let inputs = lines.enumerated().compactMap { index, entry -> (Int, String)? in
            if case .event(.input(let uid), _) = entry { return (index, uid) } else { return nil }
        }
        XCTAssertEqual(inputs.map(\.1), ["BuiltInMicrophoneDevice", "AppleUSBAudioEngine:Vendor:Mic:1", "AppleUSBAudioEngine:Vendor:Mic:1"])
        let firstPiece = try XCTUnwrap(lines.firstIndex { if case .piece = $0 { return true } else { return false } })
        XCTAssertLessThan(inputs[0].0, firstPiece)
        XCTAssertEqual(lines[inputs[1].0 - 1].recordingEvent, .routeChanged, "the new device follows route_changed")
        let resume = try XCTUnwrap(lines.firstIndex { $0.recordingEvent == .resume })
        let pieceAfterResume = try XCTUnwrap(lines[resume...].firstIndex { if case .piece = $0 { return true } else { return false } })
        XCTAssertTrue((resume..<pieceAfterResume).contains(inputs[2].0), "the resumed run names its device before its first piece")
    }

    func testADeviceWithoutAPlainUIDIsHashedOrLeftOut() throws {
        let files = MemoryFileSystem()
        let source = DeviceSource(), events = StubEvents()
        source.inputUID = "Micrófono \"externo\""
        let capture = capture(files, source: source, events: events)
        try capture.start(id: id)
        capture.finish()
        let uids = try entries(files).compactMap { entry -> String? in if case .event(.input(let uid), _) = entry { return uid } else { return nil } }
        #if canImport(CryptoKit)
        XCTAssertEqual(uids.count, 1)
        XCTAssertTrue(uids[0].hasPrefix("sha256:") && uids[0].utf8.count == 39 && ManifestInput.isValid(uids[0]), uids[0])
        XCTAssertFalse(uids[0].contains("Micr"))
        #else
        XCTAssertEqual(uids, [], "no hash here, so no line")
        #endif
    }

    // MARK: The user switch and sleep

    func testAUserSwitchPausesTheRecording() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: id)
        rig.feed(TestAudio.loud(TestAudio.seconds(1)))
        rig.events.send(.sessionSwitched)
        rig.capture.pump()
        XCTAssertEqual(rig.capture.status.phase, .paused)
        XCTAssertEqual(try FolderReading(files, id: id).state.recording.pauseReason, .sessionSwitched)
    }

    /// The source that holds the Mac's sleep is told to let it go only once the pause is on
    /// disk.
    func testASleepIsLetGoOnlyAfterThePauseIsWritten() throws {
        let files = MemoryFileSystem()
        let source = StubSource(), events = SleepEvents()
        let capture = capture(files, source: source, events: events)
        try capture.start(id: id)
        source.emit(TestAudio.loud(TestAudio.seconds(1)))
        capture.pump()
        var seen: [RecordingState] = []
        events.onEnded = { [files, id] in
            if let state = try? FolderReading(files, id: id).state.recording { seen.append(state) }
        }
        events.send(.willSleep)
        XCTAssertEqual(events.ended, 0, "nothing is let go before the capture looks")
        capture.pump()
        XCTAssertGreaterThanOrEqual(events.ended, 1)
        XCTAssertEqual(seen.first?.phase, .paused)
        XCTAssertEqual(seen.first?.pauseReason, .sleep)
        XCTAssertEqual(seen.first?.speechSamples, 16_000)
    }

    func testTheSleepHoldWaitsOnlyWhileListeningAndNeverPastItsLimit() {
        var hold = CaptureSleepHold<Int>()
        XCTAssertEqual(hold.willSleep(1, listening: false, now: 0), 1, "nothing listens: at once")
        XCTAssertFalse(hold.isHolding)
        XCTAssertNil(hold.willSleep(2, listening: true, now: 0))
        XCTAssertNil(hold.willSleep(3, listening: true, now: 5))
        XCTAssertEqual(hold.nextDeadline, CaptureSleepHold<Int>.maxHoldMs)
        XCTAssertEqual(hold.expired(now: CaptureSleepHold<Int>.maxHoldMs - 1), [])
        XCTAssertEqual(hold.expired(now: CaptureSleepHold<Int>.maxHoldMs), [2])
        XCTAssertTrue(hold.isHolding)
        XCTAssertEqual(hold.release(), [3])
        XCTAssertFalse(hold.isHolding)
        XCTAssertEqual(hold.release(), [])
        XCTAssertLessThan(CaptureSleepHold<Int>.maxHoldMs, 30_000, "under the system's own wait")
    }
}

private extension ManifestEntry {
    func isPause(_ reason: RecordingPauseReason) -> Bool {
        if case .event(.pause(reason), _) = self { return true } else { return false }
    }

    var recordingEvent: RecordingEvent? {
        if case .event(let event, _) = self { return event.recordingEvent } else { return nil }
    }
}
