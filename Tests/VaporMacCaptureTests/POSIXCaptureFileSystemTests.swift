// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore

/// The file system on disk, always under a new temporary folder that the test removes.
final class POSIXCaptureFileSystemTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("capture-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func fileSystem() -> POSIXCaptureFileSystem {
        POSIXCaptureFileSystem(CaptureRig.on, root: base.appendingPathComponent("recordings").path)!
    }

    private func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    /// A whole session on disk: every folder it made is 0700 and every file 0600, whatever
    /// the process's umask, and nothing was made outside the root.
    func testEveryFolderIs0700AndEveryFile0600() throws {
        let previous = umask(0)
        defer { umask(previous) }
        let files = fileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: "rec_01JDISK")
        rig.feed(TestAudio.talk(seconds: 40, pauseEvery: 21))
        rig.capture.pause(.toggle)
        try rig.capture.resume()
        rig.feed(TestAudio.loud(TestAudio.seconds(2)))
        rig.capture.finish()
        XCTAssertNil(rig.capture.status.failure)

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path), ["recordings"], "nothing outside the root")
        var folders = 0, regular = 0
        let root = base.appendingPathComponent("recordings")
        XCTAssertEqual(try mode(root), 0o700)
        for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])! {
            let isFolder = (try url.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true
            XCTAssertEqual(try mode(url), isFolder ? 0o700 : 0o600, url.lastPathComponent)
            if isFolder { folders += 1 } else { regular += 1 }
        }
        XCTAssertEqual(folders, 2, "the recording and its audio")
        XCTAssertEqual(regular, 2 + 3, "manifest, lock, and three chunks")
        let reading = try FolderReading(files, id: "rec_01JDISK")
        XCTAssertEqual(reading.replay.damage, [])
        XCTAssertEqual(reading.state.recording.speechSamples, Int64(TestAudio.seconds(42)))
        for piece in reading.state.orderedPieces { XCTAssertEqual(reading.chunkSamples[piece.index], piece.range.length) }
    }

    /// The lock is exclusive between owners, and free again once let go.
    func testTheOwnerLockIsExclusive() throws {
        let first = fileSystem(), second = fileSystem()
        try first.makeDirectory(.root)
        let path = CapturePath(["owner.lock"])!
        let held = try XCTUnwrap(try first.lock(path))
        XCTAssertNil(try second.lock(path), "another owner holds it")
        first.unlock(held)
        let taken = try XCTUnwrap(try second.lock(path))
        second.unlock(taken)
        XCTAssertEqual(try first.permissions(path), 0o600)
    }

    /// A new file never replaces one that is there, and never follows a link out of the root.
    func testANewFileNeverReplacesOrFollows() throws {
        let files = fileSystem()
        try files.makeDirectory(.root)
        let name = CapturePath(["c000000.caf"])!
        let file = try files.create(name)
        try files.write(file, [1, 2, 3])
        files.close(file)
        XCTAssertThrowsError(try files.create(name)) { XCTAssertEqual($0 as? CaptureFileError, .exists("c000000.caf")) }
        XCTAssertEqual(try files.read(name, at: 0, count: 10), [1, 2, 3])
        let outside = base.appendingPathComponent("outside")
        try Data([9]).write(to: outside)
        try FileManager.default.createSymbolicLink(atPath: base.appendingPathComponent("recordings/link").path, withDestinationPath: outside.path)
        XCTAssertThrowsError(try files.create(CapturePath(["link"])!))
        XCTAssertThrowsError(try files.openForAppending(CapturePath(["link"])!))
        XCTAssertEqual(try Data(contentsOf: outside), Data([9]))
    }

    /// The crash path on disk: an open chunk and a torn line, recovered with nothing lost.
    func testRecoveryOnDisk() throws {
        let id = "rec_01JTORN"
        do {
            let writing = DyingFileSystem(fileSystem())
            let rig = CaptureRig(files: writing)
            try rig.capture.start(id: id)
            rig.feed(TestAudio.loud(TestAudio.seconds(33)))
            // A line half written, then the process dies: nothing more reaches the disk, and
            // its descriptors, and so its lock, go with it when this scope ends.
            let manifest = try writing.openForAppending(RecordingFolder.manifestPath(id)!)
            try writing.write(manifest, Array(#"{"s":9,"t":"ev"#.utf8))
            writing.dead = true
        }
        let files = fileSystem()
        let offers = try RecordingRecovery.scan(CaptureRig.on, files: files, device: CaptureRig.device)
        XCTAssertEqual(offers.map(\.id), [id])
        XCTAssertEqual(offers.first?.closedSamples, 480_000)
        XCTAssertGreaterThan(offers.first?.openSamples ?? 0, 0)
        let state = try RecordingRecovery.markInterrupted(CaptureRig.on, id: id, files: files, device: CaptureRig.device, clock: StubClock())
        XCTAssertEqual(state.recording.phase, .interrupted)
        let reading = try FolderReading(files, id: id)
        XCTAssertEqual(reading.replay.damage, [])
        XCTAssertEqual(reading.state.orderedPieces.map(\.index), [0, 1])
        XCTAssertEqual(reading.chunkSamples[1], reading.state.pieces[1]?.range.length)
        XCTAssertGreaterThanOrEqual(reading.state.recording.speechSamples, Int64(TestAudio.seconds(33)) - 16_000, "at most a second lost")
    }

    /// The scan creates nothing: a folder with no lock file is read without one being made.
    /// A folder it cannot read (a lock file that is a link, a missing manifest) is reported
    /// and the scan goes on to the next.
    func testTheScanCreatesNothingAndReportsABadFolder() throws {
        let files = fileSystem()
        for id in ["rec_01JA", "rec_01JB", "rec_01JC"] {
            let rig = CaptureRig(files: files)
            try rig.capture.start(id: id)
            rig.feed(TestAudio.loud(TestAudio.seconds(1)))
            rig.capture.shutdown()
        }
        let root = base.appendingPathComponent("recordings")
        try FileManager.default.removeItem(at: root.appendingPathComponent("rec_01JA/owner.lock"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("rec_01JB/owner.lock"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("rec_01JB/owner.lock").path,
                                                   withDestinationPath: base.appendingPathComponent("elsewhere").path)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("rec_01JD"), withIntermediateDirectories: false)
        let offers = try RecordingRecovery.scan(CaptureRig.on, files: files, device: CaptureRig.device)
        XCTAssertEqual(offers.map(\.id), ["rec_01JA", "rec_01JB", "rec_01JC", "rec_01JD"])
        XCTAssertEqual(offers[0].offer, .recover)
        if case .unreadable = offers[1].offer {} else { XCTFail("\(offers[1].offer)") }
        XCTAssertEqual(offers[2].offer, .recover)
        XCTAssertEqual(offers[3].offer, .unreadable(.missing("rec_01JD/manifest.jsonl")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("rec_01JA/owner.lock").path), "no lock file made")
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.appendingPathComponent("elsewhere").path), "the link was not followed")
    }

    /// Nothing can be made without a switch that is on.
    func testTheFileSystemNeedsTheSwitch() {
        XCTAssertNil(POSIXCaptureFileSystem(.off, root: base.path))
    }

    func testFreeSpaceIsRead() throws {
        XCTAssertGreaterThan(try VolumeDiskSpace(path: base.path).availableBytes(), 0)
        XCTAssertThrowsError(try VolumeDiskSpace(path: base.appendingPathComponent("missing").path).availableBytes())
    }
}

/// A file system whose process has died: once `dead`, every write, force, and change fails,
/// while descriptors and locks are still let go, as the kernel does for a dead process.
private final class DyingFileSystem: CaptureFileSystem {
    let base: CaptureFileSystem
    var dead = false

    init(_ base: CaptureFileSystem) { self.base = base }

    private func alive(_ path: String = "") throws {
        if dead { throw CaptureFileError.io(path, 5) }
    }

    func makeDirectory(_ path: CapturePath) throws { try alive(); try base.makeDirectory(path) }
    func create(_ path: CapturePath) throws -> CaptureFile { try alive(); return try base.create(path) }
    func openForAppending(_ path: CapturePath) throws -> CaptureFile { try alive(); return try base.openForAppending(path) }
    func openForForcing(_ path: CapturePath) throws -> CaptureFile { try alive(); return try base.openForForcing(path) }
    func write(_ file: CaptureFile, _ bytes: UnsafeRawBufferPointer) throws { try alive(); try base.write(file, bytes) }
    func sync(_ file: CaptureFile) throws { try alive(); try base.sync(file) }
    func close(_ file: CaptureFile) { base.close(file) }
    func syncDirectory(_ path: CapturePath) throws { try alive(); try base.syncDirectory(path) }
    func read(_ path: CapturePath, at offset: Int64, count: Int) throws -> [UInt8] { try base.read(path, at: offset, count: count) }
    func size(_ path: CapturePath) throws -> Int64 { try base.size(path) }
    func list(_ path: CapturePath) throws -> [String] { try base.list(path) }
    func isDirectory(_ path: CapturePath) -> Bool { base.isDirectory(path) }
    func truncate(_ path: CapturePath, to length: Int64) throws { try alive(); try base.truncate(path, to: length) }
    func lock(_ path: CapturePath) throws -> CaptureLock? { try alive(); return try base.lock(path) }
    func unlock(_ lock: CaptureLock) { base.unlock(lock) }
    func isLocked(_ path: CapturePath) throws -> Bool { try base.isLocked(path) }
    func modifiedMs(_ path: CapturePath) throws -> Int64 { try base.modifiedMs(path) }
    func permissions(_ path: CapturePath) throws -> Int { try base.permissions(path) }
    func rename(_ from: CapturePath, to: CapturePath) throws { try alive(); try base.rename(from, to: to) }
    func remove(_ path: CapturePath) throws { try alive(); try base.remove(path) }
}
