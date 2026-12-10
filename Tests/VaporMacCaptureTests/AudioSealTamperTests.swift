// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
import XCTest
@testable import VaporSpeechCore

/// What a sealed file binds: every header field, every segment, the recording, the order, and
/// the end. Truncation at any byte gives exactly the verified prefix.
final class AudioSealTamperTests: XCTestCase {
    let key = SymmetricKey(size: .bits256)
    let dek = AudioKeyId([0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18])!
    let recording = "rec_01JTAMPER"
    /// A small rate keeps every-byte loops fast: 8 kHz mono, 3,200-byte segments.
    lazy var fields = AudioSealFields.chunk(index: 4, rate: 8_000, channels: 1, dek: dek)
    lazy var plaintext: [UInt8] = (0..<(3 * 3_200 + 1_000)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
    lazy var sealed: [UInt8] = try! AudioSeal.seal(plaintext, fields: fields, key: key, recording: recording)

    func open(_ bytes: [UInt8], recording: String? = nil) -> Result<AudioOpened, AudioSealFailure> {
        AudioSeal.open(bytes, key: key, recording: recording ?? self.recording)
    }

    func testAWholeFileOpens() throws {
        let opened = try open(sealed).get()
        XCTAssertEqual(opened.state, .complete)
        XCTAssertEqual(opened.plaintext, plaintext)
        XCTAssertEqual(sealed.count, AudioSealLayout.sealedSize(plaintextBytes: plaintext.count, segmentSize: 3_200))
        XCTAssertNotEqual(try AudioSeal.seal(plaintext, fields: fields, key: key, recording: recording), sealed, "each file draws its own salt")
    }

    /// One flipped bit in each header field: nothing opens (a bound breaks, or every segment
    /// fails its tag).
    func testAFlipInAnyHeaderFieldOpensNothing() {
        let fieldsAt: [(String, Range<Int>)] = [
            ("magic", 0..<8), ("version", 8..<9), ("kind", 9..<10), ("algorithm", 10..<11), ("flags", 11..<12), ("header length", 12..<14),
            ("reserved", 14..<16), ("S", 16..<20), ("index", 20..<24), ("first", 24..<28), ("last", 28..<32), ("rate", 32..<36),
            ("channels", 36..<37), ("codec", 37..<38), ("bits", 38..<39), ("reserved 39", 39..<40), ("dek_id", 40..<48), ("salt", 48..<80),
        ]
        for (name, range) in fieldsAt {
            for byte in range {
                for bit in [0, 7] {
                    var bytes = sealed
                    bytes[byte] ^= UInt8(1 << bit)
                    switch open(bytes) {
                    case .failure: break
                    case .success(let opened):
                        XCTAssertEqual(opened.verifiedSegments, 0, "\(name) byte \(byte) bit \(bit)")
                        XCTAssertNotEqual(opened.state, .complete, "\(name) byte \(byte) bit \(bit)")
                        XCTAssertTrue(opened.plaintext.isEmpty)
                    }
                }
            }
        }
    }

    func testAFlipInAnySegmentFailsThatSegment() throws {
        let slot = 3_216
        for segment in 0...3 {
            let start = 80 + segment * slot
            let end = min(sealed.count, start + slot)
            for at in [start, start + 1_000 % (end - start), end - 17, end - 16, end - 1] {
                var bytes = sealed
                bytes[at] ^= 0x40
                let opened = try open(bytes).get()
                // A final segment that fails leaves every whole one verified: a torn tail, which
                // a line that needs the file complete refuses.
                XCTAssertEqual(opened.state, segment == 3 ? .unfinished : .damaged(segment: segment), "segment \(segment) byte \(at)")
                XCTAssertEqual(opened.verifiedSegments, segment)
                XCTAssertEqual(opened.plaintext, Array(plaintext.prefix(segment * 3_200)), "only what verified")
            }
        }
    }

    func testAnotherRecordingOpensNothing() throws {
        let opened = try open(sealed, recording: "rec_01JOTHER").get()
        XCTAssertEqual(opened.verifiedSegments, 0)
        XCTAssertEqual(opened.state, .unfinished)
        XCTAssertTrue(opened.plaintext.isEmpty)
        XCTAssertEqual(open(sealed, recording: "not an id").failure, .useMismatch)
        let otherKey = AudioSeal.open(sealed, key: SymmetricKey(size: .bits256), recording: recording)
        XCTAssertEqual(try otherKey.get().verifiedSegments, 0)
    }

    /// Cut at every byte offset: the audio read is exactly the verified prefix, complete only
    /// at full length, never damaged.
    func testTruncationAtEveryByteGivesTheVerifiedPrefix() throws {
        for length in 0...sealed.count {
            let cut = Array(sealed.prefix(length))
            switch open(cut) {
            case .failure(let failure):
                XCTAssertLessThan(length, 80, "only a cut header refuses")
                XCTAssertEqual(failure, .badHeader)
            case .success(let opened):
                let whole = (length - 80) / 3_216
                let verified = min(whole, 3)
                XCTAssertEqual(opened.verifiedSegments, verified, "length \(length)")
                XCTAssertEqual(opened.state, length == sealed.count ? .complete : .unfinished, "length \(length)")
                XCTAssertEqual(opened.plaintext, length == sealed.count ? plaintext : Array(plaintext.prefix(verified * 3_200)))
            }
        }
    }

    /// The last one, two, and three whole segments zeroed or stale: unfinished with a torn
    /// tail, not damaged.
    func testZeroedAndStaleTailsAreTornNotDamaged() throws {
        let unfinished = Array(sealed.prefix(80 + 3 * 3_216))
        let stale = try AudioSeal.seal(plaintext, fields: fields, key: key, recording: recording)
        for count in 1...3 {
            for filler in ["zero", "stale"] {
                var bytes = unfinished
                let from = 80 + (3 - count) * 3_216
                for at in from..<bytes.count { bytes[at] = filler == "zero" ? 0 : stale[at] }
                let opened = try open(bytes).get()
                XCTAssertEqual(opened.state, .unfinished, "\(filler) \(count)")
                XCTAssertEqual(opened.verifiedSegments, 3 - count)
                XCTAssertEqual(opened.tornTailBytes, count * 3_216)
                XCTAssertEqual(opened.audio(forLineOf: (3 - count) * 3_200, open: true).success.map(Array.init),
                               (3 - count) == 0 ? nil : Array(plaintext.prefix((3 - count) * 3_200)))
            }
        }
    }

    /// Swap two segments, duplicate one, splice one from another file of the same recording,
    /// with a later segment intact: damaged at the first moved one. Dropping the final
    /// segment leaves it unfinished.
    func testReorderDuplicateAndSpliceAreDamage() throws {
        let slot = 3_216
        func segment(_ bytes: [UInt8], _ i: Int) -> ArraySlice<UInt8> { bytes[(80 + i * slot)..<(80 + (i + 1) * slot)] }
        var swapped = sealed
        swapped.replaceSubrange((80 + slot)..<(80 + 2 * slot), with: segment(sealed, 2))
        swapped.replaceSubrange((80 + 2 * slot)..<(80 + 3 * slot), with: segment(sealed, 1))
        XCTAssertEqual(try open(swapped).get().state, .damaged(segment: 1))
        var duplicated = sealed
        duplicated.replaceSubrange((80 + 2 * slot)..<(80 + 3 * slot), with: segment(sealed, 0))
        XCTAssertEqual(try open(duplicated).get().state, .damaged(segment: 2))
        let other = try AudioSeal.seal(plaintext, fields: fields, key: key, recording: recording)
        var spliced = sealed
        spliced.replaceSubrange((80 + slot)..<(80 + 2 * slot), with: segment(other, 1))
        XCTAssertEqual(try open(spliced).get().state, .damaged(segment: 1))
        let dropped = Array(sealed.prefix(80 + 3 * slot))
        XCTAssertEqual(try open(dropped).get().state, .unfinished)
        // A whole segment moved to the end does not open as the final one.
        XCTAssertEqual(try open(Array(sealed.prefix(80 + 2 * slot)) + Array(segment(sealed, 0))).get().state, .unfinished)
    }

    /// The header against its use: a name of another index or kind, a line of another length.
    func testTheHeaderMustAgreeWithItsUse() throws {
        let header = try open(sealed).get().header
        XCTAssertTrue(AudioSealLayout.nameAgrees(header.fields, name: "c000004.caf"))
        XCTAssertFalse(AudioSealLayout.nameAgrees(header.fields, name: "c000005.caf"))
        XCTAssertFalse(AudioSealLayout.nameAgrees(header.fields, name: "p000004.caf"))
        let opened = try open(sealed).get()
        XCTAssertEqual(opened.audio(forLineOf: plaintext.count, open: false).success.map(Array.init), plaintext)
        XCTAssertEqual(opened.audio(forLineOf: plaintext.count + 2, open: false).failure, .shorterThanLine)
        XCTAssertEqual(opened.audio(forLineOf: plaintext.count - 2, open: false).failure, .useMismatch)
        XCTAssertEqual(opened.audio(forLineOf: 3 * 3_200, open: true).success?.count, 9_600)
        XCTAssertEqual(opened.audio(forLineOf: 3 * 3_200 + 2, open: true).failure, .shorterThanLine, "open names whole segments only")
        let unfinished = try open(Array(sealed.prefix(80 + 2 * 3_216))).get()
        XCTAssertEqual(unfinished.audio(forLineOf: 6_400, open: false).failure, .shorterThanLine, "a stop line needs a complete file")
        // A use check of a sealed chunk in its folder: another key, another index, another rate.
        let seal = SymmetricRecordingSeal(key: key, dek: dek, recording: recording)
        XCTAssertNil(SealedFolder.useFailure(fields, index: 4, seal: seal, rate: 8_000, mode: .prompt))
        XCTAssertEqual(SealedFolder.useFailure(fields, index: 5, seal: seal, rate: 8_000, mode: .prompt), .useMismatch)
        XCTAssertEqual(SealedFolder.useFailure(fields, index: 4, seal: seal, rate: 16_000, mode: .prompt), .useMismatch)
        let other = SymmetricRecordingSeal(key: key, dek: AudioKeyId([9, 9, 9, 9, 9, 9, 9, 9])!, recording: recording)
        XCTAssertEqual(SealedFolder.useFailure(fields, index: 4, seal: other, rate: 8_000, mode: .prompt), .otherRecordingKey(dek))
        let stereo = AudioSealFields.chunk(index: 4, rate: 8_000, channels: 2, dek: dek)
        XCTAssertEqual(SealedFolder.useFailure(stereo, index: 4, seal: seal, rate: 8_000, mode: .prompt), .useMismatch, "a prompt is mono")
        XCTAssertNil(SealedFolder.useFailure(stereo, index: 4, seal: seal, rate: 8_000, mode: .meeting))
    }

    /// The writer consumes an index with every call and refuses after `finish` or `fail`.
    func testTheWriterNeverSealsAnIndexTwice() throws {
        let writer = try AudioSealWriter(fields: fields, key: key, recording: recording)
        XCTAssertThrowsError(try writer.segment([1, 2, 3])) { XCTAssertEqual($0 as? AudioSealWriter.Refusal, .wrongLength) }
        XCTAssertThrowsError(try writer.finish([UInt8](repeating: 0, count: 3_200))) { XCTAssertEqual($0 as? AudioSealWriter.Refusal, .wrongLength) }
        _ = try writer.segment([UInt8](repeating: 1, count: 3_200))
        XCTAssertEqual(writer.segmentsSealed, 1)
        writer.fail()
        XCTAssertThrowsError(try writer.segment([UInt8](repeating: 1, count: 3_200))) { XCTAssertEqual($0 as? AudioSealWriter.Refusal, .ended) }
        XCTAssertThrowsError(try writer.finish([])) { XCTAssertEqual($0 as? AudioSealWriter.Refusal, .ended) }
        let finished = try AudioSealWriter(fields: fields, key: key, recording: recording)
        _ = try finished.finish([])
        XCTAssertThrowsError(try finished.finish([]))
        XCTAssertThrowsError(try AudioSealWriter(fields: .chunk(index: 4, rate: 11_025, channels: 1, dek: dek), key: key, recording: recording))
        XCTAssertThrowsError(try AudioSealWriter(fields: fields, key: SymmetricKey(size: .bits128), recording: recording))
    }

    /// More than 2^20 segments is refused before anything is opened.
    func testTooManySegmentsIsRefused() {
        let size = Int64(80 + (1 << 20) * 3_216 + 20)
        let header = Array(sealed.prefix(80))
        var reads = 0
        let result = AudioSeal.open(size: size, key: key, recording: recording) { offset, count in
            reads += 1
            return offset == 0 ? header : []
        }
        XCTAssertEqual(result.failure, .tooManySegments)
        XCTAssertEqual(reads, 1, "only the header was read")
    }

    /// The streaming reader serves any range of the verified plaintext, opening only the
    /// segments it touches, up to the limit a line names.
    func testTheReaderServesRandomRanges() throws {
        var reads = 0
        let bytes = sealed
        let reader = try AudioSealReader(size: Int64(bytes.count), read: { offset, count in
            reads += 1
            return Array(bytes[Int(offset)..<min(bytes.count, Int(offset) + count)])
        }, key: key, recording: recording, line: nil)
        XCTAssertEqual(reader.length, plaintext.count)
        var rng = SeededGenerator(seed: 41)
        for _ in 0..<200 {
            let at = rng.int(0...(plaintext.count - 1)), count = rng.int(0...5_000)
            XCTAssertEqual(try reader.read(at: at, count: count), Array(plaintext[at..<min(plaintext.count, at + count)]))
        }
        let before = reads
        _ = try reader.read(at: 10, count: 10)
        _ = try reader.read(at: 20, count: 10)
        XCTAssertLessThanOrEqual(reads - before, 1, "one segment, cached")
        let limited = try makeReader(bytes, .init(bytes: 3_200, open: true))
        XCTAssertEqual(try limited.read(at: 0, count: 10_000), Array(plaintext.prefix(3_200)))
        XCTAssertThrowsError(try makeReader(bytes, .init(bytes: plaintext.count + 1, open: false)))
        // A count near Int.max does not overflow.
        XCTAssertEqual(try reader.read(at: 5, count: Int.max), Array(plaintext[5...]))
        XCTAssertEqual(try reader.read(at: plaintext.count - 1, count: Int.max - 1), [plaintext.last!])
    }

    func makeReader(_ bytes: [UInt8], _ line: AudioSealReader.Line?) throws -> AudioSealReader {
        try AudioSealReader(size: Int64(bytes.count), read: { offset, count in
            Array(bytes[Int(offset)..<min(bytes.count, Int(offset) + count)])
        }, key: key, recording: recording, line: line)
    }

    /// The streaming reader applies the line's rule, as the whole-file open does: a file
    /// whose final segment was cut is cut, never whole, for a `stop` or `forced` line, even
    /// when its plaintext is a whole number of segments and the final segment held nothing;
    /// an `open` line takes whole verified segments only.
    func testTheReaderAppliesTheLinesCut() throws {
        let whole = (0..<(2 * 3_200)).map { UInt8(truncatingIfNeeded: $0 &* 13) }
        let file = try AudioSeal.seal(whole, fields: fields, key: key, recording: recording)
        XCTAssertEqual(file.count, 80 + 2 * 3_216 + 16, "an empty final segment")
        let cut = Array(file.dropLast(16))
        for kind in CutKind.allCases where kind != .open {
            XCTAssertEqual(try makeReader(file, .init(bytes: whole.count, open: false)).read(at: 0, count: .max), whole, "\(kind)")
            XCTAssertThrowsError(try makeReader(cut, .init(bytes: whole.count, open: false)), "\(kind): a cut file is never whole") {
                XCTAssertEqual($0 as? AudioSealFailure, .shorterThanLine)
            }
            XCTAssertEqual(AudioSeal.open(cut, key: key, recording: recording).success?.audio(forLineOf: whole.count, open: false).failure,
                           .shorterThanLine, "the whole-file rule agrees")
        }
        // The same cut file serves an open line of its whole segments.
        XCTAssertEqual(try makeReader(cut, .init(bytes: whole.count, open: true)).read(at: 0, count: .max), whole)
        XCTAssertThrowsError(try makeReader(cut, .init(bytes: whole.count + 2, open: true)))
        XCTAssertThrowsError(try makeReader(cut, .init(bytes: 0, open: true)))
        // A complete file with more than the line names is another line's file.
        XCTAssertThrowsError(try makeReader(file, .init(bytes: whole.count - 2, open: false))) {
            XCTAssertEqual($0 as? AudioSealFailure, .useMismatch)
        }
        // An open line may name a complete file's whole segments.
        XCTAssertEqual(try makeReader(file, .init(bytes: 3_200, open: true)).length, 3_200)
    }

    /// The key file: a flip in any field, another recording, another device key: nothing opens.
    func testAKeyFileOpensOnlyWhole() throws {
        let device = SymmetricKey(size: .bits256)
        let kek = AudioKeyId([1, 2, 3, 4, 5, 6, 7, 8])!
        let wrapped = try AudioKeyFile.wrap(key, dek: dek, kek: kek, under: device, recording: recording)
        XCTAssertEqual(wrapped.count, 88)
        XCTAssertNoThrow(try AudioKeyFile.unwrap(wrapped, recording: recording, deviceKey: device))
        for at in 0..<88 {
            var bytes = wrapped
            bytes[at] ^= 0x01
            XCTAssertThrowsError(try AudioKeyFile.unwrap(bytes, recording: recording, deviceKey: device), "byte \(at)")
        }
        XCTAssertThrowsError(try AudioKeyFile.unwrap(wrapped, recording: "rec_01JOTHER", deviceKey: device))
        XCTAssertThrowsError(try AudioKeyFile.unwrap(wrapped, recording: recording, deviceKey: SymmetricKey(size: .bits256)))
        XCTAssertThrowsError(try AudioKeyFile.unwrap(Array(wrapped.prefix(87)), recording: recording, deviceKey: device))
    }

    /// Opening random bytes behind a valid header, and fuzzed files, never traps.
    func testFuzzedFilesNeverTrap() {
        var rng = SeededGenerator(seed: 77)
        for _ in 0..<400 {
            var bytes = Array(sealed.prefix(rng.int(0...sealed.count)))
            for _ in 0..<rng.int(0...8) where !bytes.isEmpty { bytes[rng.int(0...(bytes.count - 1))] = UInt8(rng.int(0...255)) }
            if case .success(let opened) = open(bytes) {
                XCTAssertTrue(plaintext.starts(with: opened.plaintext), "nothing that did not verify is returned")
            }
        }
    }
}

extension Result {
    var success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }
}
#endif
