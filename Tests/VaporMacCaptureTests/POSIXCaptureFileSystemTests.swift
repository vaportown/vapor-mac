import Foundation
import XCTest
@testable import VaporMacCore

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
        POSIXCaptureFileSystem(root: base.appendingPathComponent("recordings").path)!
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
            let writing = fileSystem()
            let rig = CaptureRig(files: writing)
            try rig.capture.start(id: id)
            rig.feed(TestAudio.loud(TestAudio.seconds(33)))
            // A line half written, then the process dies: its descriptors, and so its lock,
            // go with it when this scope ends.
            let manifest = try writing.openForAppending(RecordingFolder.manifestPath(id)!)
            try writing.write(manifest, Array(#"{"s":9,"t":"ev"#.utf8))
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

    func testFreeSpaceIsRead() throws {
        XCTAssertGreaterThan(try VolumeDiskSpace(path: base.path).availableBytes(), 0)
        XCTAssertThrowsError(try VolumeDiskSpace(path: base.appendingPathComponent("missing").path).availableBytes())
    }
}
