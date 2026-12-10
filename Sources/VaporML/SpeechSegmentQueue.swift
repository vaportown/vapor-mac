// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation

/// A single reader on the dictation actor drains committed PCM in capture order.
/// The file has no directory entry after creation, including if the process crashes.
final class SpeechSegmentQueue {
    private let file: FileHandle
    private var head: UInt64 = 0
    private var tail: UInt64 = 0

    init(in directory: URL) throws {
        var path = directory.appendingPathComponent("segments-XXXXXX").path.utf8CString
        let descriptor = path.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        self.file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let removed = path.withUnsafeBufferPointer { unlink($0.baseAddress!) }
        guard removed == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func append(_ samples: [Float]) throws {
        var count = UInt32(samples.count).littleEndian
        try file.seek(toOffset: tail)
        try withUnsafeBytes(of: &count) { try file.write(contentsOf: Data($0)) }
        try samples.withUnsafeBytes { try file.write(contentsOf: Data($0)) }
        tail = try file.offset()
    }

    func pop(maxFrames: Int) throws -> [Float]? {
        guard head < tail else { return nil }
        try file.seek(toOffset: head)
        let headerSize = MemoryLayout<UInt32>.size
        let header = try readExactly(headerSize)
        let frames = Int(header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
        guard (1...maxFrames).contains(frames) else { throw CocoaError(.fileReadCorruptFile) }
        let length = frames * MemoryLayout<Float>.stride
        let bytes = try readExactly(length)
        var samples = [Float](repeating: 0, count: frames)
        _ = samples.withUnsafeMutableBytes { bytes.copyBytes(to: $0) }
        head = try file.offset()
        return samples
    }
    private func readExactly(_ count: Int) throws -> Data {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            guard let part = try file.read(upToCount: count - data.count), !part.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            data.append(part)
        }
        return data
    }

}
