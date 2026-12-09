import Foundation
import XCTest
@testable import VaporMacCore

/// Stops capture between every pair of file operations, then runs recovery as the next
/// launch would, and checks what the folder keeps.
///
/// A crash freezes the disk at the operation it stops: nothing after it reaches the disk. So
/// the folder a crash at operation n leaves is the folder just before operation n runs, with
/// a random part of what was written but not forced kept. One run of the session gives that
/// folder at every operation; a sample of real stopped runs checks that they leave exactly
/// the same folder, and a sample of runs where one operation fails and the disk works again
/// checks that capture stops itself cleanly. Set `VAPOR_CAPTURE_KILL_ALL` to run the real
/// stops at every operation too.
final class CaptureKillTests: XCTestCase {
    private let id = "rec_01JKILL"
    /// 8 kHz, so a 30 s piece is half the samples.
    private let rate: Int64 = 8_000

    private static let audio: (talk: [Float], long: [Float], short: [Float], end: [Float]) = (
        TestAudio.talk(seconds: 26, pauseEvery: 21, rate: 8_000), TestAudio.loud(TestAudio.seconds(35, rate: 8_000)),
        TestAudio.loud(TestAudio.seconds(3, rate: 8_000)), TestAudio.talk(seconds: 2.5, pauseEvery: 1, rate: 8_000)
    )

    private func rig(_ files: CaptureFileSystem) -> CaptureRig { CaptureRig(files: files, rate: rate) }

    /// One recording: a cut in a pause, a forced cut, a gesture pause, a resume, sleep, a
    /// resume, and Done. Every call is made whatever happened before, as an owner that has
    /// not noticed would.
    private func session(_ rig: CaptureRig) {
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

    /// What a launch after a stop must find, given the folder as the disk kept it.
    private func checkRecovery(_ files: MemoryFileSystem, point: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        let at = "operation \(point)"
        let before = try FolderReading(files, id: id)
        let offers = try RecordingRecovery.scan(CaptureRig.on, files: files, device: CaptureRig.device)
        guard let header = before.state.header else {
            // The begin line never reached the disk: no audio did either.
            XCTAssertEqual(before.chunkSamples.values.reduce(0, +), 0, at, file: file, line: line)
            return
        }
        XCTAssertEqual(header.device, CaptureRig.device)
        XCTAssertEqual(offers.map(\.id), before.state.recording.phase.isFinal ? [] : [id], at, file: file, line: line)
        if let offer = offers.first {
            XCTAssertEqual(offer.offer, .recover, at, file: file, line: line)
            XCTAssertEqual(offer.closedSamples, before.state.recording.speechSamples, at, file: file, line: line)
        }
        try RecordingRecovery.markInterrupted(CaptureRig.on, id: id, files: files, device: CaptureRig.device, clock: StubClock())
        let after = try FolderReading(files, id: id)
        XCTAssertEqual(after.replay.damage, [], "\(at): recovery leaves a clean manifest", file: file, line: line)
        XCTAssertEqual(after.replay.tornTailBytes, 0, at, file: file, line: line)
        // Every piece line that reached the disk is kept as it was.
        for piece in before.state.orderedPieces {
            XCTAssertEqual(after.state.pieces[piece.index]?.range, piece.range, at, file: file, line: line)
        }
        // Every sample that reached a chunk file is in a piece, and each piece is its file.
        for (index, samples) in after.chunkSamples where samples > 0 {
            XCTAssertEqual(after.state.pieces[index]?.range.length, samples, "\(at): chunk \(index) is kept whole", file: file, line: line)
        }
        for piece in after.state.orderedPieces {
            XCTAssertEqual(after.chunkSamples[piece.index], piece.range.length, at, file: file, line: line)
        }
        XCTAssertFalse([.listening, .paused, .processing].contains(after.state.recording.phase), at, file: file, line: line)
        guard after.state.recording.phase == .interrupted else { return }

        // Recover and record on: the new piece takes an index no file or line has used.
        let used = Set(after.chunkSamples.keys).union(after.replay.pieceIndicesSeen)
        try RecordingRecovery.recover(CaptureRig.on, id: id, files: files, device: CaptureRig.device, clock: StubClock())
        guard try FolderReading(files, id: id).state.recording.phase == .paused else { return }
        let rig = rig(files)
        try rig.capture.open(id: id)
        try rig.capture.resume()
        rig.feed(TestAudio.loud(Int(rate / 2)))
        rig.capture.finish()
        XCTAssertNil(rig.capture.status.failure, at, file: file, line: line)
        let final = try FolderReading(files, id: id)
        XCTAssertEqual(final.replay.damage, [], at, file: file, line: line)
        let new = Set(final.state.pieces.keys).subtracting(after.state.pieces.keys)
        XCTAssertEqual(new.count, 1, at, file: file, line: line)
        XCTAssertTrue(new.isDisjoint(with: used), "\(at): an index was reused", file: file, line: line)
        XCTAssertEqual(final.state.recording.speechSamples, after.state.recording.speechSamples + rate / 2, at, file: file, line: line)
    }

    private func image(_ files: MemoryFileSystem, at point: Int) -> MemoryFileSystem {
        var rng = SeededGenerator(seed: UInt64(point) &* 0x9E37_79B9)
        return files.crashImage(&rng)
    }

    /// Operations to stop at for real: a seeded sample, or every one.
    private func sample(of total: Int, count: Int) -> [Int] {
        if ProcessInfo.processInfo.environment["VAPOR_CAPTURE_KILL_ALL"] != nil { return Array(1...total) }
        var rng = SeededGenerator(seed: 0xC0FFEE)
        return Array(Set((0..<count).map { _ in rng.int(1...total) }).union(1...12)).sorted()
    }

    private static var cleanOperations: Int {
        let files = MemoryFileSystem()
        CaptureKillTests().session(CaptureKillTests().rig(files))
        return files.operations
    }

    /// A crash at every file operation of the session, the disk keeping a random part of
    /// what was not yet forced to it, and after the last one.
    func testACrashAtEveryOperationLosesNothingForcedToDisk() throws {
        let files = MemoryFileSystem()
        var points = 0
        files.beforeOperation = { [unowned files] point in
            points += 1
            do { try self.checkRecovery(self.image(files, at: point), point: point) } catch { XCTFail("operation \(point): \(error)") }
        }
        session(rig(files))
        files.beforeOperation = nil
        try checkRecovery(image(files, at: files.operations + 1), point: files.operations + 1)
        XCTAssertGreaterThan(points, 200)
        XCTAssertEqual(points, files.operations)
        print("capture kill test: \(points) crash points")
    }

    /// Stopping a real run at an operation leaves exactly the folder the session had just
    /// before it, so the folders checked above are what a crash leaves.
    func testARealCrashLeavesTheFolderAsItWasBeforeTheOperation() throws {
        let total = Self.cleanOperations
        var wanted: [Int: MemoryFileSystem] = [:]
        let points = sample(of: total, count: 24)
        let clean = MemoryFileSystem()
        clean.beforeOperation = { [unowned clean] point in
            if points.contains(point) { wanted[point] = self.image(clean, at: point) }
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
    func testAFailureAtAnOperationStopsWithAReason() throws {
        let total = Self.cleanOperations
        for point in sample(of: total, count: 36) {
            let files = MemoryFileSystem()
            files.failAt = point
            files.failure = .once
            let rig = rig(files)
            session(rig)
            if let failure = rig.capture.status.failure {
                XCTAssertNotEqual(failure, .switchedOff)
            }
            XCTAssertFalse(rig.power.held, "operation \(point)")
            XCTAssertFalse(rig.source.isRunning, "operation \(point)")
            XCTAssertEqual(files.heldLocks, 0, "operation \(point): the folder is let go")
            XCTAssertEqual(try FolderReading(files, id: id).replay.damage, [], "operation \(point): a failed write leaves no damage")
            try checkRecovery(files.image(), point: point)
        }
    }
}
