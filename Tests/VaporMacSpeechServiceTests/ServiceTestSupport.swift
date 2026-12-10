// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore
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

    /// The departures `shutdown` was given, in order.
    private(set) var departures: [AppDeparture?] = []

    func shutdown(_ departure: AppDeparture?) {
        calls.append("shutdown")
        departures.append(departure)
        if !stuck, status?.phase == .listening {
            status?.phase = .paused
            status?.reason = departure == .quit ? .vaporQuit : .vaporQuitUnexpectedly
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
/// path a test gives capture is inside one of these.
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

}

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
            ChunkedCapture(switch: .onForTesting, atRest: .plainForTesting, files: files, source: source, clock: clock, disk: PlentyOfDisk(), power: power,
                           events: QuietEvents(), settings: CaptureSettings(device: "test-device", mode: mode))
        }
    }

    /// The recording's manifest, replayed.
    func manifest(_ id: String) throws -> ManifestState {
        let path = try XCTUnwrap(CapturePath([id, RecordingFolder.manifest]))
        return ManifestReplay.replay(try files.readAll(path), identity: ManifestIdentity(id)).state
    }
}
