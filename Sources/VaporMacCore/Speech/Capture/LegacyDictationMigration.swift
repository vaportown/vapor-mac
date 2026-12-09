// Moves the old dictation engine's recovery files (Float32 CAF, `dictation-<uuid>.caf`, in
// a caches folder the system may purge) into the recordings folder's layout: 16-bit chunks
// of at most 30 s and a manifest that ends interrupted, so the launch scan offers each one
// for recovery.
//
// Nothing is deleted that was not copied whole. For each old file: its size and modification
// time are read; a file changed in the last `quietMs` (by the injected clock) may still be
// written to, and is skipped. The copy is made in a staging folder, each chunk forced to disk
// before its line; then the copy is checked (it replays clean, ends interrupted, holds every
// sample) and its samples' checksum is compared with a fresh read of the old file. The old
// file's size and time are read again; if anything changed, the staging copy is removed and
// the old file stays. Only then is the copy renamed into place (never over a folder that is
// there) and the old file removed.
//
// A staging copy can become the only audio left: the system may purge the caches folder after
// a run stopped mid-copy. So a staging copy that holds audio is never deleted unless a copy
// holding at least as much stays. A new copy goes into a second staging folder when one is
// there, and replaces only the smaller of two. When the old file is gone, the staging copy
// holding the most audio is moved into place: finished if it is complete, otherwise closed as
// an interrupted recording (each chunk holding audio named) and offered with the others.
// Only a staging copy with no audio, or a smaller copy of the same file, is removed.
//
// Both folders are given. Nothing calls this from a launch path yet: moving a person's real
// files waits for the slice that can offer them back.

public enum LegacyDictationMigration {
    /// A file changed this recently may still be written to, and is left for a later run.
    public static let quietMs: Int64 = 5 * 60_000

    /// Why an old file stayed where it is.
    public enum LeftInPlace: Sendable, Equatable {
        /// Not mono 16-bit or Float32 audio at a rate a manifest allows.
        case notAudio
        case noAudio
        /// Changed in the last `quietMs`.
        case recentlyModified
        /// Its size, time, or samples changed while it was copied.
        case changedWhileCopying
        /// A recording with its id is there and is not a whole copy of it.
        case idTaken
        /// The copy did not read back whole.
        case copyIncomplete
        case file(CaptureFileError)
    }

    /// What happened to each old file, by name, and to staging folders left by earlier runs.
    public struct Outcome: Sendable, Equatable {
        /// Old file name and the recording id it became.
        public var migrated: [String: String] = [:]
        /// Old file name and why it stayed.
        public var leftInPlace: [String: LeftInPlace] = [:]
        /// Recording ids whose complete staging copy, left by a run that stopped after its old
        /// file went, was moved into place.
        public var finishedFromStaging: [String] = []
        /// Recording ids whose part copy, the only audio left once its old file went, was moved
        /// into place and closed as an interrupted recording.
        public var interruptedFromStaging: [String] = []
        /// Recording ids with a staging copy that could not be closed; it stays on disk.
        public var keptStaging: [String] = []
        /// Recording ids whose staging copy held no audio, or less than a copy that stays, and
        /// was removed.
        public var removedStaging: [String] = []
    }

    static let stagingPrefixes = [".migrating-", ".remigrating-"]

    /// The two staging folders an id can have.
    static func stagings(_ id: String) -> [CapturePath] {
        stagingPrefixes.compactMap { CapturePath.root.appending($0 + id) }
    }

    /// The recording id an old file becomes: the same id every time, so a migration cut short
    /// by a crash continues instead of making a second copy.
    public static func recordingId(forLegacyName name: String) -> String? {
        guard name.hasPrefix("dictation-"), name.hasSuffix(".caf") else { return nil }
        let uuid = name.dropFirst("dictation-".count).dropLast(".caf".count)
        let hex = uuid.filter { $0 != "-" }.lowercased()
        guard uuid.count == 36, hex.count == 32, hex.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return nil }
        return "rec_legacy" + hex
    }

    /// Migrates every old file in `legacy` into `recordings`, then settles staging folders
    /// left by earlier runs.
    public static func migrate(_ captureSwitch: ChunkedCaptureSwitch, legacy: CaptureFileSystem, recordings: CaptureFileSystem,
                               device: String, clock: CaptureClock) throws -> Outcome {
        guard captureSwitch.isOn else { throw CaptureError.switchedOff }
        var outcome = Outcome()
        if legacy.isDirectory(.root) {
            try recordings.makeDirectory(.root)
            for name in try legacy.list(.root).sorted() {
                guard let id = recordingId(forLegacyName: name), let source = CapturePath.root.appending(name) else { continue }
                do {
                    if let reason = try migrateOne(source, id: id, legacy: legacy, recordings: recordings, device: device, clock: clock) {
                        outcome.leftInPlace[name] = reason
                    } else {
                        outcome.migrated[name] = id
                    }
                } catch let error as CaptureFileError {
                    outcome.leftInPlace[name] = .file(error)
                } catch CaptureError.file(let error) {
                    outcome.leftInPlace[name] = .file(error)
                } catch {
                    outcome.leftInPlace[name] = .file(.io(name, 0))
                }
            }
        }
        try settleStaging(captureSwitch, legacyIds: legacyIds(legacy), recordings: recordings, device: device, clock: clock, outcome: &outcome)
        return outcome
    }

    private static func legacyIds(_ legacy: CaptureFileSystem) -> Set<String> {
        guard legacy.isDirectory(.root), let names = try? legacy.list(.root) else { return [] }
        return Set(names.compactMap(recordingId(forLegacyName:)))
    }

    /// Nil when migrated, or why the file stays.
    private static func migrateOne(_ source: CapturePath, id: String, legacy: CaptureFileSystem, recordings: CaptureFileSystem,
                                   device: String, clock: CaptureClock) throws -> LeftInPlace? {
        let before = (size: try legacy.size(source), modified: try legacy.modifiedMs(source))
        guard clock.nowMs() - before.modified >= quietMs else { return .recentlyModified }
        guard let info = CAFAudio.parse(try legacy.read(source, at: 0, count: 65_536), fileSize: before.size), info.channels == 1,
              ManifestFormat.rates.contains(info.rate), (info.isFloat && info.bitsPerChannel == 32) || (!info.isFloat && info.bitsPerChannel == 16)
        else { return .notAudio }
        guard info.frames > 0 else { return .noAudio }
        guard let final = RecordingFolder.folder(id) else { return .notAudio }
        let stagings = Self.stagings(id)
        func unchanged() throws -> Bool {
            try legacy.size(source) == before.size && legacy.modifiedMs(source) == before.modified
        }
        if recordings.isDirectory(final) {
            // A run that stopped after the rename: the copy is in place; check it, then let go.
            guard try copyIsComplete(final, id: id, frames: info.frames, files: recordings),
                  try copyChecksum(final, id: id, files: recordings) == sourceChecksum(source, info: info, legacy: legacy)
            else { return .idTaken }
        } else {
            // A free staging folder, or the one of two holding less audio: a copy left by an
            // earlier run stays until this one is in place.
            let staging: CapturePath
            if let free = stagings.first(where: { !recordings.isDirectory($0) }) {
                staging = free
            } else {
                let sized = try stagings.map { ($0, try audioBytes($0, files: recordings)) }
                staging = sized.min { $0.1 < $1.1 }!.0
                try removeStaging(staging, files: recordings)
            }
            try copy(source, info: info, id: id, into: staging, legacy: legacy, recordings: recordings, device: device, clock: clock)
            guard try copyIsComplete(staging, id: id, frames: info.frames, files: recordings) else {
                try removeStaging(staging, files: recordings)
                return .copyIncomplete
            }
            guard try copyChecksum(staging, id: id, files: recordings) == sourceChecksum(source, info: info, legacy: legacy),
                  try unchanged()
            else {
                try removeStaging(staging, files: recordings)
                return .changedWhileCopying
            }
            try recordings.rename(staging, to: final)
            try recordings.syncDirectory(.root)
            // The complete copy is in place: any other copy holds less.
            for other in stagings where other != staging { try removeStaging(other, files: recordings) }
        }
        guard try unchanged() else { return .changedWhileCopying }
        try legacy.remove(source)
        try legacy.syncDirectory(.root)
        return nil
    }

    /// Staging folders whose old file is gone. The copy holding the most audio is moved into
    /// place (unless a recording is there) and finished, or closed as interrupted; a staging
    /// folder is removed only when it holds no audio or a copy holding at least as much stays.
    private static func settleStaging(_ captureSwitch: ChunkedCaptureSwitch, legacyIds: Set<String>, recordings: CaptureFileSystem, device: String, clock: CaptureClock,
                                      outcome: inout Outcome) throws {
        guard recordings.isDirectory(.root) else { return }
        var ids: [String] = []
        for name in try recordings.list(.root).sorted() {
            guard let prefix = stagingPrefixes.first(where: { name.hasPrefix($0) }) else { continue }
            let id = String(name.dropFirst(prefix.count))
            if !legacyIds.contains(id), !ids.contains(id) { ids.append(id) }
        }
        for id in ids {
            guard let final = RecordingFolder.folder(id) else { continue }
            var copies = try stagings(id).filter { recordings.isDirectory($0) }.map { ($0, try audioBytes($0, files: recordings)) }
            copies.sort { $0.1 > $1.1 }
            var movedIn = false
            if !recordings.isDirectory(final), let best = copies.first, best.1 > 0 {
                try recordings.rename(best.0, to: final)
                try recordings.syncDirectory(.root)
                copies.removeFirst()
                movedIn = true
            }
            let inPlace = recordings.isDirectory(final) ? try audioBytes(final, files: recordings) : 0
            var removed = false, kept = false
            for (staging, bytes) in copies {
                if bytes == 0 || bytes <= inPlace {
                    try removeStaging(staging, files: recordings)
                    removed = true
                } else {
                    kept = true
                }
            }
            if recordings.isDirectory(final) {
                if (try? copyIsComplete(final, id: id, frames: nil, files: recordings)) == true {
                    if movedIn { outcome.finishedFromStaging.append(id) }
                } else if (try? RecordingRecovery.markInterrupted(captureSwitch, id: id, files: recordings, device: device,
                                                                     clock: clock))?.recording.phase == .interrupted {
                    outcome.interruptedFromStaging.append(id)
                } else {
                    kept = true
                }
            }
            if kept { outcome.keptStaging.append(id) }
            if removed { outcome.removedStaging.append(id) }
        }
    }

    /// The bytes of audio in a copy's chunk files, past their headers.
    static func audioBytes(_ folder: CapturePath, files: CaptureFileSystem) throws -> Int64 {
        guard let audio = folder.appending(RecordingFolder.audio), files.isDirectory(audio) else { return 0 }
        var total: Int64 = 0
        for name in try files.list(audio) {
            guard let path = audio.appending(name) else { continue }
            total += max(0, try files.size(path) - Int64(CAFAudio.headerBytes))
        }
        return total
    }

    /// Writes the copy into `folder`: chunks of 30 s, each forced before its line, then
    /// `owner_gone`, so the recording is interrupted and offered.
    private static func copy(_ source: CapturePath, info: CAFAudio.Info, id: String, into folder: CapturePath, legacy: CaptureFileSystem,
                             recordings: CaptureFileSystem, device: String, clock: CaptureClock) throws {
        guard let audio = folder.appending(RecordingFolder.audio), let manifestPath = folder.appending(RecordingFolder.manifest) else { return }
        try recordings.makeDirectory(folder)
        // The staging folder's name reaches the disk first, so a later run finds it.
        try recordings.syncDirectory(.root)
        try recordings.makeDirectory(audio)
        let lines = ManifestLines(writer: ManifestWriter(identity: ManifestIdentity(id)), file: try recordings.create(manifestPath), files: recordings)
        // The audio folder's and the manifest's names reach the disk before any audio does.
        try recordings.syncDirectory(folder)
        defer { recordings.close(lines.file) }
        let now = clock.nowMs()
        try lines.append(.begin(ManifestHeader(id: id, mode: .prompt, device: device, engine: "legacy-dictation", rate: info.rate, startedAtMs: now)))
        let maximum = ManifestFormat.maxPieceSamples(rate: info.rate)
        var done: Int64 = 0
        while done < info.frames {
            let length = min(maximum, info.frames - done)
            guard let index = lines.writer.nextPieceIndex, let path = audio.appending(RecordingFolder.chunkName(index)) else { return }
            let chunk = try recordings.create(path)
            defer { recordings.close(chunk) }
            // Each chunk's name is forced with its bytes, so a part copy keeps its audio.
            try recordings.syncDirectory(audio)
            try recordings.write(chunk, CAFAudio.header(rate: info.rate))
            try forEachBlock(of: source, info: info, from: done, count: length, legacy: legacy) { try recordings.write(chunk, $0) }
            try recordings.sync(chunk)
            try lines.append(.piece(index: index, range: SampleRange(done, done + length), kind: length == maximum ? .forced : .stop,
                                    rate: info.rate, startedAtMs: now + SampleClock(rate: info.rate).milliseconds(done)))
            done += length
        }
        try lines.append(.event(.ownerGone, atMs: now))
        try recordings.syncDirectory(audio)
        try recordings.syncDirectory(folder)
    }

    /// Reads `count` frames of the old file from frame `from`, a second at a time, as 16-bit.
    private static func forEachBlock(of source: CapturePath, info: CAFAudio.Info, from: Int64, count: Int64, legacy: CaptureFileSystem,
                                     _ body: ([UInt8]) throws -> Void) throws {
        let bytesPerFrame = Int64(info.bytesPerFrame)
        var copied: Int64 = 0
        while copied < count {
            let block = min(count - copied, info.rate)
            let raw = try legacy.read(source, at: info.dataOffset + (from + copied) * bytesPerFrame, count: Int(block * bytesPerFrame))
            guard raw.count == Int(block * bytesPerFrame) else { throw CaptureFileError.io(source.description, 0) }
            try body(pcm16(raw, info: info))
            copied += block
        }
    }

    /// The CRC-32 of the old file's samples as 16-bit, read afresh.
    private static func sourceChecksum(_ source: CapturePath, info: CAFAudio.Info, legacy: CaptureFileSystem) throws -> UInt32 {
        var crc = CRC32.start
        try forEachBlock(of: source, info: info, from: 0, count: info.frames, legacy: legacy) { crc = CRC32.update(crc, $0[...]) }
        return CRC32.finish(crc)
    }

    /// The CRC-32 of the copy's samples, piece by piece, as read back from its chunk files.
    private static func copyChecksum(_ folder: CapturePath, id: String, files: CaptureFileSystem) throws -> UInt32 {
        guard let manifest = folder.appending(RecordingFolder.manifest), let audio = folder.appending(RecordingFolder.audio) else { return 0 }
        let replay = ManifestReplay.replay(try files.readAll(manifest), identity: ManifestIdentity(id))
        var crc = CRC32.start
        for piece in replay.state.orderedPieces {
            guard let path = audio.appending(RecordingFolder.chunkName(piece.index)) else { return 0 }
            let bytes = try files.readAll(path)
            crc = CRC32.update(crc, bytes.dropFirst(CAFAudio.headerBytes))
        }
        return CRC32.finish(crc)
    }

    /// Little-endian 16-bit samples from `raw` in the file's own format.
    static func pcm16(_ raw: [UInt8], info: CAFAudio.Info) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: raw.count / (info.bitsPerChannel / 8) * 2)
        var o = 0
        if info.isFloat {
            var i = 0
            while i + 4 <= raw.count {
                let bits = info.littleEndian
                    ? UInt32(raw[i]) | UInt32(raw[i + 1]) << 8 | UInt32(raw[i + 2]) << 16 | UInt32(raw[i + 3]) << 24
                    : UInt32(raw[i + 3]) | UInt32(raw[i + 2]) << 8 | UInt32(raw[i + 1]) << 16 | UInt32(raw[i]) << 24
                let x = Float(bitPattern: bits)
                let clamped: Float = x < -1 ? -1 : (x > 1 ? 1 : (x == x ? x : 0))
                let value = UInt16(bitPattern: Int16(clamped * 32767 + (clamped < 0 ? -0.5 : 0.5)))
                out[o] = UInt8(value & 0xFF)
                out[o + 1] = UInt8(value >> 8)
                i += 4
                o += 2
            }
        } else {
            var i = 0
            while i + 2 <= raw.count {
                out[o] = info.littleEndian ? raw[i] : raw[i + 1]
                out[o + 1] = info.littleEndian ? raw[i + 1] : raw[i]
                i += 2
                o += 2
            }
        }
        return out
    }

    /// The copy in `folder` replays with no damage, ends interrupted, and its pieces and chunk
    /// files hold `frames` samples (any number when nil).
    private static func copyIsComplete(_ folder: CapturePath, id: String, frames: Int64?, files: CaptureFileSystem) throws -> Bool {
        guard let manifest = folder.appending(RecordingFolder.manifest), let audio = folder.appending(RecordingFolder.audio) else { return false }
        let replay = ManifestReplay.replay(try files.readAll(manifest), identity: ManifestIdentity(id))
        guard replay.damage.isEmpty, replay.tornTailBytes == 0, replay.state.recording.phase == .interrupted,
              replay.state.recording.speechSamples > 0, frames.map({ replay.state.recording.speechSamples == $0 }) ?? true
        else { return false }
        for piece in replay.state.orderedPieces {
            guard let path = audio.appending(RecordingFolder.chunkName(piece.index)) else { return false }
            let size = try files.size(path)
            guard let info = CAFAudio.parse(try files.read(path, at: 0, count: CAFAudio.headerBytes), fileSize: size), CAFAudio.isChunk(info),
                  info.frames == piece.range.length
            else { return false }
        }
        return true
    }

    /// Removes a staging folder: an unfinished copy, or one that did not check out.
    private static func removeStaging(_ staging: CapturePath, files: CaptureFileSystem) throws {
        guard files.isDirectory(staging) else { return }
        for name in try files.list(staging) {
            guard let path = staging.appending(name) else { continue }
            if files.isDirectory(path) {
                for inner in try files.list(path) {
                    if let file = path.appending(inner) { try files.remove(file) }
                }
            }
            try files.remove(path)
        }
        try files.remove(staging)
        try files.syncDirectory(.root)
    }
}
