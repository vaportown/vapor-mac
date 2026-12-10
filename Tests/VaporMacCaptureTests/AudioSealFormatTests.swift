// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore

/// The sealed format's layout, bounds, and reading rule, and manifest format 2: pure, with no
/// key, so they run on Linux too.
final class AudioSealFormatTests: XCTestCase {
    let dek = AudioKeyId([0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18])!
    let salt = [UInt8](repeating: 0xA5, count: 32)

    func header(_ fields: AudioSealFields) -> [UInt8] { AudioSealHeader(fields: fields, salt: salt).bytes }

    // MARK: Header

    func testAHeaderReadsBackAsItsFields() throws {
        let cases: [AudioSealFields] = [
            .chunk(index: 7, rate: 16_000, channels: 1, dek: dek), .chunk(index: 0, rate: 48_000, channels: 2, dek: dek),
            .piece(index: 3, codec: .opusCAF, rate: 16_000, channels: 1, dek: dek),
            .part(index: 2, pieces: 10...19, codec: .aacM4A, rate: 44_100, channels: 2, dek: dek),
        ]
        for fields in cases {
            let bytes = header(fields)
            XCTAssertEqual(bytes.count, 80)
            XCTAssertEqual(Array(bytes[0..<8]), AudioSealLayout.magic)
            XCTAssertEqual(try AudioSealHeader.parse(bytes).get(), AudioSealHeader(fields: fields, salt: salt))
            XCTAssertEqual(AudioSealLayout.inspect(prefix: bytes, fileSize: 96), .sealed(AudioSealHeader(fields: fields, salt: salt)))
        }
        XCTAssertEqual(AudioSealFields.chunk(index: 0, rate: 48_000, channels: 2, dek: dek).segmentSize, 38_400)
        XCTAssertEqual(AudioSealFields.chunk(index: 0, rate: 16_000, channels: 1, dek: dek).segmentSize, 6_400)
        for rate in ManifestFormat.rates { XCTAssertEqual(rate * 2 % 5, 0, "every rate divides into fifths of a second") }
    }

    /// Every header that breaks one bound is `badHeader`, read from the bytes before any key
    /// or size is used; a higher version is `newerVersion`.
    func testEveryBrokenBoundIsABadHeader() {
        let good = header(.chunk(index: 7, rate: 16_000, channels: 1, dek: dek))
        let piece = header(.piece(index: 7, codec: .opusCAF, rate: 16_000, channels: 1, dek: dek))
        let part = header(.part(index: 1, pieces: 0...9, codec: .opusCAF, rate: 16_000, channels: 1, dek: dek))
        func set(_ base: [UInt8], _ at: Int, _ value: [UInt8]) -> [UInt8] {
            var out = base
            out.replaceSubrange(at..<(at + value.count), with: value)
            return out
        }
        let bad: [String: [UInt8]] = [
            "magic": set(good, 1, [0x57]), "version 0": set(good, 8, [0]), "kind 0": set(good, 9, [0]), "kind 4": set(good, 9, [4]),
            "kind 5": set(good, 9, [5]), "algorithm": set(good, 10, [2]), "flags": set(good, 11, [1]), "header length": set(good, 12, [0, 81]),
            "reserved 14": set(good, 14, [0, 1]), "reserved 39": set(good, 39, [1]), "rate": set(good, 32, [0, 0, 0x3E, 0x81]),
            "channels 0": set(good, 36, [0]), "channels 3": set(good, 36, [3]), "chunk codec": set(good, 37, [2]), "codec 4": set(good, 37, [4]),
            "chunk bits": set(good, 38, [8]), "chunk S": set(good, 16, [0, 0, 0x19, 0x01]), "chunk first": set(good, 24, [0, 0, 0, 8]),
            "chunk last": set(good, 28, [0, 0, 0, 6]), "index past max": set(set(set(good, 20, [0, 0x0F, 0x42, 0x41]), 24, [0, 0x0F, 0x42, 0x41]), 28, [0, 0x0F, 0x42, 0x41]),
            "piece codec 1": set(piece, 37, [1]), "piece bits": set(piece, 38, [16]), "piece S": set(piece, 16, [0, 0, 0x19, 0]),
            "piece first": set(piece, 24, [0, 0, 0, 6]), "part first > last": set(part, 24, [0, 0, 0, 10]),
            "part ten or more": set(part, 28, [0, 0, 0, 10]), "short": Array(good.prefix(79)),
        ]
        for (name, bytes) in bad.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(AudioSealHeader.parse(bytes).failure, .badHeader, name)
        }
        XCTAssertEqual(AudioSealHeader.parse(set(good, 8, [2])).failure, .newerVersion(2))
        XCTAssertEqual(AudioSealLayout.inspect(prefix: set(good, 8, [7]), fileSize: 200), .sealedNewer(7))
        XCTAssertEqual(AudioSealLayout.inspect(prefix: set(good, 9, [4]), fileSize: 200), .sealedBadHeader)
        XCTAssertNotNil(try? AudioSealHeader.parse(part).get(), "nine pieces apart is a part")
    }

    func testFilesAreToldApartByContent() {
        let good = header(.chunk(index: 1, rate: 16_000, channels: 1, dek: dek))
        XCTAssertEqual(AudioSealLayout.inspect(prefix: [], fileSize: 0), .empty)
        XCTAssertEqual(AudioSealLayout.inspect(prefix: Array(good.prefix(40)), fileSize: 40), .sealedShort)
        XCTAssertEqual(AudioSealLayout.inspect(prefix: Array(good.prefix(3)), fileSize: 3), .sealedShort)
        XCTAssertEqual(AudioSealLayout.inspect(prefix: Array("hello world".utf8), fileSize: 11), .garbage)
        let plain = CAFAudio.header(rate: 16_000) + [0, 0, 1, 0]
        guard case .plain(let info) = AudioSealLayout.inspect(prefix: plain, fileSize: Int64(plain.count)) else { return XCTFail("plain") }
        XCTAssertEqual(info.frames, 2)
        XCTAssertNotEqual(AudioSealLayout.magic.prefix(4), Array("caff".utf8)[...], "a sealed file is never taken for a plain one")
    }

    // MARK: Segments and the reading rule

    func testSegmentArithmetic() {
        XCTAssertEqual(AudioSealLayout.sealedSize(plaintextBytes: 80_000, segmentSize: 6_400), 80_288)
        XCTAssertEqual(AudioSealLayout.sealedSize(plaintextBytes: 0, segmentSize: 6_400), 96)
        XCTAssertEqual(AudioSealLayout.sealedSize(plaintextBytes: 131_072, segmentSize: 65_536), 131_200)
        XCTAssertTrue(AudioSealLayout.segments(fileSize: 80_288, segmentSize: 6_400)! == (12, 3_216))
        XCTAssertTrue(AudioSealLayout.segments(fileSize: 96, segmentSize: 6_400)! == (0, 16))
        XCTAssertNil(AudioSealLayout.segments(fileSize: 79, segmentSize: 6_400))
        let slot = Int64(6_400 + 16)
        XCTAssertNotNil(AudioSealLayout.segments(fileSize: 80 + slot * Int64(1 << 20), segmentSize: 6_400))
        XCTAssertNil(AudioSealLayout.segments(fileSize: 80 + slot * Int64(1 << 20) + 16, segmentSize: 6_400), "more than 2^20 segments")
        XCTAssertEqual(AudioSealLayout.nonce(prefix: [1, 2, 3, 4, 5, 6, 7], index: 12, final: true), [1, 2, 3, 4, 5, 6, 7, 0, 0, 0, 12, 1])
    }

    /// Complete, unfinished with a torn tail, and damaged, over every pattern of up to five
    /// whole segments and the final one.
    func testTheReadingRuleOverEveryPattern() {
        for whole in 0...5 {
            for mask in 0..<(1 << whole) {
                let opens = (0..<whole).map { mask & (1 << $0) != 0 }
                for final in [false, true] {
                    let (state, verified) = AudioSealLayout.readState(wholeOpens: opens, finalOpens: final)
                    let firstFail = opens.firstIndex(of: false)
                    XCTAssertEqual(verified, firstFail ?? whole)
                    if firstFail == nil {
                        XCTAssertEqual(state, final ? .complete : .unfinished)
                    } else if final || opens[firstFail!...].contains(true) {
                        XCTAssertEqual(state, .damaged(segment: firstFail!))
                    } else {
                        XCTAssertEqual(state, .unfinished)
                    }
                }
            }
        }
    }

    func testANameAgreesOnlyWithItsOwnKindAndIndex() {
        let chunk = AudioSealFields.chunk(index: 5, rate: 16_000, channels: 1, dek: dek)
        XCTAssertTrue(AudioSealLayout.nameAgrees(chunk, name: "c000005.caf"))
        XCTAssertFalse(AudioSealLayout.nameAgrees(chunk, name: "c000006.caf"))
        XCTAssertFalse(AudioSealLayout.nameAgrees(chunk, name: "e000005.caf"))
        XCTAssertFalse(AudioSealLayout.nameAgrees(chunk, name: "c5.caf"))
        XCTAssertTrue(AudioSealLayout.nameAgrees(.part(index: 1_000_000, pieces: 0...0, codec: .opusCAF, rate: 16_000, channels: 1, dek: dek),
                                                 name: "p1000000.caf"))
        XCTAssertTrue(AudioSealLayout.nameAgrees(.piece(index: 3, codec: .aacM4A, rate: 16_000, channels: 1, dek: dek), name: "e000003.m4a"))
    }

    // MARK: The key file layout

    func testTheKeyFileLayout() {
        let kek = AudioKeyId([1, 2, 3, 4, 5, 6, 7, 8])!
        let layout = AudioKeyFileLayout(kek: kek, dek: dek, nonce: Array(0x60...0x6B), ciphertext: [UInt8](repeating: 7, count: 32),
                                        tag: [UInt8](repeating: 9, count: 16))
        XCTAssertEqual(layout.bytes.count, 88)
        XCTAssertEqual(AudioKeyFileLayout.parse(layout.bytes), layout)
        XCTAssertEqual(AudioKeyFileLayout.kek(of: Array(layout.bytes.prefix(20))), kek)
        XCTAssertEqual(AudioKeyFileLayout.associatedData(kek: kek, dek: dek, recording: "rec_01TESTVECTOR").count, 28 + 1 + 16)
        for at in [0, 7, 8, 9, 10, 11] {
            var bytes = layout.bytes
            bytes[at] ^= 1
            XCTAssertNil(AudioKeyFileLayout.parse(bytes), "byte \(at)")
        }
        XCTAssertNil(AudioKeyFileLayout.parse(layout.bytes + [0]))
        XCTAssertNil(AudioKeyFileLayout.parse(Array(layout.bytes.dropLast())))
    }

    // MARK: Fuzz

    /// Any bytes as a header, a file's first bytes, or a key file never trap, and nothing
    /// sized by them is allocated.
    func testAnyBytesAsAHeaderOrKeyFileNeverTrap() {
        var rng = SeededGenerator(seed: 0x5EA1)
        let good = header(.chunk(index: 7, rate: 16_000, channels: 1, dek: dek))
        for _ in 0..<3_000 {
            var bytes: [UInt8]
            if rng.int(0...1) == 0 {
                bytes = (0..<rng.int(0...120)).map { _ in UInt8(rng.int(0...255)) }
            } else {
                bytes = good
                for _ in 0..<rng.int(1...6) { bytes[rng.int(0...79)] = UInt8(rng.int(0...255)) }
            }
            let size = Int64(rng.int(0...1)) == 0 ? Int64(bytes.count) : Int64(rng.int(0...Int(Int32.max)))
            _ = AudioSealLayout.inspect(prefix: bytes, fileSize: size)
            if case .success(let parsed) = AudioSealHeader.parse(bytes) {
                XCTAssertTrue(parsed.fields.isWithinBounds)
                XCTAssertEqual(parsed.bytes, Array(bytes.prefix(80)), "a header that parses writes back as itself")
                _ = AudioSealLayout.segments(fileSize: size, segmentSize: parsed.fields.segmentSize)
            }
            _ = AudioKeyFileLayout.parse(bytes)
            _ = AudioKeyFileLayout.kek(of: bytes)
            _ = AudioKeyId(hex: String(decoding: bytes.prefix(16), as: UTF8.self))
        }
    }

    // MARK: Manifest format 2

    let identity = ManifestIdentity("rec_01JSEALED")
    let t0: Int64 = 1_796_763_851_000

    var sealedHeader: ManifestHeader {
        ManifestHeader(id: "rec_01JSEALED", mode: .prompt, device: "dev_a", engine: "parakeet@95eaa59", rate: 16_000, startedAtMs: t0)
    }

    func testAFormat2ManifestNamesItsKeyAtLine1() throws {
        XCTAssertEqual(sealedHeader.version, 2)
        var writer = ManifestWriter(identity: identity)
        var bytes = try writer.append(.begin(sealedHeader)).get()
        XCTAssertEqual(writer.prepare(.event(.pause(.toggle), atMs: t0)).failure, .key, "line 1 must be the key line")
        bytes += try writer.append(.key(dek)).get()
        XCTAssertEqual(writer.prepare(.key(dek)).failure, .key, "one key line")
        let line = String(decoding: bytes, as: UTF8.self).split(separator: "\n")[1]
        XCTAssertTrue(line.hasPrefix(#"{"s":1,"t":"key","kid":"1112131415161718","c":""#), String(line))
        bytes += try writer.append(.piece(index: 0, range: SampleRange(0, 3_200), kind: .open, rate: 16_000, startedAtMs: t0)).get()
        let replay = ManifestReplay.replay(bytes, identity: identity)
        XCTAssertEqual(replay.damage, [])
        XCTAssertEqual(replay.state.keyId, dek)
        XCTAssertTrue(replay.state.isSealed)
        XCTAssertEqual(replay.state.pieces[0]?.kind, .open)
    }

    func testAFormat2ManifestWithoutItsKeyLineIsDamaged() throws {
        let begin = ManifestLine.encode(.begin(sealedHeader), sequence: 0, identity: identity)
        let piece = ManifestLine.encode(.piece(index: 0, range: SampleRange(0, 3_200), kind: .stop, rate: 16_000, startedAtMs: t0),
                                        sequence: 1, identity: identity)
        XCTAssertEqual(ManifestReplay.replay(begin + piece, identity: identity).damage, [.noKeyLine])
        // A key line anywhere but sequence 1 is refused.
        let late = begin + ManifestLine.encode(.key(dek), sequence: 1, identity: identity) + ManifestLine.encode(.key(dek), sequence: 2, identity: identity)
        XCTAssertEqual(ManifestReplay.replay(late, identity: identity).damage, [.refused(line: 2, sequence: 2, .key)])
        // A damaged key line: reported, and the files' headers and key.seal give the key.
        var damaged = begin + ManifestLine.encode(.key(dek), sequence: 1, identity: identity)
        damaged[begin.count + 30] ^= 1
        let result = ManifestReplay.replay(damaged, identity: identity)
        XCTAssertEqual(result.damage, [.unreadable(line: 1), .noKeyLine])
        XCTAssertTrue(result.state.isSealed)
    }

    func testTheOpenCutIsFormat2Only() throws {
        var writer = ManifestWriter(identity: identity)
        var plain = sealedHeader
        plain.version = ManifestFormat.plainVersion
        _ = try writer.append(.begin(plain)).get()
        XCTAssertEqual(writer.prepare(.piece(index: 0, range: SampleRange(0, 100), kind: .open, rate: 16_000, startedAtMs: t0)).failure, .cutKind)
        // closeOpenPiece writes `stop` in format 1 and `open` in format 2, `stop` for a finished chunk.
        guard case .success(let stop) = writer.closeOpenPiece(flushedSamples: 100, rate: 16_000, startedAtMs: t0, filesWithAudio: [0]) else {
            return XCTFail("format 1")
        }
        XCTAssertTrue(String(decoding: stop.bytes, as: UTF8.self).contains(#""cut":"stop""#))
        var sealed = ManifestWriter(identity: identity)
        _ = try sealed.append(.begin(sealedHeader)).get()
        _ = try sealed.append(.key(dek)).get()
        let open = try sealed.closeOpenPiece(flushedSamples: 3_200, rate: 16_000, startedAtMs: t0, filesWithAudio: [0]).get()
        XCTAssertTrue(String(decoding: open.bytes, as: UTF8.self).contains(#""cut":"open""#))
        let finished = try sealed.closeOpenPiece(flushedSamples: 3_200, rate: 16_000, startedAtMs: t0, filesWithAudio: [0], finished: true).get()
        XCTAssertTrue(String(decoding: finished.bytes, as: UTF8.self).contains(#""cut":"stop""#))
        // An open piece ends a group of pieces, as a stop does.
        XCTAssertEqual(PartGrouping.groups([.forced, .open, .forced]).closed, [0...1])
    }

    /// Fuzzed format 2 lines: never trap, and a key line that verifies reads back as itself.
    func testAnyFormat2LineNeverTraps() {
        var rng = SeededGenerator(seed: 0xC0FFEE)
        let base = ManifestLine.encode(.key(dek), sequence: 1, identity: identity)
        for _ in 0..<3_000 {
            var line = Array(base.dropLast())
            for _ in 0..<rng.int(1...4) {
                switch rng.int(0...2) {
                case 0: line[rng.int(0...(line.count - 1))] = UInt8(rng.int(0...255))
                case 1: if line.count > 1 { line.remove(at: rng.int(0...(line.count - 1))) }
                default: line.insert(UInt8(rng.int(0...255)), at: rng.int(0...line.count))
                }
            }
            if case .entry(let sequence, .key(let id))? = Optional(ManifestLine.verify(line[...], identity: identity)) {
                XCTAssertEqual(ManifestLine.encode(.key(id), sequence: sequence, identity: identity).dropLast(), line[...])
            }
            _ = ManifestReplay.replay(Array(ManifestLine.encode(.begin(sealedHeader), sequence: 0, identity: identity)) + line + [0x0A],
                                      identity: identity)
        }
    }

    /// `speech.rest.manifest-no-speech`: every field of every line kind is a number, an
    /// enumeration value, an id, or a device or engine name from its fixed grammar, and no
    /// field takes free text.
    func testEveryManifestFieldIsFromItsFixedGrammar() throws {
        enum Grammar { case number, enumeration(Set<String>), recordingId, keyId, name, build, deviceUID, checksum }
        let reasons = Set(RecordingPauseReason.allCases.map(\.rawValue))
        let events: Set<String> = ["pause", "resume", "route_changed", "finish", "processed", "discard", "owner_gone", "recover", "recovered",
                                   "capture_failed", "gap", "app_gone", "app_back", "input"]
        let grammar: [String: Grammar] = [
            "s": .number, "t": .enumeration(["begin", "key", "piece", "event", "encoded", "part", "ingested"]), "v": .number,
            "id": .recordingId, "mode": .enumeration(Set(RecordingMode.allCases.map(\.rawValue))), "device": .name, "engine": .name,
            "rate": .number, "at": .number, "kid": .keyId, "n": .number, "from": .number, "to": .number,
            "cut": .enumeration(Set(CutKind.allCases.map(\.rawValue))), "e": .enumeration(events), "reason": .enumeration(reasons),
            "failed": .enumeration(Set(ProcessingStep.allCases.map(\.rawValue))), "confirmed": .number, "same_device": .number,
            "flushed": .number, "dropped": .number, "first": .number, "last": .number, "file": .name, "c": .checksum,
            "cause": .enumeration(Set(AppGoneCause.allCases.map(\.rawValue))), "host": .enumeration(Set(RecordingHost.allCases.map(\.rawValue))),
            "sample": .number, "service_build": .build, "app_build": .build, "gone_ms": .number, "uid": .deviceUID,
        ]
        let entries: [ManifestEntry] = [
            .begin(sealedHeader), .key(dek), .piece(index: 0, range: SampleRange(0, 3_200), kind: .open, rate: 16_000, startedAtMs: t0),
            .event(.pause(.call), atMs: t0), .event(.resume, atMs: t0), .event(.routeChanged, atMs: t0), .event(.finish, atMs: t0),
            .event(.processed(failedSteps: ProcessingStep.allCases), atMs: t0), .event(.discard(confirmed: true), atMs: t0),
            .event(.ownerGone, atMs: t0), .event(.recover(sameDevice: true), atMs: t0), .event(.recovered, atMs: t0),
            .event(.captureFailed(flushedSamples: 3), atMs: t0), .event(.gap(droppedSamples: 3), atMs: t0), .encoded(index: 0),
            .part(index: 0, pieces: 0...0), .ingested(index: 0, file: "blk_7f3a"),
            .event(.appGone(cause: .invalidated, host: .xpc, sample: 3, serviceBuild: "48"), atMs: t0),
            .event(.appBack(sample: 3, appBuild: "1.2", goneMs: 5), atMs: t0), .event(.input(uid: "BuiltInMicrophoneDevice"), atMs: t0),
            .event(.pause(.vaporQuitUnexpectedly), atMs: t0),
        ]
        for entry in entries {
            let bytes = ManifestLine.encode(entry, sequence: 1, identity: identity)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any])
            for (key, value) in object {
                guard let rule = grammar[key] else { XCTFail("\(key) is in no grammar"); continue }
                switch rule {
                case .number: XCTAssertTrue(!(value is String) && (value is NSNumber || value is Int || value is Int64 || value is Double), key)
                case .enumeration(let allowed):
                    let text = try XCTUnwrap(value as? String, key)
                    let parts = key == "failed" ? text.split(separator: ",").map(String.init) : [text]
                    XCTAssertTrue(parts.allSatisfy(allowed.contains), "\(key): \(text)")
                case .recordingId: XCTAssertTrue(ManifestLine.validId(try XCTUnwrap(value as? String)), key)
                case .keyId: XCTAssertNotNil(AudioKeyId(hex: try XCTUnwrap(value as? String)), key)
                case .name: XCTAssertTrue(ManifestLine.validName(try XCTUnwrap(value as? String), max: ManifestFormat.maxFileBytes), key)
                case .build: XCTAssertTrue(ManifestLine.validBuild(try XCTUnwrap(value as? String)), key)
                case .deviceUID: XCTAssertTrue(ManifestInput.isValid(try XCTUnwrap(value as? String)), key)
                case .checksum: XCTAssertEqual((value as? String)?.count, 8)
                }
            }
        }
        // The only free-standing strings an entry can hold are the header's device and
        // engine names, the ingested file id, the recording id, a build number, and an input
        // device's UID (from its fixed grammar): nothing a recogniser writes, and nothing
        // derived from speech.
        func strings(_ value: Any) -> [String] {
            if let text = value as? String { return [text] }
            return Mirror(reflecting: value).children.flatMap { strings($0.value) }
        }
        let allowed = Set([sealedHeader.id, sealedHeader.device, sealedHeader.engine, "blk_7f3a", "48", "1.2", "BuiltInMicrophoneDevice"])
            .union(RecordingPauseReason.allCases.map(\.rawValue))
        for entry in entries {
            for text in strings(entry) where !allowed.contains(text) { XCTFail("\(entry) holds the text \(text)") }
        }
    }
}

extension Result {
    var failure: Failure? {
        if case .failure(let failure) = self { return failure }
        return nil
    }
}
