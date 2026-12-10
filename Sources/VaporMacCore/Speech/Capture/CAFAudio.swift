// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// Chunk files are Core Audio Format files of 16-bit little-endian mono PCM. Each is written
// with its data size unknown (-1), which the format allows for a final data chunk, so a file
// cut short by a crash is still read up to its last whole sample, and a closed file needs no
// second write. 16-bit PCM is half the size of the Float32 recovery file it replaces: 115 MB
// an hour at 16 kHz. The samples are plain PCM at rest until audio is sealed; see
// `ChunkedCaptureSwitch`.

public enum CAFAudio {
    /// 'caff' header, 'desc' chunk, 'data' chunk header, and its edit count.
    public static let headerBytes = 8 + 12 + 32 + 12 + 4

    /// What a file's header says about its audio.
    public struct Info: Sendable, Equatable {
        public var rate: Int64
        public var channels: Int
        public var bitsPerChannel: Int
        public var isFloat: Bool
        public var littleEndian: Bool
        /// Where the samples begin.
        public var dataOffset: Int64
        /// The bytes of samples, from the header, or to the end of the file when unknown.
        public var dataBytes: Int64

        /// Bytes in one frame of all channels.
        public var bytesPerFrame: Int { channels * bitsPerChannel / 8 }
        /// Whole frames in the file.
        public var frames: Int64 { bytesPerFrame > 0 ? dataBytes / Int64(bytesPerFrame) : 0 }
    }

    /// The header of a chunk file at `rate`, with the data size unknown.
    public static func header(rate: Int64) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(headerBytes)
        out += Array("caff".utf8) + [0, 1, 0, 0]
        out += Array("desc".utf8) + bigEndian(UInt64(32))
        out += bigEndian(Double(rate).bitPattern)
        out += Array("lpcm".utf8)
        out += bigEndian(UInt32(2))  // little-endian signed integers
        out += bigEndian(UInt32(2))  // bytes per packet
        out += bigEndian(UInt32(1))  // frames per packet
        out += bigEndian(UInt32(1))  // channels
        out += bigEndian(UInt32(16))  // bits per channel
        out += Array("data".utf8) + bigEndian(UInt64.max)
        out += [0, 0, 0, 0]  // edit count
        return out
    }

    /// Reads the header of a file of `fileSize` bytes whose first bytes are `prefix`. Nil when
    /// it is not linear PCM this code can read. Any input is safe: no arithmetic traps.
    public static func parse(_ prefix: [UInt8], fileSize: Int64) -> Info? {
        guard prefix.count >= 8, Array(prefix[0..<4]) == Array("caff".utf8), prefix[4] == 0, prefix[5] == 1 else { return nil }
        var at = 8
        var desc: (rate: Int64, flags: UInt32, channels: Int, bits: Int)?
        for _ in 0..<64 {
            guard at <= prefix.count - 12 else { return nil }
            let type = String(decoding: prefix[at..<(at + 4)], as: UTF8.self)
            let size = Int64(bitPattern: readBig(prefix, at + 4, 8))
            let body = at + 12
            if type == "desc" {
                guard size == 32, body + 32 <= prefix.count else { return nil }
                let rate = Double(bitPattern: readBig(prefix, body, 8))
                guard String(decoding: prefix[(body + 8)..<(body + 12)], as: UTF8.self) == "lpcm",
                      rate.isFinite, rate >= 1, rate <= 1_000_000, rate == rate.rounded()
                else { return nil }
                let flags = UInt32(readBig(prefix, body + 12, 4))
                let channels = Int(readBig(prefix, body + 24, 4)), bits = Int(readBig(prefix, body + 28, 4))
                guard (1...8).contains(channels), [16, 32].contains(bits) else { return nil }
                desc = (Int64(rate), flags, channels, bits)
            } else if type == "data" {
                guard let desc, fileSize >= Int64(body) + 4 else { return nil }
                let offset = Int64(body) + 4
                let rest = fileSize - offset
                // -1 is unknown; a writer cut short may leave 0.
                let declared = size < 4 ? rest : size - 4
                guard declared >= 0 else { return nil }
                let isFloat = desc.flags & 1 != 0
                guard !isFloat || desc.bits == 32 else { return nil }
                return Info(rate: desc.rate, channels: desc.channels, bitsPerChannel: desc.bits, isFloat: isFloat,
                            littleEndian: desc.flags & 2 != 0, dataOffset: offset, dataBytes: min(declared, rest))
            }
            guard size >= 0, size <= Int64(prefix.count), body + Int(size) <= prefix.count else { return nil }
            at = body + Int(size)
        }
        return nil
    }

    /// Whether `info` is a chunk file this code writes.
    public static func isChunk(_ info: Info) -> Bool {
        info.channels == 1 && info.bitsPerChannel == 16 && !info.isFloat && info.littleEndian
            && info.dataOffset == Int64(headerBytes) && ManifestFormat.rates.contains(info.rate)
    }

    private static func bigEndian<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }

    private static func readBig(_ bytes: [UInt8], _ at: Int, _ count: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in at..<(at + count) { value = value << 8 | UInt64(bytes[index]) }
        return value
    }
}

/// Names in a recording's working folder, `<root>/<id>/`.
public enum RecordingFolder {
    public static let manifest = "manifest.jsonl"
    public static let audio = "audio"
    /// Held by the process that owns the recording; a scan that can take it knows the owner
    /// is gone.
    public static let lock = "owner.lock"

    /// `c000123.caf`: six digits at least.
    public static func chunkName(_ index: Int) -> String {
        let digits = String(index)
        return "c" + String(repeating: "0", count: max(0, 6 - digits.count)) + digits + ".caf"
    }

    /// The index of a chunk file's name, or nil for any other name. Only the spelling
    /// `chunkName` gives is a chunk.
    public static func chunkIndex(_ name: String) -> Int? {
        guard name.hasPrefix("c"), name.hasSuffix(".caf"), name.utf8.count <= 16 else { return nil }
        let digits = String(name.dropFirst().dropLast(4))
        guard let index = Int(digits), index >= 0, index <= ManifestFormat.maxIndex, chunkName(index) == name else { return nil }
        return index
    }

    /// Whether `id` names a recording: `rec_` and 1 to 40 letters or digits.
    public static func isRecordingId(_ id: String) -> Bool { ManifestLine.validId(id) }

    static func folder(_ id: String) -> CapturePath? {
        guard isRecordingId(id) else { return nil }
        return CapturePath.root.appending(id)
    }

    static func manifestPath(_ id: String) -> CapturePath? { folder(id)?.appending(manifest) }
    static func audioPath(_ id: String) -> CapturePath? { folder(id)?.appending(audio) }
    static func lockPath(_ id: String) -> CapturePath? { folder(id)?.appending(lock) }
    static func chunkPath(_ id: String, _ index: Int) -> CapturePath? { audioPath(id)?.appending(chunkName(index)) }

    /// The chunk indices in a recording's audio folder.
    static func chunksOnDisk(_ id: String, files: CaptureFileSystem) throws -> Set<Int> {
        guard let audio = audioPath(id), files.isDirectory(audio) else { return [] }
        return Set(try files.list(audio).compactMap(chunkIndex))
    }

    /// The chunks that hold at least one whole sample, with their samples and rate. An
    /// empty or header-only file is no piece and is left out (and left on disk).
    static func chunksWithAudio(_ id: String, files: CaptureFileSystem) throws -> [Int: (samples: Int64, rate: Int64?)] {
        var out: [Int: (samples: Int64, rate: Int64?)] = [:]
        for index in try chunksOnDisk(id, files: files) {
            let chunk = try samples(inChunk: index, of: id, files: files)
            if chunk.samples > 0 { out[index] = chunk }
        }
        return out
    }

    /// The whole samples in chunk `index`, read from its header and size; 0 for a file too
    /// short to hold a header, or one that is not a chunk file.
    static func samples(inChunk index: Int, of id: String, files: CaptureFileSystem) throws -> (samples: Int64, rate: Int64?) {
        guard let path = chunkPath(id, index) else { return (0, nil) }
        let size = try files.size(path)
        let prefix = try files.read(path, at: 0, count: CAFAudio.headerBytes)
        guard let info = CAFAudio.parse(prefix, fileSize: size), CAFAudio.isChunk(info) else { return (0, nil) }
        return (info.frames, info.rate)
    }
}
