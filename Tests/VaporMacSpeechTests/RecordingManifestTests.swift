import XCTest
@testable import VaporMacCore

/// Builds a plausible manifest the way the capture code writes one: pieces cut by the rules,
/// pauses that close the open piece first, encoding and parts behind capture, and the states
/// in between. Each entry is checked against replay as it is added.
struct ManifestSimulation {
    static let rate: Int64 = 16_000
    var entries: [ManifestEntry] = []
    var state = ManifestState()
    var wallMs: Int64
    var sample: Int64 = 0

    init(_ rng: inout SeededGenerator) {
        wallMs = rng.int64(1_700_000_000_000...1_900_000_000_000)
        let mode: RecordingMode = rng.chance(0.5) ? .prompt : .meeting
        add(.begin(ManifestHeader(id: "rec_01J\(rng.int(100...999))", mode: mode, device: "dev_\(rng.int(1...9))",
                                  engine: "parakeet@95eaa59", rate: Self.rate, startedAtMs: wallMs)))
    }

    @discardableResult
    mutating func add(_ entry: ManifestEntry, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let accepted = state.apply(entry)
        XCTAssertTrue(accepted, "replay refused \(entry) after \(entries.count) entries", file: file, line: line)
        if accepted { entries.append(entry) }
        return accepted
    }

    mutating func closePiece(_ rng: inout SeededGenerator, kind: CutKind) {
        let length = kind == .forced ? 30 * Self.rate : rng.int64((kind == .silence ? 20 * Self.rate : 1)...(30 * Self.rate))
        add(.piece(index: state.pieces.count, range: SampleRange(sample, sample + length), kind: kind, startedAtMs: wallMs))
        sample += length
        wallMs += length * 1000 / Self.rate
    }

    /// Encodes the oldest piece not yet encoded, and closes and ingests parts as they fill.
    mutating func catchUp(_ rng: inout SeededGenerator) {
        if let next = state.pieces.firstIndex(where: { !$0.encoded }), rng.chance(0.7) { add(.encoded(index: next)) }
        let group = state.openGroup
        let closesAtStop = group.contains { state.pieces[$0].kind == .stop }
        if group.count >= PartGrouping.piecesPerPart || (closesAtStop && rng.chance(0.8)) {
            let full = group.lowerBound + PartGrouping.piecesPerPart - 1
            let end = min(full, group.first { state.pieces[$0].kind == .stop } ?? full)
            add(.part(index: state.parts.count, pieces: group.lowerBound...end))
        }
        if let part = state.parts.indices.first(where: { state.ingested[$0] == nil }), rng.chance(0.6) {
            add(.ingested(index: part, file: "file_\(part)_\(rng.int(0...99))"))
        }
    }

    mutating func event(_ event: RecordingEvent) {
        add(.event(event, atMs: wallMs))
    }

    static func random(_ rng: inout SeededGenerator, steps: ClosedRange<Int>) -> ManifestSimulation {
        var sim = ManifestSimulation(&rng)
        let reasons = RecordingPauseReason.allCases.filter { $0 != .recovered }
        for _ in 0..<rng.int(steps) {
            switch sim.state.recording.phase {
            case .listening:
                switch rng.int(0...9) {
                case 0...4: sim.closePiece(&rng, kind: rng.chance(0.5) ? .silence : .forced)
                case 5, 6:
                    sim.closePiece(&rng, kind: .stop)
                    sim.event(.pause(rng.pick(reasons)))
                case 7: sim.event(.routeChanged)
                case 8:
                    sim.closePiece(&rng, kind: .stop)
                    sim.event(.finish)
                default: sim.event(.ownerGone)
                }
            case .paused:
                sim.wallMs += rng.int64(0...3_600_000)  // a pause takes wall time and no samples
                switch rng.int(0...5) {
                case 0...3: sim.event(.resume)
                case 4: sim.event(.finish)
                default: sim.event(.ownerGone)
                }
            case .processing:
                sim.event(rng.chance(0.8) ? .processed(failedSteps: rng.chance(0.8) ? [] : ["speakers", "fix"]) : .ownerGone)
            case .interrupted:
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
    private let header = ManifestHeader(id: "rec_01JEXAMPLE", mode: .meeting, device: "dev_a", engine: "parakeet@95eaa59",
                                        rate: 16_000, startedAtMs: 1_765_227_851_000)

    // MARK: Worked example

    /// A meeting: 30 s forced, a pause, 20.15 s cut in a pause, interrupted, recovered.
    private var exampleLines: [String] {
        [
            #"{"t":"begin","id":"rec_01JEXAMPLE","mode":"meeting","device":"dev_a","engine":"parakeet@95eaa59","rate":16000,"at":1765227851000}"#,
            #"{"t":"piece","n":0,"from":0,"to":480000,"cut":"forced","at":1765227851000}"#,
            #"{"t":"piece","n":1,"from":480000,"to":560000,"cut":"stop","at":1765227881000}"#,
            #"{"t":"event","e":"pause","reason":"call","at":1765227886000}"#,
            #"{"t":"encoded","n":0}"#,
            #"{"t":"encoded","n":1}"#,
            #"{"t":"part","n":0,"first":0,"last":1}"#,
            #"{"t":"event","e":"resume","at":1765228186000}"#,
            #"{"t":"piece","n":2,"from":560000,"to":882400,"cut":"silence","at":1765228186000}"#,
            #"{"t":"ingested","n":0,"file":"blk_7f3a"}"#,
            #"{"t":"event","e":"owner_gone","at":1765228300000}"#,
        ]
    }

    func testReplaysTheWorkedExample() {
        let bytes = Array(exampleLines.map { $0 + "\n" }.joined().utf8)
        let result = ManifestReplay.replay(bytes)
        XCTAssertEqual(result.ignoredBytes, 0)
        XCTAssertEqual(result.state.header, header)
        XCTAssertEqual(result.state.recording.phase, .interrupted)
        XCTAssertEqual(result.state.recording.interruptedFrom, .listening)
        XCTAssertEqual(result.state.pieces.map(\.range), [SampleRange(0, 480_000), SampleRange(480_000, 560_000), SampleRange(560_000, 882_400)])
        XCTAssertEqual(result.state.parts, [0...1])
        XCTAssertEqual(result.state.ingested, [0: "blk_7f3a"])
        XCTAssertEqual(result.state.openGroup, 2..<2, "piece 2 is not encoded yet")
        XCTAssertEqual(result.state.openPieceIndex, 3)
        XCTAssertEqual(result.state.timeline.elapsedMs, 55_150, "the five-minute pause is not speech time")
        XCTAssertEqual(result.state.timeline.pauses, [560_000])
    }

    func testEncodingIsTheWorkedExampleByteForByte() {
        let entries: [ManifestEntry] = [
            .begin(header),
            .piece(index: 0, range: SampleRange(0, 480_000), kind: .forced, startedAtMs: 1_765_227_851_000),
            .piece(index: 1, range: SampleRange(480_000, 560_000), kind: .stop, startedAtMs: 1_765_227_881_000),
            .event(.pause(.call), atMs: 1_765_227_886_000),
            .encoded(index: 0), .encoded(index: 1), .part(index: 0, pieces: 0...1),
            .event(.resume, atMs: 1_765_228_186_000),
            .piece(index: 2, range: SampleRange(560_000, 882_400), kind: .silence, startedAtMs: 1_765_228_186_000),
            .ingested(index: 0, file: "blk_7f3a"),
            .event(.ownerGone, atMs: 1_765_228_300_000),
        ]
        XCTAssertEqual(entries.map { String(decoding: ManifestLine.encode($0), as: UTF8.self) }, exampleLines.map { $0 + "\n" })
    }

    func testRefusesLinesThatDoNotFollow() {
        func replay(_ lines: [String]) -> ManifestReplay.Result {
            ManifestReplay.replay(Array(lines.map { $0 + "\n" }.joined().utf8))
        }
        let begin = exampleLines[0]
        // A gap in samples, a piece out of order, a resume while listening, a second begin,
        // a part of pieces not encoded, keys out of order, a non-canonical number.
        for bad in [
            #"{"t":"piece","n":0,"from":10,"to":480000,"cut":"forced","at":0}"#,
            #"{"t":"piece","n":1,"from":0,"to":480000,"cut":"forced","at":0}"#,
            #"{"t":"event","e":"resume","at":0}"#,
            begin,
            #"{"t":"part","n":0,"first":0,"last":0}"#,
            #"{"n":0,"t":"encoded"}"#,
            #"{"t":"piece","n":0,"from":0,"to":0480000,"cut":"forced","at":0}"#,
            #"{"t":"event","e":"pause","reason":"nap","at":0}"#,
            "",
        ] {
            let result = replay([begin, bad, exampleLines[1]])
            XCTAssertEqual(result.trustedBytes, begin.utf8.count + 1, bad)
            XCTAssertEqual(result.state.pieces, [], "nothing after an untrusted line is read: \(bad)")
        }
        XCTAssertNil(replay([exampleLines[1]]).state.header, "nothing counts before a begin line")
    }

    func testStringsWithQuotesAndControlCharactersRoundTrip() {
        let entry = ManifestEntry.ingested(index: 0, file: "a\"b\\c\nd\u{1}é")
        let line = ManifestLine.encode(entry)
        XCTAssertEqual(line.filter { $0 == 0x0A }.count, 1, "one newline, at the end")
        XCTAssertEqual(ManifestLine.decode(line.dropLast()), entry)
    }

    // MARK: Properties

    /// A crash can stop the append at any byte. Replaying any prefix gives exactly the state
    /// of the whole lines in it: nothing but the line being written is lost. Each prefix is
    /// read by a reader resumed from the whole lines before it, the same code `replay` runs,
    /// and checked against applying the lines one by one; one prefix per line is also
    /// replayed from the first byte.
    func testReplayAtEveryByteOffset() {
        property("manifest-every-offset") { rng in
            let sim = ManifestSimulation.random(&rng, steps: 4...14)
            let lines = sim.entries.map(ManifestLine.encode)
            let bytes = lines.flatMap { $0 }
            var ends: [Int] = []
            for line in lines { ends.append((ends.last ?? 0) + line.count) }
            var expected = ManifestState()
            var reader = ManifestReader()
            var lineStart = 0
            for (entry, line) in zip(sim.entries, lines) {
                for cut in 0..<line.count {
                    var resumed = reader
                    resumed.read(line[..<cut])
                    let result = resumed.result
                    XCTAssertEqual(result.state, expected, "offset \(lineStart + cut) of \(bytes.count)")
                    XCTAssertEqual(result.trustedBytes, lineStart)
                    XCTAssertEqual(result.ignoredBytes, cut)
                    if result.state != expected { return }
                }
                // One offset per line replayed from the first byte, as recovery reads the file.
                let offset = lineStart + rng.int(0...(line.count - 1))
                let whole = ManifestReplay.replay(bytes[..<offset])
                XCTAssertEqual(whole.state, expected)
                XCTAssertEqual(whole.trustedBytes, ends.last { $0 <= offset } ?? 0)
                XCTAssertEqual(whole.trustedBytes + whole.ignoredBytes, offset)
                XCTAssertTrue(expected.apply(entry))
                reader.read(line)
                XCTAssertEqual(reader.state, expected)
                lineStart += line.count
            }
            XCTAssertEqual(ManifestReplay.replay(bytes), ManifestReplay.Result(state: sim.state, trustedBytes: bytes.count, ignoredBytes: 0))
            XCTAssertEqual(expected, sim.state)
        }
    }

    /// Garbage after the last whole line (zeros from a power loss, a torn line, random bytes
    /// with or without newlines) never changes what the whole lines say, unless it happens
    /// to be a valid line that follows, which replay may then take.
    func testGarbageAfterTheLastLineIsIgnored() {
        property("manifest-garbage-tail") { rng in
            let sim = ManifestSimulation.random(&rng, steps: 4...30)
            let bytes = sim.entries.flatMap(ManifestLine.encode)
            var tail: [UInt8]
            switch rng.int(0...2) {
            case 0: tail = [UInt8](repeating: 0, count: rng.int(1...4096))
            case 1: tail = (0..<rng.int(1...200)).map { _ in UInt8.random(in: 0...255, using: &rng) }
            default:
                let line = ManifestLine.encode(.event(.routeChanged, atMs: 0))
                tail = Array(line[..<rng.int(1...(line.count - 2))]) + [0x0A]
            }
            let result = ManifestReplay.replay(bytes + tail)
            XCTAssertEqual(result.state, sim.state)
            XCTAssertEqual(result.trustedBytes, bytes.count)
        }
    }

    /// Every entry decodes back to itself, and its bytes are its only encoding.
    func testLinesRoundTrip() {
        property("manifest-line-round-trip") { rng in
            let sim = ManifestSimulation.random(&rng, steps: 4...30)
            for entry in sim.entries {
                let line = ManifestLine.encode(entry)
                XCTAssertEqual(line.last, 0x0A)
                XCTAssertEqual(ManifestLine.decode(line.dropLast()), entry)
                XCTAssertFalse(line.dropLast().contains(0x0A))
            }
        }
    }

    /// The open group and parts agree with the grouping rule: what recovery must join is
    /// exactly the encoded pieces after the last part.
    func testPartsMatchTheGroupingRule() {
        property("manifest-parts") { rng in
            let sim = ManifestSimulation.random(&rng, steps: 10...40)
            let state = sim.state
            var covered = 0
            for part in state.parts {
                XCTAssertEqual(part.lowerBound, covered)
                XCTAssertTrue(part.allSatisfy { state.pieces[$0].encoded })
                XCTAssertLessThanOrEqual(part.count, PartGrouping.piecesPerPart)
                covered = part.upperBound + 1
            }
            XCTAssertEqual(state.openGroup.lowerBound, covered)
            XCTAssertTrue(state.openGroup.allSatisfy { state.pieces[$0].encoded })
            XCTAssertTrue(Set(state.ingested.keys).isSubset(of: Set(state.parts.indices)))
        }
    }
}
