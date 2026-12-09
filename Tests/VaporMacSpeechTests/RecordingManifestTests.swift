import XCTest
@testable import VaporMacCore

/// Builds a plausible manifest through `ManifestWriter`, the way the capture code writes one:
/// pieces cut by the rules at a random rate, pauses that close the open piece first,
/// encoding and parts behind capture, capture failures, refused gestures, and recovery.
struct ManifestSimulation {
    var writer = ManifestWriter()
    var lines: [[UInt8]] = []
    var entries: [ManifestEntry] = []
    var wallMs: Int64
    var sample: Int64 = 0
    let rate: Int64

    var state: ManifestState { writer.state }
    var bytes: [UInt8] { lines.flatMap { $0 } }

    init(_ rng: inout SeededGenerator) {
        wallMs = rng.int64(1_700_000_000_000...1_900_000_000_000)
        rate = rng.chance(0.6) ? 16_000 : rng.pick(Array(ManifestFormat.rates).sorted())
        let mode: RecordingMode = rng.chance(0.5) ? .prompt : .meeting
        add(.begin(ManifestHeader(id: "rec_01J\(rng.int(100...999))", mode: mode, device: "dev_\(rng.int(1...9))",
                                  engine: "parakeet@95eaa59", rate: rate, startedAtMs: wallMs)))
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
        add(.piece(index: writer.nextPieceIndex, range: SampleRange(sample, sample + length), kind: kind, startedAtMs: wallMs))
        sample += length
        wallMs += length * 1000 / rate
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
                case 9: sim.event(.captureFailed(flushedSamples: rng.chance(0.5) ? 0 : rng.int64(1...(sim.rate * 29))))
                default: sim.event(.ownerGone)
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

    /// A meeting: 30 s forced, a pause for a call, a part, 20.15 s cut in a pause, then the
    /// app went away. Each checksum here was computed by zlib's CRC-32, not by this code.
    private let exampleLines = [
        #"{"s":0,"t":"begin","v":1,"id":"rec_01JEXAMPLE","mode":"meeting","device":"dev_a","engine":"parakeet@95eaa59","rate":16000,"at":1796763851000,"c":"9b862762"}"#,
        #"{"s":1,"t":"piece","n":0,"from":0,"to":480000,"cut":"forced","at":1796763851000,"c":"41a61575"}"#,
        #"{"s":2,"t":"piece","n":1,"from":480000,"to":560000,"cut":"stop","at":1796763881000,"c":"8fe7a9c7"}"#,
        #"{"s":3,"t":"event","e":"pause","reason":"call","at":1796763886000,"c":"73a6be0a"}"#,
        #"{"s":4,"t":"encoded","n":0,"c":"adb75776"}"#,
        #"{"s":5,"t":"encoded","n":1,"c":"456ae47e"}"#,
        #"{"s":6,"t":"part","n":0,"first":0,"last":1,"c":"a4a7f42a"}"#,
        #"{"s":7,"t":"event","e":"resume","at":1796764186000,"c":"bea02411"}"#,
        #"{"s":8,"t":"piece","n":2,"from":560000,"to":882400,"cut":"silence","at":1796764186000,"c":"01ed952b"}"#,
        #"{"s":9,"t":"ingested","n":0,"file":"blk_7f3a","c":"bcd572fe"}"#,
        #"{"s":10,"t":"event","e":"owner_gone","at":1796764300000,"c":"6efbe343"}"#,
    ]

    private var exampleEntries: [ManifestEntry] {
        [
            .begin(ManifestHeader(id: "rec_01JEXAMPLE", mode: .meeting, device: "dev_a", engine: "parakeet@95eaa59", rate: 16_000, startedAtMs: t0)),
            .piece(index: 0, range: SampleRange(0, 480_000), kind: .forced, startedAtMs: t0),
            .piece(index: 1, range: SampleRange(480_000, 560_000), kind: .stop, startedAtMs: t0 + 30_000),
            .event(.pause(.call), atMs: t0 + 35_000),
            .encoded(index: 0), .encoded(index: 1), .part(index: 0, pieces: 0...1),
            .event(.resume, atMs: t0 + 335_000),
            .piece(index: 2, range: SampleRange(560_000, 882_400), kind: .silence, startedAtMs: t0 + 335_000),
            .ingested(index: 0, file: "blk_7f3a"),
            .event(.ownerGone, atMs: t0 + 449_000),
        ]
    }

    private func bytes(_ lines: [String], ending: String = "\n") -> [UInt8] {
        Array(lines.map { $0 + ending }.joined().utf8)
    }

    // MARK: Worked example

    func testTheWriterWritesTheWorkedExampleByteForByte() {
        var writer = ManifestWriter()
        var out: [String] = []
        for entry in exampleEntries {
            guard case .success(let line) = writer.append(entry) else { return XCTFail("refused \(entry)") }
            out.append(String(decoding: line, as: UTF8.self))
        }
        XCTAssertEqual(out, exampleLines.map { $0 + "\n" })
    }

    func testReplaysTheWorkedExample() {
        let result = ManifestReplay.replay(bytes(exampleLines))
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

    /// The reviewer's case: two launch scans each wrote `owner_gone` before the person
    /// answered; the second is refused, and recovery and the resumed piece are still read.
    func testARefusedLineInTheMiddleKeepsEverythingAfterIt() {
        var writer = ManifestWriter()
        var lines: [[UInt8]] = []
        func add(_ entry: ManifestEntry) {
            guard case .success(let line) = writer.append(entry) else { return XCTFail("refused \(entry)") }
            lines.append(line)
        }
        add(exampleEntries[0])
        add(exampleEntries[1])
        add(.event(.ownerGone, atMs: t0 + 40_000))
        // A second scan's line, written without the writer's check.
        lines.append(ManifestLine.encode(.event(.ownerGone, atMs: t0 + 50_000), sequence: writer.nextSequence))
        writer = ManifestWriter(continuing: ManifestReplay.replay(lines.flatMap { $0 }))!
        add(.event(.recover(sameDevice: true), atMs: t0 + 60_000))
        add(.event(.recovered, atMs: t0 + 61_000))
        add(.event(.resume, atMs: t0 + 62_000))
        add(.piece(index: 1, range: SampleRange(480_000, 500_000), kind: .stop, startedAtMs: t0 + 62_000))
        let result = ManifestReplay.replay(lines.flatMap { $0 })
        XCTAssertEqual(result.damage, [.refused(line: 3, sequence: 3, .event(.notInPhase(.interrupted)))])
        XCTAssertEqual(result.state.recording.phase, .listening)
        XCTAssertEqual(result.state.pieces.count, 2)
        XCTAssertEqual(result.tornTailBytes, 0, "nothing to cut")
    }

    func testAByteOrderMarkOrCarriageReturnsCostNoPiece() {
        let plain = ManifestReplay.replay(bytes(exampleLines))
        let bom = ManifestReplay.replay([0xEF, 0xBB, 0xBF] + bytes(exampleLines))
        XCTAssertEqual(bom.state, plain.state)
        XCTAssertEqual(bom.damage, [.strayBytes(line: 0)])
        let crlf = ManifestReplay.replay(bytes(exampleLines, ending: "\r\n"))
        XCTAssertEqual(crlf.state, plain.state)
        XCTAssertEqual(crlf.damage, exampleLines.indices.map { .strayBytes(line: $0) })
        XCTAssertEqual(crlf.tornTailBytes, 0)
    }

    func testANewerFormatIsReadOnly() {
        var lines = Array(exampleLines.prefix(3)).map { Array($0.utf8) + [0x0A] }
        lines[0] = reline(#"{"s":0,"t":"begin","v":2,"id":"rec_01JEXAMPLE","mode":"meeting","colour":"red"#)
        lines.append(reline(#"{"s":3,"t":"marker","label":"chapter 2"#))
        let result = ManifestReplay.replay(lines.flatMap { $0 })
        XCTAssertTrue(result.newerFormat)
        XCTAssertFalse(result.writable)
        XCTAssertNil(ManifestWriter(continuing: result))
        XCTAssertEqual(result.state.pieces.count, 2, "what this version understands is still shown")
        XCTAssertEqual(result.damage, [], "a newer line is not damage")
    }

    func testHostileValuesAreRefusedWithoutTrapping() {
        let begin = Array(exampleLines[0].utf8) + [0x0A]
        for body in [
            #"{"s":1,"t":"piece","n":0,"from":0,"to":9300000000000000,"cut":"forced","at":0"#,
            #"{"s":1,"t":"piece","n":0,"from":0,"to":480001,"cut":"forced","at":0"#,
            #"{"s":1,"t":"piece","n":0,"from":0,"to":1,"cut":"silence","at":0"#,
            #"{"s":1,"t":"piece","n":99999999999,"from":0,"to":1,"cut":"stop","at":0"#,
            #"{"s":1,"t":"piece","n":0,"from":0,"to":1,"cut":"stop","at":9223372036854775807"#,
            #"{"s":99999999999999,"t":"encoded","n":0"#,
            #"{"s":1,"t":"event","e":"processed","failed":"speakers,nap","at":0"#,
        ] {
            let result = ManifestReplay.replay(begin + reline(body))
            XCTAssertTrue(result.state.pieces.isEmpty, body)
            XCTAssertFalse(result.damage.isEmpty, body)
            _ = result.state.timeline.elapsedMs
        }
        for header in [
            #"{"s":0,"t":"begin","v":1,"id":"rec_01JEXAMPLE","mode":"meeting","device":"dev_a","engine":"x","rate":9223372036854775807,"at":0"#,
            #"{"s":0,"t":"begin","v":1,"id":"","mode":"meeting","device":"dev_a","engine":"x","rate":16000,"at":0"#,
            #"{"s":0,"t":"begin","v":1,"id":"rec_01J","mode":"meeting","device":"","engine":"x","rate":16000,"at":0"#,
        ] {
            XCTAssertNil(ManifestReplay.replay(reline(header)).state.header, header)
        }
        // A line past the cap with no newline is a torn tail and is never held as a line.
        let long = [UInt8](repeating: 0x41, count: 100_000)
        XCTAssertEqual(ManifestReplay.replay(begin + long).tornTailBytes, long.count)
        XCTAssertEqual(ManifestReplay.replay(begin + long + [0x0A]).damage, [.unreadable(line: 1)])
        XCTAssertEqual(SampleClock(rate: 48_000).milliseconds(.max), 192_153_584_101_141_162)
        XCTAssertEqual(SampleClock(rate: 1).milliseconds(.max), .max, "saturates rather than traps")
    }

    func testTheWriterRefusesWhatReplayWouldRefuse() {
        var writer = ManifestWriter()
        XCTAssertEqual(writer.append(.encoded(index: 0)).failure, .begin)
        _ = writer.append(exampleEntries[0])
        XCTAssertEqual(writer.append(.piece(index: 1, range: SampleRange(0, 10), kind: .stop, startedAtMs: 0)).failure, .pieceIndex)
        XCTAssertEqual(writer.append(.piece(index: 0, range: SampleRange(5, 10), kind: .stop, startedAtMs: 0)).failure, .pieceRange)
        XCTAssertEqual(writer.append(.piece(index: 0, range: SampleRange(0, 10), kind: .forced, startedAtMs: 0)).failure, .pieceLength)
        XCTAssertEqual(writer.append(.event(.resume, atMs: 0)).failure, .event(.notInPhase(.listening)))
        XCTAssertEqual(writer.append(.part(index: 0, pieces: 0...0)).failure, .part)
        XCTAssertEqual(writer.nextSequence, 1, "nothing refused was counted")
        _ = writer.append(.event(.pause(.toggle), atMs: 0))
        XCTAssertEqual(writer.append(.piece(index: 0, range: SampleRange(0, 10), kind: .stop, startedAtMs: 0)).failure, .pieceNotListening)
    }

    func testTheNextPieceIndexNeverReusesOne() {
        XCTAssertEqual(ManifestRecovery.nextPieceIndex(seenInLines: [], onDisk: []), 0)
        XCTAssertEqual(ManifestRecovery.nextPieceIndex(seenInLines: [0, 1, 5], onDisk: [2]), 6)
        XCTAssertEqual(ManifestRecovery.nextPieceIndex(seenInLines: [0], onDisk: [0, 1, 2, 7]), 8)
        // A damaged piece line still names its index.
        var damaged = Array(exampleLines[2].utf8)
        damaged[damaged.count - 4] ^= 0x01
        let result = ManifestReplay.replay(Array(exampleLines[0].utf8) + [0x0A] + damaged + [0x0A])
        XCTAssertEqual(result.damage, [.unreadable(line: 1)])
        XCTAssertEqual(result.pieceIndicesSeen, [1])
        // A writer that continues it skips both the damaged line's index and the files.
        var writer = ManifestWriter(continuing: result, piecesOnDisk: [0, 1, 2])!
        XCTAssertEqual(writer.nextPieceIndex, 3)
        XCTAssertEqual(writer.append(.piece(index: 0, range: SampleRange(0, 10), kind: .stop, startedAtMs: 0)).failure, .pieceIndex)
        XCTAssertNotNil(try? writer.append(.piece(index: 3, range: SampleRange(0, 10), kind: .stop, startedAtMs: 0)).get())
        XCTAssertEqual(writer.nextPieceIndex, 4)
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
            var running = ManifestWriter()
            for entry in sim.entries {
                _ = running.append(entry)
                states.append(running.state)
            }
            var starts = [0]
            for line in sim.lines { starts.append(starts.last! + line.count) }
            let (allLines, finalTorn) = ManifestReplay.split(bytes[...])
            XCTAssertEqual(allLines.count, sim.lines.count)
            XCTAssertEqual(finalTorn, 0)
            let verified = allLines.map { ManifestReplay.verify(bytes[$0.range]) }
            for index in 0...sim.lines.count {
                let start = starts[index]
                let (lines, torn) = ManifestReplay.split(bytes[..<start])
                XCTAssertEqual(lines, Array(allLines.prefix(index)))
                XCTAssertEqual(torn, 0)
                let result = ManifestReplay.assemble(lines: lines, verified: Array(verified.prefix(index)), bytes: bytes[..<start], tornTailBytes: 0)
                XCTAssertEqual(result.state, states[index], "line \(index)")
                XCTAssertEqual(result.damage, [])
                guard index < sim.lines.count else { break }
                for offset in start..<starts[index + 1] {
                    let (partial, tail) = ManifestReplay.split(bytes[start..<offset])
                    XCTAssertTrue(partial.isEmpty, "a torn line read as a line at offset \(offset)")
                    XCTAssertEqual(tail, offset - start)
                }
                let offset = rng.int(start...(starts[index + 1] - 1))
                let replayed = ManifestReplay.replay(Array(bytes[..<offset]))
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
            let clean = ManifestReplay.replay(sim.bytes)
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
                check(ManifestReplay.replay(bytes), clean: clean, sim: sim, intact: intact, lastLineMayBeTorn: true)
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
                    let result = ManifestReplay.replay(lines.flatMap { $0 })
                    XCTAssertEqual(result.damage, [])
                    XCTAssertEqual(result.state, ManifestReplay.replay(Array(sim.lines.dropLast()).flatMap { $0 }).state)
                    return
                }
            }
            let result = ManifestReplay.replay(lines.flatMap { $0 })
            XCTAssertFalse(result.damage.isEmpty, "kind \(kind) was not reported")
            if kind != 3 { XCTAssertEqual(result.state, clean.state, "a duplicate or a swap changes nothing") }
            check(result, clean: clean, sim: sim, intact: intact, lastLineMayBeTorn: false)
        }
    }

    private func check(_ result: ManifestReplay.Result, clean: ManifestReplay.Result, sim: ManifestSimulation, intact: Set<Int>,
                       lastLineMayBeTorn: Bool, file: StaticString = #filePath, line: UInt = #line) {
        if result.damage.isEmpty {
            if result.tornTailBytes > 0, lastLineMayBeTorn {
                XCTAssertEqual(result.state, ManifestReplay.replay(Array(sim.lines.dropLast()).flatMap { $0 }).state, file: file, line: line)
            } else {
                XCTAssertEqual(result.state, clean.state, "a different state with no damage reported", file: file, line: line)
            }
        }
        for (index, entry) in sim.entries.enumerated() where intact.contains(index) {
            guard case .piece(let n, let range, _, _) = entry else { continue }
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
                case 0: body = #"{"s":\#(sequence),"t":"piece","n":\#(n()),"from":\#(n()),"to":\#(n()),"cut":"\#(rng.pick(["stop", "forced", "silence"]))","at":\#(n())"#
                case 1: body = #"{"s":\#(n()),"t":"encoded","n":\#(n())"#
                case 2: body = #"{"s":\#(sequence),"t":"part","n":\#(n()),"first":\#(n()),"last":\#(n())"#
                case 3: body = #"{"s":\#(sequence),"t":"event","e":"capture_failed","flushed":\#(n()),"at":\#(n())"#
                default: body = #"{"s":\#(sequence),"t":"ingested","n":\#(n()),"file":"f"#
                }
                lines.append(reline(body))
            }
            let state = ManifestReplay.replay(lines.flatMap { $0 }).state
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
                let decoded = ManifestLine.decode(line.dropLast())
                XCTAssertEqual(decoded?.sequence, sequence)
                XCTAssertEqual(decoded?.entry, entry)
            }
        }
    }

    /// A body (without its checksum) as a whole line with a valid checksum.
    private func reline(_ body: String) -> [UInt8] {
        let bytes = Array(body.utf8)
        return bytes + Array(",\"c\":\"\(CRC32.hex(CRC32.checksum(bytes[...])))\"}\n".utf8)
    }
}

extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
