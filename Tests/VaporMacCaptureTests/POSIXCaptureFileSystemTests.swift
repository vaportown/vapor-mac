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

    func testRecoveryOwnsTheFolderDuringReadsAndEmptyStartRemoval() throws {
        let files = fileSystem()
        let competing = fileSystem()
        let observer = DyingFileSystem(files)
        for id in ["rec_01JHOLD", "rec_01JNOLOCK"] {
            let rig = CaptureRig(files: files)
            try rig.capture.start(id: id)
            rig.capture.shutdown()
            let lock = try XCTUnwrap(RecordingFolder.lockPath(id))
            let manifest = try XCTUnwrap(RecordingFolder.manifestPath(id))
            if id == "rec_01JNOLOCK" { try files.remove(lock) }
            var read = false
            observer.beforeRead = { path in
                guard path == manifest else { return }
                read = true
                if let owner = try competing.lock(lock) {
                    competing.unlock(owner)
                    XCTFail("A writer entered while the scan was reading")
                }
            }
            _ = try RecordingRecovery.scan(CaptureRig.on, files: observer, device: CaptureRig.device)
            XCTAssertTrue(read)
            if id == "rec_01JNOLOCK" { XCTAssertFalse(FileManager.default.fileExists(atPath: files.root + "/" + lock.description)) }
            let nextOwner = try XCTUnwrap(competing.lock(lock))
            competing.unlock(nextOwner)
        }
        let id = "rec_01JEMPTY"
        let folder = try XCTUnwrap(RecordingFolder.folder(id))
        let lock = try XCTUnwrap(RecordingFolder.lockPath(id))
        let key = try XCTUnwrap(folder.appending(AudioSealLayout.keyFileName))
        try files.makeDirectory(folder)
        files.close(try files.create(key))
        var removing = false
        observer.beforeRemove = { path in
            guard path == key else { return }
            removing = true
            if let owner = try competing.lock(lock) {
                competing.unlock(owner)
                XCTFail("A writer entered while the abandoned folder was being removed")
            }
        }
        let removed = try RecordingRecovery.removeStartsWithoutAudio(CaptureRig.on, files: observer)
        XCTAssertTrue(removed.contains(id))
        XCTAssertTrue(removing)
    }

    func testEmptyStartCleanupPreservesAudioWithAnUnexpectedFileType() throws {
        let files = fileSystem()
        let id = "rec_01JAUDIO"
        try files.makeDirectory(.root)
        try files.makeDirectory(XCTUnwrap(RecordingFolder.folder(id)))
        let path = try XCTUnwrap(RecordingFolder.audioPath(id))
        let file = try files.create(path)
        try files.write(file, [1, 2, 3])
        files.close(file)
        XCTAssertEqual(try RecordingRecovery.removeStartsWithoutAudio(CaptureRig.on, files: files), [])
        XCTAssertEqual(try files.readAll(path), [1, 2, 3])
    }

    func testEmptyStartCleanupPreservesAManifestWhoseSizeCannotBeRead() throws {
        let files = fileSystem()
        let observer = DyingFileSystem(files)
        let id = "rec_01JMANIFEST"
        try files.makeDirectory(.root)
        try files.makeDirectory(XCTUnwrap(RecordingFolder.folder(id)))
        let path = try XCTUnwrap(RecordingFolder.manifestPath(id))
        let file = try files.create(path)
        try files.write(file, [1, 2, 3])
        files.close(file)
        observer.beforeSize = { if $0 == path { throw CaptureFileError.io(path.description, 5) } }
        XCTAssertThrowsError(try RecordingRecovery.removeStartsWithoutAudio(CaptureRig.on, files: observer))
        XCTAssertEqual(try files.readAll(path), [1, 2, 3])
    }

    func testAnUnexpectedDirectoryInPlaceOfAnOwnerLockStaysIntact() throws {
        let files = fileSystem()
        let id = "rec_01JBADLOCK"
        try files.makeDirectory(.root)
        try files.makeDirectory(XCTUnwrap(RecordingFolder.folder(id)))
        let lock = try XCTUnwrap(RecordingFolder.lockPath(id))
        try files.makeDirectory(lock)
        let child = try XCTUnwrap(lock.appending("keep"))
        files.close(try files.create(child))
        XCTAssertThrowsError(try RecordingRecovery.removeStartsWithoutAudio(CaptureRig.on, files: files))
        XCTAssertEqual(try files.list(lock), ["keep"])
    }

    func testEmptyStartCleanupPreservesAnUnexpectedKeyEntry() throws {
        let files = fileSystem()
        let observer = DyingFileSystem(files)
        try files.makeDirectory(.root)
        let folder = try XCTUnwrap(RecordingFolder.folder("rec_01JKEY"))
        try files.makeDirectory(folder)
        let key = try XCTUnwrap(folder.appending(AudioSealLayout.keyFileName))
        try files.makeDirectory(key)
        let child = try XCTUnwrap(key.appending("keep"))
        files.close(try files.create(child))
        observer.beforeSize = { if $0 == key { throw CaptureFileError.io(key.description, 5) } }
        XCTAssertEqual(try RecordingRecovery.removeStartsWithoutAudio(CaptureRig.on, files: observer), [])
        XCTAssertEqual(try files.list(key), ["keep"])

        let linkFolder = try XCTUnwrap(RecordingFolder.folder("rec_01JKEYLINK"))
        try files.makeDirectory(linkFolder)
        let link = try XCTUnwrap(linkFolder.appending(AudioSealLayout.keyFileName))
        let destination = base.appendingPathComponent("outside").path
        let linkPath = files.root + "/" + link.description
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: destination)
        XCTAssertEqual(try RecordingRecovery.removeStartsWithoutAudio(CaptureRig.on, files: observer), [])
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: linkPath), destination)
    }

    func testEmptyStartCleanupPreservesAKeyWhoseTypeCannotBeRead() throws {
        let files = fileSystem()
        let observer = DyingFileSystem(files)
        try files.makeDirectory(.root)
        let folder = try XCTUnwrap(RecordingFolder.folder("rec_01JKEYIO"))
        try files.makeDirectory(folder)
        let key = try XCTUnwrap(folder.appending(AudioSealLayout.keyFileName))
        let file = try files.create(key)
        try files.write(file, [1, 2, 3])
        files.close(file)
        observer.beforeRegularFile = { if $0 == key { throw CaptureFileError.io(key.description, 5) } }
        XCTAssertThrowsError(try RecordingRecovery.removeStartsWithoutAudio(CaptureRig.on, files: observer))
        XCTAssertEqual(try files.readAll(key), [1, 2, 3])
    }

    func testEmptyStartCleanupPreservesCompleteDamagedLinesAndAcceptsATornFirstWrite() throws {
        let files = fileSystem()
        try files.makeDirectory(.root)
        let corrupt = "rec_01JDAMAGED", torn = "rec_01JTORNSTART", empty = "rec_01JEMPTY"
        let damagedLine = Array("unreadable\n".utf8)
        for (id, bytes) in [(corrupt, damagedLine), (torn, Array(#"{"s":0,"#.utf8)), (empty, [])] {
            try files.makeDirectory(XCTUnwrap(RecordingFolder.folder(id)))
            let file = try files.create(XCTUnwrap(RecordingFolder.manifestPath(id)))
            try files.write(file, bytes)
            files.close(file)
        }
        XCTAssertEqual(try RecordingRecovery.removeStartsWithoutAudio(CaptureRig.on, files: files), [empty, torn])
        XCTAssertEqual(try files.readAll(XCTUnwrap(RecordingFolder.manifestPath(corrupt))), damagedLine)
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
    var beforeRead: ((CapturePath) throws -> Void)?
    var beforeSize: ((CapturePath) throws -> Void)?
    var beforeRegularFile: ((CapturePath) throws -> Void)?
    var beforeRemove: ((CapturePath) throws -> Void)?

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
    func read(_ path: CapturePath, at offset: Int64, count: Int) throws -> [UInt8] {
        try beforeRead?(path)
        return try base.read(path, at: offset, count: count)
    }
    func size(_ path: CapturePath) throws -> Int64 {
        try beforeSize?(path)
        return try base.size(path)
    }
    func list(_ path: CapturePath) throws -> [String] { try base.list(path) }
    func isDirectory(_ path: CapturePath) -> Bool { base.isDirectory(path) }
    func isRegularFile(_ path: CapturePath) throws -> Bool {
        try beforeRegularFile?(path)
        return try base.isRegularFile(path)
    }
    func truncate(_ path: CapturePath, to length: Int64) throws { try alive(); try base.truncate(path, to: length) }
    func lock(_ path: CapturePath) throws -> CaptureLock? { try alive(); return try base.lock(path) }
    func inspectionLock(_ path: CapturePath) throws -> CaptureLock? { try base.inspectionLock(path) }
    func unlock(_ lock: CaptureLock) { base.unlock(lock) }
    func isLocked(_ path: CapturePath) throws -> Bool { try base.isLocked(path) }
    func modifiedMs(_ path: CapturePath) throws -> Int64 { try base.modifiedMs(path) }
    func permissions(_ path: CapturePath) throws -> Int { try base.permissions(path) }
    func rename(_ from: CapturePath, to: CapturePath) throws { try alive(); try base.rename(from, to: to) }
    func remove(_ path: CapturePath) throws {
        try alive()
        try beforeRemove?(path)
        try base.remove(path)
    }
}
