// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporSpeechCore

/// The manifest's lines for the app's presence and the input device, and the pause reasons for
/// a quit, a loss, and a user switch. They must be in the reader before any release that can
/// turn capture on, since the reader refuses a name it does not know as a damaged line.
final class ManifestAppPresenceTests: XCTestCase {
    private let identity = ManifestIdentity("rec_01JPRESENCE")

    private func roundTrips(_ event: ManifestEvent, file: StaticString = #filePath, line: UInt = #line) {
        let entry = ManifestEntry.event(event, atMs: 1_765_000_000_000)
        let bytes = ManifestLine.encode(entry, sequence: 3, identity: identity)
        XCTAssertEqual(ManifestLine.decode(bytes.dropLast(), identity: identity)?.entry, entry, file: file, line: line)
    }

    /// A body (without its checksum) made a whole line with a valid checksum.
    private func reline(_ body: String) -> ArraySlice<UInt8> {
        let bytes = Array(body.utf8)
        return (bytes + Array(",\"c\":\"\(CRC32.hex(CRC32.finish(CRC32.update(identity.seed, bytes[...]))))\"}".utf8))[...]
    }

    func testTheNewLinesAndReasonsRoundTrip() {
        for cause in AppGoneCause.allCases {
            for host in RecordingHost.allCases {
                roundTrips(.appGone(cause: cause, host: host, sample: 480_123, serviceBuild: "48.1"))
            }
        }
        roundTrips(.appBack(sample: 0, appBuild: "49", goneMs: 12_500))
        roundTrips(.input(uid: "AppleUSBAudioEngine:Vendor:Mic:1234:1"))
        roundTrips(.input(uid: ManifestInput.hashed(digestPrefix: (0..<32).map { UInt8($0 * 7) })))
        for reason in [RecordingPauseReason.vaporQuit, .vaporQuitUnexpectedly, .serviceStopped, .sessionSwitched] {
            XCTAssertTrue(reason.isInterruption)
            roundTrips(.pause(reason))
        }
        let line = String(decoding: ManifestLine.encode(.event(.appGone(cause: .terminationImminent, host: .xpc, sample: 7, serviceBuild: "48"),
                                                               atMs: 9), sequence: 2, identity: identity), as: UTF8.self)
        XCTAssertTrue(line.contains(#""e":"app_gone","cause":"termination_imminent","host":"xpc","sample":7,"service_build":"48","at":9"#), line)
    }

    func testABadBuildCauseReasonOrUIDMakesTheLineDamaged() {
        let bodies = [
            #"{"s":2,"t":"event","e":"app_gone","cause":"invalidated","host":"xpc","sample":1,"service_build":"48a","at":1"#,
            #"{"s":2,"t":"event","e":"app_gone","cause":"invalidated","host":"xpc","sample":1,"service_build":"","at":1"#,
            #"{"s":2,"t":"event","e":"app_gone","cause":"crashed","host":"xpc","sample":1,"service_build":"48","at":1"#,
            #"{"s":2,"t":"event","e":"app_gone","cause":"invalidated","host":"daemon","sample":1,"service_build":"48","at":1"#,
            #"{"s":2,"t":"event","e":"app_gone","cause":"invalidated","host":"xpc","sample":-1,"service_build":"48","at":1"#,
            #"{"s":2,"t":"event","e":"app_back","sample":1,"app_build":"123456789012345678901234567890123","gone_ms":1,"at":1"#,
            #"{"s":2,"t":"event","e":"app_back","sample":1,"app_build":"49","gone_ms":-5,"at":1"#,
            #"{"s":2,"t":"event","e":"input","uid":"","at":1"#,
            #"{"s":2,"t":"event","e":"input","uid":"tab\u0009in","at":1"#,
            #"{"s":2,"t":"event","e":"pause","reason":"vaporLeft","at":1"#,
            #"{"s":2,"t":"event","e":"app_left","at":1"#,
        ]
        for body in bodies {
            XCTAssertEqual(ManifestLine.verify(reline(body), identity: identity), .damaged(pieceIndex: nil), body)
        }
        XCTAssertFalse(ManifestInput.isPlain(String(repeating: "u", count: 129)))
        XCTAssertFalse(ManifestInput.isPlain("quote\"d"))
        XCTAssertFalse(ManifestInput.isPlain("back\\slash"))
        XCTAssertFalse(ManifestInput.isPlain("Micrófono"))
    }

    /// A manifest an older build wrote with `appClosed` still reads, and its pause holds.
    func testAppClosedStillReads() {
        var writer = ManifestWriter(identity: identity)
        var file: [UInt8] = []
        for entry: ManifestEntry in [
            .begin(ManifestHeader(version: 1, id: identity.id, mode: .prompt, device: "dev", engine: "pending", rate: 16_000, startedAtMs: 1)),
            .piece(index: 0, range: SampleRange(0, 16_000), kind: .stop, rate: 16_000, startedAtMs: 1),
            .event(.pause(.appClosed), atMs: 2),
        ] {
            guard case .success(let bytes) = writer.append(entry) else { return XCTFail("refused \(entry)") }
            file += bytes
        }
        let replay = ManifestReplay.replay(file, identity: identity)
        XCTAssertEqual(replay.damage, [])
        XCTAssertEqual(replay.state.recording.pauseReason, .appClosed)
    }

    /// The three new lines change no state, whatever the phase, and are accepted in each.
    func testTheNewLinesChangeNoState() {
        var writer = ManifestWriter(identity: identity)
        func add(_ entry: ManifestEntry) {
            if case .failure(let refusal) = writer.append(entry) { XCTFail("refused \(entry): \(refusal)") }
        }
        add(.begin(ManifestHeader(version: 1, id: identity.id, mode: .prompt, device: "dev", engine: "pending", rate: 16_000, startedAtMs: 1)))
        add(.event(.input(uid: "Mic"), atMs: 2))
        let listening = writer.state
        add(.event(.appGone(cause: .invalidated, host: .xpc, sample: 0, serviceBuild: "48"), atMs: 3))
        XCTAssertEqual(writer.state.recording, listening.recording)
        add(.event(.pause(.vaporQuitUnexpectedly), atMs: 4))
        add(.event(.appBack(sample: 0, appBuild: "48", goneMs: 1), atMs: 5))
        XCTAssertEqual(writer.state.recording.phase, .paused)
        XCTAssertEqual(writer.state.recording.pauseReason, .vaporQuitUnexpectedly)
    }
}
