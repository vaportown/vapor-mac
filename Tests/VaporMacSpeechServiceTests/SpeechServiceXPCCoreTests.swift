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

/// The core's rules for the XPC service, which launchd starts for one app instance: no
/// capability, the build pair in `hello` and `welcome`, `attach` always refused, and the
/// service's end when the app's connection goes or the system terminates it. The transport's
/// own tests (an anonymous listener in this process) are in VaporSpeechXPCTests, on macOS.
final class SpeechServiceXPCCoreTests: XCTestCase {
    private let a = SpeechConnectionId(1), b = SpeechConnectionId(2)

    private func make(_ recorder: SpeechServiceRecorder = StubRecorder(), clock: StubServiceClock = StubServiceClock()) -> SpeechServiceCore {
        var secrets = SeededGenerator(state: 41)
        return SpeechServiceCore(launch: .xpc(build: "42"), recorder: recorder, clock: clock) { SpeechSessionSecret.mint(using: &secrets) }
    }

    private func say(_ core: SpeechServiceCore, _ id: SpeechConnectionId, _ request: SpeechAppRequest) -> [SpeechServiceOutput] {
        core.received(id, line: Array(SpeechWire.encode(request).dropLast()))
    }

    /// Connects `id` and says the app's `hello`; returns the session secret of its `welcome`.
    private func attach(_ core: SpeechServiceCore, _ id: SpeechConnectionId) -> String? {
        XCTAssertEqual(core.connected(id), [])
        guard case .send(id, .welcome(1, let session, nil, "42", _))? = say(core, id, .hello(version: 1, capability: nil, build: "42")).first
        else { return nil }
        return session
    }

    func testTheAppsHelloIsWelcomedWithTheServicesBuild() {
        let recorder = StubRecorder()
        let core = make(recorder)
        XCTAssertNotNil(attach(core, a))
        XCTAssertEqual(core.appConnection, a)
        XCTAssertFalse(core.capabilityConsumed, "there is no capability to consume")
        guard case .send(a, .state(1, let status?))? = say(core, a, .start(request: 1, recording: "rec_01JXPC", mode: .prompt)).first else {
            return XCTFail("no state")
        }
        XCTAssertEqual(status.phase, .listening)
    }

    func testAnotherBuildNoBuildOrACapabilityIsRefused() {
        let capability = SpeechServiceCapability.mint().wireText
        let core = make()
        XCTAssertEqual(core.connected(a), [])
        XCTAssertEqual(say(core, a, .hello(version: 1, capability: nil, build: "43")), [.send(a, .refused(request: nil, code: .build)), .close(a)])
        XCTAssertEqual(core.connected(a), [])
        XCTAssertEqual(say(core, a, .hello(version: 1, capability: capability, build: "42")), [.close(a)])
        XCTAssertEqual(core.connected(a), [])
        XCTAssertEqual(say(core, a, .hello(version: 1, capability: capability)), [.close(a)])
        XCTAssertEqual(core.connected(a), [])
        XCTAssertEqual(say(core, a, .hello(version: 2, capability: nil, build: "42")), [.send(a, .refused(request: nil, code: .version)), .close(a)])
        XCTAssertEqual(core.phase, .awaitingApp)
        XCTAssertEqual(core.refusedHellos, 3)
    }

    /// No request but `hello` is honoured on a connection that has not become the app, a
    /// second `hello` is refused, and `attach` is refused even with the app's own secret.
    func testOnlyTheAppsConnectionIsServedAndAttachIsAlwaysRefused() {
        let recorder = StubRecorder()
        let core = make(recorder)
        XCTAssertEqual(core.connected(b), [])
        XCTAssertEqual(say(core, b, .start(request: 1, recording: "rec_01JEARLY", mode: .meeting)), [.close(b)])
        let session = attach(core, a)
        XCTAssertEqual(core.connected(b), [])
        XCTAssertEqual(say(core, b, .hello(version: 1, capability: nil, build: "42")), [.close(b)])
        XCTAssertEqual(core.connected(b), [])
        XCTAssertEqual(say(core, b, .attach(version: 1, session: session)), [.close(b)])
        XCTAssertEqual(core.connected(b), [])
        XCTAssertEqual(say(core, b, .status(request: 2)), [.close(b)])
        XCTAssertEqual(core.refusedAttaches, 1)
        XCTAssertEqual(core.appConnection, a)
        XCTAssertEqual(recorder.calls, [])
    }

    /// A loss as this test's service, build 42, records it.
    static func lost(_ cause: AppGoneCause) -> AppDeparture { .lost(cause: cause, host: .xpc, serviceBuild: "42") }

    func testTheAppLeavingPausesLetsGoAndExitsAtOnce() {
        let recorder = StubRecorder()
        let core = make(recorder)
        _ = attach(core, a)
        _ = say(core, a, .start(request: 1, recording: "rec_01JGONE", mode: .meeting))
        XCTAssertEqual(core.disconnected(a), [.departed(Self.lost(.invalidated), recording: "rec_01JGONE"), .exit(.appGone)])
        XCTAssertEqual(recorder.calls, ["start", "shutdown"])
        XCTAssertEqual(recorder.departures, [Self.lost(.invalidated)])
        XCTAssertEqual(recorder.status?.phase, .paused)
        XCTAssertEqual(recorder.status?.reason, .vaporQuitUnexpectedly)
        XCTAssertEqual(core.phase, .exited(.appGone))
        XCTAssertEqual(core.connected(b), [.close(b)])
    }

    func testTerminationPausesLetsGoAndExitsOnce() {
        let recorder = StubRecorder()
        let core = make(recorder)
        _ = attach(core, a)
        _ = say(core, a, .start(request: 1, recording: "rec_01JTERM", mode: .prompt))
        XCTAssertEqual(core.terminate(), [.departed(Self.lost(.terminated), recording: "rec_01JTERM"), .close(a), .exit(.terminated)])
        XCTAssertEqual(recorder.status?.reason, .serviceStopped, "a termination says nothing of whether the app was quitting")
        XCTAssertEqual(core.terminate(), [])
        XCTAssertEqual(recorder.calls, ["start", "shutdown"])
    }

    /// Over a real chunked capture: the recording's lock is released when the app leaves, so
    /// the next launch's scan can take the recording at once.
    func testTheRecordingsLockIsReleasedWhenTheAppLeaves() throws {
        let folder = try TemporaryFolder(self)
        XCTAssertEqual(mkdir(folder.sub("recordings"), 0o700), 0)
        let clock = StubServiceClock()
        let rig = try CaptureRig(root: folder.sub("recordings"), clock: clock)
        let core = make(rig.recorder, clock: clock)
        _ = attach(core, a)
        let id = "rec_01JLOCK"
        _ = say(core, a, .start(request: 1, recording: id, mode: .prompt))
        let lock = try XCTUnwrap(CapturePath([id, RecordingFolder.lock]))
        XCTAssertTrue(try rig.files.isLocked(lock))
        rig.source.feed(seconds: 1)
        rig.recorder.pump()
        XCTAssertEqual(core.disconnected(a), [.departed(Self.lost(.invalidated), recording: id), .exit(.appGone)])
        XCTAssertFalse(try rig.files.isLocked(lock))
        XCTAssertFalse(rig.source.isOpen)
        let manifest = try rig.manifest(id)
        XCTAssertEqual(manifest.recording.phase, .paused)
        XCTAssertEqual(manifest.recording.pauseReason, .vaporQuitUnexpectedly)
    }

    /// The recorder the shipped service drives, and `CaptureRecorder` over a capture built with
    /// the shipped switch: both refuse every start.
    func testTheShippedRecordersRefuseToStart() throws {
        let off = SwitchedOffRecorder()
        XCTAssertEqual(off.start(id: "rec_01JOFF", mode: .prompt), .switchedOff)
        XCTAssertEqual([off.pause(.toggle), off.resume(), off.finish()], [.noRecording, .noRecording, .noRecording])
        XCTAssertNil(off.status)
        let clock = StubServiceClock()
        let folder = try TemporaryFolder(self)
        let files = try XCTUnwrap(POSIXCaptureFileSystem(.onForTesting, root: folder.path))
        let source = FedAudioSource()
        let recorder = CaptureRecorder { mode in
            ChunkedCapture(switch: .off, atRest: .plainForTesting, files: files, source: source, clock: clock, disk: PlentyOfDisk(),
                           power: CountingPower(), events: QuietEvents(), settings: CaptureSettings(device: "test-device", mode: mode))
        }
        XCTAssertEqual(recorder.start(id: "rec_01JOFF", mode: .prompt), .switchedOff)
        XCTAssertEqual(source.starts, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }
}
