// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Dispatch

// What chunked capture needs from the system, each behind a protocol so tests run it with
// stubs: the audio source, the wall clock, the file system under one root, free disk space,
// sleep and interruption notifications, and the assertion that keeps the Mac awake. Nothing
// in this folder finds a folder by itself: the root is given.

/// A path inside the file system's root: one or more names, none empty, `.`, or `..`, and none
/// holding `/` or NUL. An empty path is the root itself. There is no way to name anything
/// outside the root.
public struct CapturePath: Sendable, Hashable, CustomStringConvertible {
    public let components: [String]

    public static let root = CapturePath(checked: [])

    /// Nil when a component could escape the root.
    public init?(_ components: [String]) {
        guard components.allSatisfy(Self.isValidName) else { return nil }
        self.components = components
    }

    private init(checked: [String]) {
        components = checked
    }

    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0x2F) && !name.utf8.contains(0)
    }

    /// This path with `name` appended, or nil when `name` is not a valid name.
    public func appending(_ name: String) -> CapturePath? {
        Self.isValidName(name) ? CapturePath(checked: components + [name]) : nil
    }

    public var parent: CapturePath { CapturePath(checked: Array(components.dropLast())) }
    public var name: String? { components.last }
    public var description: String { components.joined(separator: "/") }
}

/// An open file of a `CaptureFileSystem`.
public struct CaptureFile: Sendable, Hashable {
    public let id: Int
    public init(id: Int) { self.id = id }
}

/// A held lock on a recording's folder.
public struct CaptureLock: Sendable, Hashable {
    public let id: Int
    public init(id: Int) { self.id = id }
}

/// Why a file system call failed.
public enum CaptureFileError: Error, Sendable, Equatable {
    /// The file or folder is not there.
    case missing(String)
    /// A file that must be new is already there.
    case exists(String)
    /// Any other failure, with the system's error number when there is one.
    case io(String, Int32)
}

/// The files of the recordings folder. Folders are made 0700 and files 0600; a file made new
/// is made exclusively, so nothing here overwrites a file.
public protocol CaptureFileSystem: AnyObject {
    /// Makes a folder, 0700, if it is not there. Its parent must exist.
    func makeDirectory(_ path: CapturePath) throws
    /// Makes a new file, 0600, open for appending. Fails if the name is taken.
    func create(_ path: CapturePath) throws -> CaptureFile
    /// Opens a file that exists, for appending.
    func openForAppending(_ path: CapturePath) throws -> CaptureFile
    /// Opens a file that exists, read-only, to force it: a write through it fails.
    func openForForcing(_ path: CapturePath) throws -> CaptureFile
    func write(_ file: CaptureFile, _ bytes: UnsafeRawBufferPointer) throws
    /// Forces what was written to the file to stable storage.
    func sync(_ file: CaptureFile) throws
    func close(_ file: CaptureFile)
    /// Forces a folder's names to stable storage, so a new file's name survives a power loss.
    func syncDirectory(_ path: CapturePath) throws
    /// Up to `count` bytes from `offset`.
    func read(_ path: CapturePath, at offset: Int64, count: Int) throws -> [UInt8]
    func size(_ path: CapturePath) throws -> Int64
    /// Names in a folder, in no order.
    func list(_ path: CapturePath) throws -> [String]
    func isDirectory(_ path: CapturePath) -> Bool
    /// Checks the directory entry itself, without following links.
    func isRegularFile(_ path: CapturePath) throws -> Bool
    /// Cuts a file to `length` bytes and forces the cut to stable storage.
    func truncate(_ path: CapturePath, to length: Int64) throws
    /// Takes the lock file at `path` (made 0600 if missing), or nil when another owner holds it.
    func lock(_ path: CapturePath) throws -> CaptureLock?
    /// Owns the folder during recovery, even when an interrupted start left no lock file.
    /// Opens existing files only. Nil while another writer or inspector owns the folder.
    func inspectionLock(_ path: CapturePath) throws -> CaptureLock?
    func unlock(_ lock: CaptureLock)
    /// Whether another owner holds the lock file at `path`, without making it: false when
    /// the file is not there. For the scan, which creates nothing.
    func isLocked(_ path: CapturePath) throws -> Bool
    /// When a file last changed, in milliseconds since 1970, by the file system's clock.
    func modifiedMs(_ path: CapturePath) throws -> Int64
    /// The permission bits of a file or folder.
    func permissions(_ path: CapturePath) throws -> Int
    /// Moves a file or folder within the root. Fails if `to` is taken.
    func rename(_ from: CapturePath, to: CapturePath) throws
    /// Removes a file or an empty folder. Only the migration of old recovery files calls it.
    func remove(_ path: CapturePath) throws
}

extension CaptureFileSystem {
    func write(_ file: CaptureFile, _ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { try write(file, $0) }
    }

    func readAll(_ path: CapturePath) throws -> [UInt8] {
        let length = try size(path)
        guard length <= Int64(Int.max) else { throw CaptureFileError.io(path.description, 0) }
        return try read(path, at: 0, count: Int(length))
    }
}

/// The wall clock, in milliseconds since 1970. Only labels use it; positions are samples.
public protocol CaptureClock: AnyObject {
    func nowMs() -> Int64
}

/// A clock that only moves forward, for timing forces of the live chunk; nanoseconds from
/// any fixed start.
public protocol CaptureMonotonicClock: AnyObject {
    func nanoseconds() -> UInt64
}

/// The system's monotonic clock (`DispatchTime`).
public final class SystemMonotonicClock: CaptureMonotonicClock {
    public init() {}
    public func nanoseconds() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
}

/// Free space on the volume of the recordings folder.
public protocol CaptureDiskSpace: AnyObject {
    func availableBytes() throws -> Int64
}

/// Keeps the Mac from idle sleep. Held only while a recording listens; it cannot stop the
/// sleep of a closed lid, which pauses the recording instead.
public protocol CapturePowerAssertion: AnyObject {
    func hold(reason: String)
    func release()
}

/// Something that happens to the microphone or the Mac while a recording is open.
public enum CaptureSystemEvent: Sendable, Equatable {
    /// The Mac is about to sleep.
    case willSleep
    /// A call took the audio.
    case call
    /// Another app took the microphone.
    case microphoneTaken
    /// The microphone was disconnected and no other input took over.
    case microphoneDisconnected
    /// The audio devices changed and the input stopped (on the Mac, the audio engine stops
    /// itself on any device change, even an output one).
    case deviceChanged
    /// The input moved to another microphone and capture continues on it.
    case inputChanged
    /// This user's session left the console: the person switched to another user.
    case sessionSwitched

    /// The reason a recording pauses for, or nil when it keeps listening.
    public var pauseReason: RecordingPauseReason? {
        switch self {
        case .willSleep: return .sleep
        case .sessionSwitched: return .sessionSwitched
        case .call: return .call
        case .microphoneTaken: return .microphoneTaken
        case .microphoneDisconnected: return .microphoneDisconnected
        case .deviceChanged: return .deviceChanged
        case .inputChanged: return nil
        }
    }
}

/// Delivers `CaptureSystemEvent`s from any thread while observed.
public protocol CaptureSystemEvents: AnyObject {
    func observe(_ handler: @escaping @Sendable (CaptureSystemEvent) -> Void)
    func stopObserving()
    /// The capture stopped listening, and its pause, if it wrote one, is on disk. A source
    /// that holds the Mac's sleep until the recording is paused lets it go now. Called on the
    /// capture's queue, after `stopObserving`, possibly more than once.
    func listeningEnded()
}

extension CaptureSystemEvents {
    public func listeningEnded() {}
}

/// The device an audio source records from.
public protocol CaptureInputDevice: AnyObject {
    /// The default input device's UID (`kAudioDevicePropertyDeviceUID` on the Mac), or nil
    /// when there is none. Written to the manifest (hashed when it is not plain).
    var inputUID: String? { get }
    /// The device's name, for the bar only: never written to the manifest.
    var inputName: String? { get }
}

/// Several sources of system events as one, for a capture that takes one: on the Mac, the
/// microphone's device changes and the workspace's sleep. Each source is observed in the
/// order given and stopped in the reverse order. Events reach the handler as each source
/// sends them; between sources, the capture's pending queue orders them by arrival, and the
/// first one that pauses wins, whichever source sent it.
public final class CombinedSystemEvents: CaptureSystemEvents {
    private let sources: [CaptureSystemEvents]

    public init(_ sources: [CaptureSystemEvents]) {
        self.sources = sources
    }

    public func observe(_ handler: @escaping @Sendable (CaptureSystemEvent) -> Void) {
        for source in sources { source.observe(handler) }
    }

    public func stopObserving() {
        for source in sources.reversed() { source.stopObserving() }
    }

    public func listeningEnded() {
        for source in sources.reversed() { source.listeningEnded() }
    }
}

/// Mono Float32 audio in -1...1 at `rate` samples a second.
public protocol CaptureAudioSource: AnyObject {
    var rate: Int64 { get }
    /// Starts delivering buffers to `deliver`, from any thread, until `stop`.
    func start(deliver: @escaping @Sendable (UnsafeBufferPointer<Float>) -> Void) throws
    func stop()
}
