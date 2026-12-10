// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// Finding recordings left open by a process that is gone, and the crash path for one.
//
// The scan only reads, and creates nothing: it asks whether an owner holds each folder's
// lock without making the lock file. It never deletes and never resumes; each recording it
// finds is reported for an offer to the person, and a folder it cannot read is reported as
// such without stopping the scan. Recovery is offered only for a recording this device
// captured: one copied from another Mac (Migration Assistant, a restored backup) is reported
// as such, with Discard only, and so is one whose first line is damaged, since then the
// device is unknown.

/// A recording the scan found, and what may be offered for it.
public struct RecoveryOffer: Sendable, Equatable {
    public enum Offer: Sendable, Equatable {
        /// Captured on this device: Recover or Discard.
        case recover
        /// Captured on another device: Discard only.
        case fromAnotherDevice
        /// The first line is damaged, so the device is unknown: Discard only.
        case deviceUnknown
        /// Written by a newer Vapor: shown, never written to.
        case madeByNewerVapor
        /// The folder holds another recording's manifest: it was renamed or moved. Shown,
        /// never written to.
        case movedFolder(otherId: String)
        /// The folder could not be read (no manifest, a lock or chunk that cannot be opened).
        /// Shown, never written to.
        case unreadable(CaptureFileError)
    }

    public var id: String
    public var offer: Offer
    /// The phase its manifest gives; listening, paused, or processing means its owner went
    /// away without saying so. Nil when the folder could not be read.
    public var phase: RecordingPhase?
    /// Samples in closed pieces.
    public var closedSamples: Int64
    /// Samples in chunk files that hold audio and that no line names yet.
    public var openSamples: Int64
    public var rate: Int64?
    public var damage: [ManifestDamage]
    /// Why its manifest says it last paused, when it is paused.
    public var pauseReason: RecordingPauseReason? = nil

    /// What to tell the person about a recording the app's going interrupted, at the speech
    /// time it stopped: "A recording was interrupted at 42:10 when Vapor quit unexpectedly.
    /// Recover it?". Nil for any other recording, or one that cannot be recovered here.
    public var notice: String? {
        guard case .recover = offer, phase == .paused, let rate, rate > 0 else { return nil }
        let at = TranscriptMarkdown.clock(seconds: (closedSamples + openSamples) / rate)
        switch pauseReason {
        case .vaporQuitUnexpectedly?: return "A recording was interrupted at \(at) when Vapor quit unexpectedly. Recover it?"
        case .vaporQuit?: return "A recording was paused at \(at) when Vapor quit. Recover it?"
        case .serviceStopped?: return "A recording was interrupted at \(at) when Vapor's speech service was stopped. Recover it?"
        default: return nil
        }
    }
}

public enum RecordingRecovery {
    /// The recordings in the folder whose owner is gone and that are not finished, sorted
    /// by id, and every folder that could not be read. Reads only, and creates nothing.
    public static func scan(_ captureSwitch: ChunkedCaptureSwitch, files: CaptureFileSystem, device: String) throws -> [RecoveryOffer] {
        try LaunchScan(captureSwitch, files: files, device: device, atMs: 0).offers
    }

    /// A single launch scan. A held recording has no offer. After ten seconds its id
    /// can be shown as Closing, and the next check is due every five seconds.
    public struct LaunchScan {
        private let files: CaptureFileSystem
        private let device: String
        private var pending = Set<String>()
        private var found: [String: RecoveryOffer] = [:]
        public private(set) var closing: [String] = []
        /// Monotonic milliseconds, from the same clock the caller uses for each check.
        public private(set) var nextCheckMs: Int64?
        public var offers: [RecoveryOffer] { found.values.sorted { $0.id < $1.id } }

        public init(_ captureSwitch: ChunkedCaptureSwitch, files: CaptureFileSystem, device: String, atMs now: Int64) throws {
            guard captureSwitch.isOn else { throw CaptureError.switchedOff }
            self.files = files
            self.device = device
            guard files.isDirectory(.root) else { return }
            for id in try files.list(.root).sorted() where RecordingFolder.isRecordingId(id) { inspect(id) }
            if !pending.isEmpty { nextCheckMs = now + 10_000 }
        }

        /// Call on the next deadline. Calling early never opens a recording.
        public mutating func check(atMs now: Int64) {
            guard let nextCheckMs, now >= nextCheckMs else { return }
            for id in pending.sorted() { inspect(id) }
            closing = pending.sorted()
            self.nextCheckMs = pending.isEmpty ? nil : now + 5_000
        }

        /// A service or file notification can arrive before the deadline. Always
        /// take the lock again, since a different owner may already have it.
        public mutating func ownerMayHaveClosed(_ id: String) {
            guard pending.contains(id) else { return }
            inspect(id)
            if !pending.contains(id) { closing.removeAll { $0 == id } }
            if pending.isEmpty { nextCheckMs = nil }
        }

        private mutating func inspect(_ id: String) {
            pending.remove(id)
            guard let folder = RecordingFolder.folder(id), files.isDirectory(folder),
                  let manifest = RecordingFolder.manifestPath(id), let lockPath = RecordingFolder.lockPath(id) else { return }
            do {
                guard let lock = try files.inspectionLock(lockPath) else {
                    pending.insert(id)
                    return
                }
                defer { files.unlock(lock) }
                found[id] = try RecordingRecovery.offer(id: id, manifest: manifest, files: files, device: device)
            } catch {
                let reason: CaptureFileError
                switch error {
                case let error as CaptureFileError: reason = error
                case CaptureError.file(let error): reason = error
                default: reason = .io(id, 0)
                }
                found[id] = RecoveryOffer(id: id, offer: .unreadable(reason), phase: nil, closedSamples: 0, openSamples: 0, rate: nil,
                                          damage: [])
            }
        }
    }

    private static func offer(id: String, manifest: CapturePath, files: CaptureFileSystem, device: String) throws -> RecoveryOffer? {
        let replay = ManifestReplay.replay(try files.readAll(manifest), identity: ManifestIdentity(id))
        let phase = replay.state.recording.phase
        let offer: RecoveryOffer.Offer
        if let other = replay.otherRecording {
            offer = .movedFolder(otherId: other)
        } else if replay.newerFormat {
            offer = .madeByNewerVapor
        } else if let header = replay.state.header {
            offer = header.device == device ? .recover : .fromAnotherDevice
        } else {
            offer = .deviceUnknown
        }
        if case .recover = offer, phase.isFinal { return nil }
        if case .fromAnotherDevice = offer, phase.isFinal { return nil }
        let open = try unnamedAudio(id: id, replay: replay, files: files)
        return RecoveryOffer(id: id, offer: offer, phase: phase, closedSamples: replay.state.recording.speechSamples,
                             openSamples: open.samples, rate: replay.state.rate ?? open.rate, damage: replay.damage,
                             pauseReason: phase == .paused ? replay.state.recording.pauseReason : nil)
    }

    /// The crash path for a recording this device captured, whose owner is gone: the torn
    /// tail of its manifest is cut, every chunk file that holds audio above the named ones
    /// gets its piece line (an empty file is no piece), and the recording becomes
    /// interrupted. Nothing is deleted. Returns the manifest's state.
    ///
    /// A sealed recording (format 2) needs its key first: without it nothing is written, not
    /// even the torn tail's cut (`CaptureError.key`: `locked` waits for an unlock, `missing`
    /// and `denied` are unreadable). Its open piece is the chunk with the highest index, when
    /// above every named one: the file is forced through a read-only descriptor before the
    /// manifest is touched, then opened, and its line names its verified whole segments with
    /// cut kind `open` (or, when it holds its final segment, all its samples as a `stop`).
    /// Nothing is written into the file or cut from it.
    @discardableResult
    public static func markInterrupted(_ captureSwitch: ChunkedCaptureSwitch, atRest: CaptureAtRest, id: String, files: CaptureFileSystem,
                                       device: String, clock: CaptureClock) throws -> ManifestState {
        var seal: (any RecordingSeal)?
        return try withRecording(captureSwitch, id: id, files: files, device: device, before: { replay in
            guard replay.state.isSealed || (try? files.size(keyPath(id))) != nil, let folder = RecordingFolder.folder(id) else { return }
            seal = try SealedFolder.openKey(in: folder, id: id, keyLine: replay.state.keyId, keys: atRest.keys, files: files)
            // The top chunk is forced, through a read-only descriptor, before anything is
            // written, the torn tail's cut included: a failed force writes nothing.
            let named = ManifestWriter(continuing: replay, piecesOnDisk: try RecordingFolder.chunksOnDisk(id, files: files))?.highestNamedIndex ?? -1
            if let top = try SealedFolder.chunkIndices(in: folder, files: files).max(), top > named {
                let file = try files.openForForcing(SealedFolder.chunkPath(folder, top))
                defer { files.close(file) }
                try files.sync(file)
            }
        }) { _, lines in
            let phase = lines.writer.state.recording.phase
            if let seal, let folder = RecordingFolder.folder(id) {
                let state = lines.writer.state
                if let open = try SealedFolder.openPiece(in: folder, seal: seal, rate: state.rate, mode: state.header?.mode,
                                                         named: lines.writer.highestNamedIndex, files: files),
                   case .success(let prepared) = lines.writer.closeOpenPiece(
                       flushedSamples: min(open.samples, ManifestFormat.maxPieceSamples(rate: open.rate)), rate: open.rate,
                       startedAtMs: clock.nowMs(), filesWithAudio: [open.index], finished: open.complete) {
                    try lines.append(prepared)
                }
                if [.listening, .paused, .processing, .recovering].contains(phase) {
                    try lines.append(.event(.ownerGone, atMs: clock.nowMs()))
                }
                return
            }
            let withAudio = try RecordingFolder.chunksWithAudio(id, files: files)
            for _ in 0..<withAudio.count {
                guard let index = lines.writer.openPieceIndex(filesWithAudio: withAudio.keys), let chunk = withAudio[index],
                      let rate = chunk.rate,
                      case .success(let prepared) = lines.writer.closeOpenPiece(flushedSamples: chunk.samples, rate: rate,
                                                                                startedAtMs: clock.nowMs(), filesWithAudio: withAudio.keys)
                else { break }
                try lines.append(prepared)
            }
            if [.listening, .paused, .processing, .recovering].contains(phase) {
                try lines.append(.event(.ownerGone, atMs: clock.nowMs()))
            }
        }
    }

    /// Before the launch scan: removes each recording folder a start left before its first
    /// chunk (S2 to S6): its owner is gone, no line names a piece, and its audio folder holds
    /// no file. Such a folder holds no audio, so it is never offered as interrupted at 0:00.
    /// `key.seal` goes first, then the rest, then the folder, forcing the root. A folder
    /// holding any name the start does not write is left alone. Returns the ids removed.
    @discardableResult
    public static func removeStartsWithoutAudio(_ captureSwitch: ChunkedCaptureSwitch, files: CaptureFileSystem) throws -> [String] {
        guard captureSwitch.isOn else { throw CaptureError.switchedOff }
        guard files.isDirectory(.root) else { return [] }
        var removed: [String] = []
        for id in try files.list(.root).sorted() where RecordingFolder.isRecordingId(id) {
            guard let folder = RecordingFolder.folder(id), files.isDirectory(folder), let lockPath = RecordingFolder.lockPath(id),
                  let lock = try files.inspectionLock(lockPath)
            else { continue }
            defer { files.unlock(lock) }
            let known: Set<String> = [RecordingFolder.manifest, RecordingFolder.audio, RecordingFolder.lock, AudioSealLayout.keyFileName]
            let entries = Set(try files.list(folder))
            guard entries.isSubset(of: known) else { continue }
            if entries.contains(RecordingFolder.audio) {
                guard let audio = RecordingFolder.audioPath(id), files.isDirectory(audio), try files.list(audio).isEmpty else { continue }
            }
            if entries.contains(RecordingFolder.manifest), let manifest = RecordingFolder.manifestPath(id) {
                let replay = ManifestReplay.replay(try files.readAll(manifest), identity: ManifestIdentity(id))
                // A sealed begin can be on disk before the key line. A damaged complete
                // line may have named a piece, so keep that recording for inspection.
                guard replay.damage.allSatisfy({ $0 == .noKeyLine }), replay.pieceIndicesSeen.isEmpty, replay.state.pieces.isEmpty,
                      !replay.newerFormat, replay.otherRecording == nil else { continue }
            }
            if entries.contains(AudioSealLayout.keyFileName) {
                guard let key = folder.appending(AudioSealLayout.keyFileName), try files.isRegularFile(key) else { continue }
                try files.remove(key)
                try files.syncDirectory(folder)
            }
            // Only entries inspected above may be removed. An unexpectedly nonempty
            // directory fails removal and keeps its contents.
            for name in entries.subtracting([AudioSealLayout.keyFileName]).sorted() {
                if let path = folder.appending(name) { try files.remove(path) }
            }
            try files.remove(folder)
            try files.syncDirectory(.root)
            removed.append(id)
        }
        return removed
    }

    /// The person chose Recover for an interrupted recording of this device. It continues as
    /// paused (or as processing, if it was finishing). Recognition joins in a later slice.
    @discardableResult
    public static func recover(_ captureSwitch: ChunkedCaptureSwitch, id: String, files: CaptureFileSystem, device: String,
                               clock: CaptureClock) throws -> ManifestState {
        try withRecording(captureSwitch, id: id, files: files, device: device) { _, lines in
            guard lines.writer.state.recording.phase == .interrupted else { return }
            try lines.append(.event(.recover(sameDevice: true), atMs: clock.nowMs()))
            try lines.append(.event(.recovered, atMs: clock.nowMs()))
        }
    }

    /// The person chose Discard for a paused or interrupted recording of this device: the
    /// manifest's `discard` line. The chunk files stay; removing the bytes belongs with the
    /// trash rule, which must come before the switch is turned on.
    @discardableResult
    public static func discard(_ captureSwitch: ChunkedCaptureSwitch, id: String, confirmed: Bool, files: CaptureFileSystem, device: String,
                               clock: CaptureClock) throws -> ManifestState {
        try withRecording(captureSwitch, id: id, files: files, device: device) { _, lines in
            try lines.append(.event(.discard(confirmed: confirmed), atMs: clock.nowMs()))
        }
    }

    /// The samples in chunk files holding audio that no line names, and their rate. For a
    /// sealed recording the scan has no key, so this is what the open chunk's size allows,
    /// unverified; recovery names only what verifies.
    static func unnamedAudio(id: String, replay: ManifestReplay.Result, files: CaptureFileSystem) throws -> (samples: Int64, rate: Int64?) {
        if replay.state.isSealed {
            guard let folder = RecordingFolder.folder(id), let top = try SealedFolder.chunkIndices(in: folder, files: files).max(),
                  top > (ManifestWriter(continuing: replay)?.highestNamedIndex ?? replay.pieceIndicesSeen.max() ?? -1)
            else { return (0, nil) }
            let path = SealedFolder.chunkPath(folder, top)
            let size = try files.size(path)
            guard case .sealed(let header) = AudioSealLayout.inspect(prefix: try files.read(path, at: 0, count: AudioSealLayout.headerBytes), fileSize: size),
                  let (whole, rest) = AudioSealLayout.segments(fileSize: size, segmentSize: header.fields.segmentSize)
            else { return (0, nil) }
            let bytes = whole * header.fields.segmentSize + max(0, rest - AudioSealLayout.tagBytes)
            return (Int64(bytes / (2 * header.fields.channels)), header.fields.rate)
        }
        let withAudio = try RecordingFolder.chunksWithAudio(id, files: files)
        let named = ManifestWriter(continuing: replay, piecesOnDisk: withAudio.keys)?.highestNamedIndex
            ?? replay.pieceIndicesSeen.max() ?? -1
        let unnamed = withAudio.filter { $0.key > named }
        return (unnamed.values.reduce(0) { $0 + $1.samples }, unnamed.sorted { $0.key < $1.key }.first?.value.rate)
    }

    static func keyPath(_ id: String) -> CapturePath {
        RecordingFolder.folder(id)?.appending(AudioSealLayout.keyFileName) ?? .root
    }

    /// Holds the recording's lock, replays, runs `before` (which may refuse, having written
    /// nothing), cuts the torn tail, and runs `body` with the manifest's lines.
    private static func withRecording(_ captureSwitch: ChunkedCaptureSwitch, id: String, files: CaptureFileSystem, device: String,
                                      before: (ManifestReplay.Result) throws -> Void = { _ in },
                                      _ body: (ManifestReplay.Result, ManifestLines) throws -> Void) throws -> ManifestState {
        guard captureSwitch.isOn else { throw CaptureError.switchedOff }
        guard let manifest = RecordingFolder.manifestPath(id), let lockPath = RecordingFolder.lockPath(id) else { throw CaptureError.invalidId }
        guard let lock = try files.lock(lockPath) else { throw CaptureError.inUse }
        defer { files.unlock(lock) }
        let bytes = try files.readAll(manifest)
        let replay = ManifestReplay.replay(bytes, identity: ManifestIdentity(id))
        guard let writer = ManifestWriter(continuing: replay, piecesOnDisk: try RecordingFolder.chunksOnDisk(id, files: files)) else {
            throw CaptureError.notWritable
        }
        guard replay.state.header?.device == device else { throw CaptureError.refused(.event(.otherDevice)) }
        try before(replay)
        if replay.tornTailBytes > 0 { try files.truncate(manifest, to: Int64(bytes.count - replay.tornTailBytes)) }
        let lines = ManifestLines(writer: writer, file: try files.openForAppending(manifest), files: files)
        defer { files.close(lines.file) }
        try body(replay, lines)
        return lines.writer.state
    }
}

/// A manifest open for appending: each line is prepared, written, forced to disk, and only
/// then committed.
final class ManifestLines {
    private(set) var writer: ManifestWriter
    let file: CaptureFile
    private let files: CaptureFileSystem

    init(writer: ManifestWriter, file: CaptureFile, files: CaptureFileSystem) {
        self.writer = writer
        self.file = file
        self.files = files
    }

    func append(_ entry: ManifestEntry) throws {
        try append(try writer.prepare(entry).captured())
    }

    func append(_ prepared: ManifestWriter.Prepared) throws {
        try files.write(file, prepared.bytes)
        try files.sync(file)
        guard writer.commit(prepared) else { throw CaptureError.refused(.format) }
    }
}

extension Result where Failure == ManifestRefusal {
    /// The value, or the refusal as a capture error.
    func captured() throws -> Success {
        switch self {
        case .success(let value): return value
        case .failure(let refusal): throw CaptureError.refused(refusal)
        }
    }
}
