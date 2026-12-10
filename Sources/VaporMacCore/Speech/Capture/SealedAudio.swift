// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// How the capture code reaches sealing: a recording's key in memory, and the sealed files of
// a folder read back with it. The key store and the sealer need CryptoKit; the capture code
// builds on every platform, so it holds them behind the two small protocols below.
//
// `CaptureAtRest` says how audio reaches the disk. A shipped build can only make `.sealed`,
// from a key store; no key store exists in a shipped build yet (the data-protection keychain
// item is the device key mechanism's to give), so nothing is sealed or captured until it
// does. `plainForTesting`, the format 1 writer of plain chunks, is compiled only in debug
// builds and is internal, so only this module's tests can name it, as `onForTesting` is.

#if canImport(CryptoKit)
import CryptoKit
#endif

/// How a capture, a recovery, a migration, or a conversion writes audio.
public struct CaptureAtRest: Sendable {
    let keys: (any RecordingKeySource)?

    private init(keys: (any RecordingKeySource)?) {
        self.keys = keys
    }

    #if canImport(CryptoKit)
    /// Sealed files under a recording key per recording, wrapped by `store`.
    public static func sealed(_ store: any AudioKeyStore) -> CaptureAtRest {
        CaptureAtRest(keys: StoreRecordingKeys(store: store))
    }
    #endif

    #if DEBUG
    /// Format 1: plain 16-bit chunks, as written before sealing. For this module's tests only:
    /// absent from release builds, internal to the module.
    static let plainForTesting = CaptureAtRest(keys: nil)
    #endif
}

/// A recording's key in memory: seals new files for it and opens its files.
protocol RecordingSeal: AnyObject {
    var dek: AudioKeyId { get }
    /// A writer for a new file; it draws the file's salt itself.
    func writer(_ fields: AudioSealFields) throws -> any AudioSegmentSink
    func open(_ bytes: [UInt8]) -> Result<AudioOpened, AudioSealFailure>
}

/// One sealed file's writer, as the capture code uses it.
protocol AudioSegmentSink: AnyObject {
    var headerBytes: [UInt8] { get }
    var segmentSize: Int { get }
    func segment(_ plaintext: [UInt8]) throws -> [UInt8]
    func finish(_ rest: [UInt8]) throws -> [UInt8]
    func fail()
}

/// Recording keys from a key store.
protocol RecordingKeySource: Sendable {
    /// S1: the wrapping key's id (making the first key if there is none), a new recording
    /// key and its id, and the wrapped key file's bytes; nothing on disk.
    func newRecording(_ id: String) throws -> (keyFile: [UInt8], seal: any RecordingSeal)
    /// The key in a recording's `key.seal`.
    func open(keyFile: [UInt8], recording: String) throws -> any RecordingSeal
}

#if canImport(CryptoKit)
struct StoreRecordingKeys: RecordingKeySource {
    let store: any AudioKeyStore

    func newRecording(_ id: String) throws -> (keyFile: [UInt8], seal: any RecordingSeal) {
        do {
            let kek = try store.wrappingKey(create: true)
            let key = SymmetricKey(size: .bits256)
            var generator = SystemRandomNumberGenerator()
            let dek = AudioKeyId.random(using: &generator)
            let keyFile = try store.wrap(key, dek: dek, under: kek, recording: id)
            guard keyFile.count == AudioSealLayout.keyFileBytes else { throw CaptureError.sealed(.keyFile) }
            return (keyFile, SymmetricRecordingSeal(key: key, dek: dek, recording: id))
        } catch let error as AudioKeyStoreError {
            throw CaptureError.key(error)
        }
    }

    func open(keyFile: [UInt8], recording: String) throws -> any RecordingSeal {
        do {
            let opened = try store.unwrap(keyFile, recording: recording)
            return SymmetricRecordingSeal(key: opened.key, dek: opened.dek, recording: recording)
        } catch let error as AudioKeyStoreError {
            throw CaptureError.key(error)
        } catch let error as AudioSealFailure {
            throw CaptureError.sealed(error)
        }
    }
}

final class SymmetricRecordingSeal: RecordingSeal {
    let dek: AudioKeyId
    private let key: SymmetricKey
    private let recording: String

    init(key: SymmetricKey, dek: AudioKeyId, recording: String) {
        self.key = key
        self.dek = dek
        self.recording = recording
    }

    func writer(_ fields: AudioSealFields) throws -> any AudioSegmentSink {
        do {
            return SealWriterSink(try AudioSealWriter(fields: fields, key: key, recording: recording))
        } catch {
            throw CaptureError.sealed(error)
        }
    }

    func open(_ bytes: [UInt8]) -> Result<AudioOpened, AudioSealFailure> {
        AudioSeal.open(bytes, key: key, recording: recording)
    }
}

/// An `AudioSealWriter` as the capture code holds it.
final class SealWriterSink: AudioSegmentSink {
    let writer: AudioSealWriter

    init(_ writer: AudioSealWriter) {
        self.writer = writer
    }

    var headerBytes: [UInt8] { writer.headerBytes }
    var segmentSize: Int { writer.fields.segmentSize }

    func segment(_ plaintext: [UInt8]) throws -> [UInt8] {
        do { return try writer.segment(plaintext) } catch { throw CaptureError.sealed(.tooManySegments) }
    }

    func finish(_ rest: [UInt8]) throws -> [UInt8] {
        do { return try writer.finish(rest) } catch { throw CaptureError.sealed(.tooManySegments) }
    }

    func fail() {
        writer.fail()
    }
}
#endif

/// A sealed chunk read back with its recording's key: the samples it can prove.
struct ProvenChunk: Sendable, Equatable {
    var index: Int
    /// Samples in its verified prefix, and in its final segment when it is complete.
    var samples: Int64
    var rate: Int64
    /// It holds its final segment.
    var complete: Bool
}

/// The sealed files of a recording's folder.
enum SealedFolder {
    /// Writes `key.seal` into `folder`: created exclusively, its 88 bytes written and forced,
    /// then the folder forced (S3).
    static func writeKeyFile(_ bytes: [UInt8], in folder: CapturePath, files: CaptureFileSystem) throws {
        guard let path = folder.appending(AudioSealLayout.keyFileName) else { throw CaptureError.invalidId }
        let file = try files.create(path)
        defer { files.close(file) }
        try files.write(file, bytes)
        try files.sync(file)
        try files.syncDirectory(folder)
    }

    /// The recording key of `folder`, from its `key.seal`, checked against the manifest's
    /// `key` line when it has one.
    static func openKey(in folder: CapturePath, id: String, keyLine: AudioKeyId?, keys: (any RecordingKeySource)?,
                        files: CaptureFileSystem) throws -> any RecordingSeal {
        guard let keys else { throw CaptureError.key(.unavailable) }
        guard let path = folder.appending(AudioSealLayout.keyFileName) else { throw CaptureError.invalidId }
        let size = (try? files.size(path)) ?? -1
        guard size == Int64(AudioSealLayout.keyFileBytes) else { throw CaptureError.sealed(.keyFile) }
        let seal = try keys.open(keyFile: try files.read(path, at: 0, count: AudioSealLayout.keyFileBytes), recording: id)
        if let keyLine, keyLine != seal.dek { throw CaptureError.sealed(.otherRecordingKey(seal.dek)) }
        return seal
    }

    /// Reads chunk `index` of `folder` and checks its header against its use: a chunk of
    /// this name, under this key, at `rate` when known, with channels the mode allows.
    static func readChunk(_ index: Int, in folder: CapturePath, seal: any RecordingSeal, rate: Int64?, mode: RecordingMode?,
                          files: CaptureFileSystem) throws -> Result<AudioOpened, AudioSealFailure> {
        guard let audio = folder.appending(RecordingFolder.audio), let path = audio.appending(RecordingFolder.chunkName(index)) else {
            return .failure(.useMismatch)
        }
        let size = try files.size(path)
        let prefix = try files.read(path, at: 0, count: AudioSealLayout.headerBytes)
        if case .sealed(let header) = AudioSealLayout.inspect(prefix: prefix, fileSize: size) {
            if let failure = useFailure(header.fields, index: index, seal: seal, rate: rate, mode: mode) { return .failure(failure) }
        }
        switch try boundedChunk(path, files: files) {
        case .failure(let failure): return .failure(failure)
        case .success(let bytes): return seal.open(bytes)
        }
    }

    /// The bytes of a sealed chunk, read only when its size is no more than its header's
    /// longest piece needs: a planted or corrupted file of any size is refused before it is
    /// read, never read whole into memory.
    static func boundedChunk(_ path: CapturePath, files: CaptureFileSystem) throws -> Result<[UInt8], AudioSealFailure> {
        let size = try files.size(path)
        let prefix = try files.read(path, at: 0, count: AudioSealLayout.headerBytes)
        switch AudioSealLayout.inspect(prefix: prefix, fileSize: size) {
        case .sealed(let header):
            let fields = header.fields
            let most = AudioSealLayout.sealedSize(plaintextBytes: Int(ManifestFormat.maxPieceSamples(rate: fields.rate)) * 2 * fields.channels,
                                                  segmentSize: fields.segmentSize)
            guard size <= Int64(most) else { return .failure(.tooManySegments) }
            return .success(try files.read(path, at: 0, count: Int(size)))
        case .sealedNewer(let version): return .failure(.newerVersion(version))
        default:
            // Not this format's chunk: only its header is needed to say so.
            guard size <= Int64(AudioSealLayout.headerBytes) else { return .failure(.badHeader) }
            return .success(prefix)
        }
    }

    static func useFailure(_ fields: AudioSealFields, index: Int, seal: any RecordingSeal, rate: Int64?, mode: RecordingMode?) -> AudioSealFailure? {
        if fields.dek != seal.dek { return .otherRecordingKey(fields.dek) }
        guard fields.kind == .chunk, fields.index == index else { return .useMismatch }
        if let rate, fields.rate != rate { return .useMismatch }
        switch mode {
        case .prompt: if fields.channels != 1 { return .useMismatch }
        case .meeting, nil: break
        }
        return nil
    }

    /// The chunks of `folder` above `named` that prove at least one sample, and every file
    /// above `named` that does not open, with why. Nothing is changed on disk.
    static func provenChunks(in folder: CapturePath, id: String, seal: any RecordingSeal, rate: Int64?, mode: RecordingMode?,
                             above named: Int, files: CaptureFileSystem) throws -> (proven: [Int: ProvenChunk], unreadable: [Int: AudioSealFailure]) {
        var proven: [Int: ProvenChunk] = [:]
        var unreadable: [Int: AudioSealFailure] = [:]
        for index in try chunkIndices(in: folder, files: files) where index > named {
            switch try readChunk(index, in: folder, seal: seal, rate: rate, mode: mode, files: files) {
            case .failure(let failure):
                // A file shorter than its header holds no audio; it is no failure.
                let size = try files.size(chunkPath(folder, index))
                if failure != .badHeader || size >= Int64(AudioSealLayout.headerBytes) {
                    unreadable[index] = failure
                }
            case .success(let opened):
                if case .damaged(let segment) = opened.state {
                    unreadable[index] = .damaged(segment: segment)
                    continue
                }
                let fields = opened.header.fields
                let bytes = opened.state == .complete ? opened.plaintext.count : opened.verifiedSegments * fields.segmentSize
                let samples = Int64(bytes / (2 * fields.channels))
                if samples > 0 { proven[index] = ProvenChunk(index: index, samples: samples, rate: fields.rate, complete: opened.state == .complete) }
            }
        }
        return (proven, unreadable)
    }

    /// The open piece of a sealed recording: the chunk file with the highest index, when it
    /// is above every named index and proves at least one sample. A lower file that no line
    /// names is a live chunk whose write or force failed before any segment it could name;
    /// a `gap` line counts its samples, so it gets no line.
    static func openPiece(in folder: CapturePath, seal: any RecordingSeal, rate: Int64?, mode: RecordingMode?, named: Int,
                          files: CaptureFileSystem) throws -> ProvenChunk? {
        guard let top = try chunkIndices(in: folder, files: files).max(), top > named,
              case .success(let opened) = try readChunk(top, in: folder, seal: seal, rate: rate, mode: mode, files: files)
        else { return nil }
        if case .damaged = opened.state { return nil }
        let fields = opened.header.fields
        let bytes = opened.state == .complete ? opened.plaintext.count : opened.verifiedSegments * fields.segmentSize
        let samples = Int64(bytes / (2 * fields.channels))
        return samples > 0 ? ProvenChunk(index: top, samples: samples, rate: fields.rate, complete: opened.state == .complete) : nil
    }

    /// The samples a sealed folder can prove: those its verified `piece` lines name whose
    /// chunk files open to give them.
    static func provenNamedSamples(in folder: CapturePath, id: String, state: ManifestState, seal: any RecordingSeal,
                                   files: CaptureFileSystem) throws -> Int64 {
        var total: Int64 = 0
        for piece in state.orderedPieces {
            guard case .success(let opened) = try readChunk(piece.index, in: folder, seal: seal, rate: state.rate, mode: state.header?.mode,
                                                           files: files),
                  case .success = opened.audio(forLineOf: Int(piece.range.length) * 2 * opened.header.fields.channels, open: piece.kind == .open)
            else { continue }
            total += piece.range.length
        }
        return total
    }

    static func chunkIndices(in folder: CapturePath, files: CaptureFileSystem) throws -> Set<Int> {
        guard let audio = folder.appending(RecordingFolder.audio), files.isDirectory(audio) else { return [] }
        return Set(try files.list(audio).compactMap(RecordingFolder.chunkIndex))
    }

    static func chunkPath(_ folder: CapturePath, _ index: Int) -> CapturePath {
        folder.appending(RecordingFolder.audio)!.appending(RecordingFolder.chunkName(index))!
    }

    /// Removes a folder of the recordings root that its owner may remove: `key.seal` first,
    /// then the rest (one level of subfolders), then the folder, forcing the root.
    static func remove(_ folder: CapturePath, files: CaptureFileSystem) throws {
        guard files.isDirectory(folder) else { return }
        if let key = folder.appending(AudioSealLayout.keyFileName), (try? files.size(key)) != nil {
            try files.remove(key)
            try files.syncDirectory(folder)
        }
        for name in try files.list(folder) {
            guard let path = folder.appending(name) else { continue }
            if files.isDirectory(path) {
                for inner in try files.list(path) {
                    if let file = path.appending(inner) { try files.remove(file) }
                }
            }
            try files.remove(path)
        }
        try files.remove(folder)
        try files.syncDirectory(.root)
    }
}
