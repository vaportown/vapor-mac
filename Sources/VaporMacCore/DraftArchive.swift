// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Small drafts retain their original bytes. Large drafts use one atomically
/// replaced file with bounded records, so a corrupt length cannot allocate a
/// file-sized buffer. The payload for a paired draft is already sealed.
enum DraftArchive {
    private static let marker = Data("VaporDraftChunks1\n".utf8)
    private static let chunkSize = 256 * 1024

    static func encode(_ payload: Data, legacyLimit: Int) -> Data {
        guard payload.count > legacyLimit else { return payload }
        var archive = marker
        var total = UInt64(payload.count).bigEndian
        withUnsafeBytes(of: &total) { archive.append(contentsOf: $0) }
        var start = payload.startIndex
        while start < payload.endIndex {
            let length = min(chunkSize, payload.endIndex - start)
            var count = UInt32(length).bigEndian
            withUnsafeBytes(of: &count) { archive.append(contentsOf: $0) }
            archive.append(payload[start..<(start + length)])
            start += length
        }
        return archive
    }

    static func read(_ url: URL, legacyLimit: Int, sealed: Bool = false) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadNoPermission)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              sealed || info.st_mode & 0o077 == 0,
              let size = Int(exactly: info.st_size), size >= 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        func readExactly(_ count: Int) throws -> Data {
            var data = Data()
            while data.count < count {
                guard let part = try handle.read(upToCount: min(chunkSize, count - data.count)), !part.isEmpty
                else { throw CocoaError(.fileReadCorruptFile) }
                data.append(part)
            }
            return data
        }
        let prefix = try readExactly(min(size, marker.count))
        var remaining = size - prefix.count
        var payload = Data()
        if prefix == marker {
            guard remaining > 8 else { throw CocoaError(.fileReadCorruptFile) }
            let declared = try readExactly(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            remaining -= 8
            guard let total = Int(exactly: declared), total > 0, total < remaining else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let overhead = remaining - total
            guard overhead.isMultiple(of: 4), overhead / 4 == (total - 1) / chunkSize + 1 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            while remaining > 0 {
                guard remaining > 4 else { throw CocoaError(.fileReadCorruptFile) }
                let length = try readExactly(4).reduce(0) { ($0 << 8) | Int($1) }
                remaining -= 4
                guard length == min(chunkSize, total - payload.count), length <= remaining else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                payload.append(try readExactly(length))
                remaining -= length
            }
        } else {
            guard size <= legacyLimit else { throw CocoaError(.fileReadTooLarge) }
            payload = prefix
            payload.append(try readExactly(remaining))
        }
        guard (try handle.read(upToCount: 1))?.isEmpty != false else { throw CocoaError(.fileReadCorruptFile) }
        return payload
    }
}
