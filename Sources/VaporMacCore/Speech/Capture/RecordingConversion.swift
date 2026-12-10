// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// Converts a recording written before sealing existed (a format 1 manifest and plain chunks,
// made only by test and debug builds) into a sealed copy, through its own staging prefix
// `.sealing-`, which the legacy migration does not claim:
//
// (C1) A recording key (the device's first key is made here if it has none), the staging
//      folder with its `key.seal`, then the original's lines in order: the begin line made
//      `"v":2`, the `key` line inserted at sequence 1, every later line one sequence higher
//      with its checksum recomputed, each line forced. Before each `piece` line its chunk is
//      sealed as a new file and forced with its folder. No `owner_gone` line is added.
// (C2) The copy replays with no damage to the same state, pieces, pauses, and gaps; each
//      chunk opens complete with exactly its line's samples and the CRC-32 of the original's;
//      the original's files are unchanged in size and time. A copy that fails is removed
//      (`key.seal` first) and the original kept and reported.
// (C3) `<id>` is renamed `.unsealed-<id>`, the root forced.
// (C4) `.sealing-<id>` is renamed `<id>`, the root forced.
// (C5) `.unsealed-<id>` is removed, files then folder, the root forced, without checking again.
//
// A later run resolves every combination a stop can leave: a format 1 `<id>` with or without
// a `.sealing-<id>` converts again from C1; `.unsealed-<id>` and `.sealing-<id>` without
// `<id>` is checked as C2 and finished, or the original renamed back; `.unsealed-<id>` beside
// a format 2 `<id>` finishes C5. Any other combination is kept and reported. Run it after the
// launch scan has given every chunk that holds audio its line.

public enum RecordingConversion {
    public static let sealingPrefix = ".sealing-"
    public static let unsealedPrefix = ".unsealed-"

    /// Why a recording was left as it is.
    public enum Kept: Sendable, Equatable {
        /// The key could not be had; nothing was touched.
        case key(AudioKeyStoreError)
        /// The copy did not check out; the format 1 folder stays and the conversion is tried
        /// again at the next run.
        case checkFailed
        /// The original's manifest has damage, a chunk with no line, or a newer format.
        case notConvertible
        /// The original's owner is still there.
        case inUse
        /// A combination of folders no step makes.
        case unexpectedFolders
        case file(CaptureFileError)
    }

    public struct Outcome: Sendable, Equatable {
        public var converted: [String] = []
        public var kept: [String: Kept] = [:]
    }

    /// Converts every format 1 recording in `files` and resolves every conversion a stop left.
    public static func convertAll(_ captureSwitch: ChunkedCaptureSwitch, atRest: CaptureAtRest, files: CaptureFileSystem) throws -> Outcome {
        guard captureSwitch.isOn else { throw CaptureError.switchedOff }
        var outcome = Outcome()
        guard files.isDirectory(.root) else { return outcome }
        var ids: Set<String> = []
        for name in try files.list(.root) {
            for prefix in [sealingPrefix, unsealedPrefix] where name.hasPrefix(prefix) { ids.insert(String(name.dropFirst(prefix.count))) }
            if RecordingFolder.isRecordingId(name), (try? format(of: CapturePath.root.appending(name)!, id: name, files: files)) == ManifestFormat.plainVersion {
                ids.insert(name)
            }
        }
        for id in ids.sorted() where RecordingFolder.isRecordingId(id) {
            do {
                if try convert(id, atRest: atRest, files: files) { outcome.converted.append(id) }
            } catch let kept as KeptError {
                outcome.kept[id] = kept.reason
            } catch CaptureError.key(let error) {
                outcome.kept[id] = .key(error)
            } catch let error as CaptureFileError {
                outcome.kept[id] = .file(error)
            } catch CaptureError.file(let error) {
                outcome.kept[id] = .file(error)
            } catch {
                outcome.kept[id] = .file(.io(id, 0))
            }
        }
        return outcome
    }

    struct KeptError: Error {
        let reason: Kept
    }

    /// The format of the manifest in `folder`: its begin line's version, 2 when a `key` line
    /// verified with the begin line lost, nil when neither says.
    static func format(of folder: CapturePath, id: String, files: CaptureFileSystem) throws -> Int64? {
        guard let manifest = folder.appending(RecordingFolder.manifest), files.isDirectory(folder) else { return nil }
        let state = ManifestReplay.replay(try files.readAll(manifest), identity: ManifestIdentity(id)).state
        if let header = state.header { return header.version }
        return state.keyId != nil ? ManifestFormat.version : nil
    }

    /// One recording: true when it ends converted by this run.
    static func convert(_ id: String, atRest: CaptureAtRest, files: CaptureFileSystem) throws -> Bool {
        guard let keys = atRest.keys else { throw KeptError(reason: .key(.unavailable)) }
        let original = RecordingFolder.folder(id)!
        let sealing = CapturePath.root.appending(sealingPrefix + id)!
        let unsealed = CapturePath.root.appending(unsealedPrefix + id)!
        let hasOriginal = files.isDirectory(original), hasSealing = files.isDirectory(sealing), hasUnsealed = files.isDirectory(unsealed)
        let originalFormat = hasOriginal ? try format(of: original, id: id, files: files) : nil
        switch (hasOriginal, hasUnsealed) {
        case (true, false) where originalFormat == ManifestFormat.plainVersion:
            if hasSealing { try SealedFolder.remove(sealing, files: files) }
            return try fromC1(id, original: original, sealing: sealing, unsealed: unsealed, keys: keys, files: files)
        case (false, true):
            if hasSealing, try check(copy: sealing, against: unsealed, id: id, keys: keys, files: files, unchanged: nil) {
                try files.rename(sealing, to: original)
                try files.syncDirectory(.root)
                try SealedFolder.remove(unsealed, files: files)
                return true
            }
            try files.rename(unsealed, to: original)
            try files.syncDirectory(.root)
            if hasSealing { try SealedFolder.remove(sealing, files: files) }
            return try fromC1(id, original: original, sealing: sealing, unsealed: unsealed, keys: keys, files: files)
        case (true, true) where originalFormat == ManifestFormat.version && !hasSealing:
            try SealedFolder.remove(unsealed, files: files)
            return true
        case (true, false) where originalFormat == ManifestFormat.version && !hasSealing:
            return false
        default:
            throw KeptError(reason: .unexpectedFolders)
        }
    }

    private static func fromC1(_ id: String, original: CapturePath, sealing: CapturePath, unsealed: CapturePath, keys: any RecordingKeySource,
                               files: CaptureFileSystem) throws -> Bool {
        guard let lockPath = original.appending(RecordingFolder.lock), let manifest = original.appending(RecordingFolder.manifest) else {
            throw KeptError(reason: .notConvertible)
        }
        guard let lock = try files.lock(lockPath) else { throw KeptError(reason: .inUse) }
        var locked = true
        defer { if locked { files.unlock(lock) } }
        let bytes = try files.readAll(manifest)
        let replay = ManifestReplay.replay(bytes, identity: ManifestIdentity(id))
        guard replay.damage.isEmpty, replay.tornTailBytes == 0, replay.writable, let header = replay.state.header,
              header.version == ManifestFormat.plainVersion,
              Set(try RecordingFolder.chunksWithAudio(id, files: files).keys).isSubset(of: Set(replay.state.pieces.keys))
        else { throw KeptError(reason: .notConvertible) }
        // C5 removes the original whole, so it must hold only what its manifest and these
        // steps account for: an unknown or sealed file is left, and the recording reported.
        guard try onlyAccountedFiles(original, files: files) else { throw KeptError(reason: .notConvertible) }
        let snapshot = try fileTimes(original, files: files)
        // C1: the key first; nothing is touched without it.
        let made = try keys.newRecording(id)
        try files.makeDirectory(sealing)
        try files.syncDirectory(.root)
        try SealedFolder.writeKeyFile(made.keyFile, in: sealing, files: files)
        guard let audio = sealing.appending(RecordingFolder.audio), let copyManifest = sealing.appending(RecordingFolder.manifest) else {
            throw KeptError(reason: .notConvertible)
        }
        try files.makeDirectory(audio)
        let out = try files.create(copyManifest)
        defer { files.close(out) }
        try files.syncDirectory(sealing)
        let identity = ManifestIdentity(id)
        func line(_ entry: ManifestEntry, _ sequence: Int) throws {
            try files.write(out, ManifestLine.encode(entry, sequence: sequence, identity: identity))
            try files.sync(out)
        }
        for (sequence, entry) in try entries(bytes, identity: identity) {
            switch entry {
            case .begin(var begin):
                begin.version = ManifestFormat.version
                try line(.begin(begin), 0)
                try line(.key(made.seal.dek), 1)
            case .piece(let index, let range, _, let rate, _):
                guard let path = audio.appending(RecordingFolder.chunkName(index)) else { throw KeptError(reason: .notConvertible) }
                try SealedChunkCopy.write(path: path, folder: audio, seal: made.seal, index: index, rate: rate, files: files) { emit in
                    try forEachPlainBlock(index: index, of: original, samples: range.length, files: files, emit)
                }
                try line(entry, sequence + 1)
            default:
                try line(entry, sequence + 1)
            }
        }
        // C2.
        guard try check(copy: sealing, against: original, id: id, keys: keys, files: files, unchanged: snapshot) else {
            try SealedFolder.remove(sealing, files: files)
            throw KeptError(reason: .checkFailed)
        }
        files.unlock(lock)
        locked = false
        // C3, C4, C5.
        try files.rename(original, to: unsealed)
        try files.syncDirectory(.root)
        try files.rename(sealing, to: original)
        try files.syncDirectory(.root)
        try SealedFolder.remove(unsealed, files: files)
        return true
    }

    /// True when `folder` holds only its manifest, its lock, and an audio folder of plain
    /// chunk files (or files too short to hold a header), and nothing else.
    static func onlyAccountedFiles(_ folder: CapturePath, files: CaptureFileSystem) throws -> Bool {
        let allowed: Set<String> = [RecordingFolder.manifest, RecordingFolder.lock, RecordingFolder.audio]
        guard Set(try files.list(folder)).isSubset(of: allowed) else { return false }
        guard let audio = folder.appending(RecordingFolder.audio) else { return false }
        guard files.isDirectory(audio) else { return !(try files.list(folder)).contains(RecordingFolder.audio) }
        for name in try files.list(audio) {
            guard RecordingFolder.chunkIndex(name) != nil, let path = audio.appending(name), !files.isDirectory(path) else { return false }
            let size = try files.size(path)
            let prefix = try files.read(path, at: 0, count: AudioSealLayout.headerBytes)
            switch AudioSealLayout.inspect(prefix: prefix, fileSize: size) {
            case .plain, .empty: continue
            case .garbage where size < Int64(CAFAudio.headerBytes) && Array("caff".utf8).starts(with: prefix.prefix(4)):
                // A plain chunk whose header a stop cut short: no audio, and the format's own.
                continue
            default: return false
            }
        }
        return true
    }

    /// The verified lines of a manifest in sequence order, one per sequence number.
    static func entries(_ bytes: [UInt8], identity: ManifestIdentity) throws -> [(Int, ManifestEntry)] {
        var out: [Int: ManifestEntry] = [:]
        for line in ManifestReplay.split(bytes[...]).lines {
            if let (sequence, entry) = ManifestLine.decode(bytes[line.range], identity: identity), out[sequence] == nil { out[sequence] = entry }
        }
        return out.keys.sorted().map { ($0, out[$0]!) }
    }

    /// Reads `samples` 16-bit samples of plain chunk `index` of `folder`, a second at a time.
    private static func forEachPlainBlock(index: Int, of folder: CapturePath, samples: Int64, files: CaptureFileSystem,
                                          _ body: ([UInt8]) throws -> Void) throws {
        guard let path = folder.appending(RecordingFolder.audio)?.appending(RecordingFolder.chunkName(index)) else {
            throw KeptError(reason: .notConvertible)
        }
        let size = try files.size(path)
        guard let info = CAFAudio.parse(try files.read(path, at: 0, count: CAFAudio.headerBytes), fileSize: size), CAFAudio.isChunk(info),
              info.frames >= samples
        else { throw KeptError(reason: .notConvertible) }
        var done: Int64 = 0
        while done < samples {
            let block = min(samples - done, info.rate)
            let raw = try files.read(path, at: info.dataOffset + done * 2, count: Int(block * 2))
            guard raw.count == Int(block * 2) else { throw KeptError(reason: .notConvertible) }
            try body(raw)
            done += block
        }
    }

    /// Size and modification time of every file of a folder, one level of subfolders deep.
    static func fileTimes(_ folder: CapturePath, files: CaptureFileSystem) throws -> [String: [Int64]] {
        var out: [String: [Int64]] = [:]
        for name in try files.list(folder) where name != RecordingFolder.lock {
            guard let path = folder.appending(name) else { continue }
            if files.isDirectory(path) {
                for inner in try files.list(path) {
                    guard let file = path.appending(inner) else { continue }
                    out[name + "/" + inner] = [try files.size(file), try files.modifiedMs(file)]
                }
            } else {
                out[name] = [try files.size(path), try files.modifiedMs(path)]
            }
        }
        return out
    }

    /// C2: the sealed copy against the plain original.
    static func check(copy: CapturePath, against original: CapturePath, id: String, keys: any RecordingKeySource, files: CaptureFileSystem,
                      unchanged: [String: [Int64]]?) throws -> Bool {
        let identity = ManifestIdentity(id)
        guard let copyManifest = copy.appending(RecordingFolder.manifest), let originalManifest = original.appending(RecordingFolder.manifest),
              (try? files.size(copyManifest)) != nil
        else { return false }
        let mine = ManifestReplay.replay(try files.readAll(copyManifest), identity: identity)
        let theirs = ManifestReplay.replay(try files.readAll(originalManifest), identity: identity)
        let a = mine.state, b = theirs.state
        guard mine.damage.isEmpty, mine.tornTailBytes == 0, a.isSealed, a.recording == b.recording, a.pieces == b.pieces,
              a.pauses == b.pauses, a.pauseTimesMs == b.pauseTimesMs, a.resumeTimesMs == b.resumeTimesMs, a.parts == b.parts,
              a.ingested == b.ingested, a.endSample == b.endSample, a.rate == b.rate
        else { return false }
        let seal: any RecordingSeal
        do {
            seal = try SealedFolder.openKey(in: copy, id: id, keyLine: a.keyId, keys: keys.asAtRestKeys, files: files)
        } catch CaptureError.sealed {
            return false
        }
        for piece in a.orderedPieces {
            guard case .success(let opened) = try SealedFolder.readChunk(piece.index, in: copy, seal: seal, rate: a.rate, mode: a.header?.mode,
                                                                        files: files),
                  case .success(let samples) = opened.audio(forLineOf: Int(piece.range.length) * 2, open: false)
            else { return false }
            var crc = CRC32.start
            try forEachPlainBlock(index: piece.index, of: original, samples: piece.range.length, files: files) { crc = CRC32.update(crc, $0[...]) }
            guard CRC32.finish(crc) == CRC32.checksum(samples) else { return false }
        }
        if let unchanged, try fileTimes(original, files: files) != unchanged { return false }
        return true
    }
}

extension RecordingKeySource {
    var asAtRestKeys: (any RecordingKeySource)? { self }
}
