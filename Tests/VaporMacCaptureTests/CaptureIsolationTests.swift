import Foundation
import XCTest
@testable import VaporMacCore

/// Chunked capture is unreachable in the shipped configuration, and no code of this slice
/// finds a real folder by itself.
final class CaptureIsolationTests: XCTestCase {
    /// The repository's root, from this file's path.
    private var repository: URL {
        URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func swiftFiles(under relative: String) -> [URL] {
        let root = repository.appendingPathComponent(relative)
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        return walker.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    /// The default configuration: every entry point refuses before it touches a file, the
    /// microphone, a lock, or a power assertion.
    func testTheShippedSwitchReachesNothing() throws {
        XCTAssertFalse(ChunkedCaptureSwitch.off.isOn)
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files, switch: .off)
        XCTAssertThrowsError(try rig.capture.start(id: "rec_01JOFF")) { XCTAssertEqual($0 as? CaptureError, .switchedOff) }
        XCTAssertThrowsError(try rig.capture.open(id: "rec_01JOFF")) { XCTAssertEqual($0 as? CaptureError, .switchedOff) }
        XCTAssertThrowsError(try rig.capture.resume()) { XCTAssertEqual($0 as? CaptureError, .switchedOff) }
        rig.capture.pump()
        rig.capture.pause(.toggle)
        rig.capture.finish()
        XCTAssertThrowsError(try RecordingRecovery.scan(.off, files: files, device: "dev")) { XCTAssertEqual($0 as? CaptureError, .switchedOff) }
        XCTAssertThrowsError(try RecordingRecovery.markInterrupted(.off, id: "rec_01JOFF", files: files, device: "dev", clock: StubClock()))
        XCTAssertThrowsError(try RecordingRecovery.recover(.off, id: "rec_01JOFF", files: files, device: "dev", clock: StubClock()))
        XCTAssertThrowsError(try LegacyDictationMigration.migrate(.off, legacy: files, recordings: files, device: "dev", clock: StubClock()))
        XCTAssertEqual(files.operations, 0, "no file was touched")
        XCTAssertTrue(files.touched.isEmpty)
        XCTAssertEqual(rig.source.starts, 0, "the microphone never opened")
        XCTAssertEqual(rig.power.holds, 0)
        XCTAssertFalse(rig.events.observing)
        XCTAssertEqual(rig.disk.reads, 0)
    }

    /// Nothing outside this folder names chunked capture, and nothing anywhere turns the
    /// switch on: the app, its interface, and the phone app cannot reach it.
    func testNoShippedCodeNamesTheCapture() {
        let capture = repository.appendingPathComponent("Sources/VaporMacCore/Speech/Capture").standardizedFileURL.path
        let adapter = "ChunkedCaptureMac.swift"
        let names = ["ChunkedCapture", "RecordingRecovery", "LegacyDictationMigration", "MicrophoneCaptureSource", "POSIXCaptureFileSystem"]
        let sources = swiftFiles(under: "Sources")
        XCTAssertGreaterThan(sources.count, 50, "the sources were found")
        for url in sources {
            let body = text(url)
            XCTAssertFalse(body.contains("isOn: true"), "\(url.lastPathComponent) turns the switch on")
            let path = url.standardizedFileURL.path
            guard !path.hasPrefix(capture), url.lastPathComponent != adapter else { continue }
            for name in names {
                XCTAssertFalse(body.contains(name), "\(url.lastPathComponent) names \(name)")
            }
        }
        // The microphone adapter is built only to be ready; it refuses an off switch too.
        let adapterText = swiftFiles(under: "Sources/VaporML").filter { $0.lastPathComponent == adapter }.map(text).joined()
        XCTAssertTrue(adapterText.contains("captureSwitch.isOn"), "the microphone adapter checks the switch")
    }

    /// No code of this slice resolves a home, caches, or Application Support folder: every
    /// path is under a root its caller gives.
    func testNoCodeInTheSliceFindsARealFolder() {
        let forbidden = ["homeDirectory", "NSHomeDirectory", "cachesDirectory", "applicationSupportDirectory", ".urls(for:",
                         "\"HOME\"", "~/", "Library/Caches", "Application Support", "temporaryDirectory", "NSTemporaryDirectory",
                         "getpwuid", "currentDirectoryPath"]
        let files = swiftFiles(under: "Sources/VaporMacCore/Speech/Capture")
            + swiftFiles(under: "Sources/VaporML").filter { $0.lastPathComponent == "ChunkedCaptureMac.swift" }
        XCTAssertGreaterThanOrEqual(files.count, 8)
        for url in files {
            let code = text(url).split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            for word in forbidden {
                XCTAssertFalse(code.contains(word), "\(url.lastPathComponent) uses \(word)")
            }
        }
    }

    /// A path that could leave the root is not a path.
    func testAPathCannotLeaveItsRoot() {
        XCTAssertNil(CapturePath([".."]))
        XCTAssertNil(CapturePath(["a/b"]))
        XCTAssertNil(CapturePath(["."]))
        XCTAssertNil(CapturePath([""]))
        XCTAssertNil(CapturePath(["a\u{0}"]))
        XCTAssertNil(CapturePath.root.appending(".."))
        XCTAssertNil(RecordingFolder.folder("../rec_x"))
        XCTAssertNil(RecordingFolder.folder("rec_"))
        XCTAssertNotNil(RecordingFolder.folder("rec_01J"))
        XCTAssertNil(POSIXCaptureFileSystem(root: "relative/path"))
        XCTAssertNil(POSIXCaptureFileSystem(root: "/a/../b"))
    }

    /// Under test, every path any call named stayed under the given root, by construction;
    /// and a whole session names only its own recording's folder.
    func testASessionNamesOnlyItsOwnFolder() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: "rec_01JOWN")
        rig.feed(TestAudio.loud(TestAudio.seconds(3)))
        rig.capture.finish()
        for path in files.touched where path != .root {
            XCTAssertEqual(path.components.first, "rec_01JOWN", path.description)
        }
    }
}
