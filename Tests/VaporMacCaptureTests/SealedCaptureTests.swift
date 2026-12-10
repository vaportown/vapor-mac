// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
import XCTest
@testable import VaporSpeechCore

/// A clock that moves only when a test moves it.
final class StepClock: CaptureMonotonicClock {
    var now: UInt64 = 1_000_000_000
    func nanoseconds() -> UInt64 { now }
}

/// Sealed capture, end to end through the key store's double, the test file system, and
/// stub audio: the start, live chunks, the forcing rule, a failed write in the live process,
/// recovery, and continuing a paused recording.
final class SealedCaptureTests: XCTestCase {
    let id = "rec_01JSEALED"

    func rig(_ files: MemoryFileSystem, _ store: InMemoryAudioKeyStore, clock: StepClock = StepClock()) -> CaptureRig {
        CaptureRig(files: files, atRest: .sealed(store), forceClock: clock)
    }

    static func entries(_ files: CaptureFileSystem, id: String) throws -> [ManifestEntry] {
        let bytes = try files.readAll(RecordingFolder.manifestPath(id)!)
        return try RecordingConversion.entries(bytes, identity: ManifestIdentity(id)).map(\.1)
    }

    static func keyFile(_ files: CaptureFileSystem, id: String) throws -> [UInt8] {
        try files.readAll(RecordingFolder.folder(id)!.appending(AudioSealLayout.keyFileName)!)
    }

    /// The plaintext of chunk `index`, opened with the recording's key.
    static func opened(_ files: CaptureFileSystem, _ store: InMemoryAudioKeyStore, id: String, index: Int) throws -> AudioOpened {
        let key = try XCTUnwrap(store.recordingKey(try keyFile(files, id: id), recording: id))
        return try AudioSeal.open(try files.readAll(RecordingFolder.chunkPath(id, index)!), key: key, recording: id).get()
    }

    // MARK: The start

    func testAStartSealsEveryChunkUnderTheRecordingsKey() throws {
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        let sealed = rig(files, store)
        try sealed.capture.start(id: id)
        let audio = TestAudio.talk(seconds: 50)
        sealed.feed(audio)
        sealed.capture.finish()
        XCTAssertNil(sealed.capture.status.failure)
        XCTAssertEqual(store.keysMade, 1, "the device's first key is made at its first start")
        // S3 before S4: key.seal is created, written, and forced before the manifest exists.
        let log = files.log.map { "\($0.kind) \($0.path)" }
        let keyCreated = try XCTUnwrap(log.firstIndex(of: "create \(id)/key.seal"))
        let manifestCreated = try XCTUnwrap(log.firstIndex(of: "create \(id)/manifest.jsonl"))
        XCTAssertLessThan(keyCreated, manifestCreated)
        XCTAssertTrue(log[keyCreated..<manifestCreated].contains("sync \(id)/key.seal"))
        XCTAssertTrue(log[keyCreated..<manifestCreated].contains("dirsync \(id)"))
        let keyFile = try Self.keyFile(files, id: id)
        XCTAssertEqual(keyFile.count, 88)
        let unwrapped = try store.unwrap(keyFile, recording: id)
        // S5: the begin line is format 2 and line 1 names the key.
        let entries = try Self.entries(files, id: id)
        guard case .begin(let header) = entries[0], case .key(let kid) = entries[1] else { return XCTFail("\(entries.prefix(2))") }
        XCTAssertEqual(header.version, 2)
        XCTAssertEqual(kid, unwrapped.dek)
        // The same audio through a plain capture gives the samples each sealed chunk must hold.
        let plainFiles = MemoryFileSystem()
        let plain = CaptureRig(files: plainFiles)
        try plain.capture.start(id: id)
        plain.feed(audio)
        plain.capture.finish()
        let reading = try FolderReading(files, id: id)
        XCTAssertEqual(reading.replay.damage, [])
        XCTAssertEqual(reading.state.orderedPieces.map(\.range), try FolderReading(plainFiles, id: id).state.orderedPieces.map(\.range))
        XCTAssertGreaterThanOrEqual(reading.state.pieces.count, 2)
        for piece in reading.state.orderedPieces {
            let chunk = try files.readAll(RecordingFolder.chunkPath(id, piece.index)!)
            XCTAssertEqual(Array(chunk.prefix(8)), AudioSealLayout.magic, "no chunk is plain")
            let opened = try Self.opened(files, store, id: id, index: piece.index)
            XCTAssertEqual(opened.state, .complete)
            XCTAssertEqual(opened.header.fields, .chunk(index: piece.index, rate: 16_000, channels: 1, dek: kid))
            let plainChunk = try plainFiles.readAll(RecordingFolder.chunkPath(id, piece.index)!)
            XCTAssertEqual(opened.plaintext, Array(plainChunk.dropFirst(CAFAudio.headerBytes)), "piece \(piece.index)")
        }
        // Every write to a chunk is its header, or whole segments, or one final segment:
        // nothing reaches a chunk file unsealed, and only its creator writes it.
        for write in files.writes where write.path.components.contains(RecordingFolder.audio) {
            XCTAssertTrue(write.byCreator)
            XCTAssertTrue(write.bytes.count == 80 || write.bytes.count % 6_416 == 0 || write.bytes.count < 6_416,
                          "\(write.path) \(write.bytes.count)")
        }
    }

    /// The double answering each error: the start stops before any folder, file,
    /// microphone, observer, power assertion, or disk reading.
    func testEachKeyErrorStopsTheStartBeforeAnythingIsTouched() throws {
        let errors: [AudioKeyStoreError] = [.unavailable, .locked, .missing, .denied]
        for error in errors {
            for operation in ["wrappingKey", "wrap"] {
                let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
                if operation == "wrap" { store.failWrap = error } else { store.failWrappingKey = error }
                let sealed = rig(files, store)
                XCTAssertThrowsError(try sealed.capture.start(id: id)) { XCTAssertEqual($0 as? CaptureError, .key(error)) }
                XCTAssertEqual(files.operations, 0, "\(operation) \(error)")
                XCTAssertTrue(files.touched.isEmpty)
                XCTAssertEqual(sealed.source.starts, 0)
                XCTAssertEqual(sealed.power.holds, 0)
                XCTAssertFalse(sealed.events.observing)
                XCTAssertEqual(sealed.disk.reads, 0)
            }
        }
    }

    /// The index's rules in the double: a damaged index is `denied` and makes no key; an
    /// index whose current key is gone answers `missing`; two creators make one index.
    func testTheDoublesIndexRules() throws {
        let store = InMemoryAudioKeyStore()
        for bad: [UInt8] in [[], [1], [2] + [UInt8](repeating: 0, count: 17), [1] + [UInt8](repeating: 0, count: 16) + [9],
                             [1] + [UInt8](repeating: 0, count: 16) + [1]] {
            store.setItem(InMemoryAudioKeyStore.indexAccount, bad)
            XCTAssertThrowsError(try store.wrappingKey(create: true)) { XCTAssertEqual($0 as? AudioKeyStoreError, .denied) }
        }
        XCTAssertEqual(store.keysMade, 0, "a damaged index never makes a second first key")
        store.setItem(InMemoryAudioKeyStore.indexAccount, nil)
        XCTAssertThrowsError(try store.wrappingKey(create: false)) { XCTAssertEqual($0 as? AudioKeyStoreError, .missing) }
        let first = try store.wrappingKey(create: true)
        XCTAssertEqual(try store.wrappingKey(create: true), first)
        XCTAssertEqual(store.keysMade, 1)
        store.setItem(first.hex, nil)
        XCTAssertThrowsError(try store.wrappingKey(create: true)) { XCTAssertEqual($0 as? AudioKeyStoreError, .missing) }
        let files = MemoryFileSystem()
        XCTAssertThrowsError(try rig(files, store).capture.start(id: id)) { XCTAssertEqual($0 as? CaptureError, .key(.missing)) }
        XCTAssertEqual(files.operations, 0)
        // A pending key wraps new recordings.
        let pending = AudioKeyId([7, 7, 7, 7, 7, 7, 7, 7])!
        store.setItem(pending.hex, [UInt8](repeating: 3, count: 32))
        store.setItem(InMemoryAudioKeyStore.indexAccount, InMemoryAudioKeyStore.indexBytes(.init(current: first, pending: pending, retiring: [])))
        XCTAssertEqual(try store.wrappingKey(create: false), pending)
        // The race: another creator adds its index between our two adds.
        let race = InMemoryAudioKeyStore()
        race.betweenFirstAdds = { [unowned race] in
            race.betweenFirstAdds = nil
            _ = try? race.wrappingKey(create: true)
        }
        let winner = try race.wrappingKey(create: true)
        XCTAssertEqual(try race.index().current, winner)
        XCTAssertEqual(race.accounts.filter { $0 != InMemoryAudioKeyStore.indexAccount }, [winner.hex], "the loser's key was deleted")
    }

    // MARK: The forcing rule

    /// A force at every drain that appended a segment, and at every cut; each force timed,
    /// and one over 250 ms counted and reported with its duration.
    func testEveryDrainThatAppendedIsForcedAndASlowForceIsAMiss() throws {
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore(), clock = StepClock()
        let sealed = rig(files, store, clock: clock)
        var misses: [UInt64] = []
        sealed.capture.onForceMiss = { misses.append($0) }
        var chunkSyncs = 0
        files.onSync = { path in
            guard path.components.contains(RecordingFolder.audio) else { return }
            chunkSyncs += 1
            clock.now += chunkSyncs == 7 ? 300_000_000 : 2_000_000
        }
        try sealed.capture.start(id: id)
        sealed.feed(TestAudio.talk(seconds: 35))
        sealed.capture.finish()
        let capture = sealed.capture
        XCTAssertGreaterThan(capture.drainsAppending, 100)
        XCTAssertEqual(capture.drainForces, capture.drainsAppending, "every drain that appended a segment forced the file")
        let status = capture.status
        XCTAssertEqual(status.forceMisses, 1)
        XCTAssertEqual(misses, [300_000_000])
        XCTAssertEqual(status.longestForceNs, 300_000_000)
        // Forces of chunks: one at each drain that appended, one for each header (L1), one at
        // each cut; nothing else.
        let pieces = try FolderReading(files, id: id).state.pieces.count
        XCTAssertEqual(chunkSyncs, capture.drainForces + 2 * pieces)
        XCTAssertEqual(status.forces, capture.drainForces + pieces)
    }

    // MARK: A failed write in the live process

    /// The operation number of the `n`-th call of `kind` on a chunk file, from a run with
    /// nothing injected.
    func chunkOperation(_ kind: String, _ n: Int, seconds: Double) throws -> Int {
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        let dry = rig(files, store)
        try dry.capture.start(id: id)
        dry.feed(TestAudio.loud(TestAudio.seconds(seconds)))
        dry.capture.finish()
        let matches = files.log.enumerated().filter { $0.element.kind == kind && $0.element.path.components.contains(RecordingFolder.audio) }
        return matches[n].offset + 1
    }

    struct FailureRun {
        let files: MemoryFileSystem
        let store: InMemoryAudioKeyStore
        let entries: [ManifestEntry]
        /// While listening, and after the finish.
        let status: CaptureStatus
        let final: CaptureStatus
        let fed: Int64
    }

    /// A run with a failure injected. Nothing is read from the file system until the run
    /// ends, so operation numbers match the run with nothing injected.
    func runWithFailure(_ configure: (MemoryFileSystem) -> Void, seconds: Double = 3) throws -> FailureRun {
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        configure(files)
        let sealed = rig(files, store)
        try sealed.capture.start(id: id)
        let audio = TestAudio.loud(TestAudio.seconds(seconds))
        sealed.feed(audio)
        let status = sealed.capture.status
        sealed.capture.finish()
        files.failOnceAt = []
        files.shortWriteAt = nil
        let entries = try Self.entries(files, id: id)
        XCTAssertFalse(entries.contains { if case .event(.ownerGone, _) = $0 { return true }; return false }, "no owner_gone in the live process")
        return FailureRun(files: files, store: store, entries: entries, status: status, final: sealed.capture.status, fed: Int64(audio.count))
    }

    static func isGone(_ entry: ManifestEntry) -> Bool {
        if case .event(.captureFailed, _) = entry { return true }
        return false
    }

    /// The pieces and gaps of a run, and checks that time is whole: the pieces and gaps
    /// tile every sample fed.
    func checkTiling(_ run: FailureRun, file: StaticString = #filePath, line: UInt = #line) throws {
        let reading = try FolderReading(run.files, id: id)
        XCTAssertEqual(reading.replay.damage, [], file: file, line: line)
        XCTAssertEqual(reading.state.endSample, run.fed, "pieces and gaps cover every sample, so positions match time", file: file, line: line)
        for piece in reading.state.orderedPieces {
            let opened = try Self.opened(run.files, run.store, id: id, index: piece.index)
            let bytes = Int(piece.range.length) * 2
            XCTAssertNotNil(opened.audio(forLineOf: bytes, open: piece.kind == .open).success, "piece \(piece.index)", file: file, line: line)
        }
    }

    /// A failed write of the second batch of segments: the file's first batch is its
    /// verified prefix, named by an `open` line; a `gap` line counts the rest; the next chunk
    /// starts after them.
    func testAFailedWriteNamesTheVerifiedPrefixAndAGap() throws {
        let failing = try chunkOperation("write", 2, seconds: 3)
        let run = try runWithFailure { $0.failOnceAt = [failing] }
        XCTAssertEqual(run.status.phase, .listening, "the recording keeps listening")
        XCTAssertEqual(run.status.failedChunks, 1)
        guard let openAt = run.entries.firstIndex(where: { if case .piece(_, _, .open, _, _) = $0 { return true }; return false }),
              case .piece(let index, let range, .open, 16_000, _) = run.entries[openAt],
              case .event(.gap(let dropped), _) = run.entries[openAt + 1],
              case .piece(let next, let nextRange, _, _, _) = run.entries[openAt + 2]
        else { return XCTFail("\(run.entries)") }
        XCTAssertEqual(index, 0)
        XCTAssertEqual(range, SampleRange(0, 3_200), "one whole segment was written and verified before the failed batch")
        XCTAssertGreaterThan(dropped, 0)
        XCTAssertEqual(next, 1)
        XCTAssertEqual(nextRange.from, range.to + dropped)
        XCTAssertFalse(run.entries.contains { if case .event(.ownerGone, _) = $0 { return true }; return false })
        // The failed file is never written again: its last write is the one before the failure.
        let writesToFailed = run.files.writes.filter { $0.path == RecordingFolder.chunkPath(id, 0)! }
        XCTAssertEqual(writesToFailed.count, 2, "the header and the first batch")
        try checkTiling(run)
    }

    /// A failed force: the line names only the segments a successful force covered, even
    /// though the file reads back more. The first force after the header fails: no segment
    /// was covered, so the chunk gets no line, the gap counts its samples, and its index is
    /// never used again.
    func testAFailedForceNamesOnlyWhatAForceCovered() throws {
        let failing = try chunkOperation("sync", 1, seconds: 3)
        let run = try runWithFailure { $0.failOnceAt = [failing] }
        XCTAssertEqual(run.status.phase, .listening)
        XCTAssertEqual(run.status.failedChunks, 1)
        XCTAssertGreaterThan(try run.files.readAll(RecordingFolder.chunkPath(id, 0)!).count, 80, "the file holds segments")
        guard case .event(.gap(let dropped), _) = run.entries[2], case .piece(1, let next, _, _, _) = run.entries[3] else {
            return XCTFail("\(run.entries)")
        }
        XCTAssertEqual(next.from, dropped)
        XCTAssertFalse(run.entries.contains { if case .piece(0, _, _, _, _) = $0 { return true }; return false })
        try checkTiling(run)
    }

    /// Every chunk write and every chunk force failing once, in turn, and short writes: the
    /// pieces and gaps always tile time, every line's audio verifies, and the recording
    /// keeps listening.
    func testAFailureAtAnyChunkWriteOrForceKeepsTimeWhole() throws {
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        let dry = rig(files, store)
        try dry.capture.start(id: id)
        dry.feed(TestAudio.loud(TestAudio.seconds(3)))
        dry.capture.finish()
        let points = files.log.enumerated().filter { ["write", "sync"].contains($0.element.kind) && $0.element.path.components.contains(RecordingFolder.audio) }
        XCTAssertGreaterThan(points.count, 20)
        // A chunk's create, header write, and header force are the L1 operations: a failure
        // there ends the recording with `capture_failed`, as in format 1.
        var seen: [CapturePath: Set<String>] = [:]
        var headerOps: Set<Int> = []
        for point in points where seen[point.element.path, default: []].insert(point.element.kind).inserted {
            headerOps.insert(point.offset)
        }
        for point in points {
            for short in [false, true] where !short || point.element.kind == "write" {
                let run = try runWithFailure({ files in
                    if short { files.shortWriteAt = point.offset + 1 } else { files.failOnceAt = [point.offset + 1] }
                })
                if headerOps.contains(point.offset) {
                    XCTAssertTrue(run.entries.contains(where: Self.isGone), "\(point)")
                    XCTAssertEqual(try FolderReading(run.files, id: id).replay.damage, [])
                    continue
                }
                XCTAssertEqual(run.final.failedChunks, 1, "\(point)")
                XCTAssertFalse(run.entries.contains(where: Self.isGone), "\(point) \(String(describing: run.final.failure))")
                try checkTiling(run)
                // An open line names only whole segments.
                for case .piece(_, let range, .open, _, _) in run.entries { XCTAssertEqual(range.length % 3_200, 0) }
            }
        }
    }

    /// When the manifest cannot take the failure's lines either, the recording ends with
    /// `capture_failed`, naming the covered segments it could not name before.
    func testAFailedLineAfterAFailedWriteEndsWithCaptureFailed() throws {
        let failing = try chunkOperation("write", 2, seconds: 3)
        // The operation that writes the `open` line, from a run with only the chunk's failure.
        let probe = try runWithFailure { $0.failOnceAt = [failing] }
        let lineWrite = try XCTUnwrap(probe.files.log.enumerated().first {
            $0.offset >= failing && $0.element.kind == "write" && $0.element.path == RecordingFolder.manifestPath(id)!
        }).offset + 1
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        // The chunk's write fails, then the manifest's write of the `open` line.
        files.failOnceAt = [failing, lineWrite]
        let sealed = rig(files, store)
        try sealed.capture.start(id: id)
        sealed.feed(TestAudio.loud(TestAudio.seconds(3)))
        XCTAssertNotNil(sealed.capture.status.failure)
        XCTAssertFalse(sealed.source.isRunning, "the microphone stopped")
        let entries = try Self.entries(files, id: id)
        guard let failed = entries.firstIndex(where: { if case .event(.captureFailed, _) = $0 { return true }; return false }),
              case .event(.captureFailed(let flushed), _) = entries[failed]
        else { return XCTFail("\(entries)") }
        XCTAssertEqual(flushed, 3_200)
        XCTAssertEqual(entries.count, failed + 2)
        guard case .piece(0, SampleRange(0, 3_200), .open, _, _) = entries[failed + 1] else { return XCTFail("\(entries)") }
        let reading = try FolderReading(files, id: id)
        XCTAssertEqual(reading.replay.damage, [])
        XCTAssertEqual(reading.state.recording.phase, .interrupted)
        XCTAssertEqual(files.heldLocks, 0)
    }

    // MARK: Recovery

    /// A crash while listening: the next launch forces the open chunk, opens it with the
    /// key, names its verified whole segments with an `open` line, then `owner_gone`. A
    /// second recovery changes nothing. Without the key nothing is written.
    func testRecoveryNamesTheVerifiedPrefixOfTheOpenChunk() throws {
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        let sealed = rig(files, store)
        try sealed.capture.start(id: id)
        sealed.feed(TestAudio.loud(TestAudio.seconds(12)))
        var rng = SeededGenerator(seed: 9)
        let image = files.crashImage(&rng)
        for error: AudioKeyStoreError in [.locked, .missing, .denied, .unavailable] {
            store.failUnwrap = error
            let before = image.nodes
            XCTAssertThrowsError(try RecordingRecovery.markInterrupted(CaptureRig.on, atRest: .sealed(store), id: id, files: image,
                                                                       device: CaptureRig.device, clock: StubClock())) {
                XCTAssertEqual($0 as? CaptureError, .key(error))
            }
            XCTAssertEqual(image.nodes, before, "nothing written, not even the torn tail's cut")
        }
        store.failUnwrap = nil
        XCTAssertThrowsError(try RecordingRecovery.markInterrupted(CaptureRig.on, id: id, files: image, device: CaptureRig.device, clock: StubClock())) {
            XCTAssertEqual($0 as? CaptureError, .key(.unavailable), "a plain build cannot recover a sealed recording")
        }
        let offers = try RecordingRecovery.scan(CaptureRig.on, files: image, device: CaptureRig.device)
        // The scan reads sizes only, without a key: an estimate of what the torn file holds.
        XCTAssertEqual(offers.count, 1)
        XCTAssertTrue((1...(12 * 16_000)).contains(offers.first?.openSamples ?? 0))
        let state = try RecordingRecovery.markInterrupted(CaptureRig.on, atRest: .sealed(store), id: id, files: image, device: CaptureRig.device,
                                                          clock: StubClock())
        XCTAssertEqual(state.recording.phase, .interrupted)
        let entries = try Self.entries(image, id: id)
        guard case .piece(0, let range, .open, _, _) = entries[entries.count - 2], case .event(.ownerGone, _) = entries.last else {
            return XCTFail("\(entries)")
        }
        let opened = try Self.opened(image, store, id: id, index: 0)
        XCTAssertEqual(range.length, Int64(opened.verifiedSegments) * 3_200)
        XCTAssertGreaterThan(range.length, 0)
        let bytesAfter = try image.readAll(RecordingFolder.chunkPath(id, 0)!)
        XCTAssertEqual(bytesAfter, image.data(RecordingFolder.chunkPath(id, 0)!), "nothing was written into the chunk")
        let again = try RecordingRecovery.markInterrupted(CaptureRig.on, atRest: .sealed(store), id: id, files: image, device: CaptureRig.device,
                                                          clock: StubClock())
        XCTAssertEqual(again, state, "a second recovery writes nothing more")
    }

    /// A chunk the header of a later file follows, with no line: the open piece is only the
    /// highest file, so a failed chunk's samples, which a gap counts, are never named twice.
    func testRecoveryNamesOnlyTheHighestChunk() throws {
        let failing = try chunkOperation("sync", 1, seconds: 3)
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        files.failOnceAt = [failing]
        let sealed = rig(files, store)
        try sealed.capture.start(id: id)
        sealed.feed(TestAudio.loud(TestAudio.seconds(2)))
        let image = files.image()
        let before = try FolderReading(image, id: id).state.endSample
        _ = try RecordingRecovery.markInterrupted(CaptureRig.on, atRest: .sealed(store), id: id, files: image, device: CaptureRig.device,
                                                  clock: StubClock())
        let reading = try FolderReading(image, id: id)
        XCTAssertEqual(reading.replay.damage, [])
        XCTAssertNil(reading.state.pieces[0], "the failed chunk keeps no line")
        XCTAssertEqual(reading.state.pieces[1]?.range.from, before, "the open chunk starts after the gap")
    }

    /// A plain chunk in a format 2 folder is not this format's: it is not named and is left.
    func testAPlainChunkInASealedFolderIsLeftAlone() throws {
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        let sealed = rig(files, store)
        try sealed.capture.start(id: id)
        sealed.capture.pause(.toggle)
        let plain = CAFAudio.header(rate: 16_000) + [UInt8](repeating: 1, count: 6_400)
        let file = try files.create(RecordingFolder.chunkPath(id, 0)!)
        try files.write(file, plain)
        files.close(file)
        sealed.capture.shutdown()
        _ = try RecordingRecovery.markInterrupted(CaptureRig.on, atRest: .sealed(store), id: id, files: files, device: CaptureRig.device,
                                                  clock: StubClock())
        XCTAssertTrue(try FolderReading(files, id: id).state.pieces.isEmpty)
        XCTAssertEqual(files.data(RecordingFolder.chunkPath(id, 0)!), plain)
    }

    /// A paused sealed recording continues under its own key; a plain one does not continue
    /// sealed.
    func testAPausedRecordingContinuesUnderItsKey() throws {
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        let first = rig(files, store)
        try first.capture.start(id: id)
        first.feed(TestAudio.loud(TestAudio.seconds(2)))
        first.capture.pause(.toggle)
        first.capture.shutdown()
        let second = rig(files, store)
        try second.capture.open(id: id)
        try second.capture.resume()
        second.feed(TestAudio.loud(TestAudio.seconds(2)))
        second.capture.finish()
        let reading = try FolderReading(files, id: id)
        XCTAssertEqual(reading.replay.damage, [])
        XCTAssertEqual(reading.state.pieces.count, 2)
        for index in reading.state.pieces.keys { XCTAssertEqual(try Self.opened(files, store, id: id, index: index).state, .complete) }
        let plainFiles = MemoryFileSystem()
        let plain = CaptureRig(files: plainFiles)
        try plain.capture.start(id: id)
        plain.capture.pause(.toggle)
        plain.capture.shutdown()
        XCTAssertThrowsError(try rig(plainFiles, store).capture.open(id: id)) { XCTAssertEqual($0 as? CaptureError, .notWritable) }
    }

    /// A start stopped after its folder and before any chunk: the next launch removes the
    /// folder, `key.seal` first, before the scan; nothing is offered at 0:00.
    func testAStartStoppedBeforeAnyAudioIsRemoved() throws {
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        let sealed = rig(files, store)
        try sealed.capture.start(id: id)
        let image = files.image()
        image.failAt = nil
        XCTAssertEqual(try RecordingRecovery.removeStartsWithoutAudio(CaptureRig.on, files: image), [id])
        XCTAssertEqual(image.removed.first, RecordingFolder.folder(id)!.appending(AudioSealLayout.keyFileName))
        XCTAssertFalse(image.isDirectory(RecordingFolder.folder(id)!))
        XCTAssertEqual(try RecordingRecovery.scan(CaptureRig.on, files: image, device: CaptureRig.device), [])
        // One with audio stays.
        sealed.feed(TestAudio.loud(TestAudio.seconds(1)))
        let withAudio = files.image()
        XCTAssertEqual(try RecordingRecovery.removeStartsWithoutAudio(CaptureRig.on, files: withAudio), [])
        XCTAssertThrowsError(try RecordingRecovery.removeStartsWithoutAudio(.off, files: withAudio))
    }
}
#endif
