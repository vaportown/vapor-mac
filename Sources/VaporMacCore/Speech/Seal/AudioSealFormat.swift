// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// The sealed audio file format, version 1: the byte layouts, their bounds, and the reading
// rule, without any key. Everything in this file is pure and runs on Linux too; sealing and
// opening, which need CryptoKit, are in `AudioSeal.swift`.
//
// A sealed file is an 80-byte header, then segments. Each segment is the AES-256-GCM
// ciphertext of `S` plaintext bytes (the last one, marked final, of 0 to `S - 1`) followed by
// its 16-byte tag. The file key and a 7-byte nonce prefix come from HKDF-SHA-256 over the
// recording key with the file's own random salt; the nonce of segment i is the prefix, i as
// 4 bytes big-endian, and a final byte (`01` for the last segment, `00` otherwise). Each
// segment's associated data is the header, the recording id, i, and the final byte.
//
// Integers are big-endian. The header:
//
//     0  8  magic 89 56 41 55 44 0D 0A 1A
//     8  1  format version, 1
//     9  1  kind: 1 chunk, 2 piece, 3 part
//    10  1  algorithm, 1
//    11  1  flags, 0
//    12  2  header length, 80
//    14  2  reserved, 0
//    16  4  segment size S
//    20  4  index      24  4  first      28  4  last
//    32  4  rate       36  1  channels   37  1  codec   38  1  bits   39  1  reserved, 0
//    40  8  dek_id (the recording key's id)
//    48 32  salt
//
// The wrapped recording key, `key.seal`, 88 bytes:
//
//     0  8  magic 89 56 4B 45 59 0D 0A 1A
//     8  1  format version, 1      9  1  algorithm, 1      10  2  reserved, 0
//    12  8  kek_id (the device audio key that wraps it)
//    20  8  dek_id
//    28 12  nonce     40 32  the recording key, encrypted     72 16  tag
//
// Its associated data is bytes 0 to 27, then the recording id's length and bytes.

/// Why a key store cannot give a key.
public enum AudioKeyStoreError: Error, Sendable, Equatable {
    /// No real store in this build or on this platform: no entitlement, Linux, or a test
    /// double told to answer so.
    case unavailable
    /// The device has not been unlocked since it started; try again after an unlock.
    case locked
    /// No index, or no key with that id.
    case missing
    /// The system refused (access group, signature, authentication), or the index item is
    /// malformed. Never taken as "no index", so a damaged index never makes a second first key.
    case denied
}

/// Why a sealed file, or a `key.seal`, was not opened or not used.
public enum AudioSealFailure: Error, Sendable, Equatable {
    /// Made by a newer Vapor: read-only, never opened, cut, or appended to.
    case newerVersion(UInt8)
    /// The header breaks a bound of the format.
    case badHeader
    /// The header disagrees with the file's name, its manifest line, or the recording.
    case useMismatch
    /// Sealed under another recording's key.
    case otherRecordingKey(AudioKeyId)
    /// A whole segment after the first failing one opens, or the final segment opens after a
    /// failure: kept and reported at the first failing segment.
    case damaged(segment: Int)
    /// More than `AudioSealLayout.maxSegments` segments.
    case tooManySegments
    /// The verified audio is shorter than the manifest line needs.
    case shorterThanLine
    /// A `key.seal` that is malformed, names another recording, or fails its tag.
    case keyFile
    /// The key store could not give the key.
    case key(AudioKeyStoreError)
}

/// What a sealed file holds.
public enum AudioSealKind: UInt8, Sendable, Equatable, CaseIterable {
    /// A live 16-bit PCM chunk, `audio/c<n>.caf`.
    case chunk = 1
    /// An encoded 30-second piece, `audio/e<n>`.
    case piece = 2
    /// Encoded pieces joined into a part, `audio/p<n>`.
    case part = 3

    /// The letter its file name starts with.
    public var nameLetter: Character {
        switch self {
        case .chunk: return "c"
        case .piece: return "e"
        case .part: return "p"
        }
    }
}

/// The audio inside a sealed file.
public enum AudioSealCodec: UInt8, Sendable, Equatable, CaseIterable {
    /// Raw 16-bit little-endian PCM, channels interleaved, no container (chunks only).
    case pcm16 = 1
    /// Opus in CAF (pieces and parts only).
    case opusCAF = 2
    /// AAC in M4A (pieces and parts only).
    case aacM4A = 3
}

/// Every header field but the salt, which the sealer draws itself for each file.
public struct AudioSealFields: Sendable, Equatable {
    public var kind: AudioSealKind
    /// Plaintext bytes in each segment but the last.
    public var segmentSize: Int
    public var index: Int
    public var first: Int
    public var last: Int
    /// Samples a second, one of `ManifestFormat.rates`.
    public var rate: Int64
    public var channels: Int
    public var codec: AudioSealCodec
    public var bits: Int
    /// The recording key the file is sealed under.
    public var dek: AudioKeyId

    public init(kind: AudioSealKind, segmentSize: Int, index: Int, first: Int, last: Int, rate: Int64, channels: Int,
                codec: AudioSealCodec, bits: Int, dek: AudioKeyId) {
        self.kind = kind
        self.segmentSize = segmentSize
        self.index = index
        self.first = first
        self.last = last
        self.rate = rate
        self.channels = channels
        self.codec = codec
        self.bits = bits
        self.dek = dek
    }

    /// A live chunk: a fifth of a second of 16-bit PCM in each segment.
    public static func chunk(index: Int, rate: Int64, channels: Int, dek: AudioKeyId) -> AudioSealFields {
        AudioSealFields(kind: .chunk, segmentSize: AudioSealLayout.chunkSegmentSize(rate: rate, channels: channels), index: index, first: index,
                        last: index, rate: rate, channels: channels, codec: .pcm16, bits: 16, dek: dek)
    }

    /// An encoded piece.
    public static func piece(index: Int, codec: AudioSealCodec, rate: Int64, channels: Int, dek: AudioKeyId) -> AudioSealFields {
        AudioSealFields(kind: .piece, segmentSize: AudioSealLayout.encodedSegmentSize, index: index, first: index, last: index, rate: rate,
                        channels: channels, codec: codec, bits: 0, dek: dek)
    }

    /// A part joining pieces `pieces`.
    public static func part(index: Int, pieces: ClosedRange<Int>, codec: AudioSealCodec, rate: Int64, channels: Int,
                            dek: AudioKeyId) -> AudioSealFields {
        AudioSealFields(kind: .part, segmentSize: AudioSealLayout.encodedSegmentSize, index: index, first: pieces.lowerBound,
                        last: pieces.upperBound, rate: rate, channels: channels, codec: codec, bits: 0, dek: dek)
    }

    /// Whether a reader would take a header with these fields ("Header bounds and use").
    public var isWithinBounds: Bool {
        guard ManifestFormat.rates.contains(rate), (1...2).contains(channels) else { return false }
        let indices = [index, first, last]
        guard indices.allSatisfy({ (0...ManifestFormat.maxIndex).contains($0) }) else { return false }
        switch kind {
        case .chunk:
            guard codec == .pcm16, bits == 16, segmentSize == AudioSealLayout.chunkSegmentSize(rate: rate, channels: channels) else { return false }
        case .piece, .part:
            guard codec != .pcm16, bits == 0, segmentSize == AudioSealLayout.encodedSegmentSize else { return false }
        }
        switch kind {
        case .chunk, .piece:
            return index == first && first == last
        case .part:
            return first <= last && last - first < PartGrouping.piecesPerPart
        }
    }
}

/// A header as it is on disk: the fields and the file's salt.
public struct AudioSealHeader: Sendable, Equatable {
    public var fields: AudioSealFields
    public var salt: [UInt8]

    /// The 80 bytes. The fields must be within bounds and the salt 32 bytes.
    public var bytes: [UInt8] {
        var out: [UInt8] = AudioSealLayout.magic
        out += [AudioSealLayout.version, fields.kind.rawValue, AudioSealLayout.algorithm, 0]
        out += AudioSealLayout.be16(UInt16(AudioSealLayout.headerBytes)) + [0, 0]
        out += AudioSealLayout.be32(UInt32(fields.segmentSize))
        out += AudioSealLayout.be32(UInt32(fields.index)) + AudioSealLayout.be32(UInt32(fields.first)) + AudioSealLayout.be32(UInt32(fields.last))
        out += AudioSealLayout.be32(UInt32(fields.rate))
        out += [UInt8(fields.channels), fields.codec.rawValue, UInt8(fields.bits), 0]
        out += fields.dek.bytes
        out += salt
        return out
    }

    /// Reads the first 80 bytes of a file, refusing before any size is used: `newerVersion`
    /// for a version above 1, `badHeader` for anything else out of bounds.
    public static func parse(_ bytes: some Collection<UInt8>) -> Result<AudioSealHeader, AudioSealFailure> {
        let b = Array(bytes.prefix(AudioSealLayout.headerBytes))
        guard b.count == AudioSealLayout.headerBytes, Array(b[0..<8]) == AudioSealLayout.magic else { return .failure(.badHeader) }
        if b[8] > AudioSealLayout.version { return .failure(.newerVersion(b[8])) }
        guard b[8] == AudioSealLayout.version, let kind = AudioSealKind(rawValue: b[9]), b[10] == AudioSealLayout.algorithm, b[11] == 0,
              AudioSealLayout.read16(b, 12) == UInt16(AudioSealLayout.headerBytes), AudioSealLayout.read16(b, 14) == 0, b[39] == 0,
              let codec = AudioSealCodec(rawValue: b[37]), let dek = AudioKeyId(Array(b[40..<48]))
        else { return .failure(.badHeader) }
        let fields = AudioSealFields(kind: kind, segmentSize: Int(AudioSealLayout.read32(b, 16)), index: Int(AudioSealLayout.read32(b, 20)),
                                     first: Int(AudioSealLayout.read32(b, 24)), last: Int(AudioSealLayout.read32(b, 28)),
                                     rate: Int64(AudioSealLayout.read32(b, 32)), channels: Int(b[36]), codec: codec, bits: Int(b[38]), dek: dek)
        guard fields.isWithinBounds else { return .failure(.badHeader) }
        return .success(AudioSealHeader(fields: fields, salt: Array(b[48..<80])))
    }
}

/// What the file is a reader was given, said by its first bytes and its size alone.
public enum AudioFileClass: Sendable, Equatable {
    /// Sealed in this format, with a header that passes its bounds.
    case sealed(AudioSealHeader)
    /// Sealed by a newer Vapor: kept, read-only.
    case sealedNewer(UInt8)
    /// The sealed magic, and a header that breaks its bounds: kept, reported, never opened.
    case sealedBadHeader
    /// The sealed magic and fewer than 80 bytes: holds no audio; its index counts as used.
    case sealedShort
    /// A plain Core Audio file from before sealing.
    case plain(CAFAudio.Info)
    /// Zero bytes: holds no audio; its index counts as used.
    case empty
    /// Neither magic: reported as damaged and kept.
    case garbage
}

/// The reading rule's outcome for a file whose whole segments and final segment were tried.
public enum AudioReadState: Sendable, Equatable {
    /// Every segment opens and the last is final.
    case complete
    /// A verified prefix and then a torn tail: bytes that open as nothing. Not damage.
    case unfinished
    /// Something opens after the first failure; reported at that failure.
    case damaged(segment: Int)
}

/// A sealed file opened by the reading rule: only what verified.
public struct AudioOpened: Sendable, Equatable {
    public var header: AudioSealHeader
    /// The verified prefix's plaintext, and the final segment's when the file is complete.
    public var plaintext: [UInt8]
    public var state: AudioReadState
    /// Whole segments in the verified prefix.
    public var verifiedSegments: Int
    /// Bytes after the verified prefix: the torn tail of an unfinished file, or everything
    /// from the first failing segment of a damaged one. Kept on disk, never returned.
    public var tornTailBytes: Int

    public init(header: AudioSealHeader, plaintext: [UInt8], state: AudioReadState, verifiedSegments: Int, tornTailBytes: Int) {
        self.header = header
        self.plaintext = plaintext
        self.state = state
        self.verifiedSegments = verifiedSegments
        self.tornTailBytes = tornTailBytes
    }

    /// The plaintext a manifest line may name from this file: with an `open` line, at least
    /// `bytes` in whole verified segments, of which the first `bytes` are given; with any other
    /// line, a complete file of exactly `bytes`. Nothing that did not verify is returned.
    public func audio(forLineOf bytes: Int, open: Bool) -> Result<ArraySlice<UInt8>, AudioSealFailure> {
        if case .damaged(let segment) = state { return .failure(.damaged(segment: segment)) }
        if open {
            let whole = verifiedSegments * header.fields.segmentSize
            guard bytes > 0, whole >= bytes else { return .failure(.shorterThanLine) }
            return .success(plaintext[0..<bytes])
        }
        guard state == .complete, plaintext.count >= bytes else { return .failure(.shorterThanLine) }
        guard plaintext.count == bytes else { return .failure(.useMismatch) }
        return .success(plaintext[...])
    }
}

/// Sizes, constants, and arithmetic of the format.
public enum AudioSealLayout {
    public static let magic: [UInt8] = [0x89, 0x56, 0x41, 0x55, 0x44, 0x0D, 0x0A, 0x1A]
    public static let keyFileMagic: [UInt8] = [0x89, 0x56, 0x4B, 0x45, 0x59, 0x0D, 0x0A, 0x1A]
    public static let version: UInt8 = 1
    public static let algorithm: UInt8 = 1
    public static let headerBytes = 80
    public static let tagBytes = 16
    public static let saltBytes = 32
    public static let keyFileBytes = 88
    /// A file has at most this many segments; a reader refuses more.
    public static let maxSegments = 1 << 20
    /// Pieces and parts.
    public static let encodedSegmentSize = 65_536
    /// HKDF's info for a file key.
    public static let fileKeyInfo: [UInt8] = Array("vapor-audio-file-v1".utf8)
    /// HKDF output: a 32-byte AES-256 key, then a 7-byte nonce prefix.
    public static let fileKeyOutputBytes = 39
    public static let noncePrefixBytes = 7
    /// The key file's name in a recording's folder.
    public static let keyFileName = "key.seal"

    /// A fifth of a second of 16-bit audio: rate × channels × 2 / 5.
    public static func chunkSegmentSize(rate: Int64, channels: Int) -> Int {
        Int(max(0, rate) * Int64(max(0, channels)) * 2 / 5)
    }

    /// Bytes on disk for `plaintextBytes` sealed in segments of `segmentSize`.
    public static func sealedSize(plaintextBytes: Int, segmentSize: Int) -> Int {
        let whole = plaintextBytes / segmentSize
        return headerBytes + whole * (segmentSize + tagBytes) + (plaintextBytes - whole * segmentSize) + tagBytes
    }

    /// A file's whole segments W and the remainder R, from its size: `body = size - 80`,
    /// `W = body / (S + 16)`, `R = body mod (S + 16)`. Nil when the file is shorter than its
    /// header, or would hold more segments than the format allows.
    public static func segments(fileSize: Int64, segmentSize: Int) -> (whole: Int, rest: Int)? {
        guard fileSize >= Int64(headerBytes), segmentSize > 0 else { return nil }
        let body = fileSize - Int64(headerBytes)
        let slot = Int64(segmentSize + tagBytes)
        let whole = body / slot, rest = body % slot
        guard whole + (rest > 0 ? 1 : 0) <= Int64(maxSegments) else { return nil }
        return (Int(whole), Int(rest))
    }

    /// The nonce of a segment.
    public static func nonce(prefix: [UInt8], index: Int, final: Bool) -> [UInt8] {
        prefix + be32(UInt32(index)) + [final ? 1 : 0]
    }

    /// The bytes before a segment's index in its associated data: the header and the
    /// recording id, with its length.
    public static func associatedDataPrefix(header: [UInt8], recording: String) -> [UInt8] {
        let id = Array(recording.utf8)
        return header + [UInt8(id.count)] + id
    }

    /// A segment's associated data.
    public static func associatedData(prefix: [UInt8], index: Int, final: Bool) -> [UInt8] {
        prefix + be32(UInt32(index)) + [final ? 1 : 0]
    }

    /// Whether `recording` can be bound into associated data: `rec_` and 1 to 40 letters or
    /// digits, the manifest's id.
    public static func isRecordingId(_ recording: String) -> Bool { ManifestLine.validId(recording) }

    /// What a file is, from its first bytes and its size; no key is used and nothing is
    /// allocated by a size the bytes give.
    public static func inspect(prefix: [UInt8], fileSize: Int64) -> AudioFileClass {
        if fileSize <= 0 { return .empty }
        let head = Array(prefix.prefix(min(prefix.count, magic.count)))
        if !head.isEmpty, head == Array(magic.prefix(head.count)) {
            if prefix.count > 8, prefix[8] > version { return .sealedNewer(prefix[8]) }
            guard fileSize >= Int64(headerBytes), prefix.count >= headerBytes else {
                return fileSize < Int64(headerBytes) ? .sealedShort : .sealedBadHeader
            }
            switch AudioSealHeader.parse(prefix) {
            case .success(let header): return .sealed(header)
            case .failure(.newerVersion(let v)): return .sealedNewer(v)
            case .failure: return .sealedBadHeader
            }
        }
        if let info = CAFAudio.parse(prefix, fileSize: fileSize) { return .plain(info) }
        return .garbage
    }

    /// The reading rule over the outcomes of trying each whole segment (`wholeOpens`, in
    /// order) and the last `R` bytes as the final segment (`finalOpens`, false when
    /// `R` is under 16). The verified prefix is the whole segments before the first failure.
    public static func readState(wholeOpens: [Bool], finalOpens: Bool) -> (state: AudioReadState, verified: Int) {
        let verified = wholeOpens.firstIndex(of: false) ?? wholeOpens.count
        if verified == wholeOpens.count { return (finalOpens ? .complete : .unfinished, verified) }
        if finalOpens || wholeOpens[verified...].contains(true) { return (.damaged(segment: verified), verified) }
        return (.unfinished, verified)
    }

    /// Whether a header's fields agree with the name of the file that holds it: the kind
    /// with the name's letter, and the index with the name's number.
    public static func nameAgrees(_ fields: AudioSealFields, name: String) -> Bool {
        guard let letter = name.first, letter == fields.kind.nameLetter else { return false }
        let digits = String(name.dropFirst().prefix { $0.isASCII && $0.isNumber })
        guard digits.count <= 7, let number = Int(digits), name.dropFirst(1 + digits.count).hasPrefix(".") else { return false }
        let canonical = String(number)
        return digits == String(repeating: "0", count: max(0, 6 - canonical.count)) + canonical && number == fields.index
    }

    static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    static func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
    static func read16(_ b: [UInt8], _ at: Int) -> UInt16 { UInt16(b[at]) << 8 | UInt16(b[at + 1]) }
    static func read32(_ b: [UInt8], _ at: Int) -> UInt32 {
        UInt32(b[at]) << 24 | UInt32(b[at + 1]) << 16 | UInt32(b[at + 2]) << 8 | UInt32(b[at + 3])
    }
}

/// The wrapped recording key file, `key.seal`, as bytes: its layout and associated data.
/// Wrapping and unwrapping are the key store's (`AudioKeyStore`).
public struct AudioKeyFileLayout: Sendable, Equatable {
    public var kek: AudioKeyId
    public var dek: AudioKeyId
    public var nonce: [UInt8]
    public var ciphertext: [UInt8]
    public var tag: [UInt8]

    public init(kek: AudioKeyId, dek: AudioKeyId, nonce: [UInt8], ciphertext: [UInt8], tag: [UInt8]) {
        self.kek = kek
        self.dek = dek
        self.nonce = nonce
        self.ciphertext = ciphertext
        self.tag = tag
    }

    /// Bytes 0 to 27: magic to `dek_id`.
    public static func boundBytes(kek: AudioKeyId, dek: AudioKeyId) -> [UInt8] {
        AudioSealLayout.keyFileMagic + [AudioSealLayout.version, AudioSealLayout.algorithm, 0, 0] + kek.bytes + dek.bytes
    }

    /// The associated data: bytes 0 to 27, then the recording id's length and bytes.
    public static func associatedData(kek: AudioKeyId, dek: AudioKeyId, recording: String) -> [UInt8] {
        let id = Array(recording.utf8)
        return boundBytes(kek: kek, dek: dek) + [UInt8(id.count)] + id
    }

    public var bytes: [UInt8] { Self.boundBytes(kek: kek, dek: dek) + nonce + ciphertext + tag }

    /// Nil unless `bytes` is exactly 88 bytes of this layout with every fixed byte right.
    public static func parse(_ bytes: [UInt8]) -> AudioKeyFileLayout? {
        guard bytes.count == AudioSealLayout.keyFileBytes, Array(bytes[0..<8]) == AudioSealLayout.keyFileMagic,
              bytes[8] == AudioSealLayout.version, bytes[9] == AudioSealLayout.algorithm, bytes[10] == 0, bytes[11] == 0,
              let kek = AudioKeyId(Array(bytes[12..<20])), let dek = AudioKeyId(Array(bytes[20..<28]))
        else { return nil }
        return AudioKeyFileLayout(kek: kek, dek: dek, nonce: Array(bytes[28..<40]), ciphertext: Array(bytes[40..<72]), tag: Array(bytes[72..<88]))
    }

    /// The `kek_id` of a key file's first 20 bytes, without reading the rest.
    public static func kek(of prefix: [UInt8]) -> AudioKeyId? {
        guard prefix.count >= 20, Array(prefix[0..<8]) == AudioSealLayout.keyFileMagic else { return nil }
        return AudioKeyId(Array(prefix[12..<20]))
    }
}
