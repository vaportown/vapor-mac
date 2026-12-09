// Moves the old dictation engine's recovery files (Float32 CAF, `dictation-<uuid>.caf`, in
// a caches folder the system may purge) into the recordings folder's layout: 16-bit chunks
// of at most 30 s and a manifest that ends interrupted, so the launch scan offers each one
// for recovery. Nothing is deleted unread: an old file is removed only after its copy is
// complete, forced to disk, renamed into place, and read back with every sample accounted
// for. A file that cannot be read is left where it is.
//
// Both folders are given. Nothing calls this from a launch path yet: moving a person's real
// files waits for the slice that can offer them back.

public enum LegacyDictationMigration {
    /// What happened to each old file, by name.
    public struct Outcome: Sendable, Equatable {
        /// Old file name and the recording id it became.
        public var migrated: [String: String] = [:]
        /// Old file name and why it stayed.
        public var leftInPlace: [String: String] = [:]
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

    /// Migrates every old file in `legacy` into `recordings`.
    public static func migrate(_ captureSwitch: ChunkedCaptureSwitch, legacy: CaptureFileSystem, recordings: CaptureFileSystem,
                               device: String, clock: CaptureClock) throws -> Outcome {
        guard captureSwitch.isOn else { throw CaptureError.switchedOff }
        var outcome = Outcome()
        guard legacy.isDirectory(.root) else { return outcome }
        try recordings.makeDirectory(.root)
        for name in try legacy.list(.root).sorted() {
            guard let id = recordingId(forLegacyName: name), let source = CapturePath.root.appending(name) else { continue }
            do {
                if let reason = try migrateOne(source, id: id, legacy: legacy, recordings: recordings, device: device, clock: clock) {
                    outcome.leftInPlace[name] = reason
                } else {
                    outcome.migrated[name] = id
                }
            } catch {
                outcome.leftInPlace[name] = String(describing: error)
            }
        }
        return outcome
    }

    /// Nil when migrated, or why the file stays.
    private static func migrateOne(_ source: CapturePath, id: String, legacy: CaptureFileSystem, recordings: CaptureFileSystem,
                                   device: String, clock: CaptureClock) throws -> String? {
        let size = try legacy.size(source)
        guard let info = CAFAudio.parse(try legacy.read(source, at: 0, count: 65_536), fileSize: size), info.channels == 1,
              ManifestFormat.rates.contains(info.rate), (info.isFloat && info.bitsPerChannel == 32) || (!info.isFloat && info.bitsPerChannel == 16)
        else { return "not audio this code can read" }
        let frames = info.frames
        guard frames > 0 else { return "no audio" }
        guard let final = RecordingFolder.folder(id), let staging = CapturePath.root.appending(".migrating-" + id) else { return "bad name" }
        if recordings.isDirectory(final) {
            // A run that stopped after the rename: the copy is in place; check it, then let go.
            guard try copyIsComplete(id: id, frames: frames, files: recordings) else { return "a different recording has its id" }
        } else {
            try removeStaging(staging, files: recordings)
            try copy(source, info: info, id: id, into: staging, legacy: legacy, recordings: recordings, device: device, clock: clock)
            try recordings.rename(staging, to: final)
            try recordings.syncDirectory(.root)
            guard try copyIsComplete(id: id, frames: frames, files: recordings) else { return "the copy did not read back" }
        }
        try legacy.remove(source)
        try legacy.syncDirectory(.root)
        return nil
    }

    /// Writes the copy into `folder`: chunks of 30 s, each forced before its line, then
    /// `owner_gone`, so the recording is interrupted and offered.
    private static func copy(_ source: CapturePath, info: CAFAudio.Info, id: String, into folder: CapturePath, legacy: CaptureFileSystem,
                             recordings: CaptureFileSystem, device: String, clock: CaptureClock) throws {
        guard let audio = folder.appending(RecordingFolder.audio), let manifestPath = folder.appending(RecordingFolder.manifest) else { return }
        try recordings.makeDirectory(folder)
        try recordings.makeDirectory(audio)
        let lines = ManifestLines(writer: ManifestWriter(identity: ManifestIdentity(id)), file: try recordings.create(manifestPath), files: recordings)
        defer { recordings.close(lines.file) }
        let now = clock.nowMs()
        try lines.append(.begin(ManifestHeader(id: id, mode: .prompt, device: device, engine: "legacy-dictation", rate: info.rate, startedAtMs: now)))
        let maximum = ManifestFormat.maxPieceSamples(rate: info.rate)
        let bytesPerFrame = Int64(info.bytesPerFrame)
        var done: Int64 = 0
        while done < info.frames {
            let length = min(maximum, info.frames - done)
            guard let index = lines.writer.nextPieceIndex, let path = audio.appending(RecordingFolder.chunkName(index)) else { return }
            let chunk = try recordings.create(path)
            try recordings.write(chunk, CAFAudio.header(rate: info.rate))
            var copied: Int64 = 0
            while copied < length {
                let block = min(length - copied, info.rate)
                let raw = try legacy.read(source, at: info.dataOffset + (done + copied) * bytesPerFrame, count: Int(block * bytesPerFrame))
                guard raw.count == Int(block * bytesPerFrame) else { throw CaptureFileError.io(source.description, 0) }
                try recordings.write(chunk, pcm16(raw, info: info))
                copied += block
            }
            try recordings.sync(chunk)
            recordings.close(chunk)
            try lines.append(.piece(index: index, range: SampleRange(done, done + length), kind: length == maximum ? .forced : .stop,
                                    rate: info.rate, startedAtMs: now + SampleClock(rate: info.rate).milliseconds(done)))
            done += length
        }
        try lines.append(.event(.ownerGone, atMs: now))
        try recordings.syncDirectory(audio)
        try recordings.syncDirectory(folder)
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

    /// The recording `id` replays with no damage, ends interrupted, and its pieces and chunk
    /// files hold `frames` samples.
    private static func copyIsComplete(id: String, frames: Int64, files: CaptureFileSystem) throws -> Bool {
        guard let manifest = RecordingFolder.manifestPath(id) else { return false }
        let replay = ManifestReplay.replay(try files.readAll(manifest), identity: ManifestIdentity(id))
        guard replay.damage.isEmpty, replay.tornTailBytes == 0, replay.state.recording.phase == .interrupted,
              replay.state.recording.speechSamples == frames
        else { return false }
        for piece in replay.state.orderedPieces {
            guard try RecordingFolder.samples(inChunk: piece.index, of: id, files: files).samples == piece.range.length else { return false }
        }
        return true
    }

    /// Removes a staging folder left by a run that stopped before its rename: a copy of a file
    /// that is still in the old folder.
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
    }
}
