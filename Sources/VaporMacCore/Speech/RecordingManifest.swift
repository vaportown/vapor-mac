// A recording's manifest: an append-only list of what happened, one JSON object per line,
// written to the recording's working folder and synced at every cut, pause, resume, and
// change of state. Replay reads the bytes back into a state. Appending can be torn by a crash
// or power loss, so replay trusts a line only when its newline was written and it decodes to
// exactly the bytes it came from, and it stops at the first line it cannot trust. What it
// loses is at most the line being written: the piece that was still open.
//
// This file works on bytes only; reading and writing the file belong to the capture code.

/// The mode of a recording.
public enum RecordingMode: String, Sendable, Equatable, CaseIterable {
    case prompt
    case meeting
}

/// The first line of a manifest: what the recording is.
public struct ManifestHeader: Sendable, Equatable {
    /// `rec_` and a sortable id.
    public var id: String
    public var mode: RecordingMode
    /// The id of the device that captured it. Recovery is offered only on this device.
    public var device: String
    /// The recogniser family and revision, such as `parakeet@95eaa59`.
    public var engine: String
    public var rate: Int64
    /// Wall-clock milliseconds since 1970 when capture began.
    public var startedAtMs: Int64

    public init(id: String, mode: RecordingMode, device: String, engine: String, rate: Int64, startedAtMs: Int64) {
        self.id = id
        self.mode = mode
        self.device = device
        self.engine = engine
        self.rate = rate
        self.startedAtMs = startedAtMs
    }
}

/// One line of a manifest.
public enum ManifestEntry: Sendable, Equatable {
    case begin(ManifestHeader)
    /// Piece `index` closed at a cut, holding samples `range`; `startedAtMs` is the wall clock
    /// when it began.
    case piece(index: Int, range: SampleRange, kind: CutKind, startedAtMs: Int64)
    /// A change of state, at a wall-clock time. Pieces close through `piece`, never here.
    case event(RecordingEvent, atMs: Int64)
    /// Piece `index` was encoded into its closed, kept form.
    case encoded(index: Int)
    /// Encoded pieces `pieces` were joined into part `index`.
    case part(index: Int, pieces: ClosedRange<Int>)
    /// Part `index` was handed to the store, which returned `file`.
    case ingested(index: Int, file: String)
}

/// What a manifest says, rebuilt from its bytes.
public struct ManifestState: Sendable, Equatable {
    public struct Piece: Sendable, Equatable {
        public var range: SampleRange
        public var kind: CutKind
        public var startedAtMs: Int64
        public var encoded = false
    }

    public private(set) var header: ManifestHeader?
    public private(set) var recording = RecordingState()
    public private(set) var timeline = RecordingTimeline()
    public private(set) var pieces: [Piece] = []
    /// Parts as ranges of piece indices, in order.
    public private(set) var parts: [ClosedRange<Int>] = []
    /// The store's file id for each ingested part.
    public private(set) var ingested: [Int: String] = [:]
    /// Wall-clock milliseconds of each pause and resume, in order.
    public private(set) var pauseTimesMs: [Int64] = []
    public private(set) var resumeTimesMs: [Int64] = []

    public init() {}

    /// Pieces encoded but not yet in a part: the open group, joined at recovery.
    public var openGroup: Range<Int> {
        let first = (parts.last?.upperBound ?? -1) + 1
        var end = first
        while end < pieces.count, pieces[end].encoded { end += 1 }
        return first..<end
    }

    /// The index of the piece being written when the manifest stopped: its audio file may
    /// hold up to its last flushed second.
    public var openPieceIndex: Int { pieces.count }

    /// Applies one entry, or returns false and changes nothing when it does not follow. Every
    /// check comes before the first change, so a refused entry leaves no trace.
    mutating func apply(_ entry: ManifestEntry) -> Bool {
        if case .begin(let header) = entry {
            guard self.header == nil, header.rate > 0 else { return false }
            self.header = header
            timeline = RecordingTimeline(clock: SampleClock(rate: header.rate))
            return true
        }
        guard header != nil else { return false }
        switch entry {
        case .begin:
            return false
        case .piece(let index, let range, let kind, let startedAtMs):
            guard index == pieces.count, range.from == timeline.endSample,
                  recording.apply(.pieceClosed(samples: range.length)) == nil
            else { return false }
            _ = timeline.append(.init(range: range, startedAtMs: startedAtMs))
            pieces.append(Piece(range: range, kind: kind, startedAtMs: startedAtMs))
        case .event(let event, let atMs):
            if case .pieceClosed = event { return false }
            guard recording.apply(event) == nil else { return false }
            switch event {
            case .pause:
                timeline.pause()
                pauseTimesMs.append(atMs)
            case .resume:
                resumeTimesMs.append(atMs)
            default:
                break
            }
        case .encoded(let index):
            guard pieces.indices.contains(index), !pieces[index].encoded else { return false }
            pieces[index].encoded = true
        case .part(let index, let range):
            let group = openGroup
            guard index == parts.count, range.lowerBound == group.lowerBound, range.upperBound < group.upperBound,
                  range.count <= PartGrouping.piecesPerPart
            else { return false }
            parts.append(range)
        case .ingested(let index, let file):
            guard parts.indices.contains(index), ingested[index] == nil, !file.isEmpty else { return false }
            ingested[index] = file
        }
        return true
    }
}

/// Replays a manifest's bytes.
public enum ManifestReplay {
    public struct Result: Sendable, Equatable {
        public var state: ManifestState
        /// Bytes of whole, trusted lines. A writer that continues the manifest first cuts the
        /// file to this length.
        public var trustedBytes: Int
        /// Bytes after them that were not trusted: a torn line, or what follows a bad one.
        public var ignoredBytes: Int
    }

    public static func replay<Bytes: Collection<UInt8>>(_ bytes: Bytes) -> Result {
        var reader = ManifestReader()
        reader.read(bytes)
        return reader.result
    }
}

/// Reads a manifest as its bytes arrive. Reading a file in one call or in pieces gives the
/// same result; `ManifestReplay.replay` is one call.
public struct ManifestReader: Sendable, Equatable {
    public private(set) var state = ManifestState()
    public private(set) var trustedBytes = 0
    /// Bytes of the line not yet ended.
    private var line: [UInt8] = []
    private var totalBytes = 0
    /// Set at the first line that cannot be trusted: nothing after it is read.
    private var stopped = false

    public init() {}

    public var result: ManifestReplay.Result {
        ManifestReplay.Result(state: state, trustedBytes: trustedBytes, ignoredBytes: totalBytes - trustedBytes)
    }

    public mutating func read<Bytes: Collection<UInt8>>(_ bytes: Bytes) {
        totalBytes += bytes.count
        guard !stopped else { return }
        for byte in bytes {
            guard byte == 0x0A else {
                line.append(byte)
                continue
            }
            guard let entry = ManifestLine.decode(line[...]), state.apply(entry) else {
                stopped = true
                line = []
                return
            }
            trustedBytes += line.count + 1
            line.removeAll(keepingCapacity: true)
        }
    }
}

/// The line encoding: one flat JSON object per line, keys in a fixed order per kind, so the
/// same entry is always the same bytes and the person can read and grep it.
public enum ManifestLine {
    /// The bytes of `entry`, ending in a newline.
    public static func encode(_ entry: ManifestEntry) -> [UInt8] {
        var fields: [(String, Value)] = []
        switch entry {
        case .begin(let h):
            fields = [("t", .text("begin")), ("id", .text(h.id)), ("mode", .text(h.mode.rawValue)),
                      ("device", .text(h.device)), ("engine", .text(h.engine)), ("rate", .number(h.rate)),
                      ("at", .number(h.startedAtMs))]
        case .piece(let index, let range, let kind, let at):
            fields = [("t", .text("piece")), ("n", .number(Int64(index))), ("from", .number(range.from)),
                      ("to", .number(range.to)), ("cut", .text(kind.rawValue)), ("at", .number(at))]
        case .event(let event, let at):
            fields = [("t", .text("event")), ("e", .text(name(of: event)))]
            switch event {
            case .pause(let reason): fields.append(("reason", .text(reason.rawValue)))
            case .processed(let steps): fields.append(("failed", .text(steps.joined(separator: ","))))
            case .discard(let confirmed): fields.append(("confirmed", .number(confirmed ? 1 : 0)))
            case .recover(let same): fields.append(("same_device", .number(same ? 1 : 0)))
            case .pieceClosed(let samples): fields.append(("samples", .number(samples)))
            case .resume, .routeChanged, .finish, .ownerGone, .recovered, .captureFailed: break
            }
            fields.append(("at", .number(at)))
        case .encoded(let index):
            fields = [("t", .text("encoded")), ("n", .number(Int64(index)))]
        case .part(let index, let range):
            fields = [("t", .text("part")), ("n", .number(Int64(index))), ("first", .number(Int64(range.lowerBound))),
                      ("last", .number(Int64(range.upperBound)))]
        case .ingested(let index, let file):
            fields = [("t", .text("ingested")), ("n", .number(Int64(index))), ("file", .text(file))]
        }
        var out: [UInt8] = [0x7B]
        for (offset, (key, value)) in fields.enumerated() {
            if offset > 0 { out.append(0x2C) }
            appendString(key, to: &out)
            out.append(0x3A)
            switch value {
            case .text(let text): appendString(text, to: &out)
            case .number(let number): out.append(contentsOf: Array(String(number).utf8))
            }
        }
        out.append(contentsOf: [0x7D, 0x0A])
        return out
    }

    /// The entry in `line` (without its newline), or nil unless the line is exactly the bytes
    /// `encode` writes for that entry: keys in their order, no spaces, no other escapes, and
    /// numbers without leading zeros. The check is done while reading, in one pass.
    public static func decode(_ line: ArraySlice<UInt8>) -> ManifestEntry? {
        var c = Cursor(bytes: line)
        guard c.literal("{\"t\":"), let kind = c.string() else { return nil }
        let entry: ManifestEntry
        switch kind {
        case "begin":
            guard c.key("id"), let id = c.string(), c.key("mode"), let mode = c.string().flatMap(RecordingMode.init(rawValue:)),
                  c.key("device"), let device = c.string(), c.key("engine"), let engine = c.string(),
                  c.key("rate"), let rate = c.number(), c.key("at"), let at = c.number()
            else { return nil }
            entry = .begin(ManifestHeader(id: id, mode: mode, device: device, engine: engine, rate: rate, startedAtMs: at))
        case "piece":
            guard c.key("n"), let n = c.index(), c.key("from"), let from = c.number(), c.key("to"), let to = c.number(),
                  0 <= from, from <= to, c.key("cut"), let cut = c.string().flatMap(CutKind.init(rawValue:)),
                  c.key("at"), let at = c.number()
            else { return nil }
            entry = .piece(index: n, range: SampleRange(from, to), kind: cut, startedAtMs: at)
        case "event":
            guard c.key("e"), let name = c.string(), let event = event(named: name, &c), c.key("at"), let at = c.number() else { return nil }
            entry = .event(event, atMs: at)
        case "encoded":
            guard c.key("n"), let n = c.index() else { return nil }
            entry = .encoded(index: n)
        case "part":
            guard c.key("n"), let n = c.index(), c.key("first"), let first = c.index(), c.key("last"), let last = c.index(),
                  first <= last
            else { return nil }
            entry = .part(index: n, pieces: first...last)
        case "ingested":
            guard c.key("n"), let n = c.index(), c.key("file"), let file = c.string() else { return nil }
            entry = .ingested(index: n, file: file)
        default:
            return nil
        }
        return c.literal("}") && c.atEnd ? entry : nil
    }

    enum Value: Equatable {
        case text(String)
        case number(Int64)
    }

    private static func name(of event: RecordingEvent) -> String {
        switch event {
        case .pieceClosed: return "piece_closed"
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

    private static func event(named name: String, _ c: inout Cursor) -> RecordingEvent? {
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
            return .processed(failedSteps: failed.isEmpty ? [] : failed.split(separator: ",", omittingEmptySubsequences: false).map(String.init))
        case "discard":
            return flag("confirmed").map { .discard(confirmed: $0) }
        case "recover":
            return flag("same_device").map { .recover(sameDevice: $0) }
        case "piece_closed":
            guard c.key("samples"), let samples = c.number() else { return nil }
            return .pieceClosed(samples: samples)
        case "resume": return .resume
        case "route_changed": return .routeChanged
        case "finish": return .finish
        case "owner_gone": return .ownerGone
        case "recovered": return .recovered
        case "capture_failed": return .captureFailed
        default: return nil
        }
    }

    // MARK: Bytes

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
                    } else if escaped == 0x75, literal("00"), let high = hex(), let low = hex(), high < 2 {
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
        private mutating func hex() -> UInt8? {
            guard i < bytes.endIndex else { return nil }
            let byte = bytes[i]
            i += 1
            switch byte {
            case 0x30...0x39: return byte - 0x30
            case 0x61...0x66: return byte - 0x61 + 10
            default: return nil
            }
        }

        /// A decimal integer with no leading zero and no `-0`.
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

        /// A number that fits an index.
        mutating func index() -> Int? {
            guard let value = number(), value >= 0, value <= Int64(Int32.max) else { return nil }
            return Int(value)
        }
    }
}
