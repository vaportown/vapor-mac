// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporSpeechCore

final class ChunkedCaptureTests: XCTestCase {
    private let id = "rec_01JCAPTURE"

    private func expectedPieces(stops: [Int64], silences: [SampleRange]) -> [(range: SampleRange, kind: CutKind)] {
        CutRules.standard.pieces(stops: stops, silences: silences)
    }

    /// 65 s of talk with a 400 ms pause every 23 s, then Done: the pieces are the ones the cut
    /// rules give offline, each chunk file holds exactly its piece, and the manifest replays
    /// with no damage.
    func testTalkBecomesChunksAndLines() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: id)
        XCTAssertEqual(rig.capture.status.phase, .listening)
        XCTAssertTrue(rig.power.held)
        let audio = TestAudio.talk(seconds: 65)
        rig.feed(audio)
        rig.capture.finish()
        XCTAssertEqual(rig.capture.status.phase, .processing)
        XCTAssertNil(rig.capture.status.failure)
        XCTAssertFalse(rig.power.held)
        XCTAssertEqual(files.heldLocks, 0, "the folder is let go for the recogniser")

        let reading = try FolderReading(files, id: id)
        XCTAssertEqual(reading.replay.damage, [])
        let pieces = reading.state.orderedPieces
        let silences = [SampleRange(368_000, 374_400), SampleRange(742_400, 748_800)]
        let expected = expectedPieces(stops: [Int64(audio.count)], silences: silences)
        XCTAssertEqual(pieces.map(\.range), expected.map(\.range))
        XCTAssertEqual(pieces.map(\.kind), expected.map(\.kind))
        XCTAssertEqual(pieces.map(\.kind), [.silence, .silence, .stop])
        for piece in pieces { XCTAssertEqual(reading.chunkSamples[piece.index], piece.range.length) }
        XCTAssertEqual(reading.state.recording.speechSamples, Int64(audio.count))
        // The samples are the audio, as 16-bit little endian after the header.
        let chunk = files.data(RecordingFolder.chunkPath(id, 0)!)!
        XCTAssertEqual(Array(chunk.prefix(CAFAudio.headerBytes)), CAFAudio.header(rate: 16_000))
        XCTAssertEqual(Array(chunk[CAFAudio.headerBytes..<(CAFAudio.headerBytes + 4)]), [0x66, 0x26, 0x9A, 0xD9], "0.3 and -0.3")
    }

    /// Talk with no pause: a forced cut every 30 s exactly.
    func testTalkWithoutAPauseIsCutAtThirtySeconds() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: id)
        rig.feed(TestAudio.loud(TestAudio.seconds(70)))
        rig.capture.pause(.toggle)
        let pieces = try FolderReading(files, id: id).state.orderedPieces
        XCTAssertEqual(pieces.map(\.kind), [.forced, .forced, .stop])
        XCTAssertEqual(pieces.map(\.range.length), [480_000, 480_000, 160_000])
    }

    /// Pause and resume: the open piece closes at the pause, the microphone closes, and the
    /// next piece continues the sample count, in a new chunk file.
    func testPauseClosesThePieceAndResumeContinues() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: id)
        rig.feed(TestAudio.loud(TestAudio.seconds(5)))
        rig.capture.pause(.toggle)
        XCTAssertEqual(rig.capture.status.phase, .paused)
        XCTAssertEqual(rig.capture.status.pauseReason, .toggle)
        XCTAssertFalse(rig.source.isRunning)
        XCTAssertFalse(rig.power.held)
        try rig.capture.resume()
        XCTAssertTrue(rig.power.held)
        rig.feed(TestAudio.loud(TestAudio.seconds(3)))
        rig.capture.finish()
        let state = try FolderReading(files, id: id).state
        XCTAssertEqual(state.orderedPieces.map(\.range), [SampleRange(0, 80_000), SampleRange(80_000, 128_000)])
        XCTAssertEqual(state.pauses, [80_000])
        XCTAssertEqual(rig.source.starts, 2)
    }

    /// Sleep, a call, another app taking the microphone, a disconnected microphone, and a
    /// device change each pause with their own reason and never resume by themselves; an
    /// input change keeps listening and records a marker. Audio delivered after the event and
    /// before the microphone closed is a gap, never part of the piece before it.
    func testInterruptionsPauseWithTheirReasonAndNeverResume() throws {
        let cases: [(CaptureSystemEvent, RecordingPauseReason)] = [(.willSleep, .sleep), (.call, .call), (.microphoneTaken, .microphoneTaken),
                                                                    (.microphoneDisconnected, .microphoneDisconnected),
                                                                    (.deviceChanged, .deviceChanged)]
        for (event, reason) in cases {
            let files = MemoryFileSystem()
            let rig = CaptureRig(files: files)
            try rig.capture.start(id: id)
            rig.feed(TestAudio.loud(TestAudio.seconds(2)))
            rig.events.send(.inputChanged)
            rig.feed(TestAudio.loud(TestAudio.seconds(1)))
            XCTAssertEqual(rig.capture.status.phase, .listening, "an input change keeps listening")
            rig.source.emit(TestAudio.loud(1_000))
            rig.events.send(event)
            rig.source.emit(TestAudio.loud(500))  // heard after the event, before the microphone closed
            rig.capture.pump()
            XCTAssertEqual(rig.capture.status.phase, .paused, "\(event)")
            XCTAssertEqual(rig.capture.status.pauseReason, reason)
            XCTAssertFalse(rig.power.held, "released before the Mac sleeps")
            XCTAssertFalse(rig.source.isRunning)
            rig.feed(TestAudio.loud(TestAudio.seconds(5)))
            rig.capture.pump()
            XCTAssertEqual(rig.capture.status.phase, .paused, "nothing resumes by itself")
            let state = try FolderReading(files, id: id).state
            XCTAssertEqual(state.recording.routeChanges, 1)
            XCTAssertEqual(state.recording.speechSamples, 48_000 + 1_000, "every sample delivered before the event is kept")
            XCTAssertEqual(state.recording.droppedSamples, 500, "what came after it is a recorded gap")
            XCTAssertEqual(state.orderedPieces.last?.range.to, 49_000)
            XCTAssertEqual(state.endSample, 49_500)
        }
    }

    /// Under 500 MB free nothing starts and nothing is written; under 2 GB a warning shows.
    func testLowDiskRefusesToStartAndWarns() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        rig.disk.available = 499_999_999
        XCTAssertThrowsError(try rig.capture.start(id: id)) { XCTAssertEqual($0 as? CaptureError, .diskLow(available: 499_999_999)) }
        XCTAssertEqual(files.operations, 0)
        XCTAssertEqual(rig.source.starts, 0)
        let warned = CaptureRig(files: MemoryFileSystem())
        warned.disk.available = 1_000_000_000
        try warned.capture.start(id: id)
        XCTAssertTrue(warned.capture.status.diskWarning)
    }

    /// Free space falling under 500 MB while listening pauses with "disk almost full" at the
    /// next check, never a silent stop; resuming is refused until space is back.
    func testLowDiskWhileListeningPausesWithAReason() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: id)
        rig.feed(TestAudio.loud(TestAudio.seconds(4)))
        rig.disk.available = 100_000_000
        rig.feed(TestAudio.loud(TestAudio.seconds(12)))
        XCTAssertEqual(rig.capture.status.phase, .paused)
        XCTAssertEqual(rig.capture.status.pauseReason, .diskLow)
        XCTAssertNil(rig.capture.status.failure)
        XCTAssertThrowsError(try rig.capture.resume()) { XCTAssertEqual($0 as? CaptureError, .diskLow(available: 100_000_000)) }
        XCTAssertEqual(rig.capture.status.phase, .paused)
        rig.disk.available = 10_000_000_000
        try rig.capture.resume()
        XCTAssertEqual(rig.capture.status.phase, .listening)
        let state = try FolderReading(files, id: id).state
        XCTAssertEqual(state.recording.speechSamples, state.endSample)
        XCTAssertLessThanOrEqual(state.endSample, Int64(TestAudio.seconds(16)))
    }

    /// The microphone refusing to start: nothing was captured, so the recording failed.
    func testASourceThatFailsToStartLeavesAFailedRecording() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        rig.source.failStart = true
        XCTAssertThrowsError(try rig.capture.start(id: id))
        XCTAssertEqual(try FolderReading(files, id: id).state.recording.phase, .failed)
        XCTAssertFalse(rig.power.held)
        XCTAssertEqual(files.heldLocks, 0)
    }

    /// A writer more than 6 s behind: the audio that does not fit is dropped, the piece ends
    /// where the loss began, a gap line records the lost samples, the status says so, and
    /// listening goes on in a new piece that starts after them.
    func testFallingBehindEndsThePieceAndRecordsAGap() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: id)
        rig.feed(TestAudio.loud(TestAudio.seconds(2)))
        for _ in 0..<100 { rig.source.emit(TestAudio.loud(1024)) }  // 6.4 s with no drain
        rig.capture.pump()
        XCTAssertEqual(rig.capture.status.phase, .listening)
        let dropped = Int64(100 * 1024 - 93 * 1024)
        XCTAssertEqual(rig.capture.status.droppedSamples, dropped)
        XCTAssertEqual(rig.capture.status.gaps, 1)
        rig.feed(TestAudio.loud(TestAudio.seconds(3)))
        rig.capture.finish()
        let state = try FolderReading(files, id: id).state
        let before = Int64(32_000 + 93 * 1024)
        XCTAssertEqual(state.orderedPieces.map(\.range), [SampleRange(0, before), SampleRange(before + dropped, before + dropped + 48_000)])
        XCTAssertEqual(state.recording.speechSamples + state.recording.droppedSamples, state.endSample, "positions keep matching time")
    }

    /// The queue never joins the two sides of a gap: 100 queued, 30 dropped, 25 taken, then
    /// 20 offered while still behind are dropped into the same gap.
    func testTheQueueKeepsAGapWhole() {
        let queue = CapturePendingQueue(capacity: 100)
        var buffer = [Float](repeating: 0, count: 25)
        func offer(_ n: Int) { [Float](repeating: 0.1, count: n).withUnsafeBufferPointer { _ = queue.offer($0) } }
        func take() -> CapturePendingQueue.Item { buffer.withUnsafeMutableBufferPointer { queue.take(into: $0) } }
        offer(100)
        offer(30)
        XCTAssertEqual(take(), .samples(25))
        offer(20)
        XCTAssertEqual(take(), .samples(25))
        XCTAssertEqual(take(), .samples(25))
        XCTAssertEqual(take(), .samples(25))
        XCTAssertEqual(take(), .gap(50))
        XCTAssertEqual(take(), .empty)
        offer(10)
        XCTAssertEqual(take(), .samples(10), "after the gap is taken, audio is queued again")
        XCTAssertEqual(queue.highWater, 100)
    }

    /// Control events are never dropped and never wait behind audio: under a storm of input
    /// changes and a full queue, the first pausing event is still there, shown at once, and
    /// the queue's memory is what it was.
    func testControlEventsAreNeverDroppedAndTheQueueIsBounded() {
        let queue = CapturePendingQueue(capacity: 1_000)
        let bytes = queue.bytes
        var buffer = [Float](repeating: 0, count: 4_096)
        for round in 0..<10_000 {
            queue.offer(.inputChanged)
            [Float](repeating: 0.1, count: 997).withUnsafeBufferPointer { _ = queue.offer($0) }
            if round == 5_000 { queue.offer(.willSleep) }
            queue.offer(.call)
        }
        XCTAssertEqual(queue.bytes, bytes)
        XCTAssertEqual(queue.pauseRequested, .call, "the first pausing event wins")
        var items: [CapturePendingQueue.Item] = []
        while true {
            let item = buffer.withUnsafeMutableBufferPointer { queue.take(into: $0) }
            if item == .empty { break }
            items.append(item)
        }
        XCTAssertEqual(items.filter { if case .pause = $0 { return true } else { return false } }, [.pause(.call)])
        XCTAssertEqual(items.filter { $0 == .inputChanged }.count, 1, "input changes merge into one mark")
        XCTAssertLessThanOrEqual(queue.highWater, queue.capacity)
    }

    /// A sleep the owner pumps only after wake: the piece ends where the sleep was announced,
    /// and the audio queued after it is a gap, not part of the piece.
    func testALateHandledSleepEndsThePieceWhereItWasAnnounced() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: id)
        rig.feed(TestAudio.loud(TestAudio.seconds(3)))
        rig.source.emit(TestAudio.loud(4_000))
        rig.events.send(.willSleep)
        for _ in 0..<20 { rig.source.emit(TestAudio.loud(1024)) }  // after wake, before the pump
        rig.capture.pump()
        let state = try FolderReading(files, id: id).state
        XCTAssertEqual(state.recording.pauseReason, .sleep)
        XCTAssertEqual(state.orderedPieces.last?.range.to, 52_000)
        XCTAssertEqual(state.recording.droppedSamples, 20 * 1024)
        XCTAssertEqual(state.pauses, [SampleCount(52_000 + 20 * 1024)])
    }

    /// Dropping a listening capture, or calling `shutdown`, closes the microphone, removes the
    /// observer, releases the idle-sleep assertion and the folder's lock, and keeps the audio
    /// in a paused recording.
    func testDroppingACaptureLetsEverythingGo() throws {
        for explicit in [false, true] {
            let files = MemoryFileSystem()
            let source = StubSource(), power = StubPower(), events = StubEvents()
            var capture: ChunkedCapture? = ChunkedCapture(switch: CaptureRig.on, files: files, source: source, clock: StubClock(),
                                                          disk: StubDisk(), power: power, events: events,
                                                          settings: CaptureSettings(device: CaptureRig.device))
            try capture?.start(id: id)
            source.emit(TestAudio.loud(TestAudio.seconds(2)))
            capture?.pump()
            XCTAssertTrue(power.held && source.isRunning && events.observing)
            if explicit { capture?.shutdown() }
            capture = nil
            XCTAssertFalse(source.isRunning, "explicit \(explicit)")
            XCTAssertFalse(events.observing)
            XCTAssertFalse(power.held)
            XCTAssertEqual(power.doubleCalls, 0)
            XCTAssertEqual(files.heldLocks, 0)
            let state = try FolderReading(files, id: id).state
            XCTAssertEqual(state.recording.phase, .paused)
            // Dropped or shut down with no departure: no cause is known, so no `app_gone` line.
            XCTAssertEqual(state.recording.pauseReason, .vaporQuitUnexpectedly)
            XCTAssertEqual(state.recording.speechSamples, 32_000)
        }
    }

    /// Discard writes its line (asking first past 30 s) and lets the folder go; the audio
    /// stays on disk until the trash rule removes it.
    func testDiscardWritesItsLineAndKeepsTheBytes() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: id)
        rig.feed(TestAudio.loud(TestAudio.seconds(31)))
        XCTAssertThrowsError(try rig.capture.discard(confirmed: true)) { XCTAssertEqual($0 as? CaptureError, .notPaused(.listening)) }
        rig.capture.pause(.toggle)
        XCTAssertThrowsError(try rig.capture.discard(confirmed: false)) {
            XCTAssertEqual($0 as? CaptureError, .refused(.event(.needsConfirmation)))
        }
        try rig.capture.discard(confirmed: true)
        XCTAssertEqual(files.heldLocks, 0)
        let reading = try FolderReading(files, id: id)
        XCTAssertEqual(reading.state.recording.phase, .discarded)
        XCTAssertEqual(reading.chunkSamples.values.reduce(0, +), Int64(TestAudio.seconds(31)), "the bytes stay")
    }

    /// The two Mac sources as one: observed in order, stopped in reverse, and either one's
    /// pausing event pauses.
    func testCombinedEventsReachTheCapture() throws {
        let first = StubEvents(), second = StubEvents()
        let rig = CaptureRig(files: MemoryFileSystem())
        let capture = ChunkedCapture(switch: CaptureRig.on, files: rig.files, source: rig.source, clock: rig.clock, disk: rig.disk,
                                     power: rig.power, events: CombinedSystemEvents([first, second]),
                                     settings: CaptureSettings(device: CaptureRig.device))
        try capture.start(id: id)
        XCTAssertTrue(first.observing && second.observing)
        second.send(.willSleep)
        first.send(.deviceChanged)
        capture.pump()
        XCTAssertEqual(capture.status.pauseReason, .sleep)
        XCTAssertFalse(first.observing || second.observing)
    }

    /// A recording that is not new is never started over: its folder is there.
    func testAnExistingRecordingIsNeverStartedOver() throws {
        let files = MemoryFileSystem()
        let first = CaptureRig(files: files)
        try first.capture.start(id: id)
        first.capture.finish()
        let second = CaptureRig(files: files)
        XCTAssertThrowsError(try second.capture.start(id: id)) { XCTAssertEqual($0 as? CaptureError, .exists) }
        XCTAssertThrowsError(try second.capture.start(id: "rec_../x"))
    }

    /// The lock can go away before the grace period, or at any time between later checks.
    func testLaunchScanShowsClosingAtTheDeadlineAndChecksOnlyPendingRecordings() throws {
        let files = MemoryFileSystem()
        let first = CaptureRig(files: files), second = CaptureRig(files: files)
        let early = "rec_01JEARLY", late = "rec_01JLATE"
        try first.capture.start(id: early)
        try second.capture.start(id: late)
        let now = ContinuousClock.now
        let before = files.log.count
        var scan = try RecordingRecovery.LaunchScan(CaptureRig.on, files: files, device: CaptureRig.device, at: now)
        XCTAssertTrue(scan.offers.isEmpty)
        XCTAssertTrue(scan.closing.isEmpty)
        XCTAssertEqual(scan.nextCheck, now + .seconds(10))
        scan.ownerMayHaveClosed(early)
        scan.check(at: now + .seconds(9))
        XCTAssertTrue(scan.closing.isEmpty)
        XCTAssertFalse(files.log[before...].contains { $0.kind == "read" })
        first.capture.shutdown()
        scan.ownerMayHaveClosed(early)
        XCTAssertEqual(scan.offers.map(\.id), [early])
        XCTAssertTrue(scan.closing.isEmpty)
        XCTAssertEqual(scan.nextCheck, now + .seconds(10))
        scan.check(at: now + .seconds(10))
        XCTAssertEqual(scan.closing, [late])
        XCTAssertEqual(scan.nextCheck, now + .seconds(15))
        second.capture.shutdown()
        let waiting = files.log.count
        scan.check(at: now + .seconds(14))
        scan.ownerMayHaveClosed("rec_01JUNKNOWN")
        XCTAssertEqual(files.log.count, waiting)
        scan.check(at: now + .seconds(15))
        XCTAssertTrue(scan.closing.isEmpty)
        XCTAssertEqual(scan.offers.map(\.id), [early, late])
        XCTAssertNil(scan.nextCheck)
        XCTAssertFalse(files.log[waiting...].contains { $0.path.components.first == early })
    }

    func testLaunchScanDoesNothingWhenOffAndRetiresFinalRecordingsOnRelease() throws {
        let files = MemoryFileSystem(), now = ContinuousClock.now
        XCTAssertThrowsError(try RecordingRecovery.LaunchScan(.off, files: files, device: CaptureRig.device, at: now))
        XCTAssertTrue(files.touched.isEmpty)
        let owner = CaptureRig(files: files)
        try owner.capture.start(id: id)
        var scan = try RecordingRecovery.LaunchScan(CaptureRig.on, files: files, device: CaptureRig.device, at: now)
        scan.check(at: now + .seconds(10))
        XCTAssertEqual(scan.closing, [id])
        owner.capture.pause(.toggle)
        try owner.capture.discard(confirmed: true)
        scan.ownerMayHaveClosed(id)
        XCTAssertTrue(scan.closing.isEmpty)
        XCTAssertTrue(scan.offers.isEmpty)
        XCTAssertNil(scan.nextCheck)
    }

    /// A recording another process holds is not opened, and the scan leaves it alone.
    func testARecordingInUseIsLeftAlone() throws {
        let files = MemoryFileSystem()
        let owner = CaptureRig(files: files)
        try owner.capture.start(id: id)
        owner.feed(TestAudio.loud(TestAudio.seconds(2)))
        XCTAssertEqual(try RecordingRecovery.scan(CaptureRig.on, files: files, device: CaptureRig.device), [])
        let other = CaptureRig(files: files)
        XCTAssertThrowsError(try other.capture.open(id: id)) { XCTAssertEqual($0 as? CaptureError, .inUse) }
        XCTAssertThrowsError(try RecordingRecovery.markInterrupted(CaptureRig.on, id: id, files: files, device: CaptureRig.device,
                                                                   clock: StubClock())) { XCTAssertEqual($0 as? CaptureError, .inUse) }
    }

    /// Memory is fixed once listening starts: the buffers are the same size after a minute
    /// as after a second.
    func testBuffersDoNotGrowWithTheRecording() throws {
        let rig = CaptureRig(files: MemoryFileSystem())
        try rig.capture.start(id: id)
        rig.feed(TestAudio.talk(seconds: 1))
        let early = rig.capture.bufferBytes
        rig.feed(TestAudio.talk(seconds: 70, pauseEvery: 3))
        XCTAssertEqual(rig.capture.bufferBytes, early)
        XCTAssertLessThan(early, 1_000_000, "6 s of pending audio, 250 ms of drain, and the hold-back")
    }
}
