// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore

/// The old recovery files move into the recordings layout, on temporary and in-memory
/// folders only.
final class LegacyDictationMigrationTests: XCTestCase {
    static let oldName = "dictation-0F8E2C4A-1B2D-4E6F-8A9B-0C1D2E3F4A5B.caf"
    private var oldName: String { Self.oldName }

    /// A Float32 CAF as the old engine's `AVAudioFile` writes it: desc, a free chunk, and
    /// data whose size the crash left unknown (-1) or stale (0).
    static func legacyFile(samples: [Float], dataSize: Int64 = -1, rate: Double = 16_000) -> [UInt8] {
        func big<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.bigEndian) { Array($0) } }
        var out = Array("caff".utf8) + [0, 1, 0, 0]
        out += Array("desc".utf8) + big(UInt64(32)) + big(rate.bitPattern) + Array("lpcm".utf8)
        out += big(UInt32(1 | 2)) + big(UInt32(4)) + big(UInt32(1)) + big(UInt32(1)) + big(UInt32(32))
        out += Array("free".utf8) + big(UInt64(16)) + [UInt8](repeating: 0, count: 16)
        out += Array("data".utf8) + big(UInt64(bitPattern: dataSize)) + [0, 0, 0, 0]
        out += floats(samples)
        return out
    }

    static func floats(_ samples: [Float]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(samples.count * 4)
        for sample in samples { out += withUnsafeBytes(of: sample.bitPattern.littleEndian) { Array($0) } }
        return out
    }

    private func legacyFile(samples: [Float], dataSize: Int64 = -1, rate: Double = 16_000) -> [UInt8] {
        Self.legacyFile(samples: samples, dataSize: dataSize, rate: rate)
    }

    static func put(_ bytes: [UInt8], named name: String, in files: CaptureFileSystem) throws {
        let file = try files.create(CapturePath([name])!)
        try files.write(file, bytes)
        try files.sync(file)
        files.close(file)
        try files.syncDirectory(.root)
    }

    private func put(_ bytes: [UInt8], named name: String, in files: CaptureFileSystem) throws {
        try Self.put(bytes, named: name, in: files)
    }

    func testAnOldFileBecomesAnInterruptedRecordingAndIsRemovedOnlyAfter() throws {
        let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
        let samples: [Float] = (0..<(8_000 * 65 + 123)).map { (index: Int) -> Float in Float(index % 200 - 100) / 100 }
        try put(legacyFile(samples: samples, rate: 8_000), named: oldName, in: legacy)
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
        XCTAssertEqual(reading.state.orderedPieces.map(\.range.length), [240_000, 240_000, 40_123])
        XCTAssertEqual(reading.state.orderedPieces.map(\.kind), [.forced, .forced, .stop])
        // The samples are the old ones, as 16-bit.
        let chunk = recordings.data(RecordingFolder.chunkPath(id, 0)!)!
        let first = Int16(bitPattern: UInt16(chunk[CAFAudio.headerBytes]) | UInt16(chunk[CAFAudio.headerBytes + 1]) << 8)
        XCTAssertEqual(first, -32767)
        // The scan offers it like any interrupted recording of this device.
        let offers = try RecordingRecovery.scan(CaptureRig.on, files: recordings, device: CaptureRig.device)
        XCTAssertEqual(offers.map(\.id), [id])
        XCTAssertEqual(offers.first?.offer, .recover)
        XCTAssertEqual(try recordings.list(.root), [id], "no staging folder is left")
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
        XCTAssertEqual(outcome.leftInPlace[empty], .noAudio)
        XCTAssertEqual(try legacy.list(.root), [empty])
    }

    /// A file changed in the last five minutes may still be written to: it stays, untouched,
    /// and nothing is copied.
    func testARecentFileIsLeftForALaterRun() throws {
        let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
        let clock = StubClock()
        legacy.nowMs = clock.ms - 60_000
        try put(legacyFile(samples: [0.1, 0.2]), named: oldName, in: legacy)
        let outcome = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: recordings, device: "dev", clock: clock)
        XCTAssertEqual(outcome.leftInPlace[oldName], .recentlyModified)
        XCTAssertEqual(try legacy.list(.root), [oldName])
        XCTAssertEqual(try recordings.list(.root), [])
    }

    /// The old engine appends 2 s while the copy is made: the copy is thrown away, the old
    /// file stays whole with every sample, and a later run copies all of it.
    func testAFileThatGrowsDuringTheCopyIsNeverRemoved() throws {
        for when in [3, 20] {
            let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
            let samples: [Float] = (0..<48_000).map { (index: Int) -> Float in Float(index % 50) / 100 }
            try put(legacyFile(samples: samples), named: oldName, in: legacy)
            let source = CapturePath([oldName])!
            let more = Self.floats([Float](repeating: 0.25, count: 32_000))
            recordings.beforeOperation = { [unowned legacy] point in
                if point == when { legacy.grow(source, by: more) }
            }
            let outcome = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: recordings, device: "dev",
                                                              clock: StubClock())
            XCTAssertEqual(outcome.leftInPlace[oldName], .changedWhileCopying, "grown at operation \(when)")
            XCTAssertEqual(legacy.data(source)?.count, legacyFile(samples: samples).count + more.count)
            XCTAssertEqual(try recordings.list(.root), [], "the partial copy is gone")
            recordings.beforeOperation = nil
            let later = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: recordings, device: "dev",
                                                            clock: StubClock())
            let id = try XCTUnwrap(later.migrated[oldName])
            XCTAssertEqual(try FolderReading(recordings, id: id).state.recording.speechSamples, 80_000)
        }
    }

    /// The reviewer's case: a run stops with a part copy of about 640 KB in staging, and the
    /// system purges the caches folder. The part copy is now the only audio left: it is kept,
    /// moved into place, every chunk holding audio named, and offered as interrupted.
    func testAPartCopyWhoseOldFileWasPurgedIsKeptAsInterrupted() throws {
        let samples: [Float] = (0..<(16_000 * 20)).map { (index: Int) -> Float in Float(index % 300 - 150) / 200 }
        let bytes = legacyFile(samples: samples)
        let id = try XCTUnwrap(LegacyDictationMigration.recordingId(forLegacyName: oldName))
        let staging = try XCTUnwrap(LegacyDictationMigration.stagings(id).first)
        // The power goes at the first operation after the chunk's bytes were forced, before
        // its line: what the disk holds then.
        let chunk = try XCTUnwrap(staging.appending(RecordingFolder.audio)?.appending(RecordingFolder.chunkName(0)))
        let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
        try put(bytes, named: oldName, in: legacy)
        var found: MemoryFileSystem?
        recordings.beforeOperation = { [unowned recordings] _ in
            if found == nil, recordings.nodes[chunk]?.durable.count == CAFAudio.headerBytes + 640_000 { found = recordings.durableImage() }
        }
        _ = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: recordings, device: "dev", clock: StubClock())
        let after = try XCTUnwrap(found, "a stop with the whole chunk forced and its line not yet")
        XCTAssertTrue(after.isDirectory(staging))
        XCTAssertEqual(try LegacyDictationMigration.audioBytes(staging, files: after), 640_000)
        let purged = MemoryFileSystem()
        let outcome = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: purged, recordings: after, device: "dev", clock: StubClock())
        XCTAssertEqual(outcome.interruptedFromStaging, [id])
        XCTAssertEqual(outcome.removedStaging, [])
        XCTAssertEqual(try after.list(.root), [id], "the copy is in place, no staging left")
        XCTAssertEqual(try LegacyDictationMigration.audioBytes(RecordingFolder.folder(id)!, files: after), 640_000, "every byte kept")
        let reading = try FolderReading(after, id: id)
        XCTAssertEqual(reading.replay.damage, [])
        XCTAssertEqual(reading.state.recording.phase, .interrupted)
        XCTAssertEqual(reading.state.pieces[0]?.range.length, 320_000, "the chunk is named")
        let offers = try RecordingRecovery.scan(CaptureRig.on, files: after, device: "dev")
        XCTAssertEqual(offers.map(\.id), [id])
        XCTAssertEqual(offers.first?.offer, .recover)
        XCTAssertEqual(offers.first?.closedSamples, 320_000)
    }

    /// A staging copy left by a run that stopped, whose old file the system then purged, at
    /// every few operations: a complete copy is finished, a part copy is kept as interrupted,
    /// and only a copy with no audio is removed.
    func testALeftoverStagingCopyIsFinishedOrKept() throws {
        let samples: [Float] = (0..<(8_000 * 35)).map { (index: Int) -> Float in Float(index % 7) / 10 }
        let bytes = legacyFile(samples: samples, rate: 8_000)
        let id = try XCTUnwrap(LegacyDictationMigration.recordingId(forLegacyName: oldName))
        var finished = 0, interrupted = 0, removed = 0
        let total = try Self.operations(bytes)
        for failAt in stride(from: 1, through: total, by: 13) {
            let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
            try put(bytes, named: oldName, in: legacy)
            recordings.failAt = failAt
            recordings.failure = .crash
            _ = try? LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: recordings, device: "dev", clock: StubClock())
            let after = recordings.durableImage()
            let held = try Self.largestCopy(after)
            let outcome = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: MemoryFileSystem(), recordings: after, device: "dev",
                                                              clock: StubClock())
            XCTAssertGreaterThanOrEqual(try Self.reachableAudio(after), held, "failAt \(failAt)")
            XCTAssertEqual(outcome.keptStaging, [], "failAt \(failAt)")
            finished += outcome.finishedFromStaging.count
            interrupted += outcome.interruptedFromStaging.count
            removed += outcome.removedStaging.count
            if after.isDirectory(RecordingFolder.folder(id)!) {
                let reading = try FolderReading(after, id: id)
                XCTAssertEqual(reading.replay.damage, [], "failAt \(failAt)")
                XCTAssertEqual(reading.state.recording.phase, .interrupted, "failAt \(failAt)")
                XCTAssertEqual(reading.state.recording.speechSamples, reading.chunkSamples.values.reduce(0, +), "failAt \(failAt): all named")
            } else {
                XCTAssertEqual(held, 0, "failAt \(failAt): nothing is removed that held audio")
            }
        }
        XCTAssertGreaterThan(finished, 0)
        XCTAssertGreaterThan(interrupted, 0)
        XCTAssertGreaterThan(removed, 0)
    }

    /// After any stop, and any second stop of a run that had its old file, and then a purge of
    /// the old file: the audio bytes left in the recordings folder are never fewer than the
    /// largest copy held. A sample here; every stop point in `CaptureExhaustiveTests`.
    func testNoStopAndPurgeLosesAudioACopyHeld() throws {
        try Self.checkPurges(sampled: 2)
    }

    static func checkPurges(sampled: Int?) throws {
        let samples: [Float] = (0..<(8_000 * 65)).map { (index: Int) -> Float in Float(index % 11) / 20 }
        let bytes = legacyFile(samples: samples, rate: 8_000)
        let total = try operations(bytes)
        var points = Array(1...total)
        if let sampled {
            var rng = SeededGenerator(seed: 0xB0B)
            points = Array(Set((0..<sampled).map { _ in rng.int(1...total) })).sorted()
        }
        for failAt in points {
            var rng = SeededGenerator(seed: UInt64(failAt) &* 0x51ED)
            let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
            try put(bytes, named: oldName, in: legacy)
            recordings.failAt = failAt
            recordings.failure = .crash
            _ = try? LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: recordings, device: "dev", clock: StubClock())
            var image = recordings.crashImage(&rng)
            var held = try largestCopy(image)
            if !(try legacy.list(.root)).isEmpty {
                // A second run with the old file there, stopped too.
                image.failAt = rng.int(1...total)
                image.failure = .crash
                _ = try? LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: image, device: "dev", clock: StubClock())
                image = image.crashImage(&rng)
                held = max(held, try largestCopy(image))
            }
            _ = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: MemoryFileSystem(), recordings: image, device: "dev", clock: StubClock())
            XCTAssertGreaterThanOrEqual(try reachableAudio(image), held, "failAt \(failAt)")
            for name in try image.list(.root) {
                XCTAssertFalse(LegacyDictationMigration.stagingPrefixes.contains { name.hasPrefix($0) }, "failAt \(failAt): \(name) stays")
            }
        }
    }

    /// The file operations of one whole migration of `bytes`.
    static func operations(_ bytes: [UInt8]) throws -> Int {
        let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
        try put(bytes, named: oldName, in: legacy)
        _ = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: recordings, device: "dev", clock: StubClock())
        return recordings.operations
    }

    /// The audio bytes of the largest copy, staging or in place, in `files`.
    static func largestCopy(_ files: MemoryFileSystem) throws -> Int64 {
        guard files.isDirectory(.root) else { return 0 }
        return try files.list(.root).compactMap { CapturePath.root.appending($0) }.map { try LegacyDictationMigration.audioBytes($0, files: files) }.max() ?? 0
    }

    /// The audio bytes in every folder of `files`.
    static func reachableAudio(_ files: MemoryFileSystem) throws -> Int64 {
        guard files.isDirectory(.root) else { return 0 }
        return try files.list(.root).compactMap { CapturePath.root.appending($0) }.map { try LegacyDictationMigration.audioBytes($0, files: files) }.reduce(0, +)
    }

    /// Stopped at any file operation and run again: the recording is made once, complete,
    /// and the old file is gone only once its copy is complete. A sample here; every
    /// operation in `CaptureExhaustiveTests`.
    func testAMigrationStoppedAnywhereFinishesOnTheNextRun() throws {
        try Self.checkStoppedMigrations(sampled: 1)
    }

    static func checkStoppedMigrations(sampled: Int?) throws {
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
        var points = Array(1...total)
        if let sampled {
            var rng = SeededGenerator(seed: 0xFACADE)
            points = Array(Set((0..<sampled).map { _ in rng.int(1...total) }).union([1, total])).sorted()
        }
        for failAt in points {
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
            XCTAssertEqual(try after.list(.root), [id], "failAt \(failAt): one recording, no staging")
        }
    }

    /// On disk, in a temporary folder: the copy's folders and files are 0700 and 0600.
    func testOnDiskTheCopyIsPrivate() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("old"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let legacy = POSIXCaptureFileSystem(CaptureRig.on, root: base.appendingPathComponent("old").path)!
        let recordings = POSIXCaptureFileSystem(CaptureRig.on, root: base.appendingPathComponent("recordings").path)!
        try put(legacyFile(samples: [0.1, 0.2, 0.3]), named: oldName, in: legacy)
        let clock = StubClock()
        clock.ms = Int64(Date().timeIntervalSince1970 * 1000) + LegacyDictationMigration.quietMs + 1_000
        let outcome = try LegacyDictationMigration.migrate(CaptureRig.on, legacy: legacy, recordings: recordings, device: "dev", clock: clock)
        let id = try XCTUnwrap(outcome.migrated[oldName], "\(outcome)")
        XCTAssertEqual(try recordings.permissions(.root), 0o700)
        XCTAssertEqual(try recordings.permissions(RecordingFolder.folder(id)!), 0o700)
        XCTAssertEqual(try recordings.permissions(RecordingFolder.audioPath(id)!), 0o700)
        XCTAssertEqual(try recordings.permissions(RecordingFolder.manifestPath(id)!), 0o600)
        XCTAssertEqual(try recordings.permissions(RecordingFolder.chunkPath(id, 0)!), 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.appendingPathComponent("old").path), [])
    }
}
