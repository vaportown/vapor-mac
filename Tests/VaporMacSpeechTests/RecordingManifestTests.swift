// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import VaporSpeechCore

/// Builds a plausible manifest through `ManifestWriter`, the way the capture code writes one:
/// pieces cut by the rules at a random rate, pauses that close the open piece first,
/// encoding and parts behind capture, capture failures with their flushed audio, the crash
/// path's open piece before `owner_gone`, refused gestures, and recovery.
struct ManifestSimulation {
    var writer: ManifestWriter
    var lines: [[UInt8]] = []
    var entries: [ManifestEntry] = []
    var wallMs: Int64
    let rate: Int64

    var state: ManifestState { writer.state }
    var bytes: [UInt8] { lines.flatMap { $0 } }

    init(_ rng: inout SeededGenerator) {
        wallMs = rng.int64(1_700_000_000_000...1_900_000_000_000)
        rate = rng.chance(0.6) ? 16_000 : rng.pick(Array(ManifestFormat.rates).sorted())
        let mode: RecordingMode = rng.chance(0.5) ? .prompt : .meeting
        let id = "rec_01J\(rng.int(100...999))"
        writer = ManifestWriter(identity: ManifestIdentity(id))
        add(.begin(ManifestHeader(version: ManifestFormat.plainVersion, id: id, mode: mode, device: "dev_\(rng.int(1...9))",
                                  engine: "parakeet@95eaa59", rate: rate,
                                  startedAtMs: wallMs)))
    }

    func replay(_ bytes: [UInt8]) -> ManifestReplay.Result {
        ManifestReplay.replay(bytes, identity: writer.identity)
    }

    /// Appends an entry the writer must accept.
    mutating func add(_ entry: ManifestEntry, file: StaticString = #filePath, line: UInt = #line) {
        switch writer.append(entry) {
        case .success(let bytes):
            lines.append(bytes)
            entries.append(entry)
        case .failure(let refusal):
            XCTFail("writer refused \(entry): \(refusal)", file: file, line: line)
        }
    }

    /// Appends an entry the writer may refuse; returns whether it was written.
    @discardableResult
    mutating func attempt(_ entry: ManifestEntry) -> Bool {
        guard case .success(let bytes) = writer.append(entry) else { return false }
        lines.append(bytes)
        entries.append(entry)
        return true
    }

    mutating func closePiece(_ rng: inout SeededGenerator, kind: CutKind) {
        let maximum = 30 * rate
        let length = kind == .forced ? maximum : rng.int64((kind == .silence ? 20 * rate : 1)...maximum)
        let start = state.endSample
        add(.piece(index: writer.nextPieceIndex!, range: SampleRange(start, start + length), kind: kind, rate: rate, startedAtMs: wallMs))
        wallMs += length * 1000 / rate
    }

    /// The open piece's audio that reached the disk, through `closeOpenPiece`.
    mutating func closeOpenPiece(flushed: Int64, file: StaticString = #filePath, line: UInt = #line) {
        switch writer.closeOpenPiece(flushedSamples: flushed, rate: rate, startedAtMs: wallMs, filesWithAudio: [writer.highestNamedIndex + 1]) {
        case .success(let prepared):
            XCTAssertTrue(writer.commit(prepared), file: file, line: line)
            lines.append(prepared.bytes)
            entries.append(ManifestLine.decode(prepared.bytes.dropLast(), identity: writer.identity)!.entry)
        case .failure(let refusal):
            XCTFail("open piece refused: \(refusal)", file: file, line: line)
        }
    }

    /// Encodes the oldest piece not yet encoded, and closes and ingests parts as they fill.
    mutating func catchUp(_ rng: inout SeededGenerator) {
        if let next = state.orderedPieces.first(where: { !$0.encoded }), rng.chance(0.7) { add(.encoded(index: next.index)) }
        let group = state.openGroup
        let firstStop = group.first { state.pieces[$0]?.kind == .stop }
        if group.count >= PartGrouping.piecesPerPart || (firstStop != nil && rng.chance(0.8)) {
            let full = group.lowerBound + PartGrouping.piecesPerPart - 1
            add(.part(index: (state.parts.keys.max() ?? -1) + 1, pieces: group.lowerBound...min(full, firstStop ?? full)))
        }
        if let part = state.parts.keys.sorted().first(where: { state.ingested[$0] == nil }), rng.chance(0.6) {
            add(.ingested(index: part, file: "file_\(part)_\(rng.int(0...99))"))
        }
    }

    mutating func event(_ event: ManifestEvent) {
        add(.event(event, atMs: wallMs))
    }

    static func random(_ rng: inout SeededGenerator, steps: ClosedRange<Int>) -> ManifestSimulation {
        var sim = ManifestSimulation(&rng)
        let reasons = RecordingPauseReason.allCases.filter { $0 != .recovered }
        for _ in 0..<rng.int(steps) {
            switch sim.state.recording.phase {
            case .listening:
                switch rng.int(0...10) {
                case 0...4: sim.closePiece(&rng, kind: rng.chance(0.5) ? .silence : .forced)
                case 5, 6:
                    sim.closePiece(&rng, kind: .stop)
                    sim.event(.pause(rng.pick(reasons)))
                case 7: sim.event(.routeChanged)
                case 8:
                    sim.closePiece(&rng, kind: .stop)
                    sim.event(.finish)
                case 9:
                    let flushed = rng.chance(0.5) ? 0 : rng.int64(1...(sim.rate * 29))
                    sim.event(.captureFailed(flushedSamples: flushed))
                    if flushed > 0, rng.chance(0.7) { sim.closeOpenPiece(flushed: rng.int64(1...flushed)) }
                default:
                    // The crash path: the open piece's line, then owner gone.
                    if rng.chance(0.5) { sim.closeOpenPiece(flushed: rng.int64(1...(sim.rate * 29))) }
                    sim.event(.ownerGone)
                }
            case .paused:
                sim.wallMs += rng.int64(0...3_600_000)  // a pause takes wall time and no samples
                switch rng.int(0...6) {
                case 0...3: sim.event(.resume)
                case 4: sim.event(.finish)
                case 5: sim.attempt(.event(.discard(confirmed: false), atMs: sim.wallMs))  // refused past 30 s
                default: sim.event(.ownerGone)
                }
            case .processing:
                sim.event(rng.chance(0.8) ? .processed(failedSteps: rng.chance(0.8) ? [] : [.speakers, .fix]) : .ownerGone)
            case .interrupted:
                if rng.chance(0.2) { _ = sim.attempt(.event(.recover(sameDevice: false), atMs: sim.wallMs)) }  // always refused
                sim.event(rng.chance(0.8) ? .recover(sameDevice: true) : .discard(confirmed: true))
            case .recovering:
                sim.event(.recovered)
            case .done, .discarded, .failed:
                break
            }
            sim.catchUp(&rng)
        }
        return sim
    }
}

final class RecordingManifestTests: XCTestCase {
    private let t0: Int64 = 1_796_763_851_000  // 2026-12-08T21:04:11Z
    private let identity = ManifestIdentity("rec_01JEXAMPLE")

    func testChecksumContinuesAcrossSlicesAtEverySplit() {
        // The standard CRC-32 check value for "123456789", behind an unrelated header.
        let bytes = Array("CAF123456789!".utf8)
        let samples = bytes[3..<12]
        XCTAssertEqual(CRC32.checksum(samples), 0xcbf4_3926)
        for split in samples.startIndex...samples.endIndex {
            let prefix = CRC32.update(CRC32.start, samples[..<split])
            let complete = CRC32.update(prefix, samples[split...])
            XCTAssertEqual(CRC32.finish(complete), 0xcbf4_3926)
        }
    }

    /// A meeting: 30 s forced, a pause for a call, a part, 20.15 s cut in a pause, then the
    /// app went away. Each checksum here was computed by zlib's CRC-32 over the recording's
    /// id, a newline, and the line's bytes, not by this code.
    private let exampleLines = [
        #"{"s":0,"t":"begin","v":1,"id":"rec_01JEXAMPLE","mode":"meeting","device":"dev_a","engine":"parakeet@95eaa59","rate":16000,"at":1796763851000,"c":"16fd5e0f"}"#,
        #"{"s":1,"t":"piece","n":0,"from":0,"to":480000,"cut":"forced","rate":16000,"at":1796763851000,"c":"3f7b9164"}"#,
        #"{"s":2,"t":"piece","n":1,"from":480000,"to":560000,"cut":"stop","rate":16000,"at":1796763881000,"c":"eaf634a8"}"#,
        #"{"s":3,"t":"event","e":"pause","reason":"call","at":1796763886000,"c":"6cdab1e5"}"#,
        #"{"s":4,"t":"encoded","n":0,"c":"7b397586"}"#,
        #"{"s":5,"t":"encoded","n":1,"c":"93e4c68e"}"#,
        #"{"s":6,"t":"part","n":0,"first":0,"last":1,"c":"46925211"}"#,
        #"{"s":7,"t":"event","e":"resume","at":1796764186000,"c":"44df8fcf"}"#,
        #"{"s":8,"t":"piece","n":2,"from":560000,"to":882400,"cut":"silence","rate":16000,"at":1796764186000,"c":"8840e060"}"#,
        #"{"s":9,"t":"ingested","n":0,"file":"blk_7f3a","c":"3a05a721"}"#,
        #"{"s":10,"t":"event","e":"owner_gone","at":1796764300000,"c":"73aa9a25"}"#,
    ]

    private var header: ManifestHeader {
        ManifestHeader(version: ManifestFormat.plainVersion, id: "rec_01JEXAMPLE", mode: .meeting, device: "dev_a", engine: "parakeet@95eaa59",
                       rate: 16_000, startedAtMs: t0)
    }

    private var exampleEntries: [ManifestEntry] {
        [
            .begin(header),
            .piece(index: 0, range: SampleRange(0, 480_000), kind: .forced, rate: 16_000, startedAtMs: t0),
            .piece(index: 1, range: SampleRange(480_000, 560_000), kind: .stop, rate: 16_000, startedAtMs: t0 + 30_000),
            .event(.pause(.call), atMs: t0 + 35_000),
            .encoded(index: 0), .encoded(index: 1), .part(index: 0, pieces: 0...1),
            .event(.resume, atMs: t0 + 335_000),
            .piece(index: 2, range: SampleRange(560_000, 882_400), kind: .silence, rate: 16_000, startedAtMs: t0 + 335_000),
            .ingested(index: 0, file: "blk_7f3a"),
            .event(.ownerGone, atMs: t0 + 449_000),
        ]
    }

    private func bytes(_ lines: [String], ending: String = "\n") -> [UInt8] {
        Array(lines.map { $0 + ending }.joined().utf8)
    }

    private func replay(_ bytes: [UInt8]) -> ManifestReplay.Result {
        ManifestReplay.replay(bytes, identity: identity)
    }

    private func piece(_ index: Int, _ from: Int64, _ to: Int64, _ kind: CutKind = .stop) -> ManifestEntry {
        .piece(index: index, range: SampleRange(from, to), kind: kind, rate: 16_000, startedAtMs: t0)
    }

    /// Appends `entries` through `writer`, failing on any refusal; returns the bytes.
    private func write(_ entries: [ManifestEntry], with writer: inout ManifestWriter, file: StaticString = #filePath,
                       line: UInt = #line) -> [UInt8] {
        var out: [UInt8] = []
        for entry in entries {
            switch writer.append(entry) {
            case .success(let bytes): out += bytes
            case .failure(let refusal): XCTFail("refused \(entry): \(refusal)", file: file, line: line)
            }
        }
        return out
    }

    // MARK: Worked example

    func testTheWriterWritesTheWorkedExampleByteForByte() {
        var writer = ManifestWriter(identity: identity)
        XCTAssertEqual(String(decoding: write(exampleEntries, with: &writer), as: UTF8.self), exampleLines.map { $0 + "\n" }.joined())
    }

    func testReplaysTheWorkedExample() {
        let result = replay(bytes(exampleLines))
        XCTAssertEqual(result.damage, [])
        XCTAssertEqual(result.tornTailBytes, 0)
        XCTAssertTrue(result.writable)
        XCTAssertEqual(result.nextSequence, 11)
        let state = result.state
        XCTAssertEqual(state.recording.phase, .interrupted)
        XCTAssertEqual(state.recording.interruptedFrom, .listening)
        XCTAssertEqual(state.orderedPieces.map(\.range), [SampleRange(0, 480_000), SampleRange(480_000, 560_000), SampleRange(560_000, 882_400)])
        XCTAssertEqual(state.parts, [0: 0...1])
        XCTAssertEqual(state.ingested, [0: "blk_7f3a"])
        XCTAssertEqual(state.openGroup, 2..<2, "piece 2 is not encoded yet")
        XCTAssertEqual(state.timeline.elapsedMs, 55_150, "the five-minute pause is not speech time")
        XCTAssertEqual(state.pauses, [560_000, 882_400], "the call, and the app going away while listening")
        XCTAssertEqual(ManifestRecovery.nextPieceIndex(seenInLines: result.pieceIndicesSeen, onDisk: [0, 1, 2, 3]), 4,
                       "the open piece's file c3 is on disk, so the next piece is 4")
    }

    // MARK: Damage, by hand

    /// Two launch scans each wrote `owner_gone` before the person answered; the second is
    /// refused, and recovery and the resumed piece are still read.
    func testARefusedLineInTheMiddleKeepsEverythingAfterIt() {
        var writer = ManifestWriter(identity: identity)
        var file = write([exampleEntries[0], exampleEntries[1], .event(.ownerGone, atMs: t0 + 40_000)], with: &writer)
        // A second scan's line, written without the writer's check.
        file += ManifestLine.encode(.event(.ownerGone, atMs: t0 + 50_000), sequence: writer.nextSequence, identity: identity)
        writer = ManifestWriter(continuing: replay(file))!
        file += write([.event(.recover(sameDevice: true), atMs: t0 + 60_000), .event(.recovered, atMs: t0 + 61_000),
                       .event(.resume, atMs: t0 + 62_000), piece(1, 480_000, 500_000)], with: &writer)
        let result = replay(file)
        XCTAssertEqual(result.damage, [.refused(line: 3, sequence: 3, .event(.notInPhase(.interrupted)))])
        XCTAssertEqual(result.state.recording.phase, .listening)
        XCTAssertEqual(result.state.pieces.count, 2)
        XCTAssertEqual(result.tornTailBytes, 0, "nothing to cut")
    }

    func testAByteOrderMarkOrCarriageReturnsCostNoPiece() {
        let plain = replay(bytes(exampleLines))
        let bom = replay([0xEF, 0xBB, 0xBF] + bytes(exampleLines))
        XCTAssertEqual(bom.state, plain.state)
        XCTAssertEqual(bom.damage, [.strayBytes(line: 0)])
        let crlf = replay(bytes(exampleLines, ending: "\r\n"))
        XCTAssertEqual(crlf.state, plain.state)
        XCTAssertEqual(crlf.damage, exampleLines.indices.map { .strayBytes(line: $0) })
        XCTAssertEqual(crlf.tornTailBytes, 0)
    }

    func testANewerFormatIsReadOnly() {
        var lines = Array(exampleLines.prefix(3)).map { Array($0.utf8) + [0x0A] }
        lines[0] = reline(#"{"s":0,"t":"begin","v":3,"id":"rec_01JEXAMPLE","mode":"meeting","colour":"red"#)
        lines.append(reline(#"{"s":3,"t":"marker","label":"chapter 2"#))
        let result = replay(lines.flatMap { $0 })
        XCTAssertTrue(result.newerFormat)
        XCTAssertFalse(result.writable)
        XCTAssertNil(ManifestWriter(continuing: result))
        XCTAssertEqual(result.state.pieces.count, 2, "what this version understands is still shown")
        XCTAssertEqual(result.damage, [], "a newer line is not damage")
    }

    /// Only the first line says the format: a newer begin appended later is refused and
    /// freezes nothing before it.
    func testALaterNewerBeginDoesNotFreezeTheFile() {
        let file = bytes(exampleLines) + reline(#"{"s":11,"t":"begin","v":3,"id":"rec_01JEXAMPLE""#)
        let result = replay(file)
        XCTAssertFalse(result.newerFormat)
        XCTAssertTrue(result.writable)
        XCTAssertEqual(result.damage, [.refused(line: 11, sequence: 11, .begin)])
        XCTAssertEqual(result.state, replay(bytes(exampleLines)).state)
    }

    /// A line copied from another recording's manifest does not verify here, even with a
    /// correct sequence number, because each checksum covers the recording's id.
    func testALineFromAnotherRecordingDoesNotVerify() {
        let other = ManifestIdentity("rec_01JOTHER")
        let copied = ManifestLine.encode(piece(3, 882_400, 900_000), sequence: 11, identity: other)
        let result = replay(bytes(exampleLines) + copied)
        XCTAssertEqual(result.damage, [.unreadable(line: 11)])
        XCTAssertNil(result.state.pieces[3])
        XCTAssertEqual(result.pieceIndicesSeen, [0, 1, 2, 3], "its index is still never reused")
    }

    /// One flipped bit in the begin line: the recording can still be recovered and
    /// discarded, and, since piece lines carry the rate, resumed with new pieces.
    func testADamagedFirstLineCanStillBeContinued() {
        var file = bytes(exampleLines)
        file[40] ^= 0x04
        let result = replay(file)
        XCTAssertEqual(result.damage, [.unreadable(line: 0), .missing(sequences: 0...0)])
        XCTAssertNil(result.state.header)
        XCTAssertEqual(result.state.rate, 16_000, "from the first verified piece line")
        XCTAssertEqual(result.state.recording.phase, .interrupted)
        var writer = ManifestWriter(continuing: result, piecesOnDisk: [0, 1, 2])!
        file += write([.event(.recover(sameDevice: true), atMs: t0), .event(.recovered, atMs: t0), .event(.resume, atMs: t0),
                       piece(3, 882_400, 900_000)], with: &writer)
        let after = replay(file)
        XCTAssertEqual(after.damage, result.damage, "the damage is reported as before, and nothing new")
        XCTAssertEqual(after.state.pieces.count, 4)
        XCTAssertEqual(after.state.recording.phase, .listening)
    }

    /// With the begin line lost and no piece line to give the rate, the lines that end the
    /// recording are still written; listening again is not.
    func testADamagedFirstLineWithoutPiecesCanStillEnd() {
        var file = bytes([exampleLines[0]]) + ManifestLine.encode(.event(.ownerGone, atMs: t0), sequence: 1, identity: identity)
        file[40] ^= 0x04
        let result = replay(file)
        XCTAssertNil(result.state.rate)
        var writer = ManifestWriter(continuing: result)!
        file += write([.event(.recover(sameDevice: true), atMs: t0), .event(.recovered, atMs: t0)], with: &writer)
        XCTAssertEqual(writer.append(.event(.resume, atMs: t0)).failure, .rate)
        XCTAssertEqual(writer.closeOpenPiece(flushedSamples: 10, rate: 16_000, startedAtMs: t0, filesWithAudio: [0]).failure, .pieceNotListening,
                       "recovered and paused: the open piece's line belonged before owner gone")
        file += write([.event(.discard(confirmed: false), atMs: t0)], with: &writer)
        XCTAssertEqual(replay(file).state.recording.phase, .discarded)
    }

    func testHostileValuesAreRefusedWithoutTrapping() {
        let begin = Array(exampleLines[0].utf8) + [0x0A]
        for body in [
            #"{"s":1,"t":"piece","n":0,"from":0,"to":9300000000000000,"cut":"forced","rate":16000,"at":0"#,
            #"{"s":1,"t":"piece","n":0,"from":0,"to":480001,"cut":"forced","rate":16000,"at":0"#,
            #"{"s":1,"t":"piece","n":0,"from":0,"to":1,"cut":"silence","rate":16000,"at":0"#,
            #"{"s":1,"t":"piece","n":0,"from":0,"to":1,"cut":"stop","rate":9223372036854775807,"at":0"#,
            #"{"s":1,"t":"piece","n":0,"from":0,"to":1,"cut":"stop","rate":48000,"at":0"#,
            #"{"s":1,"t":"piece","n":99999999999,"from":0,"to":1,"cut":"stop","rate":16000,"at":0"#,
            #"{"s":1,"t":"piece","n":0,"from":0,"to":1,"cut":"stop","rate":16000,"at":9223372036854775807"#,
            #"{"s":99999999999999,"t":"encoded","n":0"#,
            #"{"s":1,"t":"event","e":"processed","failed":"speakers,nap","at":0"#,
        ] {
            let result = replay(begin + reline(body))
            XCTAssertTrue(result.state.pieces.isEmpty, body)
            XCTAssertFalse(result.damage.isEmpty, body)
            _ = result.state.timeline.elapsedMs
        }
        for header in [
            #"{"s":0,"t":"begin","v":1,"id":"rec_01JEXAMPLE","mode":"meeting","device":"dev_a","engine":"x","rate":9223372036854775807,"at":0"#,
            #"{"s":0,"t":"begin","v":1,"id":"","mode":"meeting","device":"dev_a","engine":"x","rate":16000,"at":0"#,
            #"{"s":0,"t":"begin","v":1,"id":"rec_01JEXAMPLE","mode":"meeting","device":"","engine":"x","rate":16000,"at":0"#,
        ] {
            XCTAssertNil(replay(reline(header)).state.header, header)
        }
        // A line past the cap with no newline is a torn tail and is never held as a line.
        let long = [UInt8](repeating: 0x41, count: 100_000)
        XCTAssertEqual(replay(begin + long).tornTailBytes, long.count)
        XCTAssertEqual(replay(begin + long + [0x0A]).damage, [.unreadable(line: 1)])
        XCTAssertEqual(SampleClock(rate: 48_000).milliseconds(.max), 192_153_584_101_141_162)
        XCTAssertEqual(SampleClock(rate: 1).milliseconds(.max), .max, "saturates rather than traps")
        XCTAssertEqual(ManifestFormat.maxPieceSamples(rate: .max), .max)
    }

    func testTheWriterRefusesWhatReplayWouldRefuse() {
        var writer = ManifestWriter(identity: identity)
        XCTAssertEqual(writer.append(.encoded(index: 0)).failure, .begin, "a new manifest starts with its begin line")
        var other = header
        other.id = "rec_01JOTHER"
        XCTAssertEqual(writer.append(.begin(other)).failure, .begin, "a begin for another recording")
        var hostile = header
        hostile.rate = .max
        XCTAssertEqual(writer.append(.begin(hostile)).failure, .format, "the reader would refuse this rate")
        _ = writer.append(exampleEntries[0])
        XCTAssertEqual(writer.append(piece(1, 0, 10)).failure, .pieceIndex)
        XCTAssertEqual(writer.append(piece(0, 5, 10)).failure, .pieceRange)
        XCTAssertEqual(writer.append(piece(0, 0, 10, .forced)).failure, .pieceLength)
        XCTAssertEqual(writer.append(.piece(index: 0, range: SampleRange(0, 10), kind: .stop, rate: 48_000, startedAtMs: 0)).failure, .rate)
        XCTAssertEqual(writer.append(.event(.resume, atMs: 0)).failure, .event(.notInPhase(.listening)))
        XCTAssertEqual(writer.append(.event(.resume, atMs: 1 << 60)).failure, .format)
        XCTAssertEqual(writer.append(.ingested(index: 0, file: "")).failure, .format)
        XCTAssertEqual(writer.append(.event(.captureFailed(flushedSamples: 1 << 40), atMs: 0)).failure, .format)
        XCTAssertEqual(writer.append(.part(index: 0, pieces: 0...0)).failure, .part)
        XCTAssertEqual(writer.nextSequence, 1, "nothing refused was counted")
        _ = writer.append(.event(.pause(.toggle), atMs: 0))
        XCTAssertEqual(writer.append(piece(0, 0, 10)).failure, .pieceNotListening)
    }

    /// The writer moves only when the caller says the bytes are in the file.
    func testTheWriterAdvancesOnlyOnCommit() throws {
        var writer = ManifestWriter(identity: identity)
        let first = try writer.prepare(exampleEntries[0]).get()
        let again = try writer.prepare(exampleEntries[0]).get()
        XCTAssertEqual(writer.nextSequence, 0, "preparing writes nothing")
        XCTAssertTrue(writer.commit(first))
        XCTAssertFalse(writer.commit(again), "a line prepared before the last commit is stale")
        XCTAssertEqual(writer.nextSequence, 1)
        XCTAssertEqual(first.bytes, Array((exampleLines[0] + "\n").utf8))
    }

    func testTheNextPieceIndexNeverReusesOne() {
        XCTAssertEqual(ManifestRecovery.nextPieceIndex(seenInLines: [], onDisk: []), 0)
        XCTAssertEqual(ManifestRecovery.nextPieceIndex(seenInLines: [0, 1, 5], onDisk: [2]), 6)
        XCTAssertEqual(ManifestRecovery.nextPieceIndex(seenInLines: [0], onDisk: [0, 1, 2, 7]), 8)
        XCTAssertNil(ManifestRecovery.nextPieceIndex(seenInLines: [ManifestFormat.maxIndex], onDisk: []), "at the cap: no index, never a used one")
        // A damaged piece line still names its index.
        var damaged = Array(exampleLines[2].utf8)
        damaged[damaged.count - 4] ^= 0x01
        let result = replay(Array(exampleLines[0].utf8) + [0x0A] + damaged + [0x0A])
        XCTAssertEqual(result.damage, [.unreadable(line: 1)])
        XCTAssertEqual(result.pieceIndicesSeen, [1])
        // A writer that continues it skips both the damaged line's index and the files.
        var writer = ManifestWriter(continuing: result, piecesOnDisk: [0, 1, 2])!
        XCTAssertEqual(writer.nextPieceIndex, 3)
        XCTAssertEqual(writer.append(piece(0, 0, 10)).failure, .pieceIndex)
        XCTAssertNotNil(try? writer.append(piece(3, 0, 10)).get())
        XCTAssertEqual(writer.nextPieceIndex, 4)
        // At the cap, nothing more is written as a piece.
        var full = ManifestWriter(continuing: result, piecesOnDisk: [ManifestFormat.maxIndex])!
        XCTAssertNil(full.nextPieceIndex)
        XCTAssertEqual(full.append(piece(3, 0, 10)).failure, .pieceIndex)
        XCTAssertEqual(full.closeOpenPiece(flushedSamples: 10, rate: 16_000, startedAtMs: t0, filesWithAudio: [ManifestFormat.maxIndex + 1]).failure,
                       .pieceIndex)
    }

    // MARK: Flushed audio

    /// A capture failure with audio flushed: the open piece's line follows the failure, its
    /// samples count, its index is used, and the pause moves to its end.
    func testAudioFlushedBeforeACaptureFailureGetsItsPiece() throws {
        var writer = ManifestWriter(identity: identity)
        var file = write([exampleEntries[0], exampleEntries[1], .event(.captureFailed(flushedSamples: 160_000), atMs: t0)], with: &writer)
        XCTAssertEqual(writer.closeOpenPiece(flushedSamples: 160_001, rate: 16_000, startedAtMs: t0, filesWithAudio: [0, 1]).failure,
                       .pieceNotListening, "more than was flushed")
        XCTAssertEqual(writer.closeOpenPiece(flushedSamples: 160_000, rate: 16_000, startedAtMs: t0, filesWithAudio: [0]).failure,
                       .pieceIndex, "the open piece's file is not on disk")
        let open = try writer.closeOpenPiece(flushedSamples: 160_000, rate: 16_000, startedAtMs: t0, filesWithAudio: [0, 1]).get()
        XCTAssertTrue(writer.commit(open))
        file += open.bytes
        XCTAssertEqual(writer.closeOpenPiece(flushedSamples: 1, rate: 16_000, startedAtMs: t0, filesWithAudio: [0, 1, 2]).failure,
                       .pieceNotListening, "only one piece after a failure")
        file += write([.event(.recover(sameDevice: true), atMs: t0), .event(.recovered, atMs: t0)], with: &writer)
        let result = replay(file)
        XCTAssertEqual(result.damage, [])
        XCTAssertEqual(result.state, writer.state)
        XCTAssertEqual(result.state.pieces[1]?.range, SampleRange(480_000, 640_000))
        XCTAssertEqual(result.state.recording.speechSamples, 640_000)
        XCTAssertEqual(result.state.pauses, [640_000], "the pause falls after the flushed audio")
        XCTAssertEqual(result.state.recording.phase, .paused)
    }

    /// Before the first cut: the flushed audio is the whole recording, and it is kept.
    func testAFailureBeforeTheFirstCutKeepsTheFlushedAudio() throws {
        var writer = ManifestWriter(identity: identity)
        var file = write([exampleEntries[0], .event(.captureFailed(flushedSamples: 8_000), atMs: t0)], with: &writer)
        let open = try writer.closeOpenPiece(flushedSamples: 8_000, rate: 16_000, startedAtMs: t0, filesWithAudio: [0]).get()
        writer.commit(open)
        file += open.bytes
        let state = replay(file).state
        XCTAssertEqual(state.recording.phase, .interrupted)
        XCTAssertEqual(state.recording.speechSamples, 8_000)
        XCTAssertEqual(state.nextPieceIndex, 1)
    }

    /// The crash path: the launch scan writes the open piece's line while the recording is
    /// still listening, then `owner_gone`.
    func testTheCrashPathWritesTheOpenPieceBeforeOwnerGone() throws {
        var writer = ManifestWriter(identity: identity)
        var file = write([exampleEntries[0], exampleEntries[1]], with: &writer)
        // The app is gone; a later launch replays and continues.
        writer = ManifestWriter(continuing: replay(file), piecesOnDisk: [0, 1])!
        XCTAssertEqual(writer.nextPieceIndex, 2, "past the open piece's file c1")
        XCTAssertEqual(writer.closeOpenPiece(flushedSamples: 52_000, rate: 16_000, startedAtMs: t0, filesWithAudio: [0]).failure, .pieceIndex,
                       "piece 0 is named by a line, and piece 1's file is not there")
        let open = try writer.closeOpenPiece(flushedSamples: 52_000, rate: 16_000, startedAtMs: t0, filesWithAudio: [0, 1]).get()
        writer.commit(open)
        XCTAssertEqual(writer.nextPieceIndex, 2)
        file += open.bytes + write([.event(.ownerGone, atMs: t0)], with: &writer)
        let result = replay(file)
        XCTAssertEqual(result.damage, [])
        XCTAssertEqual(result.state.pieces[1]?.range, SampleRange(480_000, 532_000))
        XCTAssertEqual(result.state.pauses, [532_000])
        XCTAssertEqual(result.state.recording.phase, .interrupted)
        // Written the other way round, the open piece is refused: the order is the rule.
        let late = ManifestWriter(continuing: replay(bytes(Array(exampleLines.prefix(2))) +
                                                     ManifestLine.encode(.event(.ownerGone, atMs: t0), sequence: 2, identity: identity)))!
        XCTAssertEqual(late.closeOpenPiece(flushedSamples: 52_000, rate: 16_000, startedAtMs: t0, filesWithAudio: [0, 1]).failure, .pieceNotListening)
    }

    // MARK: The third review's lows

    /// A renamed or moved folder: every line fails its checksum under the folder's id, and
    /// the first line is another recording's begin. One fact, and nothing is written.
    func testARenamedFolderIsOneFactAndIsNotWritten() {
        let file = bytes(exampleLines)
        let moved = ManifestReplay.replay(file, identity: ManifestIdentity("rec_01JMOVED"))
        XCTAssertEqual(moved.damage, [.otherRecording(id: "rec_01JEXAMPLE")])
        XCTAssertEqual(moved.otherRecording, "rec_01JEXAMPLE")
        XCTAssertFalse(moved.writable)
        XCTAssertNil(ManifestWriter(continuing: moved, piecesOnDisk: [0, 1, 2]), "no new first line goes into it")
        XCTAssertEqual(moved.pieceIndicesSeen, [0, 1, 2])
        // Named back, it is the recording it was.
        XCTAssertEqual(replay(file).damage, [])
        // A file whose lines are all damaged, with no begin naming another id, is not this fact.
        var torn = file
        torn[40] ^= 0x04
        XCTAssertNil(ManifestReplay.replay(Array(torn.prefix(exampleLines[0].utf8.count + 1)), identity: ManifestIdentity("rec_01JMOVED")).otherRecording)
    }

    /// With the begin line lost and no piece line verified, the open piece still gets its
    /// line at the rate the capture code read from its audio file; a rate that disagrees
    /// with a verified line is refused.
    func testTheOpenPieceGetsItsLineWithTheBeginLineLost() throws {
        var file = bytes([exampleLines[0]])
        file[40] ^= 0x04
        let result = replay(file)
        XCTAssertNil(result.state.rate)
        var writer = ManifestWriter(continuing: result, piecesOnDisk: [0])!
        XCTAssertEqual(writer.nextSequence, 1, "the damaged line keeps its number")
        XCTAssertEqual(writer.prepare(.begin(header)).failure, .begin, "no second first line")
        let open = try writer.closeOpenPiece(flushedSamples: 52_000, rate: 16_000, startedAtMs: t0, filesWithAudio: [0]).get()
        XCTAssertTrue(writer.commit(open))
        file += open.bytes + write([.event(.ownerGone, atMs: t0)], with: &writer)
        let after = replay(file)
        XCTAssertEqual(after.state.pieces[0]?.range, SampleRange(0, 52_000))
        XCTAssertEqual(after.state.rate, 16_000)
        XCTAssertEqual(after.state.recording.phase, .interrupted)
        // A verified piece at 16 kHz: the open piece at 48 kHz is refused.
        let known = ManifestWriter(continuing: replay(bytes(Array(exampleLines.prefix(2)))), piecesOnDisk: [0, 1])!
        XCTAssertEqual(known.closeOpenPiece(flushedSamples: 10, rate: 48_000, startedAtMs: t0, filesWithAudio: [0, 1]).failure, .rate)
    }

    /// A line prepared by another writer, for another recording or before a re-replay of
    /// this file, is never committed, whatever its sequence number.
    func testCommitRefusesALineFromAnotherWriter() throws {
        var mine = ManifestWriter(identity: identity)
        var other = ManifestWriter(identity: ManifestIdentity("rec_01JOTHER"))
        var otherHeader = header
        otherHeader.id = "rec_01JOTHER"
        let foreign = try other.prepare(.begin(otherHeader)).get()
        XCTAssertFalse(mine.commit(foreign), "another recording's line")
        XCTAssertTrue(other.commit(foreign))
        let file = write([exampleEntries[0]], with: &mine)
        let stale = try mine.prepare(exampleEntries[1]).get()
        // The write failed; the capture code replays the file and continues from there.
        var again = ManifestWriter(continuing: replay(file))!
        XCTAssertEqual(again.nextSequence, mine.nextSequence)
        XCTAssertFalse(again.commit(stale), "prepared before the re-replay")
        XCTAssertEqual(again.nextSequence, 1)
        XCTAssertTrue(again.commit(try again.prepare(exampleEntries[1]).get()))
    }

    /// `flushed` is bounded by one longest piece at the recording's own rate, when writing
    /// and when reading.
    func testFlushedIsBoundedByTheRecordingsRate() throws {
        var slow = header
        slow.rate = 8_000
        var writer = ManifestWriter(identity: identity)
        _ = write([.begin(slow)], with: &writer)
        XCTAssertEqual(writer.append(.event(.captureFailed(flushedSamples: 240_001), atMs: t0)).failure, .pieceLength)
        XCTAssertEqual(writer.append(.event(.captureFailed(flushedSamples: 1_440_000), atMs: t0)).failure, .pieceLength)
        var file = ManifestLine.encode(.begin(slow), sequence: 0, identity: identity)
        let forged = ManifestLine.encode(.event(.captureFailed(flushedSamples: 1_440_000), atMs: t0), sequence: 1, identity: identity)
        XCTAssertEqual(replay(file + forged).damage, [.refused(line: 1, sequence: 1, .pieceLength)])
        file += write([.event(.captureFailed(flushedSamples: 240_000), atMs: t0)], with: &writer)
        let open = try writer.closeOpenPiece(flushedSamples: 240_000, rate: 8_000, startedAtMs: t0, filesWithAudio: [0]).get()
        XCTAssertTrue(writer.commit(open))
        file += open.bytes
        XCTAssertEqual(replay(file).damage, [])
        XCTAssertEqual(replay(file).state.recording.speechSamples, 240_000)
    }

    /// The open piece is the lowest file holding audio above every named index; an empty
    /// file (the capture code leaves it out) is no piece and hides nothing. Each such file
    /// gets one line, in order, and no index is ever reused.
    func testEveryLaterFileWithAudioGetsItsLine() throws {
        let begin = bytes([exampleLines[0]])
        var writer = ManifestWriter(continuing: replay(begin), piecesOnDisk: [0, 1, 4])!
        XCTAssertEqual(writer.openPieceIndex(filesWithAudio: [1, 4]), 1, "file 0 is empty")
        XCTAssertEqual(writer.nextPieceIndex, 5)
        XCTAssertEqual(writer.closeOpenPiece(flushedSamples: 10, rate: 16_000, startedAtMs: t0, filesWithAudio: []).failure, .pieceIndex,
                       "no file holds audio")
        let open = try writer.closeOpenPiece(flushedSamples: 10, rate: 16_000, startedAtMs: t0, filesWithAudio: [1, 4]).get()
        XCTAssertTrue(writer.commit(open))
        XCTAssertEqual(writer.state.pieces[1]?.range, SampleRange(0, 10))
        XCTAssertEqual(writer.openPieceIndex(filesWithAudio: [1, 4]), 4)
        XCTAssertTrue(writer.commit(try writer.closeOpenPiece(flushedSamples: 20, rate: 16_000, startedAtMs: t0, filesWithAudio: [1, 4]).get()))
        XCTAssertEqual(writer.state.pieces[4]?.range, SampleRange(10, 30))
        XCTAssertNil(writer.openPieceIndex(filesWithAudio: [1, 4]), "both are named")
        XCTAssertEqual(writer.closeOpenPiece(flushedSamples: 10, rate: 16_000, startedAtMs: t0, filesWithAudio: [1, 4]).failure, .pieceIndex,
                       "never a second line for a file")
        XCTAssertNil(writer.openPieceIndex(filesWithAudio: [0]), "a file below a named index is never the open piece")
        XCTAssertEqual(writer.nextPieceIndex, 5, "no index is reused")
        // After a capture failure, one piece of at most the flushed audio.
        var fresh = ManifestWriter(identity: identity)
        _ = write([exampleEntries[0], .event(.captureFailed(flushedSamples: 100), atMs: t0)], with: &fresh)
        XCTAssertTrue(fresh.commit(try fresh.closeOpenPiece(flushedSamples: 100, rate: 16_000, startedAtMs: t0, filesWithAudio: [0]).get()))
        XCTAssertEqual(fresh.closeOpenPiece(flushedSamples: 50, rate: 16_000, startedAtMs: t0, filesWithAudio: [0, 1]).failure,
                       .pieceNotListening)
        _ = write([.event(.recover(sameDevice: true), atMs: t0), .event(.recovered, atMs: t0), .event(.resume, atMs: t0),
                   .event(.captureFailed(flushedSamples: 50), atMs: t0)], with: &fresh)
        XCTAssertEqual(fresh.openPieceIndex(filesWithAudio: [0, 1]), 1)
        XCTAssertTrue(fresh.commit(try fresh.closeOpenPiece(flushedSamples: 50, rate: 16_000, startedAtMs: t0, filesWithAudio: [0, 1]).get()))
        XCTAssertEqual(fresh.state.recording.speechSamples, 150)
    }

    /// A gap line: written only while listening, it moves the next piece's start by the
    /// samples lost, counts them, and reads back as itself; one that would pass the position
    /// bound is refused, and replay refuses a forged one.
    func testAGapMovesTheNextPieceAndIsCounted() throws {
        var writer = ManifestWriter(identity: identity)
        var file = write([exampleEntries[0], exampleEntries[1], .event(.gap(droppedSamples: 7_168), atMs: t0)], with: &writer)
        XCTAssertEqual(writer.state.endSample, 480_000 + 7_168)
        XCTAssertEqual(writer.append(.piece(index: 1, range: SampleRange(480_000, 490_000), kind: .stop, rate: 16_000, startedAtMs: t0)).failure,
                       .pieceRange, "the samples lost are no piece's")
        file += write([.piece(index: 1, range: SampleRange(487_168, 497_168), kind: .stop, rate: 16_000, startedAtMs: t0),
                       .event(.pause(.toggle), atMs: t0)], with: &writer)
        XCTAssertEqual(writer.append(.event(.gap(droppedSamples: 10), atMs: t0)).failure, .event(.notInPhase(.paused)))
        XCTAssertEqual(writer.append(.event(.gap(droppedSamples: 0), atMs: t0)).failure, .format)
        let result = replay(file)
        XCTAssertEqual(result.damage, [])
        XCTAssertEqual(result.state, writer.state)
        XCTAssertEqual(result.state.recording.droppedSamples, 7_168)
        XCTAssertEqual(result.state.recording.gaps, 1)
        XCTAssertEqual(result.state.recording.speechSamples + 7_168, result.state.endSample)
        var near = ManifestWriter(identity: identity)
        _ = write([exampleEntries[0]], with: &near)
        XCTAssertEqual(near.append(.event(.gap(droppedSamples: ManifestFormat.maxPosition), atMs: t0)).failure, nil)
        XCTAssertEqual(near.append(.event(.gap(droppedSamples: 1), atMs: t0)).failure, .pieceRange)
        let forged = ManifestLine.encode(.event(.gap(droppedSamples: 5), atMs: t0), sequence: 5, identity: identity)
        XCTAssertEqual(replay(file + forged).damage, [.refused(line: 5, sequence: 5, .event(.notInPhase(.paused)))])
    }

    // MARK: Writer against reader

    /// Any sequence of appends, hostile values included: each append is refused, or
    /// everything written replays with no damage, to the writer's own state, and each line
    /// reads back and re-serialises to the same bytes. Nothing traps.
    func testTheWriterNeverWritesALineTheReaderRefuses() {
        property("manifest-writer-hostile") { rng in
            let identity = ManifestIdentity("rec_01J\(rng.int(100...999))")
            var writer = ManifestWriter(identity: identity)
            var file: [UInt8] = []
            var lines: [[UInt8]] = []
            let numbers: [Int64] = [0, 1, -1, 7, 160_000, 480_000, 1 << 40, (1 << 40) + 1, 1 << 53, (1 << 53) + 1, .max, .min]
            func number(_ rng: inout SeededGenerator) -> Int64 { rng.chance(0.5) ? rng.pick(numbers) : rng.int64(0...1_000_000) }
            func text(_ rng: inout SeededGenerator) -> String {
                rng.pick(["", "a", "rec_", "rec_a-b", "rec_01JX", identity.id, String(repeating: "x", count: 129), "q\"\\\n\u{0}é", "file_1"])
            }
            for _ in 0..<rng.int(1...40) {
                let entry: ManifestEntry
                switch rng.int(0...9) {
                case 0:
                    entry = .begin(ManifestHeader(version: rng.chance(0.8) ? 1 : number(&rng), id: rng.chance(0.7) ? identity.id : text(&rng),
                                                  mode: .prompt, device: text(&rng), engine: text(&rng),
                                                  rate: rng.pick([16_000, 48_000, 11_025, 96_000, 0, .max, -1]), startedAtMs: number(&rng)))
                case 1, 2, 3:
                    let from = rng.chance(0.7) ? writer.state.endSample : number(&rng)
                    let to = from &+ (rng.chance(0.5) ? rng.int64(1...480_000) : number(&rng))
                    let rate = rng.pick([16_000, 48_000, 11_025, 0, .max] as [Int64])
                    entry = .piece(index: writer.nextPieceIndex ?? 0, range: SampleRange(min(from, to), max(from, to)),
                                   kind: rng.pick([.stop, .forced, .silence]), rate: rate, startedAtMs: number(&rng))
                case 4:
                    let events: [ManifestEvent] = [.pause(.toggle), .resume, .finish, .ownerGone, .recover(sameDevice: true), .recovered,
                                                   .discard(confirmed: true), .processed(failedSteps: [.fix]),
                                                   .captureFailed(flushedSamples: number(&rng)), .routeChanged]
                    entry = .event(rng.pick(events), atMs: number(&rng))
                case 5:
                    switch writer.closeOpenPiece(flushedSamples: number(&rng), rate: rng.pick([16_000, 48_000, 11_025, 0, .max] as [Int64]),
                                                 startedAtMs: number(&rng), filesWithAudio: [writer.highestNamedIndex + 1]) {
                    case .success(let prepared):
                        XCTAssertTrue(writer.commit(prepared))
                        file += prepared.bytes
                        lines.append(prepared.bytes)
                    case .failure:
                        break
                    }
                    continue
                case 6:
                    entry = .encoded(index: Int(truncatingIfNeeded: number(&rng) % 2_000_000))
                case 7:
                    let first = Int(truncatingIfNeeded: abs(number(&rng) % 2_000_000))
                    entry = .part(index: Int(truncatingIfNeeded: number(&rng) % 2_000_000), pieces: first...(first + rng.int(0...12)))
                case 8:
                    entry = .ingested(index: rng.int(0...3), file: text(&rng))
                default:
                    entry = .encoded(index: writer.state.orderedPieces.first { !$0.encoded }?.index ?? 0)
                }
                if case .success(let bytes) = writer.append(entry) {
                    file += bytes
                    lines.append(bytes)
                }
            }
            let result = ManifestReplay.replay(file, identity: identity)
            XCTAssertEqual(result.damage, [])
            XCTAssertEqual(result.state, writer.state)
            for (sequence, line) in lines.enumerated() {
                guard let decoded = ManifestLine.decode(line.dropLast(), identity: identity) else { return XCTFail("unreadable line") }
                XCTAssertEqual(decoded.sequence, sequence)
                XCTAssertEqual(ManifestLine.encode(decoded.entry, sequence: sequence, identity: identity), line)
            }
        }
    }

    // MARK: Scale

    func testConflictAndDuplicateKeepTheFirstPieceInFileOrderAfterRepair() {
        func line(_ sequence: Int, _ entry: ManifestEntry) -> [UInt8] {
            ManifestLine.encode(entry, sequence: sequence, identity: identity)
        }
        let begin = line(0, .begin(header))
        let original = line(1, piece(0, 0, 480_000, .forced))
        let other = line(1, piece(0, 0, 240_000, .forced))
        let encoded = line(2, .encoded(index: 0))
        let expected = replay(begin + original + encoded)
        XCTAssertEqual(expected.damage, [])
        let ordered = replay([begin, original, other, original, encoded].flatMap { $0 })
        XCTAssertEqual(ordered.state, expected.state)
        XCTAssertEqual(ordered.damage, [.conflict(line: 2, sequence: 1), .duplicate(line: 3, sequence: 1)])
        let reordered = replay([begin, encoded, original, other, original].flatMap { $0 })
        XCTAssertEqual(reordered.state, expected.state)
        XCTAssertEqual(reordered.nextSequence, 3)
        XCTAssertEqual(reordered.damage, [
            .outOfOrder(line: 2, sequence: 1), .outOfOrder(line: 3, sequence: 1), .outOfOrder(line: 4, sequence: 1),
            .conflict(line: 3, sequence: 1), .duplicate(line: 4, sequence: 1)
        ])
    }

    /// Four times as many pieces must take under eight times the CPU time.
    /// Quadratic replay takes sixteen. Replay is synchronous, so measuring this
    /// thread excludes time waiting for other test bundles to yield the CPU.
    /// Alternate small and large runs to sample the same conditions.
    func testReplayGrowsLinearly() {
        func manifest(pieces: Int) -> [UInt8] {
            var entries: [ManifestEntry] = [.begin(header)]
            for index in 0..<pieces {
                let from = Int64(index) * 480_000
                entries += [piece(index, from, from + 480_000, .forced), .encoded(index: index)]
                if index % 10 == 9 { entries.append(.part(index: index / 10, pieces: (index - 9)...index)) }
            }
            return entries.enumerated().flatMap { ManifestLine.encode($0.element, sequence: $0.offset, identity: identity) }
        }
        func threadSeconds() -> Double {
            var time = timespec()
            let status = clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
            XCTAssertEqual(status, 0)
            return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
        }
        func seconds(_ file: [UInt8]) -> Double {
            let start = threadSeconds()
            let damage = replay(file).damage
            let elapsed = threadSeconds() - start
            XCTAssertEqual(damage, [])
            return elapsed
        }
        let smallFile = manifest(pieces: 300), largeFile = manifest(pieces: 1_200)
        _ = seconds(smallFile)  // warm up
        var readings: [(small: Double, large: Double)] = []
        for _ in 0..<4 {
            var small = Double.infinity, large = Double.infinity
            for _ in 0..<3 {
                small = min(small, seconds(smallFile))
                large = min(large, seconds(largeFile))
            }
            readings.append((small, large))
            if large < small * 8 { break }
        }
        let shown = readings.map { String(format: "300 pieces %.4f s, 1,200 pieces %.4f s (%.1f times)", $0.small, $0.large, $0.large / $0.small) }
        XCTAssertTrue(readings.contains { $0.large < $0.small * 8 },
                      "replay grew faster than the pieces on every attempt: " + shown.joined(separator: "; "))
    }

    /// A few manifests replayed from the first byte at every offset, with no shortcut, in
    /// case splitting ever gains state across lines.
    func testFullReplayAtEveryOffsetOfAFewManifests() {
        property("manifest-every-offset-full", cases: 3) { rng in
            let sim = ManifestSimulation.random(&rng, steps: 3...5)
            let bytes = sim.bytes
            var ends = [0]
            for line in sim.lines { ends.append(ends.last! + line.count) }
            var states = [ManifestState()]
            var running = ManifestWriter(identity: sim.writer.identity)
            for entry in sim.entries {
                _ = running.append(entry)
                states.append(running.state)
            }
            var whole = 0
            for offset in 0...bytes.count {
                while whole + 1 < ends.count, ends[whole + 1] <= offset { whole += 1 }
                let result = sim.replay(Array(bytes[..<offset]))
                XCTAssertEqual(result.state, states[whole])
                XCTAssertEqual(result.damage, [])
            }
        }
    }

    // MARK: Properties

    /// A crash can stop the append at any byte. Replaying any prefix gives exactly the state
    /// of the whole lines in it, no damage, and the rest as a torn tail. Splitting is local
    /// (bytes after a newline never change the lines before it), so each offset inside line
    /// `i` is checked by splitting from the start of line `i`, which must give no line and a
    /// torn tail reaching the offset; the lines before it are assembled once per line, as
    /// `replay` assembles them. One offset per line is also replayed from the first byte.
    func testReplayAtEveryByteOffset() {
        property("manifest-every-offset") { rng in
            let sim = ManifestSimulation.random(&rng, steps: 4...14)
            let bytes = sim.bytes
            var states = [ManifestState()]
            var running = ManifestWriter(identity: sim.writer.identity)
            for entry in sim.entries {
                _ = running.append(entry)
                states.append(running.state)
            }
            var starts = [0]
            for line in sim.lines { starts.append(starts.last! + line.count) }
            let (allLines, finalTorn) = ManifestReplay.split(bytes[...])
            XCTAssertEqual(allLines.count, sim.lines.count)
            XCTAssertEqual(finalTorn, 0)
            let verified = allLines.map { ManifestReplay.verify(bytes[$0.range], identity: sim.writer.identity) }
            for index in 0...sim.lines.count {
                let start = starts[index]
                let (lines, torn) = ManifestReplay.split(bytes[..<start])
                XCTAssertEqual(lines, Array(allLines.prefix(index)))
                XCTAssertEqual(torn, 0)
                let result = ManifestReplay.assemble(lines: lines, verified: Array(verified.prefix(index)), bytes: bytes[..<start], tornTailBytes: 0,
                                                       identity: sim.writer.identity)
                XCTAssertEqual(result.state, states[index], "line \(index)")
                XCTAssertEqual(result.damage, [])
                guard index < sim.lines.count else { break }
                for offset in start..<starts[index + 1] {
                    let (partial, tail) = ManifestReplay.split(bytes[start..<offset])
                    XCTAssertTrue(partial.isEmpty, "a torn line read as a line at offset \(offset)")
                    XCTAssertEqual(tail, offset - start)
                }
                let offset = rng.int(start...(starts[index + 1] - 1))
                let replayed = sim.replay(Array(bytes[..<offset]))
                XCTAssertEqual(replayed.state, states[index])
                XCTAssertEqual(replayed.damage, [])
                XCTAssertEqual(replayed.tornTailBytes, offset - start)
            }
            XCTAssertEqual(states.last, sim.state)
        }
    }

    /// Damage: a flipped bit anywhere, a duplicated line, a swapped pair, or a deleted line.
    /// Replay either equals the undamaged state, or reports damage; it never gives a different
    /// state without saying so, and it keeps every closed piece whose own line is intact.
    func testDamageIsReportedAndNeverCostsAnIntactPiece() {
        property("manifest-damage") { rng in
            let sim = ManifestSimulation.random(&rng, steps: 4...20)
            let clean = sim.replay(sim.bytes)
            XCTAssertEqual(clean.damage, [])
            XCTAssertEqual(clean.state, sim.state)
            var lines = sim.lines
            var intact = Set(lines.indices)
            let kind = rng.int(0...3)
            switch kind {
            case 0:
                var bytes = sim.bytes
                let at = rng.int(0...(bytes.count - 1))
                bytes[at] ^= 1 << UInt8(rng.int(0...7))
                var start = 0
                for (index, line) in sim.lines.enumerated() {
                    // A flip in a line, or in the newline before it, takes that line.
                    if at >= start - 1 && at < start + line.count { intact.remove(index) }
                    start += line.count
                }
                check(sim.replay(bytes), clean: clean, sim: sim, intact: intact, lastLineMayBeTorn: true)
                return
            case 1:
                let copy = rng.int(0...(lines.count - 1))
                lines.insert(lines[copy], at: rng.int(0...lines.count))
            case 2:
                guard lines.count >= 2 else { return }
                let first = rng.int(0...(lines.count - 2))
                lines.swapAt(first, first + 1)
            default:
                let gone = rng.int(0...(lines.count - 1))
                lines.remove(at: gone)
                intact = Set(sim.lines.indices).subtracting([gone])
                if gone == sim.lines.count - 1 {
                    // Indistinguishable from a crash before the last line was written.
                    let result = sim.replay(lines.flatMap { $0 })
                    XCTAssertEqual(result.damage, [])
                    XCTAssertEqual(result.state, sim.replay(Array(sim.lines.dropLast()).flatMap { $0 }).state)
                    return
                }
            }
            let result = sim.replay(lines.flatMap { $0 })
            XCTAssertFalse(result.damage.isEmpty, "kind \(kind) was not reported")
            if kind != 3 { XCTAssertEqual(result.state, clean.state, "a duplicate or a swap changes nothing") }
            check(result, clean: clean, sim: sim, intact: intact, lastLineMayBeTorn: false)
        }
    }

    private func check(_ result: ManifestReplay.Result, clean: ManifestReplay.Result, sim: ManifestSimulation, intact: Set<Int>,
                       lastLineMayBeTorn: Bool, file: StaticString = #filePath, line: UInt = #line) {
        if result.damage.isEmpty {
            if result.tornTailBytes > 0, lastLineMayBeTorn {
                XCTAssertEqual(result.state, sim.replay(Array(sim.lines.dropLast()).flatMap { $0 }).state, file: file, line: line)
            } else {
                XCTAssertEqual(result.state, clean.state, "a different state with no damage reported", file: file, line: line)
            }
        }
        for (index, entry) in sim.entries.enumerated() where intact.contains(index) {
            guard case .piece(let n, let range, _, _, _) = entry else { continue }
            if index == sim.lines.count - 1, result.tornTailBytes > 0 { continue }
            XCTAssertEqual(result.state.pieces[n]?.range, range, "lost piece \(n) whose line is intact", file: file, line: line)
        }
    }

    /// Lines with valid checksums and random values: replay never traps, and every figure it
    /// gives can be computed.
    func testRandomValuesWithValidChecksumsNeverTrap() {
        property("manifest-hostile") { rng in
            var lines = [Array(exampleLines[0].utf8) + [0x0A]]
            let numbers: [Int64] = [0, 1, -1, .max, .min, 1 << 40, (1 << 40) + 1, 480_000, 9_300_000_000_000_000]
            for sequence in 1...rng.int(1...20) {
                var values: [Int64] = []
                for _ in 0..<4 { values.append(rng.chance(0.5) ? rng.pick(numbers) : rng.int64(-10...600_000)) }
                var next = values.makeIterator()
                func n() -> Int64 { next.next()! }
                let body: String
                switch rng.int(0...4) {
                case 0: body = #"{"s":\#(sequence),"t":"piece","n":\#(n()),"from":\#(n()),"to":\#(n()),"cut":"\#(rng.pick(["stop", "forced", "silence"]))","rate":\#(rng.pick([16_000, 48_000, 0, 11_025])),"at":\#(n())"#
                case 1: body = #"{"s":\#(n()),"t":"encoded","n":\#(n())"#
                case 2: body = #"{"s":\#(sequence),"t":"part","n":\#(n()),"first":\#(n()),"last":\#(n())"#
                case 3: body = #"{"s":\#(sequence),"t":"event","e":"capture_failed","flushed":\#(n()),"at":\#(n())"#
                default: body = #"{"s":\#(sequence),"t":"ingested","n":\#(n()),"file":"f"#
                }
                lines.append(reline(body))
            }
            let state = replay(lines.flatMap { $0 }).state
            let timeline = state.timeline
            _ = (timeline.elapsedMs, state.endSample, state.openGroup, state.nextPieceIndex)
            XCTAssertLessThanOrEqual(state.endSample, ManifestFormat.maxPosition)
        }
    }

    /// Every entry the simulation writes decodes back to itself with its sequence number.
    func testLinesRoundTrip() {
        property("manifest-line-round-trip") { rng in
            let sim = ManifestSimulation.random(&rng, steps: 4...30)
            for (sequence, (entry, line)) in zip(sim.entries, sim.lines).enumerated() {
                XCTAssertEqual(line.last, 0x0A)
                XCTAssertFalse(line.dropLast().contains(0x0A))
                let decoded = ManifestLine.decode(line.dropLast(), identity: sim.writer.identity)
                XCTAssertEqual(decoded?.sequence, sequence)
                XCTAssertEqual(decoded?.entry, entry)
            }
        }
    }

    /// A body (without its checksum) as a whole line with a valid checksum for this recording.
    private func reline(_ body: String) -> [UInt8] {
        let bytes = Array(body.utf8)
        let checksum = CRC32.finish(CRC32.update(identity.seed, bytes[...]))
        return bytes + Array(",\"c\":\"\(CRC32.hex(checksum))\"}\n".utf8)
    }
}

extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
