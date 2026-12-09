import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// How the speech service knows the app started it. The app mints 32 random bytes, starts the
// service with a pipe's read end as the child's descriptor 3 (a spawn file action; never in
// the child's argv or its variables), writes the bytes, and closes its end. The service reads
// exactly 32 bytes and then the end of the pipe within 2 s, or refuses to run.
//
// The capability is then bound to the first app connection: the service serves nothing to
// anyone until a peer that passes the code-signature check says `hello` with these bytes,
// within 10 s of the service starting. The first such `hello` consumes it; any later
// `hello` (a replay) is refused and its connection closed. Any later connection says
// `attach` with the session secret the service gave in its newest `welcome`, and nothing else
// is served without it. The secret has the capability's form: 32 random bytes, compared in
// constant time, never logged, new at every `welcome`, and held by the app in memory only.
//
// Zeroing: the child's read buffer, the stored and presented values, the service's socket
// read buffer, its line buffer, the lines it decoded, and its outgoing buffer are zeroed when
// done with. Strings (the base64 text), `Data` from decoding, and the JSON decoder's own
// copies cannot be zeroed from Swift and are not.

/// The one-time capability the app hands the speech service.
public struct SpeechServiceCapability: Sendable, CustomStringConvertible, CustomReflectable {
    public static let byteCount = 32
    /// The child's descriptor that carries it.
    public static let descriptor: Int32 = 3
    /// How long the child waits for the bytes and the end of the pipe.
    public static let deliveryMs: Int64 = 2_000
    /// How long the service waits for the app's `hello` before it exits.
    public static let presentationMs: Int64 = 10_000

    private(set) var bytes: [UInt8]

    init?(bytes: [UInt8]) {
        guard bytes.count == Self.byteCount else { return nil }
        self.bytes = bytes
    }

    /// 32 bytes from `generator`.
    public static func mint<G: RandomNumberGenerator>(using generator: inout G) -> SpeechServiceCapability {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(byteCount)
        while bytes.count < byteCount {
            let word = generator.next()
            for shift in stride(from: 0, to: 64, by: 8) where bytes.count < byteCount { bytes.append(UInt8(truncatingIfNeeded: word >> UInt64(shift))) }
        }
        return SpeechServiceCapability(bytes: bytes)!
    }

    /// 32 bytes from the system's secure random source.
    public static func mint() -> SpeechServiceCapability {
        var generator = SystemRandomNumberGenerator()
        return mint(using: &generator)
    }

    /// The form a `hello` line carries: base64, 44 characters.
    public var wireText: String { Data(bytes).base64EncodedString() }

    /// Nil unless `text` is base64 of exactly 32 bytes in its one canonical spelling.
    public init?(wireText text: String) {
        guard text.utf8.count == 44, let data = Data(base64Encoded: text), data.count == Self.byteCount,
              data.base64EncodedString() == text
        else { return nil }
        bytes = Array(data)
    }

    /// Compares in time that does not depend on where the bytes differ.
    func matches(_ other: SpeechServiceCapability) -> Bool {
        guard bytes.count == Self.byteCount, other.bytes.count == Self.byteCount else { return false }
        var difference: UInt8 = 0
        for index in 0..<Self.byteCount { difference |= bytes[index] ^ other.bytes[index] }
        return difference == 0
    }

    /// Never the bytes.
    public var description: String { "SpeechServiceCapability(redacted)" }

    /// No children, so `dump` and `Mirror` never reach the bytes.
    public var customMirror: Mirror { Mirror(self, children: [Mirror.Child]()) }

    /// Zeroes the bytes this value holds; it matches nothing after.
    mutating func wipe() {
        bytes.withUnsafeMutableBufferPointer { buffer in
            for index in buffer.indices { buffer[index] = 0 }
        }
        bytes = []
    }
}

/// The secret a `welcome` gives the attached app, which the same app presents to take over its
/// own connection. Same form and handling as the capability.
public typealias SpeechSessionSecret = SpeechServiceCapability

/// A monotonic clock in milliseconds, for deadlines. Tests give a stub.
public protocol SpeechServiceClock: AnyObject {
    func monotonicMs() -> Int64
}

/// The system's monotonic clock.
public final class SystemSpeechServiceClock: SpeechServiceClock {
    public init() {}

    public func monotonicMs() -> Int64 {
        var time = timespec()
        clock_gettime(CLOCK_MONOTONIC, &time)
        return Int64(time.tv_sec) * 1000 + Int64(time.tv_nsec) / 1_000_000
    }
}

/// Why the service refused to run at start.
public enum CapabilityRefusal: Error, Sendable, Equatable {
    /// The descriptor is not open: the service was started without it.
    case noDescriptor
    /// The descriptor is not a pipe.
    case notAPipe
    /// The bytes, or the end of the pipe, did not arrive in time.
    case timedOut
    /// The pipe ended after this many bytes.
    case short(Int)
    /// More than 32 bytes arrived.
    case tooLong
    case readFailed(Int32)
}

public enum SpeechServiceBoot {
    /// Reads the capability from `descriptor`, which is always closed afterwards when it was
    /// open. `deadlineMs` counts from the call, by `clock`; a stub clock that does not move
    /// still ends the wait, since a poll that times out refuses.
    public static func receiveCapability(descriptor: Int32 = SpeechServiceCapability.descriptor, clock: SpeechServiceClock,
                                         deadlineMs: Int64 = SpeechServiceCapability.deliveryMs) -> Result<SpeechServiceCapability, CapabilityRefusal> {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return .failure(.noDescriptor) }
        defer { _ = closeDescriptor(descriptor) }
        guard (info.st_mode & S_IFMT) == S_IFIFO else { return .failure(.notAPipe) }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { return .failure(.readFailed(errno)) }
        let start = clock.monotonicMs()
        var buffer = [UInt8](repeating: 0, count: SpeechServiceCapability.byteCount + 1)
        defer { buffer.withUnsafeMutableBufferPointer { for index in $0.indices { $0[index] = 0 } } }
        var received = 0
        while true {
            let remaining = deadlineMs - (clock.monotonicMs() - start)
            guard remaining >= 0 else { return .failure(.timedOut) }
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(clamping: remaining))
            if ready < 0 {
                if errno == EINTR { continue }
                return .failure(.readFailed(errno))
            }
            guard ready > 0 else { return .failure(.timedOut) }
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress! + received, $0.count - received) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return .failure(.readFailed(errno))
            }
            if count == 0 {
                guard received == SpeechServiceCapability.byteCount else { return .failure(.short(received)) }
                return .success(SpeechServiceCapability(bytes: Array(buffer.prefix(received)))!)
            }
            received += count
            if received > SpeechServiceCapability.byteCount { return .failure(.tooLong) }
        }
    }
}

/// How the app starts the speech service: its own executable with one flag, the variables the
/// caller gives, and the capability on descriptor 3.
public struct SpeechServiceLaunchPlan: Sendable, Equatable {
    /// The flag that names the service entry.
    public static let serviceFlag = "--speech-service"

    public let executable: String
    public let argv: [String]
    /// `NAME=value` pairs for the child, given by the caller. The capability is never one.
    public let variables: [String]

    /// Nil unless `executable` is an absolute path.
    public init?(executable: String, variables: [String]) {
        guard executable.hasPrefix("/") else { return nil }
        self.init(executable: executable, argv: [executable, Self.serviceFlag], variables: variables)
    }

    /// Any child, for tests of the descriptor hand-over.
    init(executable: String, argv: [String], variables: [String]) {
        self.executable = executable
        self.argv = argv
        self.variables = variables
    }
}

public enum SpeechServiceLaunchError: Error, Sendable, Equatable {
    case switchedOff
    case pipe(Int32)
    case spawn(Int32)
    /// The child was started but did not take the capability.
    case delivery(Int32)
}

public enum SpeechServiceLauncher {
    /// Starts the plan's child with the capability on its descriptor 3 and returns its process
    /// id. On the Mac only the standard descriptors and descriptor 3 reach the child. The child
    /// is not reaped here: the caller reaps it only after its own check of the service
    /// (`SpeechServicePeerCheck`), so the id names no other process until then.
    public static func spawn(_ captureSwitch: ChunkedCaptureSwitch, plan: SpeechServiceLaunchPlan,
                             capability: SpeechServiceCapability) throws -> pid_t {
        guard captureSwitch.isOn else { throw SpeechServiceLaunchError.switchedOff }
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw SpeechServiceLaunchError.pipe(errno) }
        // Neither end reaches any other child; the file action below gives the read end to
        // this one as descriptor 3 only. The read end is moved above 9 first: a file action
        // that duplicates descriptor 3 onto itself would leave it closed at exec.
        //
        // Darwin has no `pipe2`, so close-on-exec is set just after `pipe`. A spawn on another
        // thread in that window that does not close stray descriptors by default could
        // inherit an end; the app starts children only through Foundation's `Process` and
        // `POSIX_SPAWN_CLOEXEC_DEFAULT`, which pass none. Either leak fails closed: a held
        // write end times the service out, a taken read end makes its read short.
        _ = fcntl(ends[0], F_SETFD, FD_CLOEXEC)
        let writeEnd = ends[1]
        _ = fcntl(writeEnd, F_SETFD, FD_CLOEXEC)
        let readEnd = fcntl(ends[0], F_DUPFD_CLOEXEC, 10)
        _ = closeDescriptor(ends[0])
        guard readEnd >= 0 else {
            let code = errno
            _ = closeDescriptor(writeEnd)
            throw SpeechServiceLaunchError.pipe(code)
        }
        defer { _ = closeDescriptor(readEnd) }

        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        #else
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        #endif
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, readEnd, SpeechServiceCapability.descriptor)
        #if canImport(Darwin)
        for standard: Int32 in 0...2 { posix_spawn_file_actions_addinherit_np(&actions, standard) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        #endif

        var argv = plan.argv.map { strdup($0) }
        argv.append(nil)
        var variables = plan.variables.map { strdup($0) }
        variables.append(nil)
        defer {
            for pointer in argv { free(pointer) }
            for pointer in variables { free(pointer) }
        }
        var child: pid_t = 0
        let status = posix_spawn(&child, plan.executable, &actions, &attributes, argv, variables)
        guard status == 0 else {
            _ = closeDescriptor(writeEnd)
            throw SpeechServiceLaunchError.spawn(status)
        }
        var written = 0
        var failure: Int32 = 0
        capability.bytes.withUnsafeBytes { bytes in
            while written < bytes.count {
                let count = write(writeEnd, bytes.baseAddress! + written, bytes.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                written += count
            }
        }
        _ = closeDescriptor(writeEnd)
        if failure != 0 { throw SpeechServiceLaunchError.delivery(failure) }
        return child
    }
}

/// The C library's `close`, apart from any type's own.
func closeDescriptor(_ descriptor: Int32) -> Int32 {
    #if canImport(Darwin)
    return Darwin.close(descriptor)
    #else
    return Glibc.close(descriptor)
    #endif
}
