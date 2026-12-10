// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore

/// Stops capture between every pair of file operations, then runs recovery as the next
/// launch would, records on, stops again, and recovers again, checking what the folder keeps.
///
/// A crash freezes the disk at the operation it stops: nothing after it reaches the disk. So
/// the folder a crash at operation n leaves is the folder just before operation n runs, with
/// a random part of what was written but not forced kept. One run of the session gives that
/// folder at every operation; a sample of real stopped runs checks that they leave exactly
/// the same folder, and a sample of runs where one operation fails and the disk works again
/// checks that capture stops itself cleanly. `CaptureExhaustiveTests` runs the real stops at
/// every operation, in the long-run job.
class CaptureKillChecks: XCTestCase {
    let id = "rec_01JKILL"
    /// 8 kHz, so a 30 s piece is half the samples.
    let rate: Int64 = 8_000

    static let audio: (talk: [Float], long: [Float], short: [Float], end: [Float]) = (
        TestAudio.talk(seconds: 26, pauseEvery: 21, rate: 8_000), TestAudio.loud(TestAudio.seconds(35, rate: 8_000)),
        TestAudio.loud(TestAudio.seconds(3, rate: 8_000)), TestAudio.talk(seconds: 2.5, pauseEvery: 1, rate: 8_000)
    )

    func rig(_ files: CaptureFileSystem) -> CaptureRig { CaptureRig(files: files, rate: rate) }

    /// One recording: a cut in a pause, a forced cut, a gesture pause, a resume, sleep, a
    /// resume, and Done. Every call is made whatever happened before, as an owner that has
    /// not noticed would.
    func session(_ rig: CaptureRig) {
        do { try rig.capture.start(id: id) } catch { return }
        rig.feed(Self.audio.talk)
        rig.feed(Self.audio.long)
        rig.capture.pause(.toggle)
        try? rig.capture.resume()
        rig.feed(Self.audio.short)
        rig.events.send(.willSleep)
        rig.capture.pump()
        try? rig.capture.resume()
        rig.feed(Self.audio.end)
        rig.capture.finish()
    }

    var cleanOperations: Int {
        let files = MemoryFileSystem()
        session(rig(files))
        return files.operations
    }

    /// What a launch finds after a stop, given the folder as the disk kept it. Returns how
    /// many chunk files held no audio (an empty or header-only file), counted, not skipped.
    @discardableResult
    func checkRecovery(_ files: MemoryFileSystem, point: Int, again: Bool = true, file: StaticString = #filePath,
                       line: UInt = #line) throws -> Int {
        let at = "\(context)operation \(point)"
        let before = try FolderReading(files, id: id)
        let offers = try RecordingRecovery.scan(CaptureRig.on, files: files, device: CaptureRig.device)
        guard let header = before.state.header else {
            // The begin line never reached the disk: no audio did either.
            XCTAssertEqual(before.chunkSamples.values.reduce(0, +), 0, at, file: file, line: line)
            return before.chunkSamples.count
        }
        XCTAssertEqual(header.device, CaptureRig.device)
        XCTAssertEqual(offers.map(\.id), before.state.recording.phase.isFinal ? [] : [id], at, file: file, line: line)
        let unnamedBefore = before.chunkSamples.filter { $0.value > 0 && before.state.pieces[$0.key] == nil }.values.reduce(0, +)
        if let offer = offers.first {
            XCTAssertEqual(offer.offer, .recover, at, file: file, line: line)
            XCTAssertEqual(offer.closedSamples, before.state.recording.speechSamples, at, file: file, line: line)
            XCTAssertEqual(offer.openSamples, unnamedBefore, "\(at): the offer counts every chunk holding unnamed audio", file: file, line: line)
        }
        try RecordingRecovery.markInterrupted(CaptureRig.on, id: id, files: files, device: CaptureRig.device, clock: StubClock())
        let after = try FolderReading(files, id: id)
        let empty = try checkFolder(after, before: before, at: at, file: file, line: line)
        guard after.state.recording.phase == .interrupted else { return empty }

        // Recover and record on: the new piece takes an index no file or line has used.
        let used = Set(after.chunkSamples.keys).union(after.replay.pieceIndicesSeen)
        try RecordingRecovery.recover(CaptureRig.on, id: id, files: files, device: CaptureRig.device, clock: StubClock())
        guard try FolderReading(files, id: id).state.recording.phase == .paused else { return empty }
        let rig = rig(files)
        try rig.capture.open(id: id)
        try rig.capture.resume()
        guard again else {
            rig.feed(TestAudio.loud(Int(rate / 2)))
            rig.capture.finish()
            XCTAssertNil(rig.capture.status.failure, at, file: file, line: line)
            let final = try FolderReading(files, id: id)
            XCTAssertEqual(final.replay.damage, [], at, file: file, line: line)
            let new = Set(final.state.pieces.keys).subtracting(after.state.pieces.keys)
            XCTAssertEqual(new.count, 1, at, file: file, line: line)
            XCTAssertTrue(new.isDisjoint(with: used), "\(at): an index was reused", file: file, line: line)
            return empty
        }
        // Stop again inside the first piece after the recovery, and recover a second time.
        var rng = SeededGenerator(seed: UInt64(point) &* 0x2545_F491)
        files.failAt = files.operations + rng.int(1...40)
        files.failure = .crash
        rig.feed(TestAudio.loud(Int(rate) * 10))
        let second = files.crashImage(&rng)
        let secondBefore = try FolderReading(second, id: id)
        try RecordingRecovery.markInterrupted(CaptureRig.on, id: id, files: second, device: CaptureRig.device, clock: StubClock())
        let secondAfter = try FolderReading(second, id: id)
        let moreEmpty = try checkFolder(secondAfter, before: secondBefore, at: "\(at), second stop", file: file, line: line)
        let new = Set(secondAfter.state.pieces.keys).subtracting(after.state.pieces.keys)
        XCTAssertTrue(new.isDisjoint(with: used), "\(at): an index was reused after the second stop", file: file, line: line)
        return empty + moreEmpty
    }

    /// After the crash path: a clean manifest, every piece line kept, every chunk holding
    /// audio named whole, and no file without audio named. Returns the files without audio.
    func checkFolder(_ after: FolderReading, before: FolderReading, at: String, file: StaticString, line: UInt) throws -> Int {
        XCTAssertEqual(after.replay.damage, [], "\(at): recovery leaves a clean manifest", file: file, line: line)
        XCTAssertEqual(after.replay.tornTailBytes, 0, at, file: file, line: line)
        for piece in before.state.orderedPieces {
            XCTAssertEqual(after.state.pieces[piece.index]?.range, piece.range, at, file: file, line: line)
        }
        var empty = 0
        for (index, samples) in after.chunkSamples {
            if samples > 0 {
                XCTAssertEqual(after.state.pieces[index]?.range.length, samples, "\(at): chunk \(index) is named whole", file: file, line: line)
            } else {
                empty += 1
                XCTAssertNil(after.state.pieces[index], "\(at): chunk \(index) holds no audio and is no piece", file: file, line: line)
            }
        }
        for piece in after.state.orderedPieces {
            XCTAssertEqual(after.chunkSamples[piece.index], piece.range.length, at, file: file, line: line)
        }
        XCTAssertEqual(after.state.recording.speechSamples, after.chunkSamples.values.reduce(0, +),
                       "\(at): every sample on disk is in a piece", file: file, line: line)
        XCTAssertFalse([.listening, .paused, .processing].contains(after.state.recording.phase), at, file: file, line: line)
        return empty
    }

    /// Prefixed to every failure message: the seed of a sampled run.
    var context = ""

    /// Crashes at `points` (every operation when nil), each recovered twice.
    func checkEveryCrash(points wanted: Set<Int>?) throws {
        let files = MemoryFileSystem()
        var points = 0, checked = 0, empty = 0
        files.beforeOperation = { [unowned files] point in
            points += 1
            guard wanted?.contains(point) ?? true else { return }
            checked += 1
            do {
                empty += try self.checkRecovery(self.image(files, at: point), point: point)
            } catch {
                XCTFail("\(self.context)operation \(point): \(error)")
            }
        }
        session(rig(files))
        files.beforeOperation = nil
        empty += try checkRecovery(image(files, at: files.operations + 1), point: files.operations + 1)
        XCTAssertGreaterThan(points, 200)
        XCTAssertEqual(points, files.operations)
        if wanted == nil {
            XCTAssertEqual(checked, points)
            XCTAssertGreaterThan(empty, 0, "chunk files with no audio were met and counted")
        }
        print("capture kill test: \(context)\(checked) of \(points) crash points, \(empty) chunk files without audio")
    }

    func image(_ files: MemoryFileSystem, at point: Int) -> MemoryFileSystem {
        var rng = SeededGenerator(seed: UInt64(point) &* 0x9E37_79B9)
        return files.crashImage(&rng)
    }

    /// Operations to stop at for real: a seeded sample plus the first twelve, or every one.
    func sample(of total: Int, count: Int?) -> [Int] {
        guard let count else { return Array(1...total) }
        var rng = SeededGenerator(seed: 0xC0FFEE)
        return Array(Set((0..<count).map { _ in rng.int(1...total) }).union(1...12)).sorted()
    }

    /// Stopping a real run at an operation leaves exactly the folder the session had just
    /// before it, so the folders checked at every operation are what a crash leaves.
    func checkRealCrashes(count: Int?) throws {
        let total = cleanOperations
        var wanted: [Int: MemoryFileSystem] = [:]
        let points = sample(of: total, count: count)
        let wantedPoints = Set(points)
        let clean = MemoryFileSystem()
        clean.beforeOperation = { [unowned clean] point in
            if wantedPoints.contains(point) { wanted[point] = self.image(clean, at: point) }
        }
        session(rig(clean))
        for point in points {
            let files = MemoryFileSystem()
            files.failAt = point
            files.failure = .crash
            let rig = rig(files)
            session(rig)
            XCTAssertFalse(rig.power.held, "operation \(point)")
            XCTAssertFalse(rig.source.isRunning, "operation \(point)")
            XCTAssertEqual(image(files, at: point).nodes, wanted[point]?.nodes, "operation \(point)")
        }
    }

    /// One failed operation, the disk working again after: capture stops with a reason,
    /// writes the failure itself when it can, lets the folder go, and recovery finds it whole.
    func checkFailures(count: Int?) throws {
        for point in sample(of: cleanOperations, count: count) {
            let files = MemoryFileSystem()
            files.failAt = point
            files.failure = .once
            let rig = rig(files)
            session(rig)
            if let failure = rig.capture.status.failure { XCTAssertNotEqual(failure, .switchedOff) }
            XCTAssertFalse(rig.power.held, "operation \(point)")
            XCTAssertFalse(rig.source.isRunning, "operation \(point)")
            XCTAssertEqual(files.heldLocks, 0, "operation \(point): the folder is let go")
            XCTAssertEqual(try FolderReading(files, id: id).replay.damage, [], "operation \(point): a failed write leaves no damage")
            try checkRecovery(files.image(), point: point, again: false)
        }
    }
}

final class CaptureKillTests: CaptureKillChecks {
    /// A crash at 64 of the session's file operations, picked by a seed (printed with any
    /// failure; set `VAPOR_CAPTURE_SEED` to replay it), the disk keeping a random part of what
    /// was not yet forced to it, and after the last one; each recovered, recorded on, stopped
    /// again inside the next piece, and recovered again. `CaptureExhaustiveTests` does this at
    /// every operation.
    func testACrashAtSampledOperationsLosesNothingForcedToDisk() throws {
        let given = ProcessInfo.processInfo.environment["VAPOR_CAPTURE_SEED"].flatMap { UInt64($0) }
        let seed = given ?? UInt64.random(in: 1...UInt64(UInt32.max))
        var rng = SeededGenerator(seed: seed)
        let total = cleanOperations
        let points = Set((0..<64).map { _ in rng.int(1...total) })
        context = "seed \(seed), "
        try checkEveryCrash(points: points)
    }

    func testARealCrashLeavesTheFolderAsItWasBeforeTheOperation() throws {
        try checkRealCrashes(count: 24)
    }

    func testAFailureAtAnOperationStopsWithAReason() throws {
        try checkFailures(count: 36)
    }

    /// The first second of a piece is lost (its name reached the disk, its bytes did not),
    /// the recording is recovered and records 10 s more, and the power goes again: the
    /// later chunk's audio gets its line, and the offer counts it first.
    func testAnEmptyChunkNeverHidesALaterOne() throws {
        let id = "rec_01JEMPTY"
        let files = MemoryFileSystem()
        let first = CaptureRig(files: files)
        try first.capture.start(id: id)
        first.feed(TestAudio.loud(TestAudio.seconds(30.5)))
        let lost = files.durableImage()
        XCTAssertEqual(try FolderReading(lost, id: id).chunkSamples[1], 0, "chunk 1 has a name and no samples")
        try RecordingRecovery.markInterrupted(CaptureRig.on, id: id, files: lost, device: CaptureRig.device, clock: StubClock())
        try RecordingRecovery.recover(CaptureRig.on, id: id, files: lost, device: CaptureRig.device, clock: StubClock())
        let second = CaptureRig(files: lost)
        try second.capture.open(id: id)
        try second.capture.resume()
        second.feed(TestAudio.loud(TestAudio.seconds(10)))
        let again = lost.durableImage()
        let reading = try FolderReading(again, id: id)
        let orphan = try XCTUnwrap(reading.chunkSamples[2])
        XCTAssertGreaterThan(orphan, 0)
        XCTAssertNil(reading.state.pieces[2])
        let offers = try RecordingRecovery.scan(CaptureRig.on, files: again, device: CaptureRig.device)
        XCTAssertEqual(offers.first?.openSamples, orphan)
        try RecordingRecovery.markInterrupted(CaptureRig.on, id: id, files: again, device: CaptureRig.device, clock: StubClock())
        let after = try FolderReading(again, id: id)
        XCTAssertEqual(after.state.pieces[2]?.range.length, orphan)
        XCTAssertNil(after.state.pieces[1], "the empty file is no piece")
        XCTAssertEqual(after.state.recording.speechSamples, 480_000 + orphan)
        XCTAssertEqual(after.replay.damage, [])
    }

    /// The same, with an I/O error inside the piece after the recovery: the capture's own
    /// failure path names that chunk, the recording is recovered and records on, the power
    /// goes, and every chunk holding audio has its line.
    func testAnEmptyChunkAndAFailureNeverHideLaterOnes() throws {
        let id = "rec_01JEMPTY2"
        let files = MemoryFileSystem()
        let first = CaptureRig(files: files)
        try first.capture.start(id: id)
        first.feed(TestAudio.loud(TestAudio.seconds(30.5)))
        let lost = files.durableImage()
        try RecordingRecovery.markInterrupted(CaptureRig.on, id: id, files: lost, device: CaptureRig.device, clock: StubClock())
        try RecordingRecovery.recover(CaptureRig.on, id: id, files: lost, device: CaptureRig.device, clock: StubClock())
        let second = CaptureRig(files: lost)
        try second.capture.open(id: id)
        try second.capture.resume()
        second.feed(TestAudio.loud(TestAudio.seconds(5)))
        lost.failAt = lost.operations + 1
        lost.failure = .once
        second.feed(TestAudio.loud(TestAudio.seconds(5)))
        XCTAssertNotNil(second.capture.status.failure)
        var state = try FolderReading(lost, id: id).state
        XCTAssertNotNil(state.pieces[2], "the failure path named chunk 2")
        if state.recording.phase == .interrupted {
            try RecordingRecovery.recover(CaptureRig.on, id: id, files: lost, device: CaptureRig.device, clock: StubClock())
        }
        state = try FolderReading(lost, id: id).state
        XCTAssertEqual(state.recording.phase, .paused)
        let third = CaptureRig(files: lost)
        try third.capture.open(id: id)
        try third.capture.resume()
        third.feed(TestAudio.loud(TestAudio.seconds(4)))
        let gone = lost.durableImage()
        try RecordingRecovery.markInterrupted(CaptureRig.on, id: id, files: gone, device: CaptureRig.device, clock: StubClock())
        let after = try FolderReading(gone, id: id)
        XCTAssertEqual(after.replay.damage, [])
        for (index, samples) in after.chunkSamples where samples > 0 {
            XCTAssertEqual(after.state.pieces[index]?.range.length, samples, "chunk \(index)")
        }
        XCTAssertEqual(after.state.recording.speechSamples, after.chunkSamples.values.reduce(0, +))
        XCTAssertEqual(after.state.recording.phase, .interrupted)
    }
}

/// The real stops and failures at every operation of the session, and the migration stopped
/// at every operation. Minutes of work: run by the long-run job with
/// `VAPOR_CAPTURE_EXHAUSTIVE=1`, skipped elsewhere.
final class CaptureExhaustiveTests: CaptureKillChecks {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VAPOR_CAPTURE_EXHAUSTIVE"] != nil,
                          "set VAPOR_CAPTURE_EXHAUSTIVE=1 to run (the long-run job does)")
    }

    func testACrashAtEveryOperationLosesNothingForcedToDisk() throws {
        try checkEveryCrash(points: nil)
    }

    func testARealCrashAtEveryOperation() throws {
        try checkRealCrashes(count: nil)
    }

    func testAFailureAtEveryOperation() throws {
        try checkFailures(count: nil)
    }

    func testTheMigrationStoppedAtEveryOperation() throws {
        try LegacyDictationMigrationTests.checkStoppedMigrations(sampled: nil)
    }

    func testNoStopAndPurgeLosesAudioACopyHeldAtEveryOperation() throws {
        try LegacyDictationMigrationTests.checkPurges(sampled: nil)
    }
}
