import Foundation
import XCTest
@testable import VaporMacCore

/// The old recovery files move into the recordings layout, on temporary and in-memory
/// folders only.
final class LegacyDictationMigrationTests: XCTestCase {
    private let oldName = "dictation-0F8E2C4A-1B2D-4E6F-8A9B-0C1D2E3F4A5B.caf"

    /// A Float32 CAF as the old engine's `AVAudioFile` writes it: desc, a free chunk, and
    /// data whose size the crash left unknown (-1) or stale (0).
    private func legacyFile(samples: [Float], dataSize: Int64 = -1, rate: Double = 16_000) -> [UInt8] {
        func big<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.bigEndian) { Array($0) } }
        var out = Array("caff".utf8) + [0, 1, 0, 0]
        out += Array("desc".utf8) + big(UInt64(32)) + big(rate.bitPattern) + Array("lpcm".utf8)
        out += big(UInt32(1 | 2)) + big(UInt32(4)) + big(UInt32(1)) + big(UInt32(1)) + big(UInt32(32))
        out += Array("free".utf8) + big(UInt64(16)) + [UInt8](repeating: 0, count: 16)
        out += Array("data".utf8) + big(UInt64(bitPattern: dataSize)) + [0, 0, 0, 0]
        for sample in samples { out += withUnsafeBytes(of: sample.bitPattern.littleEndian) { Array($0) } }
        return out
    }

    private func put(_ bytes: [UInt8], named name: String, in files: CaptureFileSystem) throws {
        let file = try files.create(CapturePath([name])!)
        try files.write(file, bytes)
        try files.sync(file)
        files.close(file)
        try files.syncDirectory(.root)
    }

    func testAnOldFileBecomesAnInterruptedRecordingAndIsRemovedOnlyAfter() throws {
        let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
        let samples: [Float] = (0..<(16_000 * 70 + 123)).map { (index: Int) -> Float in Float(index % 200 - 100) / 100 }
        try put(legacyFile(samples: samples), named: oldName, in: legacy)
        try put([1, 2, 3], named: "dictation-not-a-uuid.caf", in: legacy)
        try put([1, 2, 3], named: "segments-ABC", in: legacy)
        let outcome = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: recordings, device: CaptureRig.device,
                                                          clock: StubClock())
        let id = try XCTUnwrap(LegacyDictationMigration.recordingId(forLegacyName: oldName))
        XCTAssertEqual(outcome.migrated, [oldName: id])
        XCTAssertEqual(try legacy.list(.root).sorted(), ["dictation-not-a-uuid.caf", "segments-ABC"], "only the migrated file went")
        let reading = try FolderReading(recordings, id: id)
        XCTAssertEqual(reading.replay.damage, [])
        XCTAssertEqual(reading.state.recording.phase, .interrupted)
        XCTAssertEqual(reading.state.orderedPieces.map(\.range.length), [480_000, 480_000, 160_123])
        XCTAssertEqual(reading.state.orderedPieces.map(\.kind), [.forced, .forced, .stop])
        // The samples are the old ones, as 16-bit.
        let chunk = recordings.data(RecordingFolder.chunkPath(id, 0)!)!
        let first = Int16(bitPattern: UInt16(chunk[CAFAudio.headerBytes]) | UInt16(chunk[CAFAudio.headerBytes + 1]) << 8)
        XCTAssertEqual(first, -32767)
        // The scan offers it like any interrupted recording of this device.
        let offers = try RecordingRecovery.scan(CaptureRig.on, files: recordings, device: CaptureRig.device)
        XCTAssertEqual(offers.map(\.id), [id])
        XCTAssertEqual(offers.first?.offer, .recover)
    }

    /// A stale data size of 0 still reads to the end; a file with no audio stays where it is.
    func testStaleSizesAndEmptyFiles() throws {
        let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
        try put(legacyFile(samples: [0.5, -0.5], dataSize: 0), named: oldName, in: legacy)
        let empty = "dictation-11111111-2222-3333-4444-555555555555.caf"
        try put(legacyFile(samples: []), named: empty, in: legacy)
        let outcome = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: recordings, device: "dev",
                                                          clock: StubClock())
        XCTAssertEqual(outcome.migrated.keys.sorted(), [oldName])
        XCTAssertEqual(outcome.leftInPlace[empty], "no audio")
        XCTAssertEqual(try legacy.list(.root), [empty])
    }

    /// Stopped at any file operation and run again: the recording is made once, complete,
    /// and the old file is gone only once its copy is complete.
    func testAMigrationStoppedAnywhereFinishesOnTheNextRun() throws {
        // 8 kHz keeps the copy small: a forced 30 s piece and a stop piece all the same.
        let samples: [Float] = (0..<(8_000 * 35)).map { (index: Int) -> Float in Float(index % 7) / 10 }
        let bytes = legacyFile(samples: samples, rate: 8_000)
        let id = try XCTUnwrap(LegacyDictationMigration.recordingId(forLegacyName: oldName))
        var total = 0
        do {
            let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
            try put(bytes, named: oldName, in: legacy)
            _ = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: recordings, device: "dev", clock: StubClock())
            total = recordings.operations
        }
        for failAt in 1...total {
            let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
            try put(bytes, named: oldName, in: legacy)
            recordings.failAt = failAt
            recordings.failure = .crash
            _ = try? LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: recordings, device: "dev", clock: StubClock())
            var rng = SeededGenerator(seed: UInt64(failAt))
            let after = recordings.crashImage(&rng)
            // The old file is still there unless the copy was complete.
            if (try? legacy.list(.root))?.isEmpty == true {
                XCTAssertEqual(try FolderReading(after, id: id).state.recording.speechSamples, Int64(samples.count), "failAt \(failAt)")
            }
            let outcome = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: after, device: "dev", clock: StubClock())
            XCTAssertTrue(outcome.leftInPlace.isEmpty, "failAt \(failAt): \(outcome.leftInPlace)")
            XCTAssertEqual(try legacy.list(.root), [], "failAt \(failAt)")
            let reading = try FolderReading(after, id: id)
            XCTAssertEqual(reading.replay.damage, [], "failAt \(failAt)")
            XCTAssertEqual(reading.state.recording.speechSamples, Int64(samples.count), "failAt \(failAt)")
            XCTAssertEqual(try after.list(.root).filter { $0.hasPrefix("rec_") }, [id], "failAt \(failAt): one recording")
        }
    }

    /// On disk, in a temporary folder: the copy's folders and files are 0700 and 0600.
    func testOnDiskTheCopyIsPrivate() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("old"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let legacy = POSIXCaptureFileSystem(root: base.appendingPathComponent("old").path)!
        let recordings = POSIXCaptureFileSystem(root: base.appendingPathComponent("recordings").path)!
        try put(legacyFile(samples: [0.1, 0.2, 0.3]), named: oldName, in: legacy)
        let outcome = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: recordings, device: "dev", clock: StubClock())
        let id = try XCTUnwrap(outcome.migrated[oldName])
        XCTAssertEqual(try recordings.permissions(.root), 0o700)
        XCTAssertEqual(try recordings.permissions(RecordingFolder.folder(id)!), 0o700)
        XCTAssertEqual(try recordings.permissions(RecordingFolder.audioPath(id)!), 0o700)
        XCTAssertEqual(try recordings.permissions(RecordingFolder.manifestPath(id)!), 0o600)
        XCTAssertEqual(try recordings.permissions(RecordingFolder.chunkPath(id, 0)!), 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.appendingPathComponent("old").path), [])
    }
}
