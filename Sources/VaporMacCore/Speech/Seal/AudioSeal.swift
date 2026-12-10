// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// Sealing and opening audio files and wrapped recording keys, with CryptoKit (HKDF-SHA-256
// and AES-256-GCM). No primitive is written here; the layouts are in `AudioSealFormat.swift`.
//
// Every file key belongs to exactly one writer. The salt that names it is drawn here, from
// the system's random source, inside `AudioSealWriter`'s initialiser and inside `seal`; no
// public operation takes a salt or a header, so a caller cannot reuse a file key by copying
// an earlier file's header. A writer numbers its segments itself from 0 and consumes an
// index when it seals, whether or not the bytes reach the disk; after `fail()` or `finish`
// it seals nothing more. The one operation that takes a salt, for the known-answer vectors,
// is compiled only when `AUDIO_SEAL_TEST_SALT` is defined, which the package does for debug
// builds alone.
//
// Keys: CryptoKit's `SymmetricKey` clears its bytes when it is released. A recording key
// opened from `key.seal` passes through one `Data` from `AES.GCM.open`, which is zeroed
// after the key is made from it. Plaintext samples are not cleared.

#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// Where device audio keys live, and how a recording key is wrapped under one. The real
/// store (the data-protection keychain) is not built yet; until it is, chunked capture stays
/// off and nothing stands in for it.
public protocol AudioKeyStore: Sendable {
    /// The key new recording keys are wrapped under: the pending key if the index names one,
    /// else the current key. With `create`, makes the first key and the index only when the
    /// store answered `missing` for the index; `locked`, `unavailable`, and `denied` make
    /// nothing.
    func wrappingKey(create: Bool) throws(AudioKeyStoreError) -> AudioKeyId
    /// The 88-byte `key.seal` for `recordingKey`, whose id is `dek`, under device audio key
    /// `kek`, which must be the index's current or pending key (else `missing`).
    func wrap(_ recordingKey: SymmetricKey, dek: AudioKeyId, under kek: AudioKeyId, recording: String) throws(AudioKeyStoreError) -> [UInt8]
    /// Opens a `key.seal` with the device audio key it names, whatever its role. Throws
    /// `AudioKeyStoreError` when the store cannot give that key, and
    /// `AudioSealFailure.keyFile` when the file is malformed, names another recording, or
    /// fails its tag.
    func unwrap(_ keyFile: [UInt8], recording: String) throws -> (key: SymmetricKey, dek: AudioKeyId, kek: AudioKeyId)
}

/// Wrapping a recording key under a device audio key, for key stores: AES-256-GCM with a
/// random 96-bit nonce for each wrap and the key file's associated data.
public enum AudioKeyFile {
    /// The 88 bytes of `key.seal`.
    public static func wrap(_ recordingKey: SymmetricKey, dek: AudioKeyId, kek: AudioKeyId, under deviceKey: SymmetricKey,
                            recording: String) throws(AudioSealFailure) -> [UInt8] {
        try wrap(recordingKey, dek: dek, kek: kek, under: deviceKey, recording: recording, nonce: AES.GCM.Nonce())
    }

    #if AUDIO_SEAL_TEST_SALT
    /// The known-answer entry: a wrap with a given nonce. Absent from release builds.
    public static func wrap(_ recordingKey: SymmetricKey, dek: AudioKeyId, kek: AudioKeyId, under deviceKey: SymmetricKey, recording: String,
                            nonce: [UInt8]) throws(AudioSealFailure) -> [UInt8] {
        guard let nonce = try? AES.GCM.Nonce(data: nonce) else { throw .keyFile }
        return try wrap(recordingKey, dek: dek, kek: kek, under: deviceKey, recording: recording, nonce: nonce)
    }
    #endif

    private static func wrap(_ recordingKey: SymmetricKey, dek: AudioKeyId, kek: AudioKeyId, under deviceKey: SymmetricKey, recording: String,
                             nonce: AES.GCM.Nonce) throws(AudioSealFailure) -> [UInt8] {
        guard recordingKey.bitCount == 256, deviceKey.bitCount == 256, AudioSealLayout.isRecordingId(recording) else { throw .keyFile }
        let ad = AudioKeyFileLayout.associatedData(kek: kek, dek: dek, recording: recording)
        let box: AES.GCM.SealedBox
        do {
            box = try recordingKey.withUnsafeBytes { try AES.GCM.seal($0, using: deviceKey, nonce: nonce, authenticating: ad) }
        } catch {
            throw .keyFile
        }
        return AudioKeyFileLayout(kek: kek, dek: dek, nonce: Array(nonce), ciphertext: Array(box.ciphertext), tag: Array(box.tag)).bytes
    }

    /// The recording key in `keyFile`, opened with `deviceKey`, or `keyFile` when the bytes
    /// are malformed, bound to another recording, or fail the tag.
    public static func unwrap(_ keyFile: [UInt8], recording: String, deviceKey: SymmetricKey) throws(AudioSealFailure) -> SymmetricKey {
        guard AudioSealLayout.isRecordingId(recording), let layout = AudioKeyFileLayout.parse(keyFile),
              let nonce = try? AES.GCM.Nonce(data: layout.nonce),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: layout.ciphertext, tag: layout.tag)
        else { throw .keyFile }
        let ad = AudioKeyFileLayout.associatedData(kek: layout.kek, dek: layout.dek, recording: recording)
        guard var opened = try? AES.GCM.open(box, using: deviceKey, authenticating: ad) else { throw .keyFile }
        defer { opened.resetBytes(in: 0..<opened.count) }
        guard opened.count == 32 else { throw .keyFile }
        return SymmetricKey(data: opened)
    }
}

/// Sealing and opening whole audio files.
public enum AudioSeal {
    /// The file key and nonce prefix for a salt: HKDF-SHA-256 with the recording key as input
    /// key material, the salt as salt, and `vapor-audio-file-v1` as info, 39 bytes.
    static func fileKey(recordingKey: SymmetricKey, salt: [UInt8]) -> (key: SymmetricKey, prefix: [UInt8]) {
        let derived = HKDF<SHA256>.deriveKey(inputKeyMaterial: recordingKey, salt: salt, info: AudioSealLayout.fileKeyInfo,
                                             outputByteCount: AudioSealLayout.fileKeyOutputBytes)
        return derived.withUnsafeBytes { raw in
            (SymmetricKey(data: UnsafeRawBufferPointer(rebasing: raw[0..<32])), Array(raw[32..<39]))
        }
    }

    /// A whole file of `plaintext` sealed under `key` for `recording`, with a salt drawn
    /// here. For pieces and parts, which are sealed in one call into a new file.
    public static func seal(_ plaintext: [UInt8], fields: AudioSealFields, key: SymmetricKey, recording: String) throws(AudioSealFailure) -> [UInt8] {
        try sealWhole(plaintext, writer: AudioSealWriter(fields: fields, key: key, recording: recording))
    }

    #if AUDIO_SEAL_TEST_SALT
    /// The known-answer entry: `seal` with a given salt. Absent from release builds; only
    /// the vectors' tests call it.
    public static func seal(_ plaintext: [UInt8], fields: AudioSealFields, salt: [UInt8], key: SymmetricKey,
                            recording: String) throws(AudioSealFailure) -> [UInt8] {
        try sealWhole(plaintext, writer: AudioSealWriter(fields: fields, salt: salt, key: key, recording: recording))
    }
    #endif

    private static func sealWhole(_ plaintext: [UInt8], writer: AudioSealWriter) throws(AudioSealFailure) -> [UInt8] {
        let size = writer.fields.segmentSize
        guard (plaintext.count / size) + 1 <= AudioSealLayout.maxSegments else { throw .tooManySegments }
        var out = writer.headerBytes
        out.reserveCapacity(AudioSealLayout.sealedSize(plaintextBytes: plaintext.count, segmentSize: size))
        var at = 0
        do {
            while plaintext.count - at >= size {
                out += try writer.segment(Array(plaintext[at..<(at + size)]))
                at += size
            }
            out += try writer.finish(Array(plaintext[at...]))
        } catch {
            throw .tooManySegments
        }
        return out
    }

    /// Opens a whole file by the reading rule: the header is checked before any key is used
    /// or any size allocated, then every segment is tried.
    public static func open(_ bytes: [UInt8], key: SymmetricKey, recording: String) -> Result<AudioOpened, AudioSealFailure> {
        open(size: Int64(bytes.count), key: key, recording: recording) { offset, count in
            let start = Int(min(Int64(bytes.count), offset))
            return Array(bytes[start..<min(bytes.count, start + count)])
        }
    }

    /// Opens a file through `read(offset, count)`, by the reading rule.
    public static func open(size: Int64, key: SymmetricKey, recording: String,
                            read: (Int64, Int) throws -> [UInt8]) -> Result<AudioOpened, AudioSealFailure> {
        switch SegmentOpener.make(size: size, key: key, recording: recording, read: read) {
        case .failure(let failure): return .failure(failure)
        case .success(let opener):
            var plaintext: [UInt8] = []
            var outcomes: [Bool] = []
            outcomes.reserveCapacity(opener.whole)
            for index in 0..<opener.whole {
                if let segment = opener.segment(index, read: read) {
                    if !outcomes.contains(false) { plaintext += segment }
                    outcomes.append(true)
                } else {
                    outcomes.append(false)
                }
            }
            let final = opener.finalSegment(read: read)
            let (state, verified) = AudioSealLayout.readState(wholeOpens: outcomes, finalOpens: final != nil)
            if state == .complete, let final { plaintext += final }
            let prefixEnd = Int64(AudioSealLayout.headerBytes) + Int64(verified) * Int64(opener.slot)
            let torn = state == .complete ? 0 : Int(size - prefixEnd)
            return .success(AudioOpened(header: opener.header, plaintext: plaintext, state: state, verifiedSegments: verified, tornTailBytes: torn))
        }
    }
}

/// Opens single segments of one file.
struct SegmentOpener {
    let header: AudioSealHeader
    let key: SymmetricKey
    let prefix: [UInt8]
    let adPrefix: [UInt8]
    let whole: Int
    let rest: Int
    let size: Int64

    var slot: Int { header.fields.segmentSize + AudioSealLayout.tagBytes }

    static func make(size: Int64, key: SymmetricKey, recording: String,
                     read: (Int64, Int) throws -> [UInt8]) -> Result<SegmentOpener, AudioSealFailure> {
        guard AudioSealLayout.isRecordingId(recording) else { return .failure(.useMismatch) }
        guard let first = try? read(0, AudioSealLayout.headerBytes) else { return .failure(.badHeader) }
        let header: AudioSealHeader
        switch AudioSealLayout.inspect(prefix: first, fileSize: size) {
        case .sealed(let parsed): header = parsed
        case .sealedNewer(let version): return .failure(.newerVersion(version))
        default: return .failure(.badHeader)
        }
        guard let (whole, rest) = AudioSealLayout.segments(fileSize: size, segmentSize: header.fields.segmentSize) else {
            return .failure(.tooManySegments)
        }
        let derived = AudioSeal.fileKey(recordingKey: key, salt: header.salt)
        return .success(SegmentOpener(header: header, key: derived.key, prefix: derived.prefix,
                                      adPrefix: AudioSealLayout.associatedDataPrefix(header: first, recording: recording),
                                      whole: whole, rest: rest, size: size))
    }

    /// Whole segment `index` opened with final `00`, or nil.
    func segment(_ index: Int, read: (Int64, Int) throws -> [UInt8]) -> [UInt8]? {
        let offset = Int64(AudioSealLayout.headerBytes) + Int64(index) * Int64(slot)
        guard let bytes = try? read(offset, slot), bytes.count == slot else { return nil }
        return open(bytes, index: index, final: false)
    }

    /// The last `R` bytes opened as the final segment, or nil.
    func finalSegment(read: (Int64, Int) throws -> [UInt8]) -> [UInt8]? {
        guard rest >= AudioSealLayout.tagBytes else { return nil }
        let offset = Int64(AudioSealLayout.headerBytes) + Int64(whole) * Int64(slot)
        guard let bytes = try? read(offset, rest), bytes.count == rest else { return nil }
        return open(bytes, index: whole, final: true)
    }

    private func open(_ bytes: [UInt8], index: Int, final: Bool) -> [UInt8]? {
        let cut = bytes.count - AudioSealLayout.tagBytes
        guard let nonce = try? AES.GCM.Nonce(data: AudioSealLayout.nonce(prefix: prefix, index: index, final: final)),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: bytes[0..<cut], tag: bytes[cut...]),
              let plain = try? AES.GCM.open(box, using: key, authenticating: AudioSealLayout.associatedData(prefix: adPrefix, index: index, final: final))
        else { return nil }
        return Array(plain)
    }
}

/// Seals one file segment by segment: the only way a segment is sealed. It draws the
/// file's salt itself, numbers segments from 0, consumes an index with each call, and after
/// `finish` or `fail` refuses everything. A class, so no copy of it can seal an index twice.
public final class AudioSealWriter {
    /// Why the writer sealed nothing.
    public enum Refusal: Error, Sendable, Equatable {
        /// `finish` or `fail` was called.
        case ended
        /// `segment` takes exactly `S` bytes, `finish` fewer.
        case wrongLength
        /// The file would hold more than `AudioSealLayout.maxSegments` segments.
        case full
    }

    public let fields: AudioSealFields
    /// The 80 header bytes, with the salt this writer drew.
    public let headerBytes: [UInt8]
    private let key: SymmetricKey
    private let prefix: [UInt8]
    private let adPrefix: [UInt8]
    /// The next segment's index: every index below it is consumed.
    public private(set) var segmentsSealed = 0
    public private(set) var ended = false

    /// A writer for a new file, with a salt drawn from `SystemRandomNumberGenerator`.
    public convenience init(fields: AudioSealFields, key: SymmetricKey, recording: String) throws(AudioSealFailure) {
        var generator = SystemRandomNumberGenerator()
        var salt: [UInt8] = []
        salt.reserveCapacity(AudioSealLayout.saltBytes)
        for _ in 0..<(AudioSealLayout.saltBytes / 8) {
            let word = generator.next()
            for shift in stride(from: 56, through: 0, by: -8) { salt.append(UInt8(truncatingIfNeeded: word >> UInt64(shift))) }
        }
        try self.init(fields: fields, salt: salt, key: key, recording: recording)
    }

    #if AUDIO_SEAL_TEST_SALT
    /// The known-answer entry for a writer. Absent from release builds.
    public convenience init(fields: AudioSealFields, testSalt salt: [UInt8], key: SymmetricKey, recording: String) throws(AudioSealFailure) {
        try self.init(fields: fields, salt: salt, key: key, recording: recording)
    }
    #endif

    fileprivate init(fields: AudioSealFields, salt: [UInt8], key: SymmetricKey, recording: String) throws(AudioSealFailure) {
        guard fields.isWithinBounds, salt.count == AudioSealLayout.saltBytes else { throw .badHeader }
        guard key.bitCount == 256, AudioSealLayout.isRecordingId(recording) else { throw .useMismatch }
        self.fields = fields
        headerBytes = AudioSealHeader(fields: fields, salt: salt).bytes
        let derived = AudioSeal.fileKey(recordingKey: key, salt: salt)
        self.key = derived.key
        prefix = derived.prefix
        adPrefix = AudioSealLayout.associatedDataPrefix(header: headerBytes, recording: recording)
    }

    /// Seals the next segment, which holds exactly `S` bytes, with final `00`.
    public func segment(_ plaintext: [UInt8]) throws(Refusal) -> [UInt8] {
        guard !ended else { throw .ended }
        guard plaintext.count == fields.segmentSize else { throw .wrongLength }
        guard segmentsSealed < AudioSealLayout.maxSegments - 1 else { throw .full }
        return seal(plaintext, final: false)
    }

    /// Seals the final segment, which holds 0 to `S - 1` bytes; the writer then ends.
    public func finish(_ rest: [UInt8]) throws(Refusal) -> [UInt8] {
        guard !ended else { throw .ended }
        guard rest.count < fields.segmentSize else { throw .wrongLength }
        guard segmentsSealed < AudioSealLayout.maxSegments else { throw .full }
        ended = true
        return seal(rest, final: true)
    }

    /// After a failed or short write or force: the writer seals nothing more.
    public func fail() {
        ended = true
    }

    private func seal(_ plaintext: [UInt8], final: Bool) -> [UInt8] {
        let index = segmentsSealed
        // Consumed before sealing, so no path can seal this index again.
        segmentsSealed += 1
        let nonce = try! AES.GCM.Nonce(data: AudioSealLayout.nonce(prefix: prefix, index: index, final: final))
        let box = try! AES.GCM.seal(plaintext, using: key, nonce: nonce,
                                    authenticating: AudioSealLayout.associatedData(prefix: adPrefix, index: index, final: final))
        return Array(box.ciphertext) + Array(box.tag)
    }
}

/// Random access to a sealed file's verified plaintext, up to the length a manifest line
/// names: the file is classified by the reading rule once, then each read opens only the
/// segments it touches and keeps the last one.
public final class AudioSealReader {
    public let header: AudioSealHeader
    public let state: AudioReadState
    /// The plaintext bytes that may be read.
    public let length: Int
    private let opener: SegmentOpener
    private let read: (Int64, Int) throws -> [UInt8]
    private var cached: (index: Int, bytes: [UInt8])?

    /// The bytes a manifest line names, and whether its cut is `open`.
    public struct Line: Sendable, Equatable {
        public var bytes: Int
        public var open: Bool
        public init(bytes: Int, open: Bool) {
            self.bytes = bytes
            self.open = open
        }
    }

    /// Fails as `open` does, and by the line's rule, the same as
    /// `AudioOpened.audio(forLineOf:open:)`: an `open` line needs at least its bytes in
    /// verified whole segments; any other line needs the file complete, with exactly its
    /// bytes. A file whose final segment is missing is cut, never whole, whatever its line
    /// says. With no line, the verified bytes are served.
    public init(size: Int64, read: @escaping (Int64, Int) throws -> [UInt8], key: SymmetricKey, recording: String,
                line: Line?) throws(AudioSealFailure) {
        let opener: SegmentOpener
        switch SegmentOpener.make(size: size, key: key, recording: recording, read: read) {
        case .failure(let failure): throw failure
        case .success(let made): opener = made
        }
        var outcomes: [Bool] = []
        for index in 0..<opener.whole { outcomes.append(opener.segment(index, read: read) != nil) }
        let final = opener.finalSegment(read: read)
        let (state, verified) = AudioSealLayout.readState(wholeOpens: outcomes, finalOpens: final != nil)
        if case .damaged(let segment) = state { throw .damaged(segment: segment) }
        let whole = verified * opener.header.fields.segmentSize
        let available = whole + (state == .complete ? final?.count ?? 0 : 0)
        if let line {
            if line.open {
                guard line.bytes > 0, whole >= line.bytes else { throw .shorterThanLine }
            } else {
                guard state == .complete, available >= line.bytes else { throw .shorterThanLine }
                guard available == line.bytes else { throw .useMismatch }
            }
        }
        header = opener.header
        self.state = state
        length = line?.bytes ?? available
        self.opener = opener
        self.read = read
    }

    /// Up to `count` verified bytes from plaintext offset `at`.
    public func read(at offset: Int, count: Int) throws(AudioSealFailure) -> [UInt8] {
        guard offset >= 0, count >= 0, offset < length else { return [] }
        let end = offset + min(count, length - offset)
        let size = header.fields.segmentSize
        var out: [UInt8] = []
        out.reserveCapacity(end - offset)
        var at = offset
        while at < end {
            let index = at / size
            let segment = try bytes(of: index)
            let from = at - index * size
            let take = min(end - at, segment.count - from)
            guard take > 0 else { throw .shorterThanLine }
            out += segment[from..<(from + take)]
            at += take
        }
        return out
    }

    private func bytes(of index: Int) throws(AudioSealFailure) -> [UInt8] {
        if let cached, cached.index == index { return cached.bytes }
        let opened = index < opener.whole ? opener.segment(index, read: read) : opener.finalSegment(read: read)
        guard let opened else { throw .damaged(segment: index) }
        cached = (index, opened)
        return opened
    }
}
#endif
