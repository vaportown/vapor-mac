// Finding recordings left open by a process that is gone, and the crash path for one.
//
// The scan only reads: it takes each folder's lock only to learn whether an owner holds
// it, and lets go at once. It never deletes and never resumes; each recording it finds is
// reported for an offer to the person. Recovery is offered only for a recording this device
// captured: one copied from another Mac (Migration Assistant, a restored backup) is
// reported as such, with Discard only, and so is one whose first line is damaged, since
// then the device is unknown.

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
    }

    public var id: String
    public var offer: Offer
    /// The phase its manifest gives; listening, paused, or processing means its owner went
    /// away without saying so.
    public var phase: RecordingPhase
    /// Samples in closed pieces.
    public var closedSamples: Int64
    /// Samples in the open chunk file, which no line names yet.
    public var openSamples: Int64
    public var rate: Int64?
    public var damage: [ManifestDamage]
}

public enum RecordingRecovery {
    /// The recordings in the folder whose owner is gone and that are not finished, sorted
    /// by id. Reads only.
    public static func scan(_ captureSwitch: ChunkedCaptureSwitch, files: CaptureFileSystem, device: String) throws -> [RecoveryOffer] {
        guard captureSwitch.isOn else { throw CaptureError.switchedOff }
        guard files.isDirectory(.root) else { return [] }
        var offers: [RecoveryOffer] = []
        for id in try files.list(.root).sorted() where RecordingFolder.isRecordingId(id) {
            guard let folder = RecordingFolder.folder(id), files.isDirectory(folder), let manifest = RecordingFolder.manifestPath(id),
                  let lockPath = RecordingFolder.lockPath(id)
            else { continue }
            // An owner that holds the lock is alive.
            guard let lock = try files.lock(lockPath) else { continue }
            files.unlock(lock)
            guard let bytes = try? files.readAll(manifest) else { continue }
            let replay = ManifestReplay.replay(bytes, identity: ManifestIdentity(id))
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
            if case .recover = offer, phase.isFinal { continue }
            if case .fromAnotherDevice = offer, phase.isFinal { continue }
            let open = try openPiece(id: id, replay: replay, files: files)
            offers.append(RecoveryOffer(id: id, offer: offer, phase: phase, closedSamples: replay.state.recording.speechSamples,
                                        openSamples: open?.samples ?? 0, rate: replay.state.rate ?? open?.rate, damage: replay.damage))
        }
        return offers
    }

    /// The crash path for a recording this device captured, whose owner is gone: the torn
    /// tail of its manifest is cut, the open chunk's audio gets its piece line, and the
    /// recording becomes interrupted. Nothing is deleted. Returns the manifest's state.
    @discardableResult
    public static func markInterrupted(_ captureSwitch: ChunkedCaptureSwitch, id: String, files: CaptureFileSystem, device: String,
                                       clock: CaptureClock) throws -> ManifestState {
        try withRecording(captureSwitch, id: id, files: files, device: device) { replay, lines in
            let phase = lines.writer.state.recording.phase
            if let open = try openPiece(id: id, replay: replay, files: files), open.samples > 0, let rate = open.rate,
               case .success(let prepared) = lines.writer.closeOpenPiece(flushedSamples: open.samples, rate: rate, startedAtMs: clock.nowMs(),
                                                                         piecesOnDisk: try RecordingFolder.chunksOnDisk(id, files: files)) {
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

    /// The open chunk's whole samples and rate: the file at the next index, which no line
    /// names. Nil when there is none.
    static func openPiece(id: String, replay: ManifestReplay.Result, files: CaptureFileSystem) throws -> (samples: Int64, rate: Int64?)? {
        guard let writer = ManifestWriter(continuing: replay, piecesOnDisk: try RecordingFolder.chunksOnDisk(id, files: files)),
              try RecordingFolder.chunksOnDisk(id, files: files).contains(writer.openPieceIndex)
        else { return nil }
        return try RecordingFolder.samples(inChunk: writer.openPieceIndex, of: id, files: files)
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
