// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
import XCTest
@testable import VaporSpeechCore

/// The live failure path's edges: a failed chunk whose next chunk is not yet durable, the
/// capture-failure path after a failed force, the forcing rule through a backlog, bounded
/// chunk reads, what conversion may remove, and how recovery forces.
final class SealedFailureTests: XCTestCase {
    let id = "rec_01JSEALED"

    /// A ramp: every sample of the first three seconds is told apart from its neighbours a
    /// segment away, so a piece played at the wrong time cannot match.
    static func ramp(_ samples: Int) -> [Float] { (0..<samples).map { Float($0 % 48_000) / 40_000 - 0.6 } }

    /// The 16-bit little-endian bytes the capture writes for `audio`.
    static func pcm(_ audio: ArraySlice<Float>) -> [UInt8] {
        audio.flatMap { x -> [UInt8] in
            let clamped: Float = x < -1 ? -1 : (x > 1 ? 1 : x)
            let value = UInt16(bitPattern: Int16(clamped * 32767 + (clamped < 0 ? -0.5 : 0.5)))
            return [UInt8(value & 0xFF), UInt8(value >> 8)]
        }
    }

    func rig(_ files: MemoryFileSystem, _ store: InMemoryAudioKeyStore) -> CaptureRig {
        CaptureRig(files: files, atRest: .sealed(store), forceClock: StepClock())
    }

    /// Every piece's audio is exactly the samples heard at its position: no sample is both
    /// counted in a gap and played, and none is played at another time.
    func checkPlayedAtTheirTime(_ files: MemoryFileSystem, _ store: InMemoryAudioKeyStore, audio: [Float], _ label: String,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        let reading = try FolderReading(files, id: id)
        XCTAssertEqual(reading.replay.damage, [], label, file: file, line: line)
        XCTAssertLessThanOrEqual(reading.state.endSample, Int64(audio.count), label, file: file, line: line)
        for piece in reading.state.orderedPieces {
            let opened = try SealedCaptureTests.opened(files, store, id: id, index: piece.index)
            let played = try XCTUnwrap(opened.audio(forLineOf: Int(piece.range.length) * 2, open: piece.kind == .open).success, label)
            XCTAssertEqual(Array(played), Self.pcm(audio[Int(piece.range.from)..<Int(piece.range.to)]),
                           "\(label): piece \(piece.index) at \(piece.range)", file: file, line: line)
        }
    }

    // MARK: The window after a failed chunk

    /// The first force of chunk 0 fails, so no segment of it was covered and it gets no
    /// line; the next chunk is made durable before the gap's line. A crash at every later
    /// operation, then recovery: every sample is counted once, and every piece plays the
    /// samples heard at its position. Before the fix, a crash at the next chunk's create left
    /// the gap durable and chunk 0 on top, and recovery played its samples after the gap.
    func testAFailedChunkThenACrashAtEveryOperationCountsSamplesOnce() throws {
        let store = InMemoryAudioKeyStore()
        let audio = Self.ramp(TestAudio.seconds(3))
        // Sync 0 of chunk 0 is its header's; sync 1 the first drain's force.
        let probe = MemoryFileSystem()
        let dry = rig(probe, store)
        try dry.capture.start(id: id)
        dry.feed(audio)
        dry.capture.finish()
        let failing = try XCTUnwrap(probe.log.enumerated().filter { $0.element.kind == "sync" && $0.element.path == RecordingFolder.chunkPath(id, 0)! }
            .dropFirst().first).offset + 1
        let failed = MemoryFileSystem()
        failed.failOnceAt = [failing]
        let run = rig(failed, store)
        try run.capture.start(id: id)
        run.feed(audio)
        run.capture.finish()
        let total = failed.operations
        let log = failed.log.map { "\($0.kind) \($0.path)" }
        let gapAt = try XCTUnwrap(log.indices.filter { $0 >= failing && log[$0] == "write \(id)/manifest.jsonl" }.first)
        let nextCreate = try XCTUnwrap(log.firstIndex(of: "create \(id)/audio/c000001.caf"))
        let nextNamed = try XCTUnwrap(log.indices.first { $0 > nextCreate && log[$0] == "dirsync \(id)/audio" })
        XCTAssertLessThan(nextNamed, gapAt, "the next chunk's name is forced before the gap's line is written")
        try checkPlayedAtTheirTime(failed, store, audio: audio, "no crash")
        var recoveredChunk0 = 0, stops = 0
        for failAt in (failing + 1)...total {
            let files = MemoryFileSystem()
            files.failOnceAt = [failing]
            files.failAt = failAt
            files.failure = .crash
            let capture = rig(files, store)
            try capture.capture.start(id: id)
            capture.feed(audio)
            capture.capture.finish()
            // A power loss, and a crash whose written bytes all reached the disk.
            for seed in 0..<2 {
                var rng = SeededGenerator(seed: UInt64(failAt * 7 + seed))
                let image = seed == 0 ? files.crashImage(&rng) : files.image()
                _ = try? RecordingRecovery.markInterrupted(CaptureRig.on, atRest: .sealed(store), id: id, files: image, device: CaptureRig.device,
                                                           clock: StubClock())
                try checkPlayedAtTheirTime(image, store, audio: audio, "failAt \(failAt) seed \(seed)")
                if try FolderReading(image, id: id).state.pieces[0] != nil { recoveredChunk0 += 1 }
                stops += 1
            }
        }
        XCTAssertGreaterThan(stops, 50)
        XCTAssertGreaterThan(recoveredChunk0, 0, "some stops before the gap leave chunk 0 to be named at its own time")
    }

    // MARK: The capture-failure path

    /// The operations of a run of `audio` with `fail` failing once each.
    func run(_ audio: [Float], failing fail: Set<Int>, store: InMemoryAudioKeyStore) throws -> (MemoryFileSystem, CaptureRig) {
        let files = MemoryFileSystem()
        files.failOnceAt = fail
        let capture = rig(files, store)
        try capture.capture.start(id: id)
        capture.feed(audio)
        return (files, capture)
    }

    /// A later force of chunk 0 fails, after earlier forces covered some segments, and then
    /// the manifest refuses the `open` line too: the capture fails, and its lines name only
    /// the segments a force covered, though the file reads back more that verify.
    func testTheCaptureFailurePathNamesOnlyForcedSegments() throws {
        let store = InMemoryAudioKeyStore()
        let audio = TestAudio.loud(TestAudio.seconds(2.5))
        let (dry, _) = try run(audio, failing: [], store: store)
        let chunk0 = RecordingFolder.chunkPath(id, 0)!, manifest = RecordingFolder.manifestPath(id)!
        let syncs = dry.log.indices.filter { dry.log[$0].kind == "sync" && dry.log[$0].path == chunk0 }
        let force = syncs[4] + 1
        let (probe, _) = try run(audio, failing: [force], store: store)
        let line = try XCTUnwrap(probe.log.indices.first { $0 >= force && probe.log[$0].kind == "write" && probe.log[$0].path == manifest }) + 1
        let (files, capture) = try run(audio, failing: [force, line], store: store)
        XCTAssertNotNil(capture.capture.status.failure)
        let entries = try SealedCaptureTests.entries(files, id: id)
        guard let gone = entries.firstIndex(where: SealedCaptureTests.isGone), case .event(.captureFailed(let flushed), _) = entries[gone],
              case .piece(0, let range, .open, _, _) = entries[gone + 1] else { return XCTFail("\(entries)") }
        let opened = try SealedCaptureTests.opened(files, store, id: id, index: 0)
        XCTAssertEqual(flushed, range.length)
        XCTAssertEqual(flushed, 3 * 3_200, "the segments the three earlier drain forces covered")
        XCTAssertGreaterThan(Int64(opened.verifiedSegments) * 3_200, flushed, "the file reads back more, which is not named")
    }

    /// A new chunk's header fails to write while listening, and the force in the failure
    /// path fails too: nothing is read back, and the chunk gets no line.
    func testAFailedForceInTheFailurePathReadsNothingBack() throws {
        let store = InMemoryAudioKeyStore()
        let audio = TestAudio.talk(seconds: 33)
        let (dry, _) = try run(audio, failing: [], store: store)
        let chunk1 = RecordingFolder.chunkPath(id, 1)!
        let header = try XCTUnwrap(dry.log.indices.first { dry.log[$0].kind == "write" && dry.log[$0].path == chunk1 }) + 1
        for failSync in [false, true] {
            let (probe, _) = try run(audio, failing: [header], store: store)
            let sync = try XCTUnwrap(probe.log.indices.first { $0 >= header && probe.log[$0].kind == "sync" && probe.log[$0].path == chunk1 }) + 1
            let (files, capture) = try run(audio, failing: failSync ? [header, sync] : [header], store: store)
            XCTAssertNotNil(capture.capture.status.failure)
            let entries = try SealedCaptureTests.entries(files, id: id)
            XCTAssertTrue(entries.contains { if case .event(.captureFailed(0), _) = $0 { return true }; return false }, "\(entries)")
            XCTAssertFalse(entries.contains { if case .piece(1, _, _, _, _) = $0 { return true }; return false })
            let reads = files.log.suffix(from: sync).filter { $0.kind == "read" && $0.path == chunk1 }
            if failSync { XCTAssertEqual(reads.count, 0, "after a failed force, nothing is read back") }
        }
    }

    // MARK: The forcing rule through a backlog

    /// Two seconds of audio waiting when the pump runs: every drained block that appended a
    /// segment is forced before the next block is taken, so no more than one block's
    /// segments are ever appended and unforced.
    func testABacklogIsForcedBlockByBlock() throws {
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        let capture = rig(files, store)
        try capture.capture.start(id: id)
        let audio = TestAudio.loud(TestAudio.seconds(2))
        var at = 0
        while at < audio.count {
            let end = min(audio.count, at + 1_024)
            audio.withUnsafeBufferPointer { capture.source.emit(UnsafeBufferPointer(rebasing: $0[at..<end])) }
            at = end
        }
        capture.capture.pump()
        XCTAssertGreaterThanOrEqual(capture.capture.drainsAppending, 6, "one per block that appended, not one per pump")
        XCTAssertEqual(capture.capture.drainForces, capture.capture.drainsAppending)
        // Between two forces of the chunk, at most one block's segments are written.
        var writes = files.writes.makeIterator()
        var unforced = 0
        for entry in files.log where SealedPathsTests.isChunk(entry.path) {
            if entry.kind == "write" {
                unforced += writes.nextChunkWrite()?.bytes.count ?? 0
                XCTAssertLessThanOrEqual(unforced, 80 + 2 * 6_416, "one block of 250 ms holds at most two segments of 200 ms")
            } else if entry.kind == "sync" {
                unforced = 0
            }
        }
        capture.capture.finish()
    }

    // MARK: Bounded reads

    /// A chunk larger than its header's longest piece is refused unread, by every path that
    /// reads chunks; nothing traps and no read is larger than a header.
    func testAPlantedHugeChunkIsRefusedUnread() throws {
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        let capture = rig(files, store)
        try capture.capture.start(id: id)
        capture.feed(TestAudio.loud(TestAudio.seconds(1)))
        capture.capture.shutdown()
        let image = files.image()
        let path = RecordingFolder.chunkPath(id, 5)!
        let fields = AudioSealFields.chunk(index: 5, rate: 16_000, channels: 1,
                                           dek: try XCTUnwrap(try store.unwrap(SealedCaptureTests.keyFile(image, id: id), recording: id).dek))
        let most = AudioSealLayout.sealedSize(plaintextBytes: Int(ManifestFormat.maxPieceSamples(rate: 16_000)) * 2, segmentSize: 6_400)
        let file = try image.create(path)
        try image.write(file, AudioSealHeader(fields: fields, salt: [UInt8](repeating: 7, count: 32)).bytes + [UInt8](repeating: 0, count: most - 79))
        image.close(file)
        let key = try XCTUnwrap(store.unwrap(SealedCaptureTests.keyFile(image, id: id), recording: id).key)
        let seal = SymmetricRecordingSeal(key: key, dek: fields.dek, recording: id)
        let before = image.largestRead
        XCTAssertEqual(try SealedFolder.readChunk(5, in: RecordingFolder.folder(id)!, seal: seal, rate: 16_000, mode: .prompt, files: image).failure,
                       .tooManySegments)
        XCTAssertEqual(try SealedFolder.boundedChunk(path, files: image).failure, .tooManySegments)
        XCTAssertLessThanOrEqual(image.largestRead, max(before, 80), "only the header was read")
        _ = try RecordingRecovery.markInterrupted(CaptureRig.on, atRest: .sealed(store), id: id, files: image, device: CaptureRig.device,
                                                  clock: StubClock())
        XCTAssertNil(try FolderReading(image, id: id).state.pieces[5], "the planted file is not named")
        XCTAssertEqual(image.data(path)?.count, 80 + most - 79, "and is kept")
        // At exactly the bound it is read.
        let exact = RecordingFolder.chunkPath(id, 6)!
        let made = try image.create(exact)
        try image.write(made, AudioSealHeader(fields: .chunk(index: 6, rate: 16_000, channels: 1, dek: fields.dek), salt: [UInt8](repeating: 8, count: 32)).bytes
                        + [UInt8](repeating: 0, count: most - 80))
        image.close(made)
        XCTAssertNotNil(try SealedFolder.boundedChunk(exact, files: image).success)
    }

    // MARK: Conversion removes only what it accounts for

    func testAConversionLeavesAFolderWithFilesItCannotAccountFor() throws {
        let store = InMemoryAudioKeyStore()
        func plain() throws -> MemoryFileSystem {
            let files = MemoryFileSystem()
            let capture = CaptureRig(files: files)
            try capture.capture.start(id: id)
            capture.feed(TestAudio.loud(TestAudio.seconds(1.2)))
            capture.capture.finish()
            return files
        }
        let sealedBytes = try AudioSeal.seal([1, 2, 3, 4], fields: .chunk(index: 9, rate: 16_000, channels: 1, dek: AudioKeyId([1, 1, 1, 1, 1, 1, 1, 1])!),
                                             key: SymmetricKey(size: .bits256), recording: id)
        let planted: [(String, [String], [UInt8])] = [
            ("a note at the top", ["notes.txt"], [1]),
            ("a key file", [AudioSealLayout.keyFileName], [UInt8](repeating: 0, count: 88)),
            ("a sealed chunk", [RecordingFolder.audio, RecordingFolder.chunkName(9)], sealedBytes),
            ("another name in audio", [RecordingFolder.audio, "c9.caf"], [1, 2]),
            ("a file that is not audio", [RecordingFolder.audio, RecordingFolder.chunkName(9)], Array("not audio at all, longer than a header".utf8)),
        ]
        for (label, components, bytes) in planted {
            let files = try plain()
            let path = CapturePath(RecordingFolder.folder(id)!.components + components)!
            let file = try files.create(path)
            try files.write(file, bytes)
            files.close(file)
            let before = files.nodes.mapValues(\.data)
            let outcome = try RecordingConversion.convertAll(CaptureRig.on, atRest: .sealed(store), files: files)
            XCTAssertEqual(outcome.kept[id], .notConvertible, label)
            XCTAssertEqual(files.nodes.mapValues(\.data), before, "\(label): nothing touched")
        }
        // A plain chunk whose header a stop cut short is the format's own, and converts.
        let files = try plain()
        let torn = try files.create(RecordingFolder.chunkPath(id, 7)!)
        try files.write(torn, Array(CAFAudio.header(rate: 16_000).prefix(10)))
        files.close(torn)
        XCTAssertEqual(try RecordingConversion.convertAll(CaptureRig.on, atRest: .sealed(store), files: files).converted, [id])
    }

    // MARK: Recovery's force

    /// Recovery forces the top chunk through a read-only handle, before it cuts the
    /// manifest's torn tail; when that force fails, nothing is written at all.
    func testRecoveryForcesReadOnlyBeforeItTouchesTheManifest() throws {
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        let capture = rig(files, store)
        try capture.capture.start(id: id)
        capture.feed(TestAudio.loud(TestAudio.seconds(2)))
        let image = files.image()
        // A torn tail on the manifest.
        let manifest = RecordingFolder.manifestPath(id)!
        let handle = try image.openForAppending(manifest)
        try image.write(handle, Array(#"{"s":9,"t":"ev"#.utf8))
        image.close(handle)
        let start = image.log.count
        let failing = image.operations + 1
        let copy = image.image()
        _ = try RecordingRecovery.markInterrupted(CaptureRig.on, atRest: .sealed(store), id: id, files: image, device: CaptureRig.device,
                                                  clock: StubClock())
        let log = image.log[start...].map { "\($0.kind) \($0.path)" }
        let force = try XCTUnwrap(log.firstIndex(of: "sync \(id)/audio/c000000.caf"))
        XCTAssertEqual(log[log.index(before: force)], "openforce \(id)/audio/c000000.caf")
        XCTAssertFalse(log.contains("open \(id)/audio/c000000.caf"), "no chunk is opened writable")
        let cut = try XCTUnwrap(log.firstIndex(of: "truncate \(manifest)"))
        XCTAssertLessThan(force, cut)
        // The same with the force failing: nothing is written.
        let opsBefore = copy.operations
        let forceOp = opsBefore + (force - log.startIndex) + 1
        copy.failOnceAt = [forceOp]
        let untouched = copy.nodes.mapValues(\.data)
        XCTAssertThrowsError(try RecordingRecovery.markInterrupted(CaptureRig.on, atRest: .sealed(store), id: id, files: copy,
                                                                   device: CaptureRig.device, clock: StubClock()))
        XCTAssertEqual(copy.nodes.mapValues(\.data), untouched)
        _ = failing
    }
}

extension IndexingIterator where Elements == [(path: CapturePath, handle: Int, byCreator: Bool, bytes: [UInt8])] {
    /// The next write to a chunk file.
    mutating func nextChunkWrite() -> Element? {
        while let next = next() {
            if SealedPathsTests.isChunk(next.path) { return next }
        }
        return nil
    }
}
#endif
