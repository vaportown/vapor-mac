import XCTest
@testable import VaporMacCore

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

    /// Sleep, a call, another app taking the microphone, and a disconnected microphone each
    /// pause with their reason and never resume by themselves; an input change keeps
    /// listening and records a marker.
    func testInterruptionsPauseWithTheirReasonAndNeverResume() throws {
        let cases: [(CaptureSystemEvent, RecordingPauseReason)] = [(.willSleep, .sleep), (.call, .call), (.microphoneTaken, .microphoneTaken),
                                                                    (.microphoneDisconnected, .microphoneDisconnected)]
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
            rig.source.emit(TestAudio.loud(500))  // heard before the microphone closed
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
            XCTAssertEqual(state.recording.speechSamples, 48_000 + 1_500, "every sample delivered before the stop is kept")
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

    /// A writer more than 6 s behind: the newest audio is dropped and the recording pauses
    /// with a reason, rather than going on with a hole.
    func testFallingBehindPausesWithAReason() throws {
        let rig = CaptureRig(files: MemoryFileSystem())
        try rig.capture.start(id: id)
        for _ in 0..<100 { rig.source.emit(TestAudio.loud(1024)) }  // 6.4 s with no drain
        rig.capture.pump()
        XCTAssertEqual(rig.capture.status.phase, .paused)
        XCTAssertEqual(rig.capture.status.pauseReason, .captureLost)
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
