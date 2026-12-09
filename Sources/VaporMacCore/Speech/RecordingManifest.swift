// A recording's manifest, `manifest.jsonl` in its working folder: an append-only list of
// what happened, one JSON object per line, synced at every cut, pause, resume, and change of
// state. This file works on bytes only; reading and writing the file belong to the capture
// code.
//
// The line format, version 1:
//
//     {"s":<sequence>,"t":"<kind>",<fields in a fixed order>,"c":"<crc32>"}\n
//
// The first line (`"s":0`) is `begin` and carries the format version as `"v":1`. The
// sequence number counts lines from 0 with no gaps. The checksum is CRC-32 (the IEEE
// polynomial of zip and PNG) of the line's bytes before `,"c":"`, in lower-case hex: it
// detects every single-bit error and every burst of up to 32 bits, which is what a torn
// sector or a flipped bit produces, and it needs no library on Linux. It is not a defence
// against someone who edits the file on purpose; the file is plain so a person can read it.
//
// Replay keeps every line that verifies, applies them in sequence order, and reports each
// thing that is wrong: a line that does not verify, a duplicate, a gap, a line out of
// order, a line the recording's rules refuse, and bytes outside any line (a byte order
// mark, a carriage return before the newline). Nothing that verifies is dropped because of
// a line before it. A writer may cut only a torn tail, the bytes after the last newline,
// and never reuses a piece index any line or audio file already uses.

/// The manifest format and its bounds.
public enum ManifestFormat {
    /// The format this code writes. A file with a higher version is read-only here.
    public static let version: Int64 = 1
    /// The longest line read. A longer line is reported and skipped, never held whole.
    public static let maxLineBytes = 4096
    /// Sample rates a recording may have.
    public static let rates: Set<Int64> = [8_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000]
    /// The longest piece, in seconds, at any rate.
    public static let maxPieceSeconds: Int64 = 30
    /// The shortest piece cut in a pause, in seconds.
    public static let minSilencePieceSeconds: Int64 = 20
    /// Positions past this many samples (more than 260 days at 48 kHz) are refused, so
    /// converting any accepted position to milliseconds cannot overflow.
    public static let maxPosition: Int64 = 1 << 40
    /// Wall-clock times are milliseconds since 1970 within this bound.
    public static let maxWallMs: Int64 = 1 << 53
    public static let maxIndex = 1_000_000
    public static let maxSequence = 1 << 31
}

/// The mode of a recording.
public enum RecordingMode: String, Sendable, Equatable, CaseIterable {
    case prompt
    case meeting
}

/// The first line of a manifest: what the recording is.
public struct ManifestHeader: Sendable, Equatable {
    /// The format version the file was written in.
    public var version: Int64
    /// `rec_` and a sortable id of letters and digits.
    public var id: String
    public var mode: RecordingMode
    /// The id of the device that captured it. Recovery is offered only on this device.
    public var device: String
    /// The recogniser family and revision, such as `parakeet@95eaa59`.
    public var engine: String
    /// Samples a second, one of `ManifestFormat.rates`.
    public var rate: Int64
    /// Wall-clock milliseconds since 1970 when capture began.
    public var startedAtMs: Int64

    public init(version: Int64 = ManifestFormat.version, id: String, mode: RecordingMode, device: String,
                engine: String, rate: Int64, startedAtMs: Int64) {
        self.version = version
        self.id = id
        self.mode = mode
        self.device = device
        self.engine = engine
        self.rate = rate
        self.startedAtMs = startedAtMs
    }

    /// The longest piece at this header's rate.
    public var maxPieceSamples: Int64 { ManifestFormat.maxPieceSeconds * rate }
}

/// A change of state as a manifest line records it. Pieces close through `piece` lines,
/// so there is no event for that.
public enum ManifestEvent: Sendable, Equatable {
    case pause(RecordingPauseReason)
    case resume
    case routeChanged
    case finish
    case processed(failedSteps: [ProcessingStep])
    case discard(confirmed: Bool)
    case ownerGone
    case recover(sameDevice: Bool)
    case recovered
    case captureFailed(flushedSamples: Int64)

    public var recordingEvent: RecordingEvent {
        switch self {
        case .pause(let reason): return .pause(reason)
        case .resume: return .resume
        case .routeChanged: return .routeChanged
        case .finish: return .finish
        case .processed(let steps): return .processed(failedSteps: steps)
        case .discard(let confirmed): return .discard(confirmed: confirmed)
        case .ownerGone: return .ownerGone
        case .recover(let same): return .recover(sameDevice: same)
        case .recovered: return .recovered
        case .captureFailed(let flushed): return .captureFailed(flushedSamples: flushed)
        }
    }
}

/// One line of a manifest.
public enum ManifestEntry: Sendable, Equatable {
    case begin(ManifestHeader)
    /// Piece `index` closed at a cut, holding samples `range`; `startedAtMs` is the wall clock
    /// when it began.
    case piece(index: Int, range: SampleRange, kind: CutKind, startedAtMs: Int64)
    /// A change of state, at a wall-clock time.
    case event(ManifestEvent, atMs: Int64)
    /// Piece `index` was encoded into its closed, kept form.
    case encoded(index: Int)
    /// Encoded pieces `pieces` were joined into part `index`.
    case part(index: Int, pieces: ClosedRange<Int>)
    /// Part `index` was handed to the store, which returned `file`.
    case ingested(index: Int, file: String)
}

/// Why an entry cannot be appended, or why replay refused a line.
public enum ManifestRefusal: Error, Sendable, Equatable {
    /// The recording's state machine refuses the event.
    case event(RecordingRejection)
    /// A second `begin`, or a line before the first `begin` when writing.
    case begin
    /// A piece index already used, or (when writing) not the next one.
    case pieceIndex
    /// A piece that overlaps another, or (when writing) does not start at the end.
    case pieceRange
    /// A piece longer than the maximum, or whose kind does not match its length.
    case pieceLength
    /// A piece closed while the recording was not listening.
    case pieceNotListening
    /// An `encoded` line for a piece that is missing or already encoded.
    case encoding
    /// A part that reuses an index, overlaps another part, or (when writing) is not the
    /// next group of encoded pieces.
    case part
    /// An `ingested` line for a missing or already ingested part.
    case ingest
}

/// Something wrong in a manifest's bytes. Lines count from 0 in file order.
public enum ManifestDamage: Sendable, Equatable {
    /// The line is longer than the cap, fails its checksum, is not in canonical form, or
    /// holds a value out of bounds.
    case unreadable(line: Int)
    /// Bytes outside any line were skipped: a byte order mark before line 0, or a carriage
    /// return before a line's newline. The line itself verified and was kept.
    case strayBytes(line: Int)
    /// The same line again.
    case duplicate(line: Int, sequence: Int)
    /// A different line with a sequence number already used; the first one is kept.
    case conflict(line: Int, sequence: Int)
    /// A line that comes after a line with a higher sequence number.
    case outOfOrder(line: Int, sequence: Int)
    /// Sequence numbers no verified line carries, below the highest that one does.
    case missing(sequences: ClosedRange<Int>)
    /// The line verified, but the recording's rules refused it.
    case refused(line: Int, sequence: Int, ManifestRefusal)
    /// The line was kept, but it does not follow from the lines before it.
    case inconsistent(line: Int, sequence: Int, ManifestRefusal)
}

/// What a manifest says, rebuilt from its lines.
public struct ManifestState: Sendable, Equatable {
    public struct Piece: Sendable, Equatable {
        public var index: Int
        public var range: SampleRange
        public var kind: CutKind
        public var startedAtMs: Int64
        public var encoded = false
    }

    public private(set) var header: ManifestHeader?
    public private(set) var recording = RecordingState()
    /// Closed pieces by index.
    public private(set) var pieces: [Int: Piece] = [:]
    /// Parts as ranges of piece indices, by part index.
    public private(set) var parts: [Int: ClosedRange<Int>] = [:]
    /// The store's file id for each ingested part.
    public private(set) var ingested: [Int: String] = [:]
    /// Sample positions where the recording paused, in order.
    public private(set) var pauses: [SampleCount] = []
    /// Wall-clock milliseconds of each pause and resume, in order.
    public private(set) var pauseTimesMs: [Int64] = []
    public private(set) var resumeTimesMs: [Int64] = []

    public init() {}

    /// Pieces in index order.
    public var orderedPieces: [Piece] { pieces.keys.sorted().map { pieces[$0]! } }

    /// The end of the last piece: where the next piece starts.
    public var endSample: SampleCount { pieces.values.map(\.range.to).max() ?? 0 }

    public var clock: SampleClock { SampleClock(rate: header?.rate ?? SampleClock.capture.rate) }

    /// The pieces and pauses as a timeline in sample time.
    public var timeline: RecordingTimeline {
        var timeline = RecordingTimeline(clock: clock)
        for piece in orderedPieces { _ = timeline.insert(.init(range: piece.range, startedAtMs: piece.startedAtMs)) }
        timeline.setPauses(pauses)
        return timeline
    }

    /// The next piece index for this state alone. The capture code uses
    /// `ManifestRecovery.nextPieceIndex`, which also counts damaged lines and audio files.
    public var nextPieceIndex: Int { (pieces.keys.max() ?? -1) + 1 }

    /// Pieces encoded and in no part, from the first piece after the last part: the open
    /// group, joined into a part at recovery.
    public var openGroup: Range<Int> {
        let first = (parts.values.map(\.upperBound).max() ?? -1) + 1
        var end = first
        while let piece = pieces[end], piece.encoded { end += 1 }
        return first..<end
    }

    /// Why `entry` may not be appended to a manifest in this state, or nil when it may. The
    /// capture code checks before it writes; `ManifestWriter` does this for it.
    public func refusal(appending entry: ManifestEntry) -> ManifestRefusal? {
        if case .begin = entry { return header == nil && pieces.isEmpty ? nil : .begin }
        guard header != nil else { return .begin }
        switch entry {
        case .piece(let index, let range, _, _):
            guard index >= nextPieceIndex else { return .pieceIndex }
            guard range.from == endSample else { return .pieceRange }
            if recording.phase != .listening { return .pieceNotListening }
        case .part(let index, let range):
            let group = openGroup
            guard index == (parts.keys.max() ?? -1) + 1, range.lowerBound == group.lowerBound,
                  range.upperBound < group.upperBound
            else { return .part }
        case .ingested(let index, _):
            guard parts[index] != nil else { return .ingest }
        default:
            break
        }
        var copy = self
        let outcome = copy.apply(entry)
        return outcome.refusal ?? outcome.inconsistency
    }

    /// Applies one entry as replay does. A refused entry changes nothing. A piece whose line
    /// verifies is kept even when it does not follow from the lines before it, which is then
    /// reported as an inconsistency, because its audio is on disk.
    mutating func apply(_ entry: ManifestEntry) -> (refusal: ManifestRefusal?, inconsistency: ManifestRefusal?) {
        switch entry {
        case .begin(let header):
            guard self.header == nil else { return (.begin, nil) }
            self.header = header
            let rebuilt = RecordingState(rate: header.rate)
            // Lines before the begin cannot exist in sequence order; a missing begin leaves
            // the default rate, which is replaced only while nothing has happened.
            if recording == RecordingState() { recording = rebuilt }
            return (nil, nil)
        case .piece(let index, let range, let kind, let startedAtMs):
            guard pieces[index] == nil else { return (.pieceIndex, nil) }
            guard !pieces.values.contains(where: { $0.range.from < range.to && range.from < $0.range.to }) else {
                return (.pieceRange, nil)
            }
            if let header {
                let length = range.length
                let maximum = header.maxPieceSamples
                let fits: Bool
                switch kind {
                case .forced: fits = length == maximum
                case .silence: fits = length >= ManifestFormat.minSilencePieceSeconds * header.rate && length <= maximum
                case .stop: fits = length <= maximum
                }
                guard fits else { return (.pieceLength, nil) }
            }
            let follows = range.from == endSample
            pieces[index] = Piece(index: index, range: range, kind: kind, startedAtMs: startedAtMs)
            if recording.apply(.pieceClosed(samples: range.length)) != nil {
                recording.absorb(samples: range.length)
                return (nil, .pieceNotListening)
            }
            return (nil, follows ? nil : .pieceRange)
        case .event(let event, let atMs):
            let from = recording.phase
            if let rejection = recording.apply(event.recordingEvent) { return (.event(rejection), nil) }
            switch event {
            case .pause:
                pause(at: atMs)
            case .ownerGone, .captureFailed:
                if from == .listening { pause(at: atMs) }
            case .resume:
                resumeTimesMs.append(atMs)
            default:
                break
            }
            return (nil, nil)
        case .encoded(let index):
            guard var piece = pieces[index], !piece.encoded else { return (.encoding, nil) }
            piece.encoded = true
            pieces[index] = piece
            return (nil, nil)
        case .part(let index, let range):
            guard parts[index] == nil, range.count <= PartGrouping.piecesPerPart,
                  !parts.values.contains(where: { $0.overlaps(range) })
            else { return (.part, nil) }
            parts[index] = range
            let complete = range.allSatisfy { pieces[$0]?.encoded == true }
            return (nil, complete ? nil : .part)
        case .ingested(let index, let file):
            guard ingested[index] == nil else { return (.ingest, nil) }
            ingested[index] = file
            return (nil, parts[index] == nil ? .ingest : nil)
        }
    }

    private mutating func pause(at atMs: Int64) {
        if pauses.last != endSample { pauses.append(endSample) }
        pauseTimesMs.append(atMs)
    }
}

/// Writes lines for a manifest it holds the state of, refusing what replay would refuse.
public struct ManifestWriter: Sendable, Equatable {
    public private(set) var state: ManifestState
    public private(set) var nextSequence: Int
    /// The only index the next piece may take.
    public private(set) var nextPieceIndex: Int

    /// A writer for a new manifest.
    public init() {
        state = ManifestState()
        nextSequence = 0
        nextPieceIndex = 0
    }

    /// A writer that continues a replayed manifest, or nil when the file must not be
    /// written: a newer format, or no verified `begin`. `piecesOnDisk` are the indices of the
    /// audio files in the recording's folder; the next piece takes an index past them and
    /// past every index any line names. The capture code first cuts the file's torn tail,
    /// `result.tornTailBytes`, and nothing else.
    public init?(continuing result: ManifestReplay.Result, piecesOnDisk: some Sequence<Int> = [Int]()) {
        guard result.writable else { return nil }
        state = result.state
        nextSequence = result.nextSequence
        nextPieceIndex = ManifestRecovery.nextPieceIndex(seenInLines: result.pieceIndicesSeen, onDisk: piecesOnDisk)
    }

    /// The bytes to append for `entry`, or the refusal. The state moves only on success.
    public mutating func append(_ entry: ManifestEntry) -> Result<[UInt8], ManifestRefusal> {
        if case .piece(let index, _, _, _) = entry, index != nextPieceIndex { return .failure(.pieceIndex) }
        if let refusal = state.refusal(appending: entry) { return .failure(refusal) }
        _ = state.apply(entry)
        if case .piece(let index, _, _, _) = entry { nextPieceIndex = index + 1 }
        let line = ManifestLine.encode(entry, sequence: nextSequence)
        nextSequence += 1
        return .success(line)
    }
}

/// Choosing indices after a crash.
public enum ManifestRecovery {
    /// The next piece index: one past every index seen in any line, verified or not, and in
    /// any audio file on disk, so a new piece never overwrites audio that is there.
    public static func nextPieceIndex(seenInLines: some Sequence<Int>, onDisk: some Sequence<Int>) -> Int {
        let highest = max(seenInLines.max() ?? -1, onDisk.max() ?? -1)
        return highest >= ManifestFormat.maxIndex ? ManifestFormat.maxIndex : highest + 1
    }
}

/// Replays a manifest's bytes.
public enum ManifestReplay {
    public struct Result: Sendable, Equatable {
        public var state: ManifestState
        /// Everything found wrong, in file order where it has a line.
        public var damage: [ManifestDamage]
        /// Bytes after the last newline: a line the crash tore. The only bytes a writer cuts.
        public var tornTailBytes: Int
        /// The file was written by a newer format: show it as made by a newer Vapor, and never
        /// cut or append to it.
        public var newerFormat: Bool
        /// The sequence number for the next line.
        public var nextSequence: Int
        /// Piece indices named by any line, including lines that did not verify.
        public var pieceIndicesSeen: Set<Int>

        /// Whether a writer may continue this file.
        public var writable: Bool { !newerFormat && state.header != nil }
    }

    /// A line's place in the file.
    struct Line: Equatable {
        var number: Int
        var range: Range<Int>
        var stray: Bool
    }

    public static func replay(_ bytes: [UInt8]) -> Result {
        let (lines, torn) = split(bytes[...])
        return assemble(lines: lines, verified: lines.map { verify(bytes[$0.range]) }, bytes: bytes[...], tornTailBytes: torn)
    }

    /// The lines of `bytes`, each without its newline and without a stray carriage return or
    /// byte order mark, and the length of the torn tail.
    static func split(_ bytes: ArraySlice<UInt8>) -> (lines: [Line], torn: Int) {
        var lines: [Line] = []
        var start = bytes.startIndex
        var stray = false
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            start += 3
            stray = true
        }
        var index = start
        while index < bytes.endIndex {
            if bytes[index] == 0x0A {
                var end = index
                var lineStray = stray
                if end > start, bytes[end - 1] == 0x0D {
                    end -= 1
                    lineStray = true
                }
                lines.append(Line(number: lines.count, range: start..<end, stray: lineStray))
                start = index + 1
                stray = false
            }
            index += 1
        }
        return (lines, bytes.endIndex - start)
    }

    /// One line's sequence number and entry, or the reason it does not verify.
    static func verify(_ line: ArraySlice<UInt8>) -> ManifestLine.Verified {
        ManifestLine.verify(line)
    }

    static func assemble(lines: [Line], verified: [ManifestLine.Verified], bytes: ArraySlice<UInt8>, tornTailBytes: Int) -> Result {
        var damage: [ManifestDamage] = []
        var seen: Set<Int> = []
        var accepted: [(line: Line, sequence: Int, entry: ManifestEntry)] = []
        let newer = verified.contains {
            if case .entry(_, .begin(let header)) = $0 { return header.version > ManifestFormat.version }
            return false
        }
        for (line, result) in zip(lines, verified) {
            if line.stray { damage.append(.strayBytes(line: line.number)) }
            switch result {
            case .entry(let sequence, let entry):
                if case .piece(let index, _, _, _) = entry { seen.insert(index) }
                accepted.append((line, sequence, entry))
            case .newerKind:
                if !newer { damage.append(.unreadable(line: line.number)) }
            case .damaged(let pieceIndex):
                if let pieceIndex { seen.insert(pieceIndex) }
                damage.append(.unreadable(line: line.number))
            }
        }
        // File order: a sequence number lower than one before it is out of order.
        var highest = -1
        for item in accepted {
            if item.sequence < highest { damage.append(.outOfOrder(line: item.line.number, sequence: item.sequence)) }
            highest = max(highest, item.sequence)
        }
        // Sequence order: keep the first line of each number.
        let ordered = accepted.enumerated().sorted { ($0.element.sequence, $0.offset) < ($1.element.sequence, $1.offset) }.map(\.element)
        var state = ManifestState()
        var previous: (sequence: Int, range: Range<Int>)?
        var expected = 0
        for item in ordered {
            if let previous, previous.sequence == item.sequence {
                let same = bytes[previous.range].elementsEqual(bytes[item.line.range])
                damage.append(same ? .duplicate(line: item.line.number, sequence: item.sequence)
                                   : .conflict(line: item.line.number, sequence: item.sequence))
                continue
            }
            if item.sequence > expected { damage.append(.missing(sequences: expected...(item.sequence - 1))) }
            expected = item.sequence + 1
            previous = (item.sequence, item.line.range)
            if item.sequence == 0, state.header == nil {
                if case .begin = item.entry {} else { damage.append(.inconsistent(line: item.line.number, sequence: 0, .begin)) }
            }
            let outcome = state.apply(item.entry)
            if let refusal = outcome.refusal {
                damage.append(.refused(line: item.line.number, sequence: item.sequence, refusal))
            } else if let inconsistency = outcome.inconsistency {
                damage.append(.inconsistent(line: item.line.number, sequence: item.sequence, inconsistency))
            }
        }
        return Result(state: state, damage: damage, tornTailBytes: tornTailBytes, newerFormat: newer,
                      nextSequence: expected, pieceIndicesSeen: seen)
    }
}

/// The line encoding.
public enum ManifestLine {
    /// The outcome of reading one line.
    enum Verified: Equatable {
        case entry(sequence: Int, ManifestEntry)
        /// The checksum holds but the kind is unknown: a line of a newer format.
        case newerKind
        /// The line does not verify; the piece index it names, if it looks like a piece line.
        case damaged(pieceIndex: Int?)
    }

    /// The bytes of `entry` as line `sequence`, ending in a newline.
    public static func encode(_ entry: ManifestEntry, sequence: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(128)
        out.append(contentsOf: Array("{\"s\":\(sequence),\"t\":".utf8))
        func text(_ key: String, _ value: String) {
            out.append(contentsOf: Array(",\"\(key)\":".utf8))
            appendString(value, to: &out)
        }
        func number(_ key: String, _ value: Int64) {
            out.append(contentsOf: Array(",\"\(key)\":\(value)".utf8))
        }
        switch entry {
        case .begin(let h):
            appendString("begin", to: &out)
            number("v", h.version)
            text("id", h.id)
            text("mode", h.mode.rawValue)
            text("device", h.device)
            text("engine", h.engine)
            number("rate", h.rate)
            number("at", h.startedAtMs)
        case .piece(let index, let range, let kind, let at):
            appendString("piece", to: &out)
            number("n", Int64(index))
            number("from", range.from)
            number("to", range.to)
            text("cut", kind.rawValue)
            number("at", at)
        case .event(let event, let at):
            appendString("event", to: &out)
            text("e", name(of: event))
            switch event {
            case .pause(let reason): text("reason", reason.rawValue)
            case .processed(let steps): text("failed", steps.map(\.rawValue).joined(separator: ","))
            case .discard(let confirmed): number("confirmed", confirmed ? 1 : 0)
            case .recover(let same): number("same_device", same ? 1 : 0)
            case .captureFailed(let flushed): number("flushed", flushed)
            case .resume, .routeChanged, .finish, .ownerGone, .recovered: break
            }
            number("at", at)
        case .encoded(let index):
            appendString("encoded", to: &out)
            number("n", Int64(index))
        case .part(let index, let range):
            appendString("part", to: &out)
            number("n", Int64(index))
            number("first", Int64(range.lowerBound))
            number("last", Int64(range.upperBound))
        case .ingested(let index, let file):
            appendString("ingested", to: &out)
            number("n", Int64(index))
            text("file", file)
        }
        let checksum = CRC32.checksum(out[...])
        out.append(contentsOf: Array(",\"c\":\"\(CRC32.hex(checksum))\"}\n".utf8))
        return out
    }

    /// The sequence number and entry of `line` (without its newline), or nil.
    public static func decode(_ line: ArraySlice<UInt8>) -> (sequence: Int, entry: ManifestEntry)? {
        if case .entry(let sequence, let entry) = verify(line) { return (sequence, entry) }
        return nil
    }

    static func verify(_ line: ArraySlice<UInt8>) -> Verified {
        let damaged = Verified.damaged(pieceIndex: pieceIndex(in: line))
        // `,"c":"` + 8 hex + `"}`: 16 bytes at the end.
        guard line.count <= ManifestFormat.maxLineBytes, line.count > 16 else { return damaged }
        let body = line[line.startIndex..<(line.endIndex - 16)]
        var tail = Cursor(bytes: line[(line.endIndex - 16)...])
        guard tail.literal(",\"c\":\""), let stored = tail.hex32(), tail.literal("\"}"), tail.atEnd,
              stored == CRC32.checksum(body)
        else { return damaged }
        var c = Cursor(bytes: body)
        guard c.literal("{\"s\":"), let sequence = c.bounded(0...Int64(ManifestFormat.maxSequence)),
              c.literal(",\"t\":"), let kind = c.string()
        else { return damaged }
        let entry: ManifestEntry
        let index = 0...Int64(ManifestFormat.maxIndex)
        let position = 0...ManifestFormat.maxPosition
        let wall = -ManifestFormat.maxWallMs...ManifestFormat.maxWallMs
        switch kind {
        case "begin":
            guard c.key("v"), let version = c.bounded(1...Int64(Int32.max)) else { return damaged }
            // A newer format may add fields; its begin still names its version and id.
            if version > ManifestFormat.version {
                guard c.key("id"), let id = c.string(), validId(id) else { return damaged }
                return .entry(sequence: Int(sequence), .begin(ManifestHeader(version: version, id: id, mode: .prompt, device: "",
                                                                             engine: "", rate: SampleClock.capture.rate, startedAtMs: 0)))
            }
            guard c.key("id"), let id = c.string(), validId(id),
                  c.key("mode"), let mode = c.string().flatMap(RecordingMode.init(rawValue:)),
                  c.key("device"), let device = c.string(), validName(device),
                  c.key("engine"), let engine = c.string(), validName(engine),
                  c.key("rate"), let rate = c.number(), ManifestFormat.rates.contains(rate),
                  c.key("at"), let at = c.bounded(wall)
            else { return damaged }
            entry = .begin(ManifestHeader(version: version, id: id, mode: mode, device: device, engine: engine, rate: rate, startedAtMs: at))
        case "piece":
            guard c.key("n"), let n = c.bounded(index), c.key("from"), let from = c.bounded(position),
                  c.key("to"), let to = c.bounded(position), from < to,
                  to - from <= ManifestFormat.maxPieceSeconds * (ManifestFormat.rates.max() ?? 48_000),
                  c.key("cut"), let cut = c.string().flatMap(CutKind.init(rawValue:)),
                  c.key("at"), let at = c.bounded(wall)
            else { return damaged }
            entry = .piece(index: Int(n), range: SampleRange(from, to), kind: cut, startedAtMs: at)
        case "event":
            guard c.key("e"), let name = c.string(), let event = event(named: name, &c), c.key("at"), let at = c.bounded(wall) else {
                return damaged
            }
            entry = .event(event, atMs: at)
        case "encoded":
            guard c.key("n"), let n = c.bounded(index) else { return damaged }
            entry = .encoded(index: Int(n))
        case "part":
            guard c.key("n"), let n = c.bounded(index), c.key("first"), let first = c.bounded(index),
                  c.key("last"), let last = c.bounded(index), first <= last
            else { return damaged }
            entry = .part(index: Int(n), pieces: Int(first)...Int(last))
        case "ingested":
            guard c.key("n"), let n = c.bounded(index), c.key("file"), let file = c.string(), validName(file, max: 128) else {
                return damaged
            }
            entry = .ingested(index: Int(n), file: file)
        default:
            return .newerKind
        }
        return c.atEnd ? .entry(sequence: Int(sequence), entry) : damaged
    }

    /// `rec_` and 1 to 40 letters or digits.
    static func validId(_ id: String) -> Bool {
        let rest = id.utf8.dropFirst(4)
        return id.hasPrefix("rec_") && (1...40).contains(rest.count) && rest.allSatisfy {
            (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0)
        }
    }

    /// 1 to `max` bytes, no control characters.
    static func validName(_ name: String, max: Int = 64) -> Bool {
        (1...max).contains(name.utf8.count) && name.utf8.allSatisfy { $0 >= 0x20 && $0 != 0x7F }
    }

    /// The `n` of a line that looks like a piece line, read leniently, so a damaged line
    /// still keeps its index from being reused.
    static func pieceIndex(in line: ArraySlice<UInt8>) -> Int? {
        let marker = Array("\"t\":\"piece\",\"n\":".utf8)
        guard line.count >= marker.count, line.count <= ManifestFormat.maxLineBytes else { return nil }
        var i = line.startIndex
        while i + marker.count <= line.endIndex {
            if line[i..<(i + marker.count)].elementsEqual(marker) {
                var c = Cursor(bytes: line[(i + marker.count)...])
                return c.bounded(0...Int64(ManifestFormat.maxIndex)).map(Int.init)
            }
            i += 1
        }
        return nil
    }

    private static func name(of event: ManifestEvent) -> String {
        switch event {
        case .pause: return "pause"
        case .resume: return "resume"
        case .routeChanged: return "route_changed"
        case .finish: return "finish"
        case .processed: return "processed"
        case .discard: return "discard"
        case .ownerGone: return "owner_gone"
        case .recover: return "recover"
        case .recovered: return "recovered"
        case .captureFailed: return "capture_failed"
        }
    }

    private static func event(named name: String, _ c: inout Cursor) -> ManifestEvent? {
        func flag(_ key: StaticString) -> Bool? {
            guard c.key(key) else { return nil }
            switch c.number() {
            case 0: return false
            case 1: return true
            default: return nil
            }
        }
        switch name {
        case "pause":
            guard c.key("reason"), let reason = c.string().flatMap(RecordingPauseReason.init(rawValue:)) else { return nil }
            return .pause(reason)
        case "processed":
            guard c.key("failed"), let failed = c.string() else { return nil }
            if failed.isEmpty { return .processed(failedSteps: []) }
            let steps = failed.split(separator: ",", omittingEmptySubsequences: false).map { ProcessingStep(rawValue: String($0)) }
            guard steps.allSatisfy({ $0 != nil }) else { return nil }
            return .processed(failedSteps: steps.compactMap { $0 })
        case "discard":
            return flag("confirmed").map { .discard(confirmed: $0) }
        case "recover":
            return flag("same_device").map { .recover(sameDevice: $0) }
        case "capture_failed":
            guard c.key("flushed"), let flushed = c.bounded(0...(ManifestFormat.maxPieceSeconds * 48_000)) else { return nil }
            return .captureFailed(flushedSamples: flushed)
        case "resume": return .resume
        case "route_changed": return .routeChanged
        case "finish": return .finish
        case "owner_gone": return .ownerGone
        case "recovered": return .recovered
        default: return nil
        }
    }

    private static func appendString(_ text: String, to out: inout [UInt8]) {
        out.append(0x22)
        for byte in text.utf8 {
            switch byte {
            case 0x22: out.append(contentsOf: [0x5C, 0x22])
            case 0x5C: out.append(contentsOf: [0x5C, 0x5C])
            case 0x00..<0x20:
                let hex = Array("0123456789abcdef".utf8)
                out.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hex[Int(byte >> 4)], hex[Int(byte & 0xF)]])
            default: out.append(byte)
            }
        }
        out.append(0x22)
    }

    /// Reads one line, accepting only what `encode` writes.
    struct Cursor {
        let bytes: ArraySlice<UInt8>
        var i: Int

        init(bytes: ArraySlice<UInt8>) {
            self.bytes = bytes
            i = bytes.startIndex
        }

        var atEnd: Bool { i == bytes.endIndex }

        mutating func literal(_ text: StaticString) -> Bool {
            let count = text.utf8CodeUnitCount
            guard bytes.endIndex - i >= count else { return false }
            let start = text.utf8Start
            for offset in 0..<count where bytes[i + offset] != start[offset] { return false }
            i += count
            return true
        }

        /// `,"key":`
        mutating func key(_ name: StaticString) -> Bool {
            literal(",\"") && literal(name) && literal("\":")
        }

        mutating func string() -> String? {
            guard literal("\"") else { return nil }
            var out: [UInt8] = []
            while i < bytes.endIndex {
                let byte = bytes[i]
                i += 1
                switch byte {
                case 0x22:
                    let text = String(decoding: out, as: UTF8.self)
                    // Invalid UTF-8 would come back changed; `encode` never writes it.
                    return text.utf8.elementsEqual(out) ? text : nil
                case 0x00..<0x20:
                    return nil
                case 0x5C:
                    guard i < bytes.endIndex else { return nil }
                    let escaped = bytes[i]
                    i += 1
                    if escaped == 0x22 || escaped == 0x5C {
                        out.append(escaped)
                    } else if escaped == 0x75, literal("00"), let high = hexDigit(), let low = hexDigit(), high < 2 {
                        out.append(high << 4 | low)
                    } else {
                        return nil
                    }
                default:
                    out.append(byte)
                }
            }
            return nil
        }

        /// A lower-case hex digit, as `encode` writes them.
        private mutating func hexDigit() -> UInt8? {
            guard i < bytes.endIndex else { return nil }
            let byte = bytes[i]
            i += 1
            switch byte {
            case 0x30...0x39: return byte - 0x30
            case 0x61...0x66: return byte - 0x61 + 10
            default: return nil
            }
        }

        /// Eight lower-case hex digits.
        mutating func hex32() -> UInt32? {
            var value: UInt32 = 0
            for _ in 0..<8 {
                guard let digit = hexDigit() else { return nil }
                value = value << 4 | UInt32(digit)
            }
            return value
        }

        /// A decimal integer with no leading zero and no `-0`, read with checked arithmetic.
        mutating func number() -> Int64? {
            let negative = i < bytes.endIndex && bytes[i] == 0x2D
            if negative { i += 1 }
            let start = i
            var value: Int64 = 0
            while i < bytes.endIndex, (0x30...0x39).contains(bytes[i]) {
                let digit = Int64(bytes[i] - 0x30)
                let (times, overflow1) = value.multipliedReportingOverflow(by: 10)
                let (sum, overflow2) = negative ? times.subtractingReportingOverflow(digit) : times.addingReportingOverflow(digit)
                guard !overflow1, !overflow2 else { return nil }
                value = sum
                i += 1
            }
            let digits = i - start
            guard digits > 0, digits == 1 || bytes[start] != 0x30, !(negative && value == 0) else { return nil }
            return value
        }

        mutating func bounded(_ range: ClosedRange<Int64>) -> Int64? {
            guard let value = number(), range.contains(value) else { return nil }
            return value
        }
    }
}

/// CRC-32 with the IEEE polynomial (reflected, 0xEDB88320), as zip and PNG use it.
public enum CRC32 {
    static let table: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    public static func checksum(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }

    static func hex(_ value: UInt32) -> String {
        let digits = Array("0123456789abcdef")
        return String((0..<8).map { digits[Int((value >> (28 - 4 * UInt32($0))) & 0xF)] })
    }
}
