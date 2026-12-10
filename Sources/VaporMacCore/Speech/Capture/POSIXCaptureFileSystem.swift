// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The recordings folder on disk, under one absolute root given by the caller. Folders are
/// made 0700 and files 0600, a new file is made exclusively and never follows a link, and on
/// the Mac a sync is `F_FULLFSYNC`, which reaches the disk's own storage rather than its cache.
public final class POSIXCaptureFileSystem: CaptureFileSystem {
    public let root: String
    private var open: [Int: Int32] = [:]
    private var locks: [Int: [Int32]] = [:]
    private var nextId = 0

    /// `root` must be an absolute path; its parent must exist. Nil when the switch is off:
    /// nothing in a shipped build can make, rename, or remove files through this.
    public init?(_ captureSwitch: ChunkedCaptureSwitch, root: String) {
        guard captureSwitch.isOn, root.hasPrefix("/"), !root.split(separator: "/").contains(where: { $0 == ".." }) else { return nil }
        self.root = root.count > 1 && root.hasSuffix("/") ? String(root.dropLast()) : root
    }

    deinit {
        for descriptor in open.values { _ = systemClose(descriptor) }
        for descriptors in locks.values {
            for descriptor in descriptors.reversed() { _ = systemClose(descriptor) }
        }
    }

    private func full(_ path: CapturePath) -> String {
        path.components.isEmpty ? root : root + "/" + path.components.joined(separator: "/")
    }

    private func failure(_ path: CapturePath) -> CaptureFileError {
        let code = errno
        switch code {
        case ENOENT: return .missing(path.description)
        case EEXIST: return .exists(path.description)
        default: return .io(path.description, code)
        }
    }

    private func descriptor(_ file: CaptureFile) throws -> Int32 {
        guard let descriptor = open[file.id] else { throw CaptureFileError.io("closed file", EBADF) }
        return descriptor
    }

    private func register(_ descriptor: Int32) -> Int {
        nextId += 1
        open[nextId] = descriptor
        return nextId
    }

    public func makeDirectory(_ path: CapturePath) throws {
        if mkdir(full(path), 0o700) == 0 {
            guard chmod(full(path), 0o700) == 0 else { throw failure(path) }
            return
        }
        guard errno == EEXIST, isDirectory(path) else { throw failure(path) }
    }

    public func create(_ path: CapturePath) throws -> CaptureFile {
        let descriptor = systemOpen(full(path), O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw failure(path) }
        guard fchmod(descriptor, 0o600) == 0 else {
            let error = failure(path)
            _ = systemClose(descriptor)
            throw error
        }
        return CaptureFile(id: register(descriptor))
    }

    public func openForAppending(_ path: CapturePath) throws -> CaptureFile {
        let descriptor = systemOpen(full(path), O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0)
        guard descriptor >= 0 else { throw failure(path) }
        return CaptureFile(id: register(descriptor))
    }

    public func openForForcing(_ path: CapturePath) throws -> CaptureFile {
        // A full sync works on a read-only descriptor; nothing can be written through it.
        let descriptor = systemOpen(full(path), O_RDONLY | O_CLOEXEC | O_NOFOLLOW, 0)
        guard descriptor >= 0 else { throw failure(path) }
        return CaptureFile(id: register(descriptor))
    }

    public func write(_ file: CaptureFile, _ bytes: UnsafeRawBufferPointer) throws {
        let descriptor = try descriptor(file)
        var offset = 0
        while offset < bytes.count {
            let written = systemWrite(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
            if written < 0 {
                if errno == EINTR { continue }
                throw failure(CapturePath.root)
            }
            offset += written
        }
    }

    public func sync(_ file: CaptureFile) throws {
        let descriptor = try descriptor(file)
        guard Self.fullSync(descriptor) else { throw failure(CapturePath.root) }
    }

    private static func fullSync(_ descriptor: Int32) -> Bool {
        #if canImport(Darwin)
        // F_FULLFSYNC is refused on some file systems; fsync is then the best there is.
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return true }
        #endif
        return fsync(descriptor) == 0
    }

    public func close(_ file: CaptureFile) {
        if let descriptor = open.removeValue(forKey: file.id) { _ = systemClose(descriptor) }
    }

    public func syncDirectory(_ path: CapturePath) throws {
        let descriptor = systemOpen(full(path), O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0)
        guard descriptor >= 0 else { throw failure(path) }
        defer { _ = systemClose(descriptor) }
        guard Self.fullSync(descriptor) else { throw failure(path) }
    }

    public func read(_ path: CapturePath, at offset: Int64, count: Int) throws -> [UInt8] {
        let descriptor = systemOpen(full(path), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0)
        guard descriptor >= 0 else { throw failure(path) }
        defer { _ = systemClose(descriptor) }
        try requireRegularFile(descriptor, at: path)
        let total = max(0, count)
        var out = [UInt8](repeating: 0, count: total)
        var done = 0
        while done < total {
            let n = out.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress! + done, total - done, off_t(offset) + off_t(done)) }
            if n < 0 {
                if errno == EINTR { continue }
                throw failure(path)
            }
            if n == 0 { break }
            done += n
        }
        return Array(out.prefix(done))
    }

    public func size(_ path: CapturePath) throws -> Int64 {
        var info = stat()
        guard lstat(full(path), &info) == 0 else { throw failure(path) }
        return Int64(info.st_size)
    }

    public func list(_ path: CapturePath) throws -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: full(path))
        } catch {
            throw CaptureFileError.missing(path.description)
        }
    }

    public func isDirectory(_ path: CapturePath) -> Bool {
        var info = stat()
        return lstat(full(path), &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    public func isRegularFile(_ path: CapturePath) throws -> Bool {
        var info = stat()
        guard lstat(full(path), &info) == 0 else { throw failure(path) }
        return info.st_mode & S_IFMT == S_IFREG
    }

    public func truncate(_ path: CapturePath, to length: Int64) throws {
        let descriptor = systemOpen(full(path), O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0)
        guard descriptor >= 0 else { throw failure(path) }
        defer { _ = systemClose(descriptor) }
        guard ftruncate(descriptor, off_t(length)) == 0, Self.fullSync(descriptor) else { throw failure(path) }
    }

    public func lock(_ path: CapturePath) throws -> CaptureLock? {
        try acquire(path, create: true)
    }

    public func inspectionLock(_ path: CapturePath) throws -> CaptureLock? {
        try acquire(path, create: false)
    }

    private func acquire(_ path: CapturePath, create: Bool) throws -> CaptureLock? {
        // A folder is visible before its first lock file exists. Both paths take its lock
        // first, and keep the existing file lock for compatibility with older owners.
        let folder = systemOpen(full(path.parent), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW, 0)
        guard folder >= 0 else { throw failure(path.parent) }
        var descriptors = [folder]
        defer { for descriptor in descriptors { _ = systemClose(descriptor) } }
        guard try exclusive(folder, path: path.parent) else { return nil }
        let flags = (create ? O_RDWR | O_CREAT : O_RDONLY) | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        let file = systemOpen(full(path), flags, 0o600)
        if file >= 0 {
            descriptors.append(file)
            try requireRegularFile(file, at: path)
            guard try exclusive(file, path: path) else { return nil }
            if create, fchmod(file, 0o600) != 0 { throw failure(path) }
        } else if create || errno != ENOENT {
            throw failure(path)
        }
        nextId += 1
        locks[nextId] = descriptors
        descriptors.removeAll()
        return CaptureLock(id: nextId)
    }

    private func exclusive(_ descriptor: Int32, path: CapturePath) throws -> Bool {
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return true }
        if errno == EWOULDBLOCK { return false }
        throw failure(path)
    }

    private func requireRegularFile(_ descriptor: Int32, at path: CapturePath) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw failure(path) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw CaptureFileError.io(path.description, EINVAL) }
    }

    public func isLocked(_ path: CapturePath) throws -> Bool {
        do {
            guard let lock = try inspectionLock(path) else { return true }
            unlock(lock)
            return false
        } catch CaptureFileError.missing { return false }
    }

    public func modifiedMs(_ path: CapturePath) throws -> Int64 {
        var info = stat()
        guard lstat(full(path), &info) == 0 else { throw failure(path) }
        #if canImport(Darwin)
        let time = info.st_mtimespec
        #else
        let time = info.st_mtim
        #endif
        return Int64(time.tv_sec) * 1000 + Int64(time.tv_nsec) / 1_000_000
    }

    public func unlock(_ lock: CaptureLock) {
        if let descriptors = locks.removeValue(forKey: lock.id) {
            for descriptor in descriptors.reversed() { _ = systemClose(descriptor) }
        }
    }

    public func permissions(_ path: CapturePath) throws -> Int {
        var info = stat()
        guard lstat(full(path), &info) == 0 else { throw failure(path) }
        return Int(info.st_mode & 0o7777)
    }

    public func rename(_ from: CapturePath, to: CapturePath) throws {
        guard !isDirectory(to), (try? size(to)) == nil else { throw CaptureFileError.exists(to.description) }
        guard systemRename(full(from), full(to)) == 0 else {
            if errno == EEXIST { throw CaptureFileError.exists(to.description) }
            throw failure(from)
        }
    }

    public func remove(_ path: CapturePath) throws {
        let result = isDirectory(path) ? rmdir(full(path)) : unlink(full(path))
        guard result == 0 else { throw failure(path) }
    }
}

// The C library's names, apart from this type's own `open`, `write`, `close`, and `rename`.
private func systemOpen(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 {
    #if canImport(Darwin)
    return Darwin.open(path, flags, mode)
    #else
    return Glibc.open(path, flags, mode)
    #endif
}

private func systemClose(_ descriptor: Int32) -> Int32 {
    #if canImport(Darwin)
    return Darwin.close(descriptor)
    #else
    return Glibc.close(descriptor)
    #endif
}

private func systemWrite(_ descriptor: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    #if canImport(Darwin)
    return Darwin.write(descriptor, buffer, count)
    #else
    return Glibc.write(descriptor, buffer, count)
    #endif
}

private func systemRename(_ from: String, _ to: String) -> Int32 {
    #if canImport(Darwin)
    // Never replaces a destination made between the check and the rename.
    return renamex_np(from, to, UInt32(RENAME_EXCL))
    #else
    return Glibc.rename(from, to)
    #endif
}

/// Free space on the volume holding `path`, from `statvfs`.
public final class VolumeDiskSpace: CaptureDiskSpace {
    private let path: String

    public init(path: String) {
        self.path = path
    }

    public func availableBytes() throws -> Int64 {
        var info = statvfs()
        guard statvfs(path, &info) == 0 else { throw CaptureFileError.io("free space", errno) }
        let (bytes, overflow) = Int64(info.f_bavail).multipliedReportingOverflow(by: Int64(info.f_frsize))
        return overflow ? .max : bytes
    }
}

/// The system's wall clock.
public final class SystemCaptureClock: CaptureClock {
    public init() {}

    public func nowMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
    }
}
