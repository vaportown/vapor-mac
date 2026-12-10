// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
import XCTest
@testable import VaporSpeechCore

/// Every write path that seals: a stop at every file operation of each, with the invariants
/// checked on every crash image and after the next run; nonce uniqueness as a property over
/// all of them; reading format 1 recordings; the migration and conversion under the key
/// store's errors.
final class SealedPathsTests: XCTestCase {
    let id = "rec_01JSEALED"
    let oldName = LegacyDictationMigrationTests.oldName

    // MARK: Invariants

    /// Every file under `files`, with its bytes.
    static func allFiles(_ files: MemoryFileSystem) -> [(CapturePath, [UInt8])] {
        files.nodes.compactMap { path, node in node.isDirectory ? nil : (path, node.data) }.sorted { $0.0.description < $1.0.description }
    }

    static func isChunk(_ path: CapturePath) -> Bool { path.parent.name == RecordingFolder.audio }
    static func isSealed(_ bytes: [UInt8]) -> Bool { bytes.count >= 8 && Array(bytes.prefix(8)) == AudioSealLayout.magic }
    static func isPlain(_ bytes: [UInt8]) -> Bool { bytes.count >= 4 && Array(bytes.prefix(4)) == Array("caff".utf8) }

    /// Holds on any image of a sealed path: no plaintext chunk outside a folder a rule
    /// removes or converts, and no sealed chunk in a folder without its `key.seal`.
    static func checkImage(_ files: MemoryFileSystem, plainAllowedIn: (String) -> Bool = { _ in false }, _ label: String,
                           file: StaticString = #filePath, line: UInt = #line) {
        for (path, bytes) in allFiles(files) where isChunk(path) {
            let folder = path.parent.parent
            let name = folder.name ?? ""
            if isPlain(bytes) { XCTAssertTrue(plainAllowedIn(name), "\(label): plaintext \(path)", file: file, line: line) }
            if isSealed(bytes) {
                XCTAssertEqual(files.nodes[folder.appending(AudioSealLayout.keyFileName)!]?.data.count, 88,
                               "\(label): \(path) without its key file", file: file, line: line)
            }
        }
    }

    /// After a path finishes: every chunk that holds a verified segment is named by a line,
    /// and opens with the audio its line names.
    static func checkNamed(_ files: MemoryFileSystem, store: InMemoryAudioKeyStore, id: String, _ label: String,
                           file: StaticString = #filePath, line: UInt = #line) throws {
        let reading = try FolderReading(files, id: id)
        XCTAssertEqual(reading.replay.damage, [], label, file: file, line: line)
        guard let keyFile = files.nodes[RecordingFolder.folder(id)!.appending(AudioSealLayout.keyFileName)!]?.data,
              let key = store.recordingKey(keyFile, recording: id) else { return }
        for (path, bytes) in allFiles(files) where isChunk(path) && path.parent.parent == RecordingFolder.folder(id)! {
            guard case .success(let opened) = AudioSeal.open(bytes, key: key, recording: id) else { continue }
            let index = opened.header.fields.index
            guard let piece = reading.state.pieces[index] else {
                XCTAssertEqual(opened.verifiedSegments, 0, "\(label): \(path) holds audio no line names", file: file, line: line)
                continue
            }
            XCTAssertGreaterThanOrEqual(piece.range.length, Int64(opened.verifiedSegments * opened.header.fields.segmentSize / 2) - 0,
                                        "\(label): verified audio beyond its line", file: file, line: line)
            XCTAssertNotNil(opened.audio(forLineOf: Int(piece.range.length) * 2, open: piece.kind == .open).success, "\(label): \(path)",
                            file: file, line: line)
        }
    }

    // MARK: The live path and recovery

    /// Stopped at every file operation of a start and a short recording, then recovered:
    /// no sealed chunk ever lacks its key file, no plaintext chunk is ever written, every
    /// verified segment is named after recovery, and a second recovery writes nothing.
    func testALiveRecordingStoppedAtEveryOperation() throws {
        let store = InMemoryAudioKeyStore()
        let audio = TestAudio.loud(TestAudio.seconds(2.5))
        let total: Int = try {
            let files = MemoryFileSystem()
            let run = CaptureRig(files: files, atRest: .sealed(store), forceClock: StepClock())
            try run.capture.start(id: id)
            run.feed(audio)
            run.capture.finish()
            return files.operations
        }()
        XCTAssertGreaterThan(total, 30)
        for failAt in 1...total {
            let files = MemoryFileSystem()
            files.failAt = failAt
            files.failure = .crash
            let run = CaptureRig(files: files, atRest: .sealed(store), forceClock: StepClock())
            if (try? run.capture.start(id: id)) != nil {
                run.feed(audio)
                run.capture.finish()
            }
            var rng = SeededGenerator(seed: UInt64(failAt) &* 0x9E37)
            let image = files.crashImage(&rng)
            Self.checkImage(image, "failAt \(failAt)")
            let removed = try RecordingRecovery.removeStartsWithoutAudio(CaptureRig.on, files: image)
            guard !removed.contains(id), image.isDirectory(RecordingFolder.folder(id)!),
                  image.nodes[RecordingFolder.manifestPath(id)!].map({ !$0.data.isEmpty }) == true else { continue }
            _ = try? RecordingRecovery.markInterrupted(CaptureRig.on, atRest: .sealed(store), id: id, files: image, device: CaptureRig.device,
                                                       clock: StubClock())
            try Self.checkNamed(image, store: store, id: id, "failAt \(failAt)")
            let before = image.nodes
            _ = try? RecordingRecovery.markInterrupted(CaptureRig.on, atRest: .sealed(store), id: id, files: image, device: CaptureRig.device,
                                                       clock: StubClock())
            XCTAssertEqual(image.nodes.mapValues(\.data), before.mapValues(\.data), "failAt \(failAt): a second recovery changes nothing")
        }
    }

    /// A format 1 recording, made by the plain test build, is read and recovered by a
    /// sealing build as it was: plain chunks, `stop` lines, no key needed.
    func testAFormat1RecordingIsReadAsItWas() throws {
        let files = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        let plain = CaptureRig(files: files)
        try plain.capture.start(id: id)
        plain.feed(TestAudio.loud(TestAudio.seconds(3)))
        var rng = SeededGenerator(seed: 3)
        let image = files.crashImage(&rng)
        store.failUnwrap = .locked
        store.failWrappingKey = .locked
        let state = try RecordingRecovery.markInterrupted(CaptureRig.on, atRest: .sealed(store), id: id, files: image, device: CaptureRig.device,
                                                          clock: StubClock())
        XCTAssertEqual(state.header?.version, ManifestFormat.plainVersion)
        XCTAssertFalse(state.isSealed)
        XCTAssertEqual(state.pieces[0]?.kind, .stop)
        XCTAssertEqual(store.calls, 0, "a format 1 recording asks the store for nothing")
        XCTAssertNil(image.nodes[RecordingFolder.folder(id)!.appending(AudioSealLayout.keyFileName)!])
        Self.checkImage(image, plainAllowedIn: { $0 == self.id }, "format 1")
    }

    // MARK: The migration

    func testTheMigrationSealsItsCopyAndWaitsForTheKey() throws {
        let samples: [Float] = (0..<(8_000 * 35)).map { Float($0 % 7) / 10 }
        let bytes = LegacyDictationMigrationTests.legacyFile(samples: samples, rate: 8_000)
        let recordingId = try XCTUnwrap(LegacyDictationMigration.recordingId(forLegacyName: oldName))
        for error: AudioKeyStoreError in [.unavailable, .locked, .missing, .denied] {
            let legacy = MemoryFileSystem(), recordings = MemoryFileSystem(), store = InMemoryAudioKeyStore()
            store.failWrappingKey = error
            try LegacyDictationMigrationTests.put(bytes, named: oldName, in: legacy)
            let outcome = try LegacyDictationMigration.migrate(CaptureRig.on, atRest: .sealed(store), legacy: legacy, recordings: recordings,
                                                               device: "dev", clock: StubClock())
            XCTAssertEqual(outcome.leftInPlace[oldName], .key(error))
            XCTAssertEqual(try legacy.list(.root), [oldName])
            XCTAssertFalse(recordings.nodes.keys.contains { $0.components.first?.contains(recordingId.dropFirst(4)) == true })
        }
        let legacy = MemoryFileSystem(), recordings = MemoryFileSystem(), store = InMemoryAudioKeyStore()
        try LegacyDictationMigrationTests.put(bytes, named: oldName, in: legacy)
        let outcome = try LegacyDictationMigration.migrate(CaptureRig.on, atRest: .sealed(store), legacy: legacy, recordings: recordings,
                                                           device: "dev", clock: StubClock())
        XCTAssertEqual(outcome.migrated[oldName], recordingId)
        XCTAssertEqual(try legacy.list(.root), [])
        let reading = try FolderReading(recordings, id: recordingId)
        XCTAssertTrue(reading.state.isSealed)
        XCTAssertEqual(reading.state.recording.speechSamples, Int64(samples.count))
        Self.checkImage(recordings, "migrated")
        try Self.checkNamed(recordings, store: store, id: recordingId, "migrated")
        // The samples come back, as 16-bit integers.
        let key = try XCTUnwrap(store.recordingKey(try recordings.readAll(RecordingFolder.folder(recordingId)!.appending(AudioSealLayout.keyFileName)!),
                                                   recording: recordingId))
        var decoded: [Int16] = []
        for piece in reading.state.orderedPieces {
            let opened = try AudioSeal.open(try recordings.readAll(RecordingFolder.chunkPath(recordingId, piece.index)!), key: key, recording: recordingId).get()
            decoded += stride(from: 0, to: opened.plaintext.count, by: 2).map { Int16(bitPattern: UInt16(opened.plaintext[$0]) | UInt16(opened.plaintext[$0 + 1]) << 8) }
        }
        XCTAssertEqual(decoded.count, samples.count)
        XCTAssertEqual(decoded[3], Int16((Float(3) / 10 * 32_767).rounded()))
        // A staging copy whose key cannot be had is left untouched.
        let staged = MemoryFileSystem(), again = MemoryFileSystem()
        try LegacyDictationMigrationTests.put(bytes, named: oldName, in: again)
        staged.failAt = recordings.operations - 3
        staged.failure = .crash
        _ = try? LegacyDictationMigration.migrate(CaptureRig.on, atRest: .sealed(store), legacy: again, recordings: staged, device: "dev", clock: StubClock())
        let purged = MemoryFileSystem()
        var rng = SeededGenerator(seed: 5)
        let image = staged.crashImage(&rng)
        store.failUnwrap = .locked
        let before = image.nodes.mapValues(\.data)
        let waiting = try LegacyDictationMigration.migrate(CaptureRig.on, atRest: .sealed(store), legacy: purged, recordings: image, device: "dev",
                                                           clock: StubClock())
        if !waiting.waitingForKey.isEmpty { XCTAssertEqual(image.nodes.mapValues(\.data), before, "nothing touched while the key is locked") }
    }

    /// Stopped at every operation and run again: one sealed recording, complete; the old file
    /// goes only after its copy is complete; no image has a plaintext chunk or a sealed chunk
    /// without its key file.
    func testASealedMigrationStoppedAtEveryOperation() throws {
        let samples: [Float] = (0..<(8_000 * 12)).map { Float($0 % 7) / 10 }
        let bytes = LegacyDictationMigrationTests.legacyFile(samples: samples, rate: 8_000)
        let recordingId = try XCTUnwrap(LegacyDictationMigration.recordingId(forLegacyName: oldName))
        let store = InMemoryAudioKeyStore()
        let total: Int = try {
            let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
            try LegacyDictationMigrationTests.put(bytes, named: oldName, in: legacy)
            _ = try LegacyDictationMigration.migrate(CaptureRig.on, atRest: .sealed(store), legacy: legacy, recordings: recordings, device: "dev",
                                                     clock: StubClock())
            return recordings.operations
        }()
        for failAt in 1...total {
            let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
            try LegacyDictationMigrationTests.put(bytes, named: oldName, in: legacy)
            recordings.failAt = failAt
            recordings.failure = .crash
            _ = try? LegacyDictationMigration.migrate(CaptureRig.on, atRest: .sealed(store), legacy: legacy, recordings: recordings, device: "dev",
                                                      clock: StubClock())
            var rng = SeededGenerator(seed: UInt64(failAt) &* 0x2545)
            let image = recordings.crashImage(&rng)
            Self.checkImage(image, "failAt \(failAt)")
            if (try legacy.list(.root)).isEmpty {
                XCTAssertEqual(try FolderReading(image, id: recordingId).state.recording.speechSamples, Int64(samples.count), "failAt \(failAt)")
            }
            let outcome = try LegacyDictationMigration.migrate(CaptureRig.on, atRest: .sealed(store), legacy: legacy, recordings: image, device: "dev",
                                                               clock: StubClock())
            XCTAssertTrue(outcome.leftInPlace.isEmpty, "failAt \(failAt): \(outcome.leftInPlace)")
            XCTAssertEqual(try image.list(.root), [recordingId], "failAt \(failAt)")
            XCTAssertEqual(try FolderReading(image, id: recordingId).state.recording.speechSamples, Int64(samples.count), "failAt \(failAt)")
            Self.checkImage(image, "failAt \(failAt) after")
            try Self.checkNamed(image, store: store, id: recordingId, "failAt \(failAt) after")
        }
    }

    // MARK: The conversion

    /// A format 1 recording with two pieces and a pause, made by the plain test build.
    func plainRecording() throws -> (MemoryFileSystem, ManifestState) {
        let files = MemoryFileSystem()
        let plain = CaptureRig(files: files)
        try plain.capture.start(id: id)
        plain.feed(TestAudio.loud(TestAudio.seconds(1.5)))
        plain.capture.pause(.toggle)
        try plain.capture.resume()
        plain.feed(TestAudio.loud(TestAudio.seconds(1.2)))
        plain.capture.finish()
        return (files, try FolderReading(files, id: id).state)
    }

    func testAConvertedRecordingKeepsEveryLineAndSample() throws {
        let (files, original) = try plainRecording()
        XCTAssertGreaterThanOrEqual(original.pieces.count, 2)
        let plainChunks = try original.orderedPieces.map { try files.readAll(RecordingFolder.chunkPath(id, $0.index)!) }
        let store = InMemoryAudioKeyStore()
        let outcome = try RecordingConversion.convertAll(CaptureRig.on, atRest: .sealed(store), files: files)
        XCTAssertEqual(outcome.converted, [id])
        XCTAssertEqual(try files.list(.root), [id])
        let converted = try FolderReading(files, id: id)
        XCTAssertEqual(converted.replay.damage, [])
        XCTAssertTrue(converted.state.isSealed)
        XCTAssertEqual(converted.state.orderedPieces.map(\.range), original.orderedPieces.map(\.range))
        XCTAssertEqual(converted.state.recording, original.recording)
        let entries = try SealedCaptureTests.entries(files, id: id)
        guard case .key = entries[1] else { return XCTFail("\(entries)") }
        XCTAssertFalse(entries.contains { if case .event(.ownerGone, _) = $0 { return true }; return false })
        for (piece, plainChunk) in zip(converted.state.orderedPieces, plainChunks) {
            let opened = try SealedCaptureTests.opened(files, store, id: id, index: piece.index)
            XCTAssertEqual(opened.state, .complete)
            XCTAssertEqual(opened.plaintext, Array(plainChunk.dropFirst(CAFAudio.headerBytes)))
        }
        Self.checkImage(files, "converted")
        XCTAssertEqual(try RecordingConversion.convertAll(CaptureRig.on, atRest: .sealed(store), files: files), .init(), "nothing left to do")
    }

    func testAConversionWithoutItsKeyTouchesNothing() throws {
        let (files, _) = try plainRecording()
        for error: AudioKeyStoreError in [.unavailable, .locked, .missing, .denied] {
            let store = InMemoryAudioKeyStore()
            store.failWrappingKey = error
            let before = files.nodes.mapValues(\.data)
            let outcome = try RecordingConversion.convertAll(CaptureRig.on, atRest: .sealed(store), files: files)
            XCTAssertEqual(outcome.kept[id], .key(error))
            XCTAssertEqual(files.nodes.mapValues(\.data), before)
        }
        XCTAssertThrowsError(try RecordingConversion.convertAll(.off, atRest: .sealed(InMemoryAudioKeyStore()), files: files))
    }

    /// Stopped at every operation, which reaches every combination of folders a stop can
    /// leave, and run again: one sealed recording with the original's lines and samples; a
    /// plaintext chunk only ever in the format 1 folder or `.unsealed-`, which the rules
    /// remove; no sealed chunk without its key file.
    func testAConversionStoppedAtEveryOperation() throws {
        let (files, original) = try plainRecording()
        let store = InMemoryAudioKeyStore()
        let total: Int = try {
            let copy = files.image()
            let before = copy.operations
            _ = try RecordingConversion.convertAll(CaptureRig.on, atRest: .sealed(store), files: copy)
            return copy.operations - before
        }()
        var combinations: Set<[String]> = []
        for failAt in 1...total {
            let run = files.image()
            run.failAt = run.operations + failAt
            run.failure = .crash
            _ = try? RecordingConversion.convertAll(CaptureRig.on, atRest: .sealed(store), files: run)
            var rng = SeededGenerator(seed: UInt64(failAt) &* 0xC0DE)
            let image = run.crashImage(&rng)
            combinations.insert(try image.list(.root).map { $0.replacingOccurrences(of: id, with: "") }.sorted())
            Self.checkImage(image, plainAllowedIn: { $0 == self.id || $0 == RecordingConversion.unsealedPrefix + self.id }, "failAt \(failAt)")
            let outcome = try RecordingConversion.convertAll(CaptureRig.on, atRest: .sealed(store), files: image)
            XCTAssertEqual(outcome.kept, [:], "failAt \(failAt)")
            XCTAssertEqual(try image.list(.root), [id], "failAt \(failAt)")
            let reading = try FolderReading(image, id: id)
            XCTAssertTrue(reading.state.isSealed, "failAt \(failAt)")
            XCTAssertEqual(reading.state.orderedPieces.map(\.range), original.orderedPieces.map(\.range), "failAt \(failAt)")
            Self.checkImage(image, "failAt \(failAt) after")
            try Self.checkNamed(image, store: store, id: id, "failAt \(failAt) after")
        }
        // Every combination the rules name was reached.
        for expected: [String] in [[""], ["", RecordingConversion.sealingPrefix], [RecordingConversion.sealingPrefix, RecordingConversion.unsealedPrefix],
                                   ["", RecordingConversion.unsealedPrefix]] {
            XCTAssertTrue(combinations.contains(expected.sorted()), "\(expected) in \(combinations)")
        }
    }

    // MARK: Nonce uniqueness

    /// Over 100 seeded runs of every write path (a start, live chunks with failures injected,
    /// recovery run twice, the migration, the conversion): no chunk file is created twice,
    /// only the handle that created a file writes it, recovery writes no chunk, and every
    /// sealed file's salt, so its file key and nonces, is its own. A key file's nonce is too.
    func testNoNonceIsEverUsedTwice() throws {
        var salts = NonceLedger(), keyNonces = NonceLedger()
        func collect(_ fs: MemoryFileSystem, _ scope: String, _ label: String) {
            for (path, bytes) in Self.allFiles(fs) {
                if Self.isChunk(path), bytes.count >= 80, case .success(let header) = AudioSealHeader.parse(Array(bytes.prefix(80))) {
                    salts.add(header.salt, file: "\(scope) \(path)")
                }
                if path.name == AudioSealLayout.keyFileName, let layout = AudioKeyFileLayout.parse(bytes) {
                    keyNonces.add(layout.nonce, file: "\(scope) \(path)")
                }
            }
            var created: [CapturePath: Int] = [:]
            for entry in fs.log where entry.kind == "create" && Self.isChunk(entry.path) { created[entry.path, default: 0] += 1 }
            XCTAssertTrue(created.values.allSatisfy { $0 == 1 }, "\(label): a chunk created twice")
            XCTAssertTrue(fs.writes.allSatisfy { !Self.isChunk($0.path) || $0.byCreator }, "\(label): a chunk written by another handle")
        }
        for seed in 0..<100 {
            var rng = SeededGenerator(seed: UInt64(seed) &+ 0xA11CE)
            let store = InMemoryAudioKeyStore()
            let fs = MemoryFileSystem()
            let probe = MemoryFileSystem()
            do {
                let dry = CaptureRig(files: probe, atRest: .sealed(store), forceClock: StepClock())
                try dry.capture.start(id: id)
                dry.feed(TestAudio.loud(TestAudio.seconds(1.5)))
                dry.capture.finish()
            }
            let chunkOps = probe.log.enumerated().filter { Self.isChunk($0.element.path) && ["write", "sync"].contains($0.element.kind) }.map { $0.offset + 1 }
            fs.failOnceAt = Set((0..<rng.int(0...2)).map { _ in chunkOps[rng.int(0...(chunkOps.count - 1))] })
            let live = CaptureRig(files: fs, atRest: .sealed(store), forceClock: StepClock())
            try live.capture.start(id: id)
            live.feed(TestAudio.loud(TestAudio.seconds(1.5)))
            fs.failOnceAt = []
            let image = fs.crashImage(&rng)
            collect(fs, "seed \(seed) live", "seed \(seed) live")
            for _ in 0..<2 {
                _ = try? RecordingRecovery.markInterrupted(CaptureRig.on, atRest: .sealed(store), id: id, files: image, device: CaptureRig.device,
                                                           clock: StubClock())
                XCTAssertFalse(image.writes.contains { Self.isChunk($0.path) }, "seed \(seed): recovery wrote a chunk")
            }
            collect(image, "seed \(seed) live", "seed \(seed) recovered")
            if seed % 10 == 0 {
                let legacy = MemoryFileSystem(), recordings = MemoryFileSystem()
                let samples: [Float] = (0..<(8_000 * 3)).map { _ in Float(rng.int(0...100)) / 200 }
                try LegacyDictationMigrationTests.put(LegacyDictationMigrationTests.legacyFile(samples: samples, rate: 8_000), named: oldName, in: legacy)
                _ = try LegacyDictationMigration.migrate(CaptureRig.on, atRest: .sealed(store), legacy: legacy, recordings: recordings, device: "dev",
                                                         clock: StubClock())
                collect(recordings, "seed \(seed) migration", "seed \(seed) migration")
                let (plain, _) = try plainRecording()
                _ = try RecordingConversion.convertAll(CaptureRig.on, atRest: .sealed(store), files: plain)
                collect(plain, "seed \(seed) conversion", "seed \(seed) conversion")
            }
        }
        XCTAssertEqual(salts.repeats, [], "a salt, so a file key and its nonces, under two files")
        XCTAssertEqual(keyNonces.repeats, [])
        XCTAssertEqual(salts.distinctValues, salts.files)
        XCTAssertGreaterThan(salts.files, 150)
        XCTAssertGreaterThanOrEqual(keyNonces.files, 120)
    }

    /// The ledger fails on a repeat: the same sealed file copied under a second name, a file
    /// whose salt changed, and a second wrap with a key file's nonce.
    func testTheNonceLedgerCatchesARepeat() throws {
        let key = SymmetricKey(size: .bits256)
        let fields = AudioSealFields.chunk(index: 0, rate: 16_000, channels: 1, dek: AudioKeyId([1, 2, 3, 4, 5, 6, 7, 8])!)
        let a = try AudioSeal.seal([1, 2], fields: fields, key: key, recording: id)
        let b = try AudioSeal.seal([1, 2], fields: fields, key: key, recording: id)
        var ledger = NonceLedger()
        ledger.add(Array(a[48..<80]), file: "x/c000000.caf")
        ledger.add(Array(b[48..<80]), file: "x/c000001.caf")
        ledger.add(Array(a[48..<80]), file: "x/c000000.caf")
        XCTAssertEqual(ledger.repeats, [], "the same file seen twice is one file")
        XCTAssertEqual(ledger.files, 2)
        ledger.add(Array(a[48..<80]), file: "y/c000000.caf")
        XCTAssertEqual(ledger.repeats, ["y/c000000.caf repeats x/c000000.caf"])
        var changed = NonceLedger()
        changed.add(Array(a[48..<80]), file: "x/c000000.caf")
        changed.add(Array(b[48..<80]), file: "x/c000000.caf")
        XCTAssertEqual(changed.repeats, ["x/c000000.caf has a second salt"])
        #if AUDIO_SEAL_TEST_SALT
        // A deliberate repeat through the known-answer entry, as a writer reusing a salt would.
        let salt = Array(a[48..<80])
        let again = try AudioSeal.seal([3, 4], fields: fields, salt: salt, key: key, recording: id)
        var reused = NonceLedger()
        reused.add(Array(a[48..<80]), file: "x/c000000.caf")
        reused.add(Array(again[48..<80]), file: "z/c000000.caf")
        XCTAssertEqual(reused.repeats.count, 1)
        #endif
    }

    // MARK: The test file system

    /// The test file system: a rename is lost to a power loss until its folder is forced,
    /// and the old name stays; after the force the new name is kept.
    func testARenameKeepsTheOldNameUntilItsFolderIsForced() throws {
        let files = MemoryFileSystem()
        let from = CapturePath.root.appending(".sealing-x")!, to = CapturePath.root.appending("x")!
        try files.makeDirectory(.root)
        try files.makeDirectory(from)
        let file = try files.create(from.appending("f")!)
        try files.write(file, [1, 2, 3])
        try files.sync(file)
        try files.syncDirectory(from)
        try files.syncDirectory(.root)
        try files.rename(from, to: to)
        var rng = SeededGenerator(seed: 1)
        let lost = files.crashImage(&rng)
        XCTAssertTrue(lost.isDirectory(from))
        XCTAssertFalse(lost.isDirectory(to))
        XCTAssertEqual(lost.data(from.appending("f")!), [1, 2, 3])
        try files.syncDirectory(.root)
        let kept = files.crashImage(&rng)
        XCTAssertTrue(kept.isDirectory(to))
        XCTAssertFalse(kept.isDirectory(from))
        XCTAssertEqual(kept.data(to.appending("f")!), [1, 2, 3])
    }
}
/// Every sealed file's salt (or key file's nonce) by the file's identity: a repeat is a salt
/// under two identities, or one identity with two salts.
struct NonceLedger {
    private var byValue: [[UInt8]: String] = [:]
    private var byFile: [String: [UInt8]] = [:]
    private(set) var repeats: [String] = []
    var files: Int { byFile.count }
    var distinctValues: Int { byValue.count }

    mutating func add(_ value: [UInt8], file: String) {
        if let seen = byFile[file] {
            if seen != value { repeats.append("\(file) has a second salt") }
            return
        }
        byFile[file] = value
        if let other = byValue[value] {
            repeats.append("\(file) repeats \(other)")
        } else {
            byValue[value] = file
        }
    }
}
#endif
