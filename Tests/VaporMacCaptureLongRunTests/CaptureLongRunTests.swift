import Foundation
import XCTest
@testable import VaporMacCore
#if canImport(Darwin)
import Darwin
#endif

/// Two hours of audio from a stub source, as fast as the writer goes (at least 50 times
/// real time), with the file system's audio bytes counted rather than kept: the run checks
/// that memory stays flat and that the pieces are the ones the cut rules give.
final class CaptureLongRunTests: XCTestCase {
    func testTwoHoursAtFiftyTimesSpeedStayFlat() throws {
        let rate: Int64 = 16_000
        let hours: Int64 = 2
        let total = Int(hours * 3_600 * rate)
        // 23 s of talk and a 400 ms pause, over and over.
        let loud = 368_000, cycle = 374_400
        var pattern = [Float](repeating: 0, count: cycle)
        for index in 0..<loud { pattern[index] = index % 2 == 0 ? 0.3 : -0.3 }

        let files = CountingFileSystem()
        let source = LongRunSource(rate: rate)
        let capture = ChunkedCapture(switch: ChunkedCaptureSwitch(isOn: true), files: files, source: source, clock: LongRunClock(),
                                     disk: LongRunDisk(), power: LongRunPower(), events: LongRunEvents(),
                                     settings: CaptureSettings(device: "dev_long"))
        let id = "rec_01JLONGRUN"
        let started = Date()
        try capture.start(id: id)
        var sent = 0
        var sincePump = 0
        var peakAtTenMinutes: Int64?
        var buffersAtTenMinutes = 0
        let tenMinutes = Int(600 * rate)
        while sent < total {
            let count = min(1024, total - sent, cycle - sent % cycle)
            pattern.withUnsafeBufferPointer { all in
                source.emit(UnsafeBufferPointer(rebasing: all[(sent % cycle)..<(sent % cycle + count)]))
            }
            sent += count
            sincePump += count
            if sincePump >= 4_000 {
                capture.pump()
                sincePump = 0
            }
            if peakAtTenMinutes == nil, sent >= tenMinutes {
                capture.pump()
                peakAtTenMinutes = Self.peakResidentBytes()
                buffersAtTenMinutes = capture.bufferBytes
            }
        }
        capture.pump()
        let peakAtEnd = Self.peakResidentBytes()
        let buffersAtEnd = capture.bufferBytes
        capture.finish()
        let seconds = Date().timeIntervalSince(started)
        XCTAssertNil(capture.status.failure)

        // The pieces: exactly the cut rules' offline answer for this audio.
        let silences = stride(from: loud, to: total, by: cycle).map { SampleRange(Int64($0), Int64(min($0 + cycle - loud, total))) }
        let expected = CutRules.standard.pieces(stops: [Int64(total)], silences: silences)
        let replay = ManifestReplay.replay(files.manifest, identity: ManifestIdentity(id))
        XCTAssertEqual(replay.damage, [])
        XCTAssertEqual(replay.state.orderedPieces.map(\.range), expected.map(\.range))
        XCTAssertEqual(replay.state.recording.speechSamples, Int64(total))
        XCTAssertEqual(files.audioBytes, Int64(total) * 2 + Int64(expected.count * CAFAudio.headerBytes))
        XCTAssertEqual(files.audioFiles, expected.count)

        // Memory: the capture's buffers did not change, and the process's peak resident size
        // grew by less than 16 MB from minute 10 to minute 120.
        let early = try XCTUnwrap(peakAtTenMinutes)
        XCTAssertEqual(buffersAtEnd, buffersAtTenMinutes)
        let growth = peakAtEnd - early
        XCTAssertLessThan(growth, 16 << 20, "peak resident size grew by \(growth) bytes")
        let speed = Double(total) / Double(rate) / seconds
        XCTAssertGreaterThanOrEqual(speed, 50, "ran at \(speed) times real time")
        print("PERF_METRIC capture_long_run_speed=\(Int(speed)) pieces=\(expected.count) peak_growth_bytes=\(growth) buffers_bytes=\(buffersAtEnd)")
    }

    /// The process's peak resident size in bytes.
    static func peakResidentBytes() -> Int64 {
        #if canImport(Darwin)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Int64(usage.ru_maxrss)
        #else
        // VmHWM, in kB: the same peak, without glibc's enum for RUSAGE_SELF.
        let status = (try? String(contentsOfFile: "/proc/self/status", encoding: .utf8)) ?? ""
        let line = status.split(separator: "\n").first { $0.hasPrefix("VmHWM:") } ?? ""
        return (Int64(line.split(whereSeparator: { $0 == " " || $0 == "\t" }).dropFirst().first ?? "") ?? 0) * 1024
        #endif
    }
}

/// Keeps the manifest's bytes and counts the audio's.
final class CountingFileSystem: CaptureFileSystem {
    private(set) var manifest: [UInt8] = []
    private(set) var audioBytes: Int64 = 0
    private(set) var audioFiles = 0
    private var directories: Set<CapturePath> = [.root]
    private var sizes: [CapturePath: Int64] = [:]
    private var handles: [Int: CapturePath] = [:]
    private var next = 0

    func makeDirectory(_ path: CapturePath) throws { directories.insert(path) }
    func create(_ path: CapturePath) throws -> CaptureFile {
        guard sizes[path] == nil else { throw CaptureFileError.exists(path.description) }
        sizes[path] = 0
        if path.name?.hasSuffix(".caf") == true { audioFiles += 1 }
        return handle(path)
    }
    func openForAppending(_ path: CapturePath) throws -> CaptureFile { handle(path) }
    private func handle(_ path: CapturePath) -> CaptureFile {
        next += 1
        handles[next] = path
        return CaptureFile(id: next)
    }
    func write(_ file: CaptureFile, _ bytes: UnsafeRawBufferPointer) throws {
        guard let path = handles[file.id] else { return }
        sizes[path, default: 0] += Int64(bytes.count)
        if path.name == RecordingFolder.manifest { manifest.append(contentsOf: bytes) } else { audioBytes += Int64(bytes.count) }
    }
    func sync(_ file: CaptureFile) throws {}
    func close(_ file: CaptureFile) { handles[file.id] = nil }
    func syncDirectory(_ path: CapturePath) throws {}
    func read(_ path: CapturePath, at offset: Int64, count: Int) throws -> [UInt8] {
        guard path.name == RecordingFolder.manifest else { return [] }
        return Array(manifest.dropFirst(Int(offset)).prefix(count))
    }
    func size(_ path: CapturePath) throws -> Int64 { sizes[path] ?? 0 }
    func list(_ path: CapturePath) throws -> [String] { sizes.keys.filter { $0.parent == path }.compactMap(\.name) }
    func isDirectory(_ path: CapturePath) -> Bool { directories.contains(path) }
    func truncate(_ path: CapturePath, to length: Int64) throws {}
    func lock(_ path: CapturePath) throws -> CaptureLock? { CaptureLock(id: 0) }
    func unlock(_ lock: CaptureLock) {}
    func permissions(_ path: CapturePath) throws -> Int { 0o600 }
    func rename(_ from: CapturePath, to: CapturePath) throws {}
    func remove(_ path: CapturePath) throws {}
}

final class LongRunSource: CaptureAudioSource {
    let rate: Int64
    private var deliver: (@Sendable (UnsafeBufferPointer<Float>) -> Void)?
    init(rate: Int64) { self.rate = rate }
    func start(deliver: @escaping @Sendable (UnsafeBufferPointer<Float>) -> Void) throws { self.deliver = deliver }
    func stop() { deliver = nil }
    func emit(_ samples: UnsafeBufferPointer<Float>) { deliver?(samples) }
}

final class LongRunClock: CaptureClock {
    private var ms: Int64 = 1_796_763_851_000
    func nowMs() -> Int64 {
        ms += 250
        return ms
    }
}

final class LongRunDisk: CaptureDiskSpace {
    func availableBytes() throws -> Int64 { 100_000_000_000 }
}

final class LongRunPower: CapturePowerAssertion {
    func hold(reason: String) {}
    func release() {}
}

final class LongRunEvents: CaptureSystemEvents {
    func observe(_ handler: @escaping @Sendable (CaptureSystemEvent) -> Void) {}
    func stopObserving() {}
}
