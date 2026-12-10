// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore

/// An in-memory file system that models what survives a crash: a file's bytes are durable
/// once synced, and a new name once its folder is synced. It can fail at the n-th
/// operation, once or for good (a crash: every later call fails too), and `crashImage`
/// gives what a later launch would find, keeping a random part of what was written but not
/// synced.
final class MemoryFileSystem: CaptureFileSystem {
    struct Node: Equatable {
        var isDirectory: Bool
        var data: [UInt8] = []
        var durable: [UInt8] = []
        var mode: Int
        var nameDurable: Bool
        var modifiedMs: Int64 = 0
        /// The name this node had before a rename whose new name is not yet durable: a power
        /// loss before the folder is forced leaves it there, not lost.
        var previous: CapturePath?
    }

    enum Failure {
        case once
        case crash
    }

    private(set) var nodes: [CapturePath: Node] = [.root: Node(isDirectory: true, mode: 0o700, nameDurable: true)]
    private var handles: [Int: CapturePath] = [:]
    private var lockHolders: [CapturePath: Int] = [:]
    private var lockPaths: [Int: CapturePath] = [:]
    private var nextId = 0
    /// Operations that can fail, counted from 1.
    private(set) var operations = 0
    var failAt: Int?
    var failure = Failure.crash
    /// Operations that fail once each, the run going on after them.
    var failOnceAt: Set<Int> = []
    private(set) var crashed = false
    private(set) var removed: [CapturePath] = []
    /// Called with each operation's number before it runs: what the disk holds then is what
    /// a crash at that operation leaves.
    var beforeOperation: ((Int) -> Void)?
    /// Every path a call named.
    private(set) var touched: Set<CapturePath> = []
    /// The file system's clock, for modification times.
    var nowMs: Int64 = 0
    /// Every counted operation, in order: its kind and path.
    private(set) var log: [(kind: String, path: CapturePath)] = []
    /// Called before each sync of a file, to time forces.
    var onSync: ((CapturePath) -> Void)?
    /// A write at this operation number appends half its bytes and then fails: a short write.
    var shortWriteAt: Int?
    /// Every write, by the handle that made it: the file's path, the handle, and whether the
    /// handle is the one that created the file.
    private(set) var writes: [(path: CapturePath, handle: Int, byCreator: Bool, bytes: [UInt8])] = []
    private var creators: [CapturePath: Int] = [:]

    private func step(_ path: CapturePath, _ kind: String = "other") throws {
        touched.insert(path)
        if crashed { throw CaptureFileError.io("crashed", 5) }
        operations += 1
        log.append((kind, path))
        beforeOperation?(operations)
        if operations == failAt {
            if failure == .crash { crashed = true }
            throw CaptureFileError.io("injected at \(operations)", 5)
        }
        if failOnceAt.contains(operations) { throw CaptureFileError.io("injected once at \(operations)", 5) }
    }

    private func parentExists(_ path: CapturePath) -> Bool { nodes[path.parent]?.isDirectory == true }

    func makeDirectory(_ path: CapturePath) throws {
        try step(path, "mkdir")
        if let node = nodes[path] {
            guard node.isDirectory else { throw CaptureFileError.exists(path.description) }
            return
        }
        guard parentExists(path) else { throw CaptureFileError.missing(path.description) }
        nodes[path] = Node(isDirectory: true, mode: 0o700, nameDurable: false)
    }

    func create(_ path: CapturePath) throws -> CaptureFile {
        try step(path, "create")
        guard nodes[path] == nil else { throw CaptureFileError.exists(path.description) }
        guard parentExists(path) else { throw CaptureFileError.missing(path.description) }
        nodes[path] = Node(isDirectory: false, mode: 0o600, nameDurable: false, modifiedMs: nowMs)
        let made = handle(path)
        creators[path] = made.id
        return made
    }

    func openForAppending(_ path: CapturePath) throws -> CaptureFile {
        try step(path, "open")
        guard nodes[path]?.isDirectory == false else { throw CaptureFileError.missing(path.description) }
        return handle(path)
    }

    /// Handles opened read-only, to force: a write through one fails.
    private var readOnly: Set<Int> = []

    func openForForcing(_ path: CapturePath) throws -> CaptureFile {
        try step(path, "openforce")
        guard nodes[path]?.isDirectory == false else { throw CaptureFileError.missing(path.description) }
        let made = handle(path)
        readOnly.insert(made.id)
        return made
    }

    private func handle(_ path: CapturePath) -> CaptureFile {
        nextId += 1
        handles[nextId] = path
        return CaptureFile(id: nextId)
    }

    func write(_ file: CaptureFile, _ bytes: UnsafeRawBufferPointer) throws {
        guard let path = handles[file.id] else { throw CaptureFileError.io("closed", 9) }
        guard !readOnly.contains(file.id) else { throw CaptureFileError.io("read-only", 9) }
        if !crashed, operations + 1 == shortWriteAt {
            operations += 1
            log.append(("write", path))
            beforeOperation?(operations)
            let half = Array(bytes.prefix(bytes.count / 2))
            nodes[path]?.data.append(contentsOf: half)
            writes.append((path, file.id, creators[path] == file.id, half))
            throw CaptureFileError.io("short write at \(operations)", 28)
        }
        try step(path, "write")
        nodes[path]?.data.append(contentsOf: bytes)
        nodes[path]?.modifiedMs = nowMs
        writes.append((path, file.id, creators[path] == file.id, Array(bytes)))
    }

    func sync(_ file: CaptureFile) throws {
        guard let path = handles[file.id] else { throw CaptureFileError.io("closed", 9) }
        onSync?(path)
        try step(path, "sync")
        if let data = nodes[path]?.data { nodes[path]?.durable = data }
    }

    func close(_ file: CaptureFile) {
        handles[file.id] = nil
        readOnly.remove(file.id)
    }

    func syncDirectory(_ path: CapturePath) throws {
        try step(path, "dirsync")
        for key in nodes.keys where key.components.count == path.components.count + 1 && key.parent == path {
            nodes[key]?.nameDurable = true
            nodes[key]?.previous = nil
        }
    }

    func read(_ path: CapturePath, at offset: Int64, count: Int) throws -> [UInt8] {
        try step(path, "read")
        guard let node = nodes[path], !node.isDirectory else { throw CaptureFileError.missing(path.description) }
        let start = Int(min(Int64(node.data.count), max(0, offset)))
        let out = Array(node.data[start..<(start + min(node.data.count - start, max(0, count)))])
        largestRead = max(largestRead, out.count)
        return out
    }

    /// The most bytes one read returned.
    private(set) var largestRead = 0

    func size(_ path: CapturePath) throws -> Int64 {
        try step(path)
        guard let node = nodes[path], !node.isDirectory else { throw CaptureFileError.missing(path.description) }
        return Int64(node.data.count)
    }

    func list(_ path: CapturePath) throws -> [String] {
        try step(path)
        guard nodes[path]?.isDirectory == true else { throw CaptureFileError.missing(path.description) }
        return nodes.keys.filter { $0.components.count == path.components.count + 1 && $0.parent == path }.compactMap(\.name)
    }

    func isDirectory(_ path: CapturePath) -> Bool {
        touched.insert(path)
        return nodes[path]?.isDirectory == true
    }

    func isRegularFile(_ path: CapturePath) throws -> Bool {
        try step(path)
        guard let node = nodes[path] else { throw CaptureFileError.missing(path.description) }
        return !node.isDirectory
    }

    func truncate(_ path: CapturePath, to length: Int64) throws {
        try step(path, "truncate")
        guard var node = nodes[path], !node.isDirectory else { throw CaptureFileError.missing(path.description) }
        node.data = Array(node.data.prefix(Int(length)))
        node.durable = node.data
        nodes[path] = node
    }

    func lock(_ path: CapturePath) throws -> CaptureLock? {
        try takeLock(path, create: true)
    }

    func inspectionLock(_ path: CapturePath) throws -> CaptureLock? {
        try takeLock(path, create: false)
    }

    private func takeLock(_ path: CapturePath, create: Bool) throws -> CaptureLock? {
        try step(path)
        guard lockHolders[path] == nil else { return nil }
        if create, nodes[path] == nil {
            guard parentExists(path) else { throw CaptureFileError.missing(path.description) }
            nodes[path] = Node(isDirectory: false, mode: 0o600, nameDurable: false)
        }
        nextId += 1
        lockHolders[path] = nextId
        lockPaths[nextId] = path
        return CaptureLock(id: nextId)
    }

    func unlock(_ lock: CaptureLock) {
        if let path = lockPaths.removeValue(forKey: lock.id) { lockHolders[path] = nil }
    }

    var heldLocks: Int { lockHolders.count }

    func isLocked(_ path: CapturePath) throws -> Bool {
        try step(path)
        return lockHolders[path] != nil
    }

    func modifiedMs(_ path: CapturePath) throws -> Int64 {
        try step(path)
        guard let node = nodes[path] else { throw CaptureFileError.missing(path.description) }
        return node.modifiedMs
    }

    /// Appends to a file as another program would, outside the counted operations.
    func grow(_ path: CapturePath, by bytes: [UInt8]) {
        guard var node = nodes[path] else { return }
        node.data.append(contentsOf: bytes)
        node.durable = node.data
        node.modifiedMs = nowMs
        nodes[path] = node
    }

    func permissions(_ path: CapturePath) throws -> Int {
        guard let node = nodes[path] else { throw CaptureFileError.missing(path.description) }
        return node.mode
    }

    func rename(_ from: CapturePath, to: CapturePath) throws {
        try step(from, "rename")
        guard nodes[to] == nil, nodes[from] != nil else { throw CaptureFileError.exists(to.description) }
        for (key, node) in nodes where key.components.starts(with: from.components) {
            let moved = CapturePath(to.components + key.components.dropFirst(from.components.count))!
            nodes[key] = nil
            var node = node
            if key == from {
                // Until the folder is forced, a power loss leaves the old name, as a real
                // rename does, not neither name.
                node.previous = node.nameDurable ? from : node.previous
                node.nameDurable = false
            }
            nodes[moved] = node
        }
    }

    func remove(_ path: CapturePath) throws {
        try step(path, "remove")
        guard let node = nodes[path] else { throw CaptureFileError.missing(path.description) }
        if node.isDirectory, nodes.keys.contains(where: { $0.parent == path && $0 != path }) {
            throw CaptureFileError.io("not empty", 66)
        }
        nodes[path] = nil
        removed.append(path)
    }

    /// What a later launch finds: names whose folders were synced, each file's synced bytes,
    /// and a random part of the bytes written after (the disk may have kept some).
    /// Where `path` is after a power loss: a renamed folder whose new name is not durable is
    /// back at its old name, with its contents. Nil when the name is lost.
    private func durablePath(_ path: CapturePath) -> CapturePath? {
        var components: [String] = []
        for depth in 1...max(1, path.components.count) where depth <= path.components.count {
            let prefix = CapturePath(Array(path.components.prefix(depth)))!
            guard let node = nodes[prefix] else { return nil }
            if node.nameDurable {
                components.append(prefix.name!)
            } else if let previous = node.previous, previous.components.count == depth {
                components = previous.components
            } else {
                return nil
            }
        }
        return CapturePath(components)
    }

    func crashImage(_ rng: inout SeededGenerator) -> MemoryFileSystem {
        let image = MemoryFileSystem()
        let order = nodes.keys.sorted { ($0.components.count, $0.description) < ($1.components.count, $1.description) }
        for original in order where original != .root {
            guard let path = durablePath(original), var node = nodes[original], image.nodes[path.parent] != nil, image.nodes[path] == nil else { continue }
            node.nameDurable = true
            node.previous = nil
            var kept = node
            // Files are only appended to, and a truncate sets both, so the synced bytes are
            // always a prefix of the written ones.
            if !node.isDirectory {
                kept.data = Array(node.data.prefix(node.durable.count + rng.int(0...max(0, node.data.count - node.durable.count))))
            }
            kept.durable = kept.data
            image.nodes[path] = kept
        }
        return image
    }

    /// Only what was forced to disk: a power loss with nothing more kept.
    func durableImage() -> MemoryFileSystem {
        let image = MemoryFileSystem()
        let order = nodes.keys.sorted { ($0.components.count, $0.description) < ($1.components.count, $1.description) }
        for original in order where original != .root {
            guard let path = durablePath(original), var node = nodes[original], image.nodes[path.parent] != nil, image.nodes[path] == nil else { continue }
            node.nameDurable = true
            node.previous = nil
            var kept = node
            kept.data = node.durable
            image.nodes[path] = kept
        }
        return image
    }

    /// Every byte as written, as if the disk kept it all.
    func image() -> MemoryFileSystem {
        let image = MemoryFileSystem()
        for (path, node) in nodes {
            var kept = node
            kept.durable = node.data
            kept.nameDurable = true
            image.nodes[path] = kept
        }
        return image
    }

    func data(_ path: CapturePath) -> [UInt8]? { nodes[path]?.data }
}

final class StubSource: CaptureAudioSource {
    let rate: Int64
    private var deliver: (@Sendable (UnsafeBufferPointer<Float>) -> Void)?
    private(set) var starts = 0
    private(set) var stops = 0
    var failStart = false

    init(rate: Int64 = 16_000) {
        self.rate = rate
    }

    var isRunning: Bool { deliver != nil }

    func start(deliver: @escaping @Sendable (UnsafeBufferPointer<Float>) -> Void) throws {
        guard !failStart else { throw CaptureFileError.io("no microphone", 0) }
        starts += 1
        self.deliver = deliver
    }

    func stop() {
        if deliver != nil { stops += 1 }
        deliver = nil
    }

    func emit(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { deliver?($0) }
    }

    func emit(_ samples: UnsafeBufferPointer<Float>) {
        deliver?(samples)
    }
}

final class StubClock: CaptureClock {
    var ms: Int64 = 1_796_763_851_000
    func nowMs() -> Int64 {
        ms += 1
        return ms
    }
}

final class StubDisk: CaptureDiskSpace {
    var available: Int64 = 50_000_000_000
    private(set) var reads = 0
    func availableBytes() throws -> Int64 {
        reads += 1
        return available
    }
}

final class StubPower: CapturePowerAssertion {
    private(set) var held = false
    private(set) var holds = 0
    private(set) var doubleCalls = 0
    func hold(reason: String) {
        if held { doubleCalls += 1 }
        held = true
        holds += 1
    }
    func release() {
        if !held { doubleCalls += 1 }
        held = false
    }
}

final class StubEvents: CaptureSystemEvents {
    private var handler: (@Sendable (CaptureSystemEvent) -> Void)?
    var observing: Bool { handler != nil }
    func observe(_ handler: @escaping @Sendable (CaptureSystemEvent) -> Void) { self.handler = handler }
    func stopObserving() { handler = nil }
    func send(_ event: CaptureSystemEvent) { handler?(event) }
}

/// A capture with stubs around it, driven the way its owner drives it: buffers of 1,024
/// samples from the source, a pump every 250 ms of audio.
struct CaptureRig {
    let files: CaptureFileSystem
    let source: StubSource
    let clock = StubClock()
    let disk = StubDisk()
    let power = StubPower()
    let events = StubEvents()
    let capture: ChunkedCapture
    static let device = "dev_test"
    static let on = ChunkedCaptureSwitch.onForTesting

    init(files: CaptureFileSystem, switch captureSwitch: ChunkedCaptureSwitch = CaptureRig.on, rate: Int64 = 16_000,
         atRest: CaptureAtRest = .plainForTesting, forceClock: CaptureMonotonicClock = SystemMonotonicClock()) {
        self.files = files
        source = StubSource(rate: rate)
        capture = ChunkedCapture(switch: captureSwitch, atRest: atRest, files: files, source: source, clock: clock, disk: disk, power: power,
                                 events: events, settings: CaptureSettings(device: Self.device), forceClock: forceClock)
    }

    /// Feeds `audio` and pumps every 250 ms of it, checking that the power assertion is held
    /// exactly while listening.
    func feed(_ audio: [Float], file: StaticString = #filePath, line: UInt = #line) {
        var index = 0
        var sincePump = 0
        let quarter = Int(source.rate / 4)
        while index < audio.count, source.isRunning {
            let end = min(audio.count, index + 1024)
            audio.withUnsafeBufferPointer { source.emit(UnsafeBufferPointer(rebasing: $0[index..<end])) }
            sincePump += end - index
            index = end
            if sincePump >= quarter {
                capture.pump()
                sincePump = 0
                checkPower(file: file, line: line)
            }
        }
        capture.pump()
        checkPower(file: file, line: line)
    }

    func checkPower(file: StaticString = #filePath, line: UInt = #line) {
        let listening = capture.status.phase == .listening && capture.status.failure == nil
        XCTAssertEqual(power.held, listening && source.isRunning, "the assertion is held only while listening", file: file, line: line)
        XCTAssertEqual(power.doubleCalls, 0, file: file, line: line)
    }
}

/// Speech-like audio: loud stretches and silences, in samples (16 kHz unless given).
enum TestAudio {
    static func loud(_ samples: Int) -> [Float] {
        var out = [Float](repeating: 0.3, count: samples)
        for index in stride(from: 1, to: samples, by: 2) { out[index] = -0.3 }
        return out
    }

    static func quiet(_ samples: Int) -> [Float] {
        [Float](repeating: 0, count: samples)
    }

    static func seconds(_ s: Double, rate: Int64 = 16_000) -> Int { Int(s * Double(rate)) }

    /// Talk with a 400 ms pause every `every` seconds, for `total` seconds.
    static func talk(seconds total: Double, pauseEvery every: Double = 23, rate: Int64 = 16_000) -> [Float] {
        var out: [Float] = []
        let pause = seconds(0.4, rate: rate), all = seconds(total, rate: rate)
        while out.count < all {
            out += loud(min(seconds(every, rate: rate), all - out.count))
            if out.count < all { out += quiet(min(pause, all - out.count)) }
        }
        return out
    }
}

/// A small, seedable generator (SplitMix64), so a failing case replays from its seed.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound) &+ 1
        return range.lowerBound + Int(span == 0 ? next() : next().multipliedFullWidth(by: span).high)
    }
}

/// What a recording's folder holds, read back.
struct FolderReading {
    let replay: ManifestReplay.Result
    /// Whole samples in each chunk file, by index.
    let chunkSamples: [Int: Int64]

    init(_ files: CaptureFileSystem, id: String) throws {
        let manifest = RecordingFolder.manifestPath(id)!
        replay = ManifestReplay.replay((try? files.readAll(manifest)) ?? [], identity: ManifestIdentity(id))
        var samples: [Int: Int64] = [:]
        for index in try RecordingFolder.chunksOnDisk(id, files: files) {
            samples[index] = try RecordingFolder.samples(inChunk: index, of: id, files: files).samples
        }
        chunkSamples = samples
    }

    var state: ManifestState { replay.state }
}

// The merged tests drive format 1, plain chunks: these keep their calls as they were.
extension ChunkedCapture {
    convenience init(switch captureSwitch: ChunkedCaptureSwitch, files: CaptureFileSystem, source: CaptureAudioSource, clock: CaptureClock,
                     disk: CaptureDiskSpace, power: CapturePowerAssertion, events: CaptureSystemEvents, settings: CaptureSettings) {
        self.init(switch: captureSwitch, atRest: .plainForTesting, files: files, source: source, clock: clock, disk: disk, power: power,
                  events: events, settings: settings)
    }
}

extension RecordingRecovery {
    @discardableResult
    static func markInterrupted(_ captureSwitch: ChunkedCaptureSwitch, id: String, files: CaptureFileSystem, device: String,
                                clock: CaptureClock) throws -> ManifestState {
        try markInterrupted(captureSwitch, atRest: .plainForTesting, id: id, files: files, device: device, clock: clock)
    }
}

extension LegacyDictationMigration {
    static func migrate(_ captureSwitch: ChunkedCaptureSwitch, legacy: CaptureFileSystem, recordings: CaptureFileSystem, device: String,
                        clock: CaptureClock) throws -> Outcome {
        try migrate(captureSwitch, atRest: .plainForTesting, legacy: legacy, recordings: recordings, device: device, clock: clock)
    }
}
