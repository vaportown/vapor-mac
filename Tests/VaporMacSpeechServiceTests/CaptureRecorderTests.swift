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

/// The service's rules over a real chunked capture in a temporary folder, fed by a test: the
/// app's requests reach the recording, and an orphaned recording is paused on disk.
final class CaptureRecorderTests: XCTestCase {
    private func attachedCore(_ rig: CaptureRig, _ clock: StubServiceClock) -> (SpeechServiceCore, SpeechConnectionId) {
        var generator = SeededGenerator(state: 31)
        let capability = SpeechServiceCapability.mint(using: &generator)
        let core = SpeechServiceCore(capability: capability, recorder: rig.recorder, clock: clock)
        let app = SpeechConnectionId(1)
        _ = core.connected(app)
        _ = core.received(app, line: Array(SpeechWire.encode(.hello(version: 1, capability: capability.wireText)).dropLast()))
        XCTAssertEqual(core.appConnection, app)
        return (core, app)
    }

    private func say(_ core: SpeechServiceCore, _ id: SpeechConnectionId, _ request: SpeechAppRequest) -> [SpeechServiceOutput] {
        core.received(id, line: Array(SpeechWire.encode(request).dropLast()))
    }

    func testARecordingThroughTheRules() throws {
        let folder = try TemporaryFolder(self)
        XCTAssertEqual(mkdir(folder.sub("recordings"), 0o700), 0)
        let clock = StubServiceClock()
        let rig = try CaptureRig(root: folder.sub("recordings"), clock: clock)
        let (core, app) = attachedCore(rig, clock)
        let id = "rec_01JTHROUGH"
        _ = say(core, app, .start(request: 1, recording: id, mode: .prompt))
        XCTAssertTrue(rig.source.isOpen)
        rig.source.feed(seconds: 2)
        rig.recorder.pump()
        guard case .send(_, .state(2, let paused?))? = say(core, app, .pause(request: 2, reason: .toggle)).first else { return XCTFail("no state") }
        XCTAssertEqual(paused.phase, .paused)
        XCTAssertFalse(rig.source.isOpen)
        _ = say(core, app, .resume(request: 3))
        XCTAssertTrue(rig.source.isOpen)
        rig.source.feed(seconds: 1)
        rig.recorder.pump()
        guard case .send(_, .state(4, let finished?))? = say(core, app, .finish(request: 4)).first else { return XCTFail("no state") }
        XCTAssertEqual(finished.id, id)
        XCTAssertEqual(finished.speechMs, 3_000)
        XCTAssertFalse(rig.source.isOpen)
    }

    /// The app's connection ends mid-recording. 10 s later the recording is paused on disk
    /// with `vaporQuitUnexpectedly`, every sample delivered before is kept, and the service exits 60 s
    /// after that with the recording still paused for the next launch to continue.
    func testAnOrphanedRecordingIsPausedOnDiskAndTheServiceExits() throws {
        let folder = try TemporaryFolder(self)
        XCTAssertEqual(mkdir(folder.sub("recordings"), 0o700), 0)
        let clock = StubServiceClock()
        let rig = try CaptureRig(root: folder.sub("recordings"), clock: clock)
        let (core, app) = attachedCore(rig, clock)
        let id = "rec_01JORPHAN"
        _ = say(core, app, .start(request: 1, recording: id, mode: .meeting))
        rig.source.feed(seconds: 2)
        rig.recorder.pump()
        _ = core.disconnected(app)
        rig.source.feed(seconds: 5)
        rig.recorder.pump()
        clock.advance(9_000)
        _ = core.tick()
        XCTAssertTrue(rig.source.isOpen, "still listening at 9 s")
        clock.advance(1_000)
        _ = core.tick()
        XCTAssertFalse(rig.source.isOpen, "paused at 10 s")
        XCTAssertFalse(rig.power.held)
        var manifest = try rig.manifest(id)
        XCTAssertEqual(manifest.recording.phase, .paused)
        XCTAssertEqual(manifest.recording.pauseReason, .vaporQuitUnexpectedly)
        XCTAssertEqual(manifest.recording.speechSamples, 7 * 16_000, "every sample delivered before the pause is kept")
        clock.advance(SpeechServiceCore.orphanExitMs)
        XCTAssertEqual(core.tick(), [.exit(.orphaned)])
        manifest = try rig.manifest(id)
        XCTAssertEqual(manifest.recording.phase, .paused)
    }
}
