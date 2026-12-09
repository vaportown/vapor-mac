import Foundation
import XCTest
@testable import VaporMacCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A monotonic clock that moves only when a test says so.
final class StubServiceClock: SpeechServiceClock, CaptureClock {
    var now: Int64

    init(_ now: Int64 = 1_000_000) { self.now = now }

    func monotonicMs() -> Int64 { now }
    func nowMs() -> Int64 { 1_765_000_000_000 + now }
    func advance(_ ms: Int64) { now += ms }
}

/// Gives the verdicts it is told, in order, then its default.
final class StubVerifier: SpeechPeerVerifier {
    var queue: [PeerVerdict] = []
    var otherwise: PeerVerdict
    private(set) var checks = 0

    init(_ otherwise: PeerVerdict = .app) { self.otherwise = otherwise }

    func verify(descriptor: Int32) -> PeerVerdict {
        checks += 1
        return queue.isEmpty ? otherwise : queue.removeFirst()
    }
}

/// A token check with a set token and verdict, recording the tokens it judged.
final class StubTokenVerifier: SpeechPeerTokenVerifier {
    var tokenValue: SpeechPeerToken?
    var verdict: PeerVerdict = .app
    private(set) var checked: [SpeechPeerToken] = []

    init(token: SpeechPeerToken?) { tokenValue = token }

    func verify(descriptor: Int32) -> PeerVerdict { tokenValue.map(verify(token:)) ?? .refused(.noCredentials(0)) }
    func token(_ descriptor: Int32) -> SpeechPeerToken? { tokenValue }
    func verify(token: SpeechPeerToken) -> PeerVerdict {
        checked.append(token)
        return verdict
    }
}

/// A recorder that keeps a status and counts what it was asked.
final class StubRecorder: SpeechServiceRecorder {
    var status: SpeechRecordingStatus?
    private(set) var starts = 0
    private(set) var calls: [String] = []
    var refuseStart: SpeechRefusal?
    /// A recorder whose pause and shutdown fail and whose phase stays listening.
    var stuck = false

    func start(id: String, mode: RecordingMode) -> SpeechRefusal? {
        calls.append("start")
        if let refuseStart { return refuseStart }
        starts += 1
        status = SpeechRecordingStatus(id: id, mode: mode, phase: .listening, reason: nil, speechMs: 0)
        return nil
    }

    func pause(_ reason: RecordingPauseReason) -> SpeechRefusal? {
        calls.append("pause:\(reason.rawValue)")
        if stuck { return .failed }
        guard status?.phase == .listening else { return .notListening }
        status?.phase = .paused
        status?.reason = reason
        return nil
    }

    func resume() -> SpeechRefusal? {
        calls.append("resume")
        guard status?.phase == .paused else { return .notPaused }
        status?.phase = .listening
        status?.reason = nil
        return nil
    }

    func finish() -> SpeechRefusal? {
        calls.append("finish")
        status?.phase = .processing
        status?.reason = nil
        return nil
    }

    func pump() {}

    func shutdown() {
        calls.append("shutdown")
        if !stuck, status?.phase == .listening {
            status?.phase = .paused
            status?.reason = .appClosed
        }
    }

    /// The system paused the recording by itself.
    func interrupt(_ reason: RecordingPauseReason) {
        status?.phase = .paused
        status?.reason = reason
    }

    func heard(ms: Int64) { status?.speechMs += ms }
}

/// A fresh folder under the system's temporary folder, removed when the test ends. Every
/// path a test gives the service or a store is inside one of these.
final class TemporaryFolder {
    let path: String

    init(_ test: XCTestCase) throws {
        let base = NSTemporaryDirectory().hasSuffix("/") ? NSTemporaryDirectory() : NSTemporaryDirectory() + "/"
        var template = Array((base + "vss-XXXXXX").utf8CString)
        guard let made = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!) }) else {
            throw XCTSkip("no temporary folder")
        }
        path = URL(fileURLWithPath: String(cString: made)).resolvingSymlinksInPath().path
        let path = self.path
        test.addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
    }

    func sub(_ name: String) -> String { path + "/" + name }

    func mode(_ name: String) -> Int? {
        var info = stat()
        guard lstat(sub(name), &info) == 0 else { return nil }
        return Int(info.st_mode & 0o7777)
    }

    func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted() }
}

/// The test's end of a socket pair: writes requests, reads replies without blocking.
final class StubPeer {
    let descriptor: Int32
    private var buffer = SpeechLineBuffer()
    private(set) var bytesReceived = 0
    private(set) var closed = false

    /// A pair: the peer's end and the end to give the service.
    static func pair() throws -> (peer: StubPeer, service: Int32) {
        var ends: [Int32] = [-1, -1]
        #if canImport(Darwin)
        let made = socketpair(AF_UNIX, SOCK_STREAM, 0, &ends)
        #else
        let made = socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &ends)
        #endif
        guard made == 0 else { throw XCTSkip("no socket pair") }
        guard prepareConnection(ends[0]) else { throw XCTSkip("socket options") }
        return (StubPeer(descriptor: ends[0]), ends[1])
    }

    init(descriptor: Int32) { self.descriptor = descriptor }

    deinit { _ = closeDescriptor(descriptor) }

    func send(_ request: SpeechAppRequest) { sendRaw(SpeechWire.encode(request)) }

    func sendRaw(_ bytes: [UInt8]) { _ = sendSome(descriptor, bytes[...]) }

    /// Every reply waiting; marks the peer closed at the end of the stream.
    func replies() -> [SpeechServiceReply] {
        var out: [SpeechServiceReply] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !closed {
            let count = chunk.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress!, $0.count, 0) }
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                closed = true
                break
            }
            if count == 0 {
                closed = true
                break
            }
            bytesReceived += count
            for line in buffer.append(chunk[0..<count]) {
                if let reply = SpeechWire.decodeReply(line) { out.append(reply) } else { XCTFail("not a reply: \(String(decoding: line, as: UTF8.self))") }
            }
        }
        return out
    }

    func close() { _ = shutdown(descriptor, Int32(SHUT_RDWR)) }
}

/// A deterministic random source.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: Stubs for chunked capture under the service

/// Audio that arrives only when a test feeds it.
final class FedAudioSource: CaptureAudioSource {
    let rate: Int64 = 16_000
    private var deliver: (@Sendable (UnsafeBufferPointer<Float>) -> Void)?
    private(set) var starts = 0
    private(set) var stops = 0
    var isOpen: Bool { deliver != nil }

    func start(deliver: @escaping @Sendable (UnsafeBufferPointer<Float>) -> Void) throws {
        starts += 1
        self.deliver = deliver
    }

    func stop() {
        stops += 1
        deliver = nil
    }

    /// Feeds `seconds` of a loud tone in 100 ms buffers.
    func feed(seconds: Double) {
        let buffer = (0..<1600).map { Float(sin(Double($0) * 0.3) * 0.5) }
        for _ in 0..<Int(seconds * 10) { buffer.withUnsafeBufferPointer { deliver?($0) } }
    }
}

final class PlentyOfDisk: CaptureDiskSpace {
    func availableBytes() throws -> Int64 { 50_000_000_000 }
}

final class CountingPower: CapturePowerAssertion {
    private(set) var held = false
    func hold(reason: String) { held = true }
    func release() { held = false }
}

final class QuietEvents: CaptureSystemEvents {
    func observe(_ handler: @escaping @Sendable (CaptureSystemEvent) -> Void) {}
    func stopObserving() {}
}

/// A real chunked capture in a temporary recordings folder, fed by a test.
final class CaptureRig {
    let source = FedAudioSource()
    let power = CountingPower()
    let files: POSIXCaptureFileSystem
    let recorder: CaptureRecorder

    init(root: String, clock: StubServiceClock) throws {
        files = try XCTUnwrap(POSIXCaptureFileSystem(.onForTesting, root: root))
        let (files, source, power) = (files, source, power)
        recorder = CaptureRecorder { mode in
            ChunkedCapture(switch: .onForTesting, files: files, source: source, clock: clock, disk: PlentyOfDisk(), power: power,
                           events: QuietEvents(), settings: CaptureSettings(device: "test-device", mode: mode))
        }
    }

    /// The recording's manifest, replayed.
    func manifest(_ id: String) throws -> ManifestState {
        let path = try XCTUnwrap(CapturePath([id, RecordingFolder.manifest]))
        return ManifestReplay.replay(try files.readAll(path), identity: ManifestIdentity(id)).state
    }
}
