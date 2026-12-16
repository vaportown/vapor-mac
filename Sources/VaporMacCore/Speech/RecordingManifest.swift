// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
#endif

// A recording's manifest, `manifest.jsonl` in its working folder: an append-only list of
// what happened, one JSON object per line, synced at every cut, pause, resume, and change of
// state. This file works on bytes only; reading and writing the file belong to the capture
// code.
//
// The line format, version 1:
//
//     {"s":<sequence>,"t":"<kind>",<fields in a fixed order>,"c":"<crc32>"}\n
//
// The first line (`"s":0`) is `begin` and carries the format version. Format 1 (`"v":1`)
// was written before audio was sealed: its chunks are plain. Format 2 (`"v":2`) names the
// recording key by a `key` line at sequence 1, `{"s":1,"t":"key","kid":"<dek_id>",…}`,
// whose chunks are sealed files under that key, and adds the cut kind `open`. A `gap`
// event says audio was lost while listening; the piece after it starts that many samples
// after the piece before, so sample positions keep matching time. Format 2 also has three
// lines that change no state: `app_gone` (the app went without a goodbye: its cause, the
// host, the sample position, and the service's build), `app_back` (an app returned: the
// position, its build, and how long it was gone), and `input` (the input device's UID, or
// its hash, never its name); and the pause reasons `vaporQuit`, `vaporQuitUnexpectedly`,
// `serviceStopped`, and `sessionSwitched`. `appClosed` is still read and no longer written. A reader refuses an
// event name or reason it does not know as a damaged line, so anything added after a
// release that can turn capture on needs a new format version. The
// sequence number counts lines from 0 with no gaps. The checksum is CRC-32 (the IEEE
// polynomial of zip and PNG), in lower-case hex, of the recording's id and a newline
// followed by the line's bytes before `,"c":"`. The id comes from the recording's folder,
// so a line copied from another recording does not verify. CRC-32 detects every single-bit
// error and every burst of up to 32 bits, which is what a torn sector or a flipped bit
// produces, and it needs no library on Linux. It is not a defence against someone who edits
// the file on purpose; the file is plain so a person can read it.
//
// Replay keeps every line that verifies, applies them in sequence order, and reports each
// thing that is wrong: a line that does not verify, a duplicate, a gap, a line out of
// order, a line the recording's rules refuse, and bytes outside any line (a byte order
// mark, a carriage return before the newline). Nothing that verifies is dropped because of
// a line before it. A writer may cut only a torn tail, the bytes after the last newline,
// and never reuses a piece index any line or audio file already uses.

/// The manifest format and its bounds.
public enum ManifestFormat {
    /// The format this code writes: sealed audio, with a `key` line. A file with a higher
    /// version is read-only here.
    public static let version: Int64 = 2
    /// The format written before audio was sealed, still read and converted.
    public static let plainVersion: Int64 = 1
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
    /// Files named in `ingested` lines are at most this many bytes.
    public static let maxFileBytes = 128
    /// Device and engine names are at most this many bytes.
    public static let maxNameBytes = 64
    /// The most audio a `capture_failed` line may say was flushed: one longest piece at the
    /// highest rate.
    public static let maxFlushedSamples: Int64 = 30 * 48_000

    /// The longest piece at `rate`, saturating rather than trapping for any input.
    public static func maxPieceSamples(rate: Int64) -> Int64 {
        let (samples, overflow) = maxPieceSeconds.multipliedReportingOverflow(by: max(0, rate))
        return overflow ? .max : samples
    }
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
    public var maxPieceSamples: Int64 { ManifestFormat.maxPieceSamples(rate: rate) }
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
    /// Audio lost while listening: `droppedSamples` of time between the piece before and the
    /// piece after, which starts that many samples later.
    case gap(droppedSamples: Int64)
    /// The app went away without saying goodbye while the recording was open: how it went,
    /// which process held the recording, the sample position then, and that process's build.
    /// It changes no state; the pause after it, if any, does.
    case appGone(cause: AppGoneCause, host: RecordingHost, sample: Int64, serviceBuild: String)
    /// An app came back to a recording its predecessor left: the sample position, its build,
    /// and how long the recording was without an app. It changes no state.
    case appBack(sample: Int64, appBuild: String, goneMs: Int64)
    /// The input device a listening run records from, as `ManifestInput` writes it. It changes
    /// no state.
    case input(uid: String)

    /// The reducer's event, or nil for a line that changes no state.
    public var recordingEvent: RecordingEvent? {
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
        case .gap(let dropped): return .gap(droppedSamples: dropped)
        case .appGone, .appBack, .input: return nil
        }
    }
}

/// How the app's connection to the process holding a recording ended.
public enum AppGoneCause: String, Sendable, Equatable, CaseIterable {
    /// The connection was invalidated: the app exited, crashed, or was killed.
    case invalidated
    /// The holding process got `SIGTERM`.
    case terminated
    /// The system said the holding process is about to be ended.
    case terminationImminent = "termination_imminent"
}

/// How the app left the process holding its recording.
public enum AppDeparture: Sendable, Equatable {
    /// It said goodbye first: a quit.
    case quit
    /// It went without one.
    case lost(cause: AppGoneCause, host: RecordingHost, serviceBuild: String)

    /// The pause a listening recording gets: `vaporQuit` after a goodbye, `serviceStopped` when
    /// the system stopped the service first (it says nothing of the app), and
    /// `vaporQuitUnexpectedly` when the app's connection went.
    public var pauseReason: RecordingPauseReason {
        switch self {
        case .quit: return .vaporQuit
        case .lost(.terminated, _, _), .lost(.terminationImminent, _, _): return .serviceStopped
        case .lost(.invalidated, _, _): return .vaporQuitUnexpectedly
        }
    }
}

/// Which process held a recording.
public enum RecordingHost: String, Sendable, Equatable, CaseIterable {
    /// The XPC service in the app's bundle.
    case xpc
    /// A login-item agent. No build writes this yet.
    case agent
}

/// The input device's id as the manifest holds it. Never its name.
public enum ManifestInput {
    /// The most bytes of a device UID kept as it is.
    public static let maxUIDBytes = 128
    static let hashPrefix = "sha256:"

    /// Whether `uid` may be kept as it is: 1 to 128 bytes of printable ASCII other than `"`
    /// and `\`.
    public static func isPlain(_ uid: String) -> Bool {
        (1...maxUIDBytes).contains(uid.utf8.count) && uid.utf8.allSatisfy { (0x20...0x7E).contains($0) && $0 != 0x22 && $0 != 0x5C }
    }

    /// Whether `value` is what an `input` line may hold: a plain UID, or `sha256:` and 32
    /// lower-case hex digits. The hashed form is itself plain, so the one check covers both.
    public static func isValid(_ value: String) -> Bool { isPlain(value) }

    /// What an `input` line holds for device UID `uid`: the UID itself when it is plain, else
    /// its hash. Nil where no hash is available (Linux, which records nothing).
    public static func value(forUID uid: String) -> String? {
        if isPlain(uid) { return uid }
        #if canImport(CryptoKit)
        return hashed(digestPrefix: SHA256.hash(data: Array(uid.utf8)))
        #else
        return nil
        #endif
    }

    /// `sha256:` and 32 lower-case hex digits: how a UID that is not plain is written, given
    /// the first 16 bytes of its SHA-256.
    public static func hashed(digestPrefix bytes: some Sequence<UInt8>) -> String {
        let digits = Array("0123456789abcdef")
        return hashPrefix + String(bytes.prefix(16).flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 0xF)]] })
    }
}

/// One line of a manifest.
public enum ManifestEntry: Sendable, Equatable {
    case begin(ManifestHeader)
    /// Piece `index` closed at a cut, holding samples `range` at `rate` samples a second;
    /// `startedAtMs` is the wall clock when it began. Each piece line carries the rate, so a
    /// manifest whose begin line is lost still knows it.
    case piece(index: Int, range: SampleRange, kind: CutKind, rate: Int64, startedAtMs: Int64)
    /// A change of state, at a wall-clock time.
    case event(ManifestEvent, atMs: Int64)
    /// Piece `index` was encoded into its closed, kept form.
    case encoded(index: Int)
    /// Encoded pieces `pieces` were joined into part `index`.
    case part(index: Int, pieces: ClosedRange<Int>)
    /// Part `index` was handed to the store, which returned `file`.
    case ingested(index: Int, file: String)
    /// Format 2's line at sequence 1: the id of the recording key every sealed file of the
    /// recording is sealed under. The checksum detects a damaged id; the key file's tag and
    /// every sealed file's header bind the key to the recording.
    case key(AudioKeyId)
}

/// Why an entry cannot be appended, or why replay refused a line.
public enum ManifestRefusal: Error, Sendable, Equatable {
    /// The recording's state machine refuses the event.
    case event(RecordingRejection)
    /// A `begin` anywhere but as the first line, or one naming another recording.
    case begin
    /// A piece index already used, or (when writing) not the next one, or past the cap.
    case pieceIndex
    /// A piece that overlaps another, or (when writing) does not start at the end.
    case pieceRange
    /// A piece longer than the maximum, or whose kind does not match its length, or a
    /// `capture_failed` line that says more was flushed than one piece at the recording's rate.
    case pieceLength
    /// A piece closed while the recording was not listening, beyond the audio flushed
    /// before a capture failure.
    case pieceNotListening
    /// A piece whose rate is not the recording's, or a line that needs the rate before any
    /// verified line has given it.
    case rate
    /// An `encoded` line for a piece that is missing or already encoded.
    case encoding
    /// A part that reuses an index, overlaps another part, or (when writing) is not the
    /// next group of encoded pieces.
    case part
    /// An `ingested` line for a missing or already ingested part.
    case ingest
    /// A value outside the format's bounds: the reader would refuse the line.
    case format
    /// A `key` line anywhere but at sequence 1 of a format 2 manifest, a second one, or (when
    /// writing) any other line where format 2 needs its `key` line.
    case key
    /// The cut kind `open` in a format 1 manifest.
    case cutKind
}

/// Something wrong in a manifest's bytes. Lines count from 0 in file order.
public enum ManifestDamage: Sendable, Equatable {
    /// The line is longer than the cap, fails its checksum (which covers the recording's id,
    /// so a line from another recording fails it too), is not in canonical form, or holds a
    /// value out of bounds.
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
    /// No line verifies, and the first line is the begin line of recording `id`: the folder
    /// was renamed or moved. Reported once, in place of a damage entry for every line, and
    /// the file is not written to.
    case otherRecording(id: String)
    /// The line was kept, but it does not follow from the lines before it.
    case inconsistent(line: Int, sequence: Int, ManifestRefusal)
    /// A format 2 manifest with no verified `key` line: its recording key is taken from
    /// `key.seal` and the sealed files' headers.
    case noKeyLine
}

/// The recording a manifest belongs to, named by its folder. Every line's checksum covers
/// this id, so a line copied from another recording's manifest does not verify here.
public struct ManifestIdentity: Sendable, Equatable {
    public let id: String
    let seed: UInt32

    public init(_ id: String) {
        self.id = id
        seed = CRC32.update(CRC32.start, Array(id.utf8)[...] + [0x0A])
    }
}

/// Ranges kept sorted by start, none overlapping, so a new one is placed in logarithmic time.
struct DisjointRanges<Bound: Comparable & Sendable>: Sendable, Equatable {
    private(set) var ranges: [Range<Bound>] = []

    /// Inserts `range`, or returns false when it overlaps one already there.
    mutating func insert(_ range: Range<Bound>) -> Bool {
        guard canInsert(range) else { return false }
        ranges.insert(range, at: position(of: range.lowerBound))
        return true
    }

    func canInsert(_ range: Range<Bound>) -> Bool {
        let at = position(of: range.lowerBound)
        if at > 0, ranges[at - 1].upperBound > range.lowerBound { return false }
        if at < ranges.count, ranges[at].lowerBound < range.upperBound { return false }
        return true
    }

    /// The first index whose range starts at or after `bound`.
    private func position(of bound: Bound) -> Int {
        var low = 0, high = ranges.count
        // Appending in order is the common case.
        if let last = ranges.last, last.lowerBound < bound { return ranges.count }
        while low < high {
            let mid = (low + high) / 2
            if ranges[mid].lowerBound < bound { low = mid + 1 } else { high = mid }
        }
        return low
    }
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
    /// Samples a second: the begin line's, or, when that line is lost, the first verified
    /// piece line's. Nil until one of them is read.
    public private(set) var rate: Int64?
    /// The recording key's id, from the `key` line of a format 2 manifest.
    public private(set) var keyId: AudioKeyId?
    /// The end of the last piece: where the next piece starts.
    public private(set) var endSample: SampleCount = 0
    /// Lines applied so far.
    public private(set) var applied = 0
    private var highestPieceIndex = -1
    private var highestPartIndex = -1
    private var lastPartEnd = -1
    private var pieceRanges = DisjointRanges<SampleCount>()
    private var partRanges = DisjointRanges<Int>()

    public init() {}

    /// Pieces in index order.
    public var orderedPieces: [Piece] { pieces.keys.sorted().map { pieces[$0]! } }

    public var clock: SampleClock { SampleClock(rate: rate ?? SampleClock.capture.rate) }

    /// Whether the recording's audio is sealed: a format 2 begin line, or, with that line
    /// lost, a verified `key` line.
    public var isSealed: Bool { (header?.version ?? 0) >= 2 || keyId != nil }

    /// The pieces and pauses as a timeline in sample time.
    public var timeline: RecordingTimeline {
        var timeline = RecordingTimeline(clock: clock)
        for piece in orderedPieces { _ = timeline.insert(.init(range: piece.range, startedAtMs: piece.startedAtMs)) }
        timeline.setPauses(pauses)
        return timeline
    }

    /// The next piece index for this state alone. The capture code uses
    /// `ManifestWriter.nextPieceIndex`, which also counts damaged lines and audio files.
    public var nextPieceIndex: Int { highestPieceIndex + 1 }

    /// Pieces encoded and in no part, from the first piece after the last part: the open
    /// group, joined into a part at recovery.
    public var openGroup: Range<Int> {
        let first = lastPartEnd + 1
        var end = first
        while let piece = pieces[end], piece.encoded { end += 1 }
        return first..<end
    }

    /// Why `entry` may not be appended to a manifest in this state, or nil when it may. It
    /// checks the format's bounds as the reader does, then the recording's rules; nothing
    /// it accepts can make a reader report damage. `ManifestWriter` calls it before writing.
    public func refusal(appending entry: ManifestEntry) -> ManifestRefusal? {
        refusal(appending: entry, checkingBounds: true)
    }

    /// `ManifestWriter` reads its own line back instead of checking the bounds here.
    func refusal(appending entry: ManifestEntry, checkingBounds: Bool) -> ManifestRefusal? {
        if checkingBounds, !ManifestLine.isWithinBounds(entry) { return .format }
        // Format 2's second line is its key line, and only there.
        let needsKey = (header?.version ?? 0) >= 2 && keyId == nil
        if case .key = entry {
            guard needsKey, applied == 1 else { return .key }
        } else if needsKey, applied >= 1 {
            return .key
        }
        switch entry {
        case .begin:
            return applied == 0 ? nil : .begin
        case .piece(let index, let range, _, _, _):
            guard index >= nextPieceIndex else { return .pieceIndex }
            guard range.from == endSample else { return .pieceRange }
        case .part(let index, let range):
            let group = openGroup
            guard index == highestPartIndex + 1, range.lowerBound == group.lowerBound, range.upperBound < group.upperBound
            else { return .part }
        case .ingested(let index, _):
            guard parts[index] != nil else { return .ingest }
        case .event(.resume, _):
            // Listening again means new pieces, which need the rate.
            if rate == nil { return .rate }
        case .event, .encoded, .key:
            break
        }
        let outcome = outcome(of: entry)
        return outcome.refusal ?? outcome.inconsistency
    }

    /// What applying `entry` would do: refuse it, or keep it and perhaps report that it
    /// does not follow from the lines before it.
    func outcome(of entry: ManifestEntry) -> (refusal: ManifestRefusal?, inconsistency: ManifestRefusal?) {
        switch entry {
        case .begin(let header):
            guard self.header == nil, applied == 0, ManifestFormat.rates.contains(header.rate) else { return (.begin, nil) }
            return (nil, nil)
        case .piece(let index, let range, let kind, let pieceRate, _):
            guard pieces[index] == nil else { return (.pieceIndex, nil) }
            guard ManifestFormat.rates.contains(pieceRate), rate == nil || rate == pieceRate else { return (.rate, nil) }
            let length = range.length
            let maximum = ManifestFormat.maxPieceSamples(rate: pieceRate)
            let fits: Bool
            switch kind {
            case .forced: fits = length == maximum
            case .silence: fits = length >= ManifestFormat.minSilencePieceSeconds * pieceRate && length <= maximum
            case .stop, .open: fits = length > 0 && length <= maximum
            }
            guard fits else { return (.pieceLength, nil) }
            if kind == .open, let header, header.version < 2 { return (.cutKind, nil) }
            guard pieceRanges.canInsert(range.from..<range.to) else { return (.pieceRange, nil) }
            var recording = recording
            if recording.apply(.pieceClosed(samples: length)) != nil { return (nil, .pieceNotListening) }
            return (nil, range.from == endSample ? nil : .pieceRange)
        case .event(let event, _):
            // The open piece holds at most one longest piece at the recording's own rate.
            if case .captureFailed(let flushed) = event, let rate, flushed > ManifestFormat.maxPieceSamples(rate: rate) {
                return (.pieceLength, nil)
            }
            // A gap moves the next piece's start; the position stays within the format's bound.
            if case .gap(let dropped) = event, dropped > ManifestFormat.maxPosition - endSample { return (.pieceRange, nil) }
            var recording = recording
            if let change = event.recordingEvent, let rejection = recording.apply(change) { return (.event(rejection), nil) }
            return (nil, nil)
        case .encoded(let index):
            guard let piece = pieces[index], !piece.encoded else { return (.encoding, nil) }
            return (nil, nil)
        case .part(let index, let range):
            guard parts[index] == nil, range.count <= PartGrouping.piecesPerPart,
                  partRanges.canInsert(range.lowerBound..<(range.upperBound + 1))
            else { return (.part, nil) }
            let complete = range.allSatisfy { pieces[$0]?.encoded == true }
            return (nil, complete ? nil : .part)
        case .ingested(let index, _):
            guard ingested[index] == nil else { return (.ingest, nil) }
            return (nil, parts[index] == nil ? .ingest : nil)
        case .key:
            guard keyId == nil, header.map({ $0.version >= 2 }) ?? true else { return (.key, nil) }
            return (nil, nil)
        }
    }

    /// Applies one entry as replay does. A refused entry changes nothing. A piece whose line
    /// verifies is kept even when it does not follow from the lines before it, which is then
    /// reported as an inconsistency, because its audio is on disk.
    @discardableResult
    mutating func apply(_ entry: ManifestEntry) -> (refusal: ManifestRefusal?, inconsistency: ManifestRefusal?) {
        let result = outcome(of: entry)
        guard result.refusal == nil else { return result }
        applied += 1
        switch entry {
        case .begin(let header):
            self.header = header
            rate = header.rate
            recording.setRate(header.rate)
        case .piece(let index, let range, let kind, let pieceRate, let startedAtMs):
            if rate == nil {
                rate = pieceRate
                recording.setRate(pieceRate)
            }
            pieces[index] = Piece(index: index, range: range, kind: kind, startedAtMs: startedAtMs)
            _ = pieceRanges.insert(range.from..<range.to)
            highestPieceIndex = max(highestPieceIndex, index)
            let wasListening = recording.phase == .listening
            if recording.apply(.pieceClosed(samples: range.length)) != nil { recording.absorb(samples: range.length) }
            // Audio flushed before a capture failure belongs before the pause it caused.
            if !wasListening, pauses.last == range.from, range.from == endSample { pauses[pauses.count - 1] = range.to }
            endSample = max(endSample, range.to)
        case .event(let event, let atMs):
            let from = recording.phase
            if let change = event.recordingEvent { recording.apply(change) }
            switch event {
            case .pause:
                pause(at: atMs)
            case .ownerGone, .captureFailed:
                if from == .listening { pause(at: atMs) }
            case .resume:
                resumeTimesMs.append(atMs)
            case .gap(let dropped):
                endSample += dropped
            default:
                break
            }
        case .encoded(let index):
            pieces[index]?.encoded = true
        case .part(let index, let range):
            parts[index] = range
            _ = partRanges.insert(range.lowerBound..<(range.upperBound + 1))
            highestPartIndex = max(highestPartIndex, index)
            lastPartEnd = max(lastPartEnd, range.upperBound)
        case .ingested(let index, let file):
            ingested[index] = file
        case .key(let id):
            keyId = id
        }
        return result
    }

    private mutating func pause(at atMs: Int64) {
        if pauses.last != endSample { pauses.append(endSample) }
        pauseTimesMs.append(atMs)
    }
}

/// Writes the lines of one recording's manifest, refusing anything replay would refuse or
/// report as damage.
///
/// Writing is two steps, so the writer never gets ahead of the file: `prepare` gives the
/// bytes of a line, the capture code appends and syncs them, and only then calls `commit`.
/// If the write fails, it does not commit; it replays the file again, cuts the torn tail,
/// and continues from that replay.
///
/// The crash path, for the capture code: when a launch scan finds a recording whose owner
/// is gone, it replays the manifest, cuts the torn tail, and, if the open piece's audio file
/// holds samples, writes that piece's line (`closeOpenPiece`) while the recording is still
/// listening, before the `owner_gone` line. After a capture failure, the audio flushed
/// before it may be written the same way after the `capture_failed` line, up to the
/// `flushed` count that line gives, while the recording is interrupted, recovering, or
/// paused. Either way the samples count as speech and the file's index is used, not skipped.
///
/// The capture code supplies the open piece's rate (it is in the audio file's header), so
/// the piece gets its line even when the begin line is lost and no piece line verified; a
/// rate that disagrees with a verified line is refused. It passes the indices of the audio
/// files in the folder that hold at least one sample. An empty file (a power loss in a
/// piece's first second, or a full disk while its header was written) is no piece: it gets
/// no line and hides nothing. Each file above every named index gets one line, lowest first,
/// so audio in a later file is never left without one.
public struct ManifestWriter: Sendable, Equatable {
    /// A line ready to append: its bytes, and the writer it leaves once committed.
    public struct Prepared: Sendable, Equatable {
        public let bytes: [UInt8]
        fileprivate let identity: ManifestIdentity
        fileprivate let writer: UInt64
        fileprivate let base: Int
        fileprivate let entry: ManifestEntry
        fileprivate let nextPieceIndex: Int??
    }

    public let identity: ManifestIdentity
    /// Tells this writer apart from one made by another replay of the same file, so a line
    /// prepared before a failed write and a new replay is never committed after it.
    private let generation: UInt64
    public private(set) var state: ManifestState
    public private(set) var nextSequence: Int
    /// Piece indices any line names, damaged lines included.
    private var indicesInLines: Set<Int>
    /// The only index the next piece may take; nil when the index cap is reached, after
    /// which no piece can be written.
    public private(set) var nextPieceIndex: Int?

    /// A writer for a new manifest in the folder of recording `identity`.
    public init(identity: ManifestIdentity) {
        self.identity = identity
        generation = UInt64.random(in: 0 ... .max)
        state = ManifestState()
        nextSequence = 0
        nextPieceIndex = 0
        indicesInLines = []
    }

    /// A writer that continues a replayed manifest, or nil when the file was written by a
    /// newer format. `piecesOnDisk` are the indices of the audio files in the recording's
    /// folder; the next piece takes an index past them and past every index any line names.
    /// When the begin line is lost, the writer can still end the recording (owner gone,
    /// recover, discard, finish); once a verified piece line has given the rate, it can
    /// write everything else too. The capture code first cuts the file's torn tail,
    /// `result.tornTailBytes`, and nothing else.
    /// A file whose lines all belong to another recording (`result.otherRecording`) is not
    /// continued either.
    public init?(continuing result: ManifestReplay.Result, piecesOnDisk: some Sequence<Int> = [Int]()) {
        guard result.writable else { return nil }
        identity = result.identity
        generation = UInt64.random(in: 0 ... .max)
        state = result.state
        nextSequence = result.nextSequence
        nextPieceIndex = ManifestRecovery.nextPieceIndex(seenInLines: result.pieceIndicesSeen, onDisk: piecesOnDisk)
        indicesInLines = result.pieceIndicesSeen
    }

    /// The line for `entry`, or why it may not be written. Nothing changes until `commit`.
    public func prepare(_ entry: ManifestEntry) -> Result<Prepared, ManifestRefusal> {
        prepare(entry, openPiece: false)
    }

    private func prepare(_ entry: ManifestEntry, openPiece: Bool) -> Result<Prepared, ManifestRefusal> {
        var next: Int?? = .none
        switch entry {
        case .begin(let header):
            guard header.id == identity.id, nextSequence == 0 else { return .failure(.begin) }
        case .piece(let index, _, _, _, _):
            guard nextSequence > 0 else { return .failure(.begin) }
            if openPiece {
                // The open piece's own audio file, which `closeOpenPiece` checked is on disk.
                next = .some(Self.after(max(index, (nextPieceIndex ?? .max) - 1)))
            } else {
                guard let expected = nextPieceIndex, index == expected else { return .failure(.pieceIndex) }
                next = .some(Self.after(index))
            }
        default:
            guard nextSequence > 0 else { return .failure(.begin) }
        }
        // Read back as replay will: a line the reader would not take is never written. This
        // checks every bound before the recording's rules do any arithmetic.
        let bytes = ManifestLine.encode(entry, sequence: nextSequence, identity: identity)
        guard case .entry(nextSequence, entry) = ManifestLine.verify(bytes.dropLast(), identity: identity) else {
            return .failure(.format)
        }
        if let refusal = state.refusal(appending: entry, checkingBounds: false) { return .failure(refusal) }
        return .success(Prepared(bytes: bytes, identity: identity, writer: generation, base: nextSequence, entry: entry,
                                 nextPieceIndex: next))
    }

    /// The index after `index`, or nil past the cap.
    private static func after(_ index: Int) -> Int? {
        index >= ManifestFormat.maxIndex ? nil : index + 1
    }

    /// Records that `prepared`'s bytes are in the file. Refused when it was prepared by
    /// another writer (another recording, or another replay of this file) or from another
    /// state of this one.
    @discardableResult
    public mutating func commit(_ prepared: Prepared) -> Bool {
        guard prepared.identity == identity, prepared.writer == generation, prepared.base == nextSequence else { return false }
        state.apply(prepared.entry)
        nextSequence += 1
        if let next = prepared.nextPieceIndex { nextPieceIndex = next }
        if case .piece(let index, _, _, _, _) = prepared.entry { indicesInLines.insert(index) }
        return true
    }

    /// Prepares and commits in one step, for callers that write to memory.
    public mutating func append(_ entry: ManifestEntry) -> Result<[UInt8], ManifestRefusal> {
        switch prepare(entry) {
        case .success(let prepared):
            commit(prepared)
            return .success(prepared.bytes)
        case .failure(let refusal):
            return .failure(refusal)
        }
    }

    /// The highest index any line names, damaged lines included; -1 when none does.
    public var highestNamedIndex: Int {
        max(indicesInLines.max() ?? -1, state.nextPieceIndex - 1)
    }

    /// The open piece: the lowest of `filesWithAudio` (the indices of the audio files that
    /// hold at least one sample) above every index a line names. Nil when there is none.
    public func openPieceIndex(filesWithAudio: some Sequence<Int>) -> Int? {
        let named = highestNamedIndex
        return filesWithAudio.filter { $0 > named && $0 <= ManifestFormat.maxIndex }.min()
    }

    /// The line for the open piece's audio that reached the disk: `flushedSamples` from the
    /// end of the last piece, at `rate` (the audio file's). The open piece is
    /// `openPieceIndex(filesWithAudio:)`; without such a file there is no line. Once it has
    /// its line it is named, and the next file holding audio, if any, is the open piece.
    /// Refused when `rate` is not the recording's.
    ///
    /// In a format 1 manifest the piece is a `stop`, as before. In format 2 it is `open` (a
    /// sealed chunk with no final segment, named for its verified whole segments) unless
    /// `finished`, when the chunk was sealed to its final segment and the line is a `stop`.
    public func closeOpenPiece(flushedSamples: Int64, rate: Int64, startedAtMs: Int64, filesWithAudio: some Sequence<Int>,
                               finished: Bool = false) -> Result<Prepared, ManifestRefusal> {
        guard let index = openPieceIndex(filesWithAudio: filesWithAudio) else { return .failure(.pieceIndex) }
        if let known = state.rate, known != rate { return .failure(.rate) }
        let (end, overflow) = state.endSample.addingReportingOverflow(flushedSamples)
        guard flushedSamples > 0, !overflow else { return .failure(.pieceLength) }
        let kind: CutKind = state.isSealed && !finished ? .open : .stop
        return prepare(.piece(index: index, range: SampleRange(state.endSample, end), kind: kind, rate: rate, startedAtMs: startedAtMs),
                       openPiece: true)
    }

    /// Counts `index` as used without a line: a sealed chunk whose write failed before any
    /// segment reached the disk keeps its index, and the next piece takes one past it.
    public mutating func skipPast(index: Int) {
        guard let next = nextPieceIndex, index >= next else { return }
        nextPieceIndex = Self.after(index)
    }
}

/// Choosing indices after a crash.
public enum ManifestRecovery {
    /// The next piece index: one past every index seen in any line, verified or not, and in
    /// any audio file on disk, so a new piece never overwrites audio that is there. Nil when
    /// that would pass the index cap: the recording takes no more pieces.
    public static func nextPieceIndex(seenInLines: some Sequence<Int>, onDisk: some Sequence<Int>) -> Int? {
        let highest = max(seenInLines.max() ?? -1, onDisk.max() ?? -1)
        return highest >= ManifestFormat.maxIndex ? nil : highest + 1
    }
}

/// Replays a manifest's bytes.
public enum ManifestReplay {
    public struct Result: Sendable, Equatable {
        public var identity: ManifestIdentity
        public var state: ManifestState
        /// Everything found wrong, in file order where it has a line.
        public var damage: [ManifestDamage]
        /// Bytes after the last newline: a line the crash tore. The only bytes a writer cuts.
        public var tornTailBytes: Int
        /// The file was written by a newer format: its first line is a newer `begin`, or,
        /// with that line lost, some line has a kind this version does not know. Show it as
        /// made by a newer Vapor, and never cut or append to it.
        public var newerFormat: Bool
        /// The sequence number for the next line.
        public var nextSequence: Int
        /// Piece indices named by any line, including lines that did not verify.
        public var pieceIndicesSeen: Set<Int>
        /// The recording whose manifest this is, when no line verifies for this folder's and
        /// the first line is another recording's begin: the folder was renamed or moved.
        public var otherRecording: String?

        /// Whether a writer may continue this file.
        public var writable: Bool { !newerFormat && otherRecording == nil }
    }

    /// A line's place in the file.
    struct Line: Equatable {
        var number: Int
        var range: Range<Int>
        var stray: Bool
    }

    /// Replays the manifest of recording `identity`, in time linear in its size.
    public static func replay(_ bytes: [UInt8], identity: ManifestIdentity) -> Result {
        let (lines, torn) = split(bytes[...])
        return assemble(lines: lines, verified: lines.lazy.map { verify(bytes[$0.range], identity: identity) }, bytes: bytes[...],
                        tornTailBytes: torn, identity: identity)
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
    static func verify(_ line: ArraySlice<UInt8>, identity: ManifestIdentity) -> ManifestLine.Verified {
        ManifestLine.verify(line, identity: identity)
    }

    static func assemble(lines: [Line], verified: some Sequence<ManifestLine.Verified>, bytes: ArraySlice<UInt8>, tornTailBytes: Int,
                         identity: ManifestIdentity) -> Result {
        var damage: [ManifestDamage] = []
        var seen: Set<Int> = []
        var accepted: [(line: Line, sequence: Int, entry: ManifestEntry)] = []
        var newerKinds: [Int] = []
        var firstBegin: ManifestHeader?
        for (line, result) in zip(lines, verified) {
            if line.stray { damage.append(.strayBytes(line: line.number)) }
            switch result {
            case .entry(let sequence, let entry):
                if case .piece(let index, _, _, _, _) = entry { seen.insert(index) }
                if sequence == 0, case .begin(let header) = entry, firstBegin == nil { firstBegin = header }
                accepted.append((line, sequence, entry))
            case .newerKind:
                newerKinds.append(line.number)
            case .damaged(let pieceIndex):
                if let pieceIndex { seen.insert(pieceIndex) }
                damage.append(.unreadable(line: line.number))
            }
        }
        // Only the first line says the format. A newer begin appended later is refused below
        // and changes nothing before it.
        let newer: Bool
        if let firstBegin {
            newer = firstBegin.version > ManifestFormat.version
        } else {
            newer = !newerKinds.isEmpty
        }
        if !newer { damage += newerKinds.map { .unreadable(line: $0) } }
        // File order: a sequence number lower than one before it is out of order.
        var highest = -1
        var inOrder = true
        for item in accepted {
            if item.sequence < highest {
                inOrder = false
                damage.append(.outOfOrder(line: item.line.number, sequence: item.sequence))
            }
            highest = max(highest, item.sequence)
        }
        // Most files arrive in sequence order. When a file needs repair, break
        // ties by line number so the first entry owns a repeated sequence.
        if !inOrder {
            accepted.sort { ($0.sequence, $0.line.number) < ($1.sequence, $1.line.number) }
        }
        var state = ManifestState()
        var previous: (sequence: Int, range: Range<Int>)?
        var expected = 0
        for item in accepted {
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
            // A key line is format 2's line 1 and nowhere else.
            if case .key = item.entry, item.sequence != 1 {
                damage.append(.refused(line: item.line.number, sequence: item.sequence, .key))
                continue
            }
            let outcome = state.apply(item.entry)
            if let refusal = outcome.refusal {
                damage.append(.refused(line: item.line.number, sequence: item.sequence, refusal))
            } else if let inconsistency = outcome.inconsistency {
                damage.append(.inconsistent(line: item.line.number, sequence: item.sequence, inconsistency))
            }
        }
        if let header = state.header, header.version >= 2, header.version <= ManifestFormat.version, state.keyId == nil {
            damage.append(.noKeyLine)
        }
        // Nothing verifies, and the first line is another recording's begin: one fact.
        if accepted.isEmpty, newerKinds.isEmpty, let first = lines.first, let other = ManifestLine.otherRecording(bytes[first.range], identity: identity) {
            return Result(identity: identity, state: state, damage: [.otherRecording(id: other)], tornTailBytes: tornTailBytes,
                          newerFormat: false, nextSequence: 0, pieceIndicesSeen: seen, otherRecording: other)
        }
        // With no line verified, each damaged line still took a sequence number: the next line
        // follows them, and no new first line goes into a file that has one.
        let next = accepted.isEmpty ? lines.count : expected
        return Result(identity: identity, state: state, damage: damage, tornTailBytes: tornTailBytes, newerFormat: newer,
                      nextSequence: next, pieceIndicesSeen: seen)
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

    /// The bytes of `entry` as line `sequence` of recording `identity`'s manifest, ending in
    /// a newline. The bytes need not verify: `ManifestWriter` reads them back before writing.
    public static func encode(_ entry: ManifestEntry, sequence: Int, identity: ManifestIdentity) -> [UInt8] {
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
        case .piece(let index, let range, let kind, let rate, let at):
            appendString("piece", to: &out)
            number("n", Int64(index))
            number("from", range.from)
            number("to", range.to)
            text("cut", kind.rawValue)
            number("rate", rate)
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
            case .gap(let dropped): number("dropped", dropped)
            case .appGone(let cause, let host, let sample, let build):
                text("cause", cause.rawValue)
                text("host", host.rawValue)
                number("sample", sample)
                text("service_build", build)
            case .appBack(let sample, let build, let goneMs):
                number("sample", sample)
                text("app_build", build)
                number("gone_ms", goneMs)
            case .input(let uid): text("uid", uid)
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
        case .key(let id):
            appendString("key", to: &out)
            text("kid", id.hex)
        }
        let checksum = CRC32.finish(CRC32.update(identity.seed, out[...]))
        out.append(contentsOf: Array(",\"c\":\"\(CRC32.hex(checksum))\"}\n".utf8))
        return out
    }

    /// The sequence number and entry of `line` (without its newline), or nil.
    public static func decode(_ line: ArraySlice<UInt8>, identity: ManifestIdentity) -> (sequence: Int, entry: ManifestEntry)? {
        if case .entry(let sequence, let entry) = verify(line, identity: identity) { return (sequence, entry) }
        return nil
    }

    /// Whether every value of `entry` is within the format's bounds: its line reads back as
    /// itself. Any id will do for this; a begin is checked against its own.
    static func isWithinBounds(_ entry: ManifestEntry) -> Bool {
        var id = "rec_0"
        if case .begin(let header) = entry { id = header.id }
        let identity = ManifestIdentity(id)
        let bytes = encode(entry, sequence: 0, identity: identity)
        return verify(bytes.dropLast(), identity: identity) == .entry(sequence: 0, entry)
    }

    static func verify(_ line: ArraySlice<UInt8>, identity: ManifestIdentity) -> Verified {
        let damaged = Verified.damaged(pieceIndex: pieceIndex(in: line))
        // `,"c":"` + 8 hex + `"}`: 16 bytes at the end.
        guard line.count <= ManifestFormat.maxLineBytes, line.count > 16 else { return damaged }
        let body = line[line.startIndex..<(line.endIndex - 16)]
        var tail = Cursor(bytes: line[(line.endIndex - 16)...])
        guard tail.literal(",\"c\":\""), let stored = tail.hex32(), tail.literal("\"}"), tail.atEnd,
              stored == CRC32.finish(CRC32.update(identity.seed, body))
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
                guard c.key("id"), let id = c.string(), id == identity.id else { return damaged }
                return .entry(sequence: Int(sequence), .begin(ManifestHeader(version: version, id: id, mode: .prompt, device: "",
                                                                             engine: "", rate: SampleClock.capture.rate, startedAtMs: 0)))
            }
            guard c.key("id"), let id = c.string(), validId(id), id == identity.id,
                  c.key("mode"), let mode = c.string().flatMap(RecordingMode.init(rawValue:)),
                  c.key("device"), let device = c.string(), validName(device, max: ManifestFormat.maxNameBytes),
                  c.key("engine"), let engine = c.string(), validName(engine, max: ManifestFormat.maxNameBytes),
                  c.key("rate"), let rate = c.number(), ManifestFormat.rates.contains(rate),
                  c.key("at"), let at = c.bounded(wall)
            else { return damaged }
            entry = .begin(ManifestHeader(version: version, id: id, mode: mode, device: device, engine: engine, rate: rate, startedAtMs: at))
        case "piece":
            guard c.key("n"), let n = c.bounded(index), c.key("from"), let from = c.bounded(position),
                  c.key("to"), let to = c.bounded(position), from < to,
                  c.key("cut"), let cut = c.string().flatMap(CutKind.init(rawValue:)),
                  c.key("rate"), let rate = c.number(), ManifestFormat.rates.contains(rate),
                  to - from <= ManifestFormat.maxPieceSamples(rate: rate),
                  c.key("at"), let at = c.bounded(wall)
            else { return damaged }
            entry = .piece(index: Int(n), range: SampleRange(from, to), kind: cut, rate: rate, startedAtMs: at)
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
            guard c.key("n"), let n = c.bounded(index), c.key("file"), let file = c.string(), validName(file, max: ManifestFormat.maxFileBytes) else {
                return damaged
            }
            entry = .ingested(index: Int(n), file: file)
        case "key":
            guard c.key("kid"), let hex = c.string(), let id = AudioKeyId(hex: hex) else { return damaged }
            entry = .key(id)
        default:
            return .newerKind
        }
        return c.atEnd ? .entry(sequence: Int(sequence), entry) : damaged
    }

    /// The id of the recording whose begin line `line` is, when that is not `identity`'s: the
    /// line verifies with the id it names.
    static func otherRecording(_ line: ArraySlice<UInt8>, identity: ManifestIdentity) -> String? {
        guard line.count <= ManifestFormat.maxLineBytes else { return nil }
        var c = Cursor(bytes: line)
        guard c.literal("{\"s\":0,\"t\":\"begin\""), c.key("v"), c.number() != nil, c.key("id"), let id = c.string(),
              validId(id), id != identity.id
        else { return nil }
        if case .entry(0, .begin) = verify(line, identity: ManifestIdentity(id)) { return id }
        return nil
    }

    /// `rec_` and 1 to 40 letters or digits.
    static func validId(_ id: String) -> Bool {
        let rest = id.utf8.dropFirst(4)
        return id.hasPrefix("rec_") && (1...40).contains(rest.count) && rest.allSatisfy {
            (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0)
        }
    }

    /// A build as a manifest holds it: 1 to 32 characters, digits and dots.
    static func validBuild(_ build: String) -> Bool {
        (1...32).contains(build.utf8.count) && build.utf8.allSatisfy { (0x30...0x39).contains($0) || $0 == 0x2E }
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
        case .gap: return "gap"
        case .appGone: return "app_gone"
        case .appBack: return "app_back"
        case .input: return "input"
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
            guard c.key("flushed"), let flushed = c.bounded(0...ManifestFormat.maxFlushedSamples) else { return nil }
            return .captureFailed(flushedSamples: flushed)
        case "gap":
            guard c.key("dropped"), let dropped = c.bounded(1...ManifestFormat.maxPosition) else { return nil }
            return .gap(droppedSamples: dropped)
        case "app_gone":
            guard c.key("cause"), let cause = c.string().flatMap(AppGoneCause.init(rawValue:)),
                  c.key("host"), let host = c.string().flatMap(RecordingHost.init(rawValue:)),
                  c.key("sample"), let sample = c.bounded(0...ManifestFormat.maxPosition),
                  c.key("service_build"), let build = c.string(), validBuild(build)
            else { return nil }
            return .appGone(cause: cause, host: host, sample: sample, serviceBuild: build)
        case "app_back":
            guard c.key("sample"), let sample = c.bounded(0...ManifestFormat.maxPosition),
                  c.key("app_build"), let build = c.string(), validBuild(build),
                  c.key("gone_ms"), let goneMs = c.bounded(0...ManifestFormat.maxWallMs)
            else { return nil }
            return .appBack(sample: sample, appBuild: build, goneMs: goneMs)
        case "input":
            guard c.key("uid"), let uid = c.string(), ManifestInput.isValid(uid) else { return nil }
            return .input(uid: uid)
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

    /// The register before any byte.
    static let start: UInt32 = 0xFFFF_FFFF

    /// The register after `bytes`, continuing from `crc`.
    static func update(_ crc: UInt32, _ bytes: ArraySlice<UInt8>) -> UInt32 {
        var crc = crc
        // Recovery verifies whole recordings, often as slices after a CAF header.
        // Keep the table local and use the slice indices to avoid per-byte iterator work.
        let lookup = table
        var i = bytes.startIndex
        while i < bytes.endIndex {
            crc = lookup[Int((crc ^ UInt32(bytes[i])) & 0xFF)] ^ (crc >> 8)
            i += 1
        }
        return crc
    }

    static func finish(_ crc: UInt32) -> UInt32 { crc ^ 0xFFFF_FFFF }

    public static func checksum(_ bytes: ArraySlice<UInt8>) -> UInt32 { finish(update(start, bytes)) }

    static func hex(_ value: UInt32) -> String {
        let digits = Array("0123456789abcdef")
        return String((0..<8).map { digits[Int((value >> (28 - 4 * UInt32($0))) & 0xF)] })
    }
}
