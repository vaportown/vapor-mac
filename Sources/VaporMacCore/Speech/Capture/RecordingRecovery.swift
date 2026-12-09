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
}

public enum RecordingRecovery {
    /// The recordings in the folder whose owner is gone and that are not finished, sorted
    /// by id, and every folder that could not be read. Reads only, and creates nothing.
    public static func scan(_ captureSwitch: ChunkedCaptureSwitch, files: CaptureFileSystem, device: String) throws -> [RecoveryOffer] {
        guard captureSwitch.isOn else { throw CaptureError.switchedOff }
        guard files.isDirectory(.root) else { return [] }
        var offers: [RecoveryOffer] = []
        for id in try files.list(.root).sorted() where RecordingFolder.isRecordingId(id) {
            guard let folder = RecordingFolder.folder(id), files.isDirectory(folder) else { continue }
            do {
                if let offer = try offer(id: id, files: files, device: device) { offers.append(offer) }
            } catch {
                let reason: CaptureFileError
                switch error {
                case let error as CaptureFileError: reason = error
                case CaptureError.file(let error): reason = error
                default: reason = .io(id, 0)
                }
                offers.append(RecoveryOffer(id: id, offer: .unreadable(reason), phase: nil, closedSamples: 0, openSamples: 0, rate: nil,
                                            damage: []))
            }
        }
        return offers
    }

    private static func offer(id: String, files: CaptureFileSystem, device: String) throws -> RecoveryOffer? {
        guard let manifest = RecordingFolder.manifestPath(id), let lockPath = RecordingFolder.lockPath(id) else { return nil }
        // An owner that holds the lock is alive.
        if try files.isLocked(lockPath) { return nil }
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
                             openSamples: open.samples, rate: replay.state.rate ?? open.rate, damage: replay.damage)
    }

    /// The crash path for a recording this device captured, whose owner is gone: the torn
    /// tail of its manifest is cut, every chunk file that holds audio above the named ones
    /// gets its piece line (an empty file is no piece), and the recording becomes
    /// interrupted. Nothing is deleted. Returns the manifest's state.
    @discardableResult
    public static func markInterrupted(_ captureSwitch: ChunkedCaptureSwitch, id: String, files: CaptureFileSystem, device: String,
                                       clock: CaptureClock) throws -> ManifestState {
        try withRecording(captureSwitch, id: id, files: files, device: device) { _, lines in
            let phase = lines.writer.state.recording.phase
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

    /// The samples in chunk files holding audio that no line names, and their rate.
    static func unnamedAudio(id: String, replay: ManifestReplay.Result, files: CaptureFileSystem) throws -> (samples: Int64, rate: Int64?) {
        let withAudio = try RecordingFolder.chunksWithAudio(id, files: files)
        let named = ManifestWriter(continuing: replay, piecesOnDisk: withAudio.keys)?.highestNamedIndex
            ?? replay.pieceIndicesSeen.max() ?? -1
        let unnamed = withAudio.filter { $0.key > named }
        return (unnamed.values.reduce(0) { $0 + $1.samples }, unnamed.sorted { $0.key < $1.key }.first?.value.rate)
    }

    /// Holds the recording's lock, replays and cuts the torn tail, and runs `body` with the
    /// manifest's lines.
    private static func withRecording(_ captureSwitch: ChunkedCaptureSwitch, id: String, files: CaptureFileSystem, device: String,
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
