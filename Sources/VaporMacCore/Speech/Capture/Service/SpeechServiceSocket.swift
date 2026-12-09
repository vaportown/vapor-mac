import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// The speech service's socket and its loop. The caller gives the state folder; nothing here
// finds a folder by itself, and there is no default: a service without paths refuses.
//
// The folder is made 0700 (or narrowed to 0700 when this user owns it) and checked before
// use. The socket is bound under a random temporary name inside that folder, set to 0600,
// checked, and only then renamed to `speech.sock`, so the name a client connects to never
// exists with wider permissions; one service holds `speech.sock.lock` while it runs, so the
// rename replaces only a socket no service is serving.

/// Where the service's socket lives.
public struct SpeechServicePaths: Sendable, Equatable {
    public static let socketName = "speech.sock"
    public static let lockName = "speech.sock.lock"

    /// An absolute folder, owned by this user, with nothing above it named `..`.
    public let stateFolder: String

    /// Nil unless `stateFolder` is an absolute path with no `.` or `..` component.
    public init?(stateFolder: String) {
        let parts = stateFolder.split(separator: "/", omittingEmptySubsequences: true)
        guard stateFolder.hasPrefix("/"), !parts.isEmpty, !parts.contains(where: { $0 == ".." || $0 == "." }),
              !stateFolder.utf8.contains(0)
        else { return nil }
        self.stateFolder = "/" + parts.joined(separator: "/")
    }

    public var socketPath: String { stateFolder + "/" + Self.socketName }
    public var lockPath: String { stateFolder + "/" + Self.lockName }
}

/// What the service runs with. Every path is given; none has a default.
public struct SpeechServiceConfiguration: Sendable {
    public var paths: SpeechServicePaths?

    public init(paths: SpeechServicePaths? = nil) {
        self.paths = paths
    }
}

public enum SpeechServiceError: Error, Sendable, Equatable {
    case switchedOff
    /// No state folder was given.
    case pathsNotGiven
    /// The state folder is not a folder this user owns, or stays wider than 0700.
    case folderNotPrivate
    /// Another service holds the lock.
    case inUse
    /// The socket's path is longer than the system allows.
    case pathTooLong
    case system(String, Int32)
}

/// The listening socket at `speech.sock`.
final class SpeechSocketListener {
    let descriptor: Int32
    private let lockDescriptor: Int32
    let paths: SpeechServicePaths
    private let inode: UInt64
    private var closed = false

    private init(descriptor: Int32, lockDescriptor: Int32, paths: SpeechServicePaths, inode: UInt64) {
        self.descriptor = descriptor
        self.lockDescriptor = lockDescriptor
        self.paths = paths
        self.inode = inode
    }

    deinit { close() }

    static func open(_ captureSwitch: ChunkedCaptureSwitch, paths: SpeechServicePaths) throws -> SpeechSocketListener {
        guard captureSwitch.isOn else { throw SpeechServiceError.switchedOff }
        try preparePrivateFolder(paths.stateFolder)
        let lock = systemOpen(paths.lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw SpeechServiceError.system("lock", errno) }
        guard fchmod(lock, 0o600) == 0 else {
            let code = errno
            _ = closeDescriptor(lock)
            throw SpeechServiceError.system("lock", code)
        }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            _ = closeDescriptor(lock)
            if code == EWOULDBLOCK { throw SpeechServiceError.inUse }
            throw SpeechServiceError.system("lock", code)
        }
        var temporary: String?
        var socketDescriptor: Int32 = -1
        do {
            socketDescriptor = try makeSocket()
            let name = paths.stateFolder + "/.speech-" + randomHex(8)
            var address = try SocketAddress(path: name)
            var bound = false
            try address.withPointer { pointer, length in
                guard bind(socketDescriptor, pointer, length) == 0 else { throw SpeechServiceError.system("bind", errno) }
                bound = true
            }
            if bound { temporary = name }
            guard chmod(name, 0o600) == 0 else { throw SpeechServiceError.system("chmod", errno) }
            var info = stat()
            guard lstat(name, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == geteuid(),
                  (info.st_mode & 0o777) == 0o600
            else { throw SpeechServiceError.folderNotPrivate }
            guard rename(name, paths.socketPath) == 0 else { throw SpeechServiceError.system("rename", errno) }
            temporary = nil
            var placed = stat()
            guard lstat(paths.socketPath, &placed) == 0, placed.st_ino == info.st_ino else { throw SpeechServiceError.system("socket moved", 0) }
            guard listen(socketDescriptor, 8) == 0 else { throw SpeechServiceError.system("listen", errno) }
            return SpeechSocketListener(descriptor: socketDescriptor, lockDescriptor: lock, paths: paths, inode: UInt64(placed.st_ino))
        } catch {
            if let temporary { _ = unlink(temporary) }
            if socketDescriptor >= 0 { _ = closeDescriptor(socketDescriptor) }
            _ = flock(lock, LOCK_UN)
            _ = closeDescriptor(lock)
            throw error
        }
    }

    /// Makes the folder 0700 if it is missing (its parent must exist), or narrows a folder this
    /// user owns to 0700, and checks the result: a folder, not a link, owned by this user, 0700.
    static func preparePrivateFolder(_ path: String) throws {
        if mkdir(path, 0o700) != 0, errno != EEXIST { throw SpeechServiceError.system("mkdir", errno) }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == geteuid() else {
            throw SpeechServiceError.folderNotPrivate
        }
        if (info.st_mode & 0o077) != 0 {
            guard chmod(path, 0o700) == 0, lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == geteuid(),
                  (info.st_mode & 0o077) == 0
            else { throw SpeechServiceError.folderNotPrivate }
        }
    }

    /// A new connection, made non-blocking and close-on-exec, or nil when none waits.
    func accept() -> Int32? {
        while true {
            let client = systemAccept(descriptor)
            if client < 0 {
                if errno == EINTR { continue }
                return nil
            }
            guard prepareConnection(client) else {
                _ = closeDescriptor(client)
                continue
            }
            return client
        }
    }

    /// Stops listening and removes `speech.sock` if it is still this listener's.
    func close() {
        guard !closed else { return }
        closed = true
        var info = stat()
        if lstat(paths.socketPath, &info) == 0, UInt64(info.st_ino) == inode { _ = unlink(paths.socketPath) }
        _ = closeDescriptor(descriptor)
        _ = flock(lockDescriptor, LOCK_UN)
        _ = closeDescriptor(lockDescriptor)
    }

    private static func makeSocket() throws -> Int32 {
        #if canImport(Darwin)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { throw SpeechServiceError.system("socket", errno) }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
            let code = errno
            _ = closeDescriptor(descriptor)
            throw SpeechServiceError.system("socket", code)
        }
        return descriptor
    }

    private static func randomHex(_ count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        let digits = Array("0123456789abcdef")
        return String((0..<(count * 2)).map { _ in digits[Int(generator.next() & 0xF)] })
    }
}

/// The app's side of `speech.sock`.
///
/// For part B, which wires the app: every descriptor the app's client holds is close-on-exec
/// from the call that makes it. Darwin has no `SOCK_CLOEXEC`, so the flag is set on the line
/// after `socket`, before `connect`, and the app starts children only through Foundation's
/// `Process` or `POSIX_SPAWN_CLOEXEC_DEFAULT`. A leaked client socket would hand a child an
/// already-checked connection to the service. Before it sends `hello`, the app checks the
/// peer with `SpeechServicePeerCheck`.
public enum SpeechSocketClient {
    /// A blocking connection to the service's socket, close-on-exec and without SIGPIPE.
    public static func connect(_ paths: SpeechServicePaths) throws -> Int32 {
        #if canImport(Darwin)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { throw SpeechServiceError.system("socket", errno) }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            let code = errno
            _ = closeDescriptor(descriptor)
            throw SpeechServiceError.system("socket", code)
        }
        #if canImport(Darwin)
        var on: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        do {
            var address = try SocketAddress(path: paths.socketPath)
            #if canImport(Darwin)
            let status = address.withPointer { Darwin.connect(descriptor, $0, $1) }
            #else
            let status = address.withPointer { Glibc.connect(descriptor, $0, $1) }
            #endif
            guard status == 0 else { throw SpeechServiceError.system("connect", errno) }
        } catch {
            _ = closeDescriptor(descriptor)
            throw error
        }
        return descriptor
    }
}

/// A Unix socket address.
struct SocketAddress {
    private var storage = sockaddr_un()

    init(path: String) throws {
        storage.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        let capacity = MemoryLayout.size(ofValue: storage.sun_path)
        guard bytes.count <= capacity else { throw SpeechServiceError.pathTooLong }
        withUnsafeMutableBytes(of: &storage.sun_path) { $0.copyBytes(from: bytes) }
        #if canImport(Darwin)
        storage.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
    }

    mutating func withPointer<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) rethrows -> T {
        try withUnsafePointer(to: &storage) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}

/// Non-blocking, close-on-exec, and no signal when the other side has gone.
func prepareConnection(_ descriptor: Int32) -> Bool {
    guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { return false }
    #if canImport(Darwin)
    var on: Int32 = 1
    guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else { return false }
    #endif
    return true
}

/// Sends what it can without blocking: the bytes sent, or nil when the other side is gone.
func sendSome(_ descriptor: Int32, _ bytes: ArraySlice<UInt8>) -> Int? {
    guard !bytes.isEmpty else { return 0 }
    while true {
        let count = bytes.withUnsafeBytes { buffer -> Int in
            #if canImport(Darwin)
            return send(descriptor, buffer.baseAddress!, buffer.count, 0)
            #else
            return send(descriptor, buffer.baseAddress!, buffer.count, Int32(MSG_NOSIGNAL))
            #endif
        }
        if count >= 0 { return count }
        if errno == EINTR { continue }
        if errno == EAGAIN || errno == EWOULDBLOCK { return 0 }
        return nil
    }
}

private func systemOpen(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 {
    #if canImport(Darwin)
    return Darwin.open(path, flags, mode)
    #else
    return Glibc.open(path, flags, mode)
    #endif
}

private func systemAccept(_ descriptor: Int32) -> Int32 {
    #if canImport(Darwin)
    return Darwin.accept(descriptor, nil, nil)
    #else
    return Glibc.accept(descriptor, nil, nil)
    #endif
}

/// Why the service did not start.
public enum SpeechServiceStartFailure: Error, Sendable, Equatable {
    case capability(CapabilityRefusal)
    case service(SpeechServiceError)
}

extension SpeechServiceBoot {
    /// The `--speech-service` entry: refuses, reading nothing, when the switch is off or no
    /// paths were given; then takes the capability from `descriptor` and refuses without it;
    /// only then opens `speech.sock`.
    public static func start(_ captureSwitch: ChunkedCaptureSwitch, configuration: SpeechServiceConfiguration,
                             descriptor: Int32 = SpeechServiceCapability.descriptor, verifier: SpeechPeerVerifier,
                             recorder: SpeechServiceRecorder, clock: SpeechServiceClock) throws -> SpeechServiceRunner {
        guard captureSwitch.isOn else { throw SpeechServiceStartFailure.service(.switchedOff) }
        guard configuration.paths != nil else { throw SpeechServiceStartFailure.service(.pathsNotGiven) }
        let capability: SpeechServiceCapability
        switch receiveCapability(descriptor: descriptor, clock: clock) {
        case .success(let received): capability = received
        case .failure(let refusal): throw SpeechServiceStartFailure.capability(refusal)
        }
        do {
            return try SpeechServiceRunner(captureSwitch, configuration: configuration, capability: capability, verifier: verifier,
                                           recorder: recorder, clock: clock)
        } catch let error as SpeechServiceError {
            throw SpeechServiceStartFailure.service(error)
        }
    }
}

/// The service: its socket, its connections, its rules, and its recorder, run one poll at a
/// time. `run` loops until the service exits; tests call `step` with a stub clock.
public final class SpeechServiceRunner {
    /// The recorder is pumped at least this often.
    public static let pumpMs: Int64 = 250
    /// The most bytes waiting to be sent to one connection; past it the connection is closed.
    static let maxPendingBytes = 262_144
    /// The most connections taken from the backlog in one step. A connection taken while the
    /// rules hold their most connections is closed before its peer is checked.
    static let maxAcceptsPerStep = 16
    /// Refused peers counted per window; when a window fills, the backlog is left alone until
    /// the window ends, and the kernel refuses what does not fit in it. This bounds the work
    /// refused peers cause and keeps the recorder pumped. It does not keep the app in: during
    /// a flood the backlog can be full when the app connects, so a same-user flood can keep
    /// the app out past the orphan pause and exit. Same-user denial of service is not what
    /// this guards against; the app's client retries.
    static let refusalWindowMs: Int64 = 1_000
    static let maxRefusalsPerWindow = 64

    private struct Connection {
        var descriptor: Int32
        var lines = SpeechLineBuffer()
        var outgoing: [UInt8] = []
    }

    private let listener: SpeechSocketListener
    private let verifier: SpeechPeerVerifier
    private let recorder: SpeechServiceRecorder
    private let clock: SpeechServiceClock
    public let core: SpeechServiceCore
    private var connections: [SpeechConnectionId: Connection] = [:]
    private var nextId = 0
    private var exitReason: SpeechServiceExit?
    private var windowStart: Int64?
    private var refusalsInWindow = 0

    /// Opens `speech.sock` in the configured folder. Refuses, touching nothing, when the
    /// switch is off or no paths were given.
    public init(_ captureSwitch: ChunkedCaptureSwitch, configuration: SpeechServiceConfiguration, capability: SpeechServiceCapability,
                verifier: SpeechPeerVerifier, recorder: SpeechServiceRecorder, clock: SpeechServiceClock) throws {
        guard captureSwitch.isOn else { throw SpeechServiceError.switchedOff }
        guard let paths = configuration.paths else { throw SpeechServiceError.pathsNotGiven }
        listener = try SpeechSocketListener.open(captureSwitch, paths: paths)
        self.verifier = verifier
        self.recorder = recorder
        self.clock = clock
        core = SpeechServiceCore(capability: capability, recorder: recorder, clock: clock)
    }

    deinit {
        for connection in connections.values { _ = closeDescriptor(connection.descriptor) }
        listener.close()
    }

    /// The sockets this service serves, by name.
    public var socketNames: [String] { [SpeechServicePaths.socketName] }

    /// Takes a connected socket as if it had been accepted: it is checked like any other.
    @discardableResult
    func adopt(descriptor: Int32) -> SpeechConnectionId? {
        guard prepareConnection(descriptor) else {
            _ = closeDescriptor(descriptor)
            return nil
        }
        return admit(descriptor)
    }

    /// Runs until the service exits, and returns why.
    public func run() -> SpeechServiceExit {
        while true {
            if let reason = step(timeoutMs: Int32(Self.pumpMs)) { return reason }
        }
    }

    /// Waits at most `timeoutMs` (less when a deadline comes sooner) for the sockets, then
    /// serves what is ready, pumps the recorder, and acts on the time. Returns the exit
    /// reason once the service has exited.
    @discardableResult
    public func step(timeoutMs: Int32) -> SpeechServiceExit? {
        if let exitReason { return exitReason }
        var wait = Int64(timeoutMs)
        let now = clock.monotonicMs()
        if let deadline = core.nextDeadline { wait = min(wait, max(0, deadline - now)) }
        let listening = !windowFull(now)
        if !listening, let windowStart { wait = min(wait, max(0, windowStart + Self.refusalWindowMs - now)) }
        let ids = connections.keys.sorted { $0.value < $1.value }
        var pollers = [pollfd(fd: listener.descriptor, events: listening ? Int16(POLLIN) : 0, revents: 0)]
        for id in ids {
            let connection = connections[id]!
            let events = Int16(POLLIN) | (connection.outgoing.isEmpty ? 0 : Int16(POLLOUT))
            pollers.append(pollfd(fd: connection.descriptor, events: events, revents: 0))
        }
        let ready = poll(&pollers, nfds_t(pollers.count), Int32(clamping: wait))
        // The recorder first, so no backlog of peers delays what was captured.
        recorder.pump()
        if ready > 0 {
            for (offset, id) in ids.enumerated() where pollers[offset + 1].revents != 0 {
                if pollers[offset + 1].revents & Int16(POLLOUT) != 0 { flush(id) }
                if pollers[offset + 1].revents & (Int16(POLLIN) | Int16(POLLHUP) | Int16(POLLERR)) != 0 { readFrom(id) }
            }
            if pollers[0].revents & Int16(POLLIN) != 0 {
                var taken = 0
                while taken < Self.maxAcceptsPerStep, !windowFull(clock.monotonicMs()), let client = listener.accept() {
                    taken += 1
                    _ = admit(client)
                }
            }
        }
        apply(core.tick())
        return exitReason
    }

    private func windowFull(_ now: Int64) -> Bool {
        if windowStart.map({ now - $0 >= Self.refusalWindowMs }) ?? true {
            windowStart = now
            refusalsInWindow = 0
        }
        return refusalsInWindow >= Self.maxRefusalsPerWindow
    }

    private func admit(_ descriptor: Int32) -> SpeechConnectionId? {
        nextId += 1
        let id = SpeechConnectionId(nextId)
        // A full house is refused before the check runs: the check is the costly part.
        let verdict = core.connectionCount >= SpeechServiceCore.maxConnections ? .refused(.notChecked) : verifier.verify(descriptor: descriptor)
        connections[id] = Connection(descriptor: descriptor)
        apply(core.connected(id, verdict: verdict))
        if connections[id] == nil { refusalsInWindow += 1 }
        return connections[id] == nil ? nil : id
    }

    private func readFrom(_ id: SpeechConnectionId) {
        // A `hello` or `attach` line passes through here: the buffer is zeroed when done.
        var buffer = [UInt8](repeating: 0, count: 4096)
        defer { buffer.withUnsafeMutableBufferPointer { for index in $0.indices { $0[index] = 0 } } }
        while let connection = connections[id] {
            let count = buffer.withUnsafeMutableBytes { recv(connection.descriptor, $0.baseAddress!, $0.count, 0) }
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                return lost(id)
            }
            if count == 0 { return lost(id) }
            var lines = connections[id]!.lines.append(buffer[0..<count])
            defer { for index in lines.indices { zeroBytes(&lines[index]) } }
            if connections[id]!.lines.overflowed { return lost(id) }
            for line in lines {
                guard connections[id] != nil else { return }
                apply(core.received(id, line: line))
            }
        }
    }

    /// The other side went, or broke the rules of the line format.
    private func lost(_ id: SpeechConnectionId) {
        guard var connection = connections.removeValue(forKey: id) else { return }
        _ = closeDescriptor(connection.descriptor)
        Self.wipe(&connection)
        apply(core.disconnected(id))
    }

    /// Zeroes what a connection's buffers held: a `welcome` carries the session secret.
    private static func wipe(_ connection: inout Connection) {
        connection.lines.wipe()
        zeroBytes(&connection.outgoing)
    }

    private func flush(_ id: SpeechConnectionId) {
        guard let connection = connections[id] else { return }
        guard let sent = sendSome(connection.descriptor, connection.outgoing[...]) else { return lost(id) }
        guard sent > 0 else { return }
        // A copy of what is left, then the old buffer zeroed, so no sent byte stays behind.
        var old = connections[id]!.outgoing
        connections[id]!.outgoing = Array(old[sent...])
        zeroBytes(&old)
    }

    private func apply(_ outputs: [SpeechServiceOutput]) {
        for output in outputs {
            switch output {
            case .send(let id, let reply):
                guard connections[id] != nil else { continue }
                connections[id]!.outgoing += SpeechWire.encode(reply)
                if connections[id]!.outgoing.count > Self.maxPendingBytes {
                    lost(id)
                    continue
                }
                flush(id)
            case .close(let id):
                // The rules already let it go; whatever was queued for it is sent first.
                guard var connection = connections.removeValue(forKey: id) else { continue }
                _ = sendSome(connection.descriptor, connection.outgoing[...])
                _ = closeDescriptor(connection.descriptor)
                Self.wipe(&connection)
            case .exit(let reason):
                for var connection in connections.values {
                    _ = closeDescriptor(connection.descriptor)
                    Self.wipe(&connection)
                }
                connections.removeAll()
                listener.close()
                exitReason = reason
            }
        }
    }
}
