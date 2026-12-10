// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

/// spec[verify naming.compat.features]
final class DaemonFeaturesTests: XCTestCase {
    private func meta(_ json: String) throws -> DaemonFeatures {
        try JSONDecoder().decode(DaemonFeatures.self, from: Data(json.utf8))
    }

    func testNewDaemonIsGatedOnItsMetaFeatureList() throws {
        let features = try meta("""
        {"host":"mac","features":[{"name":"events","levels":[]},{"name":"rename","levels":[]}],
         "log":{"id":"l","head":3,"lost":0},"version":"0.8.0","daemonProtocol":{"min":1,"max":1},
         "updatePending":null,"liveSessions":2}
        """)
        XCTAssertEqual(features.features, ["events", "rename"])
        let set = DaemonCapabilitySet(healthVersion: "0.8.0", features: features)
        for feature in DaemonFeature.allCases { XCTAssertTrue(set.supports(feature), feature.rawValue) }
        XCTAssertFalse(set.needsUpdate)
        XCTAssertNil(set.updateMessage)
    }

    func testPendingUpdateWaitsForSessions() throws {
        let features = try meta("""
        {"features":["rename"],"version":"0.8.0","daemonProtocol":{"min":1,"max":1},"updatePending":{"version":"0.8.1"},"liveSessions":2}
        """)
        let set = DaemonCapabilitySet(healthVersion: "0.8.0", features: features)
        XCTAssertEqual(set.pendingVersion, "0.8.1")
        XCTAssertFalse(set.needsUpdate)
        XCTAssertEqual(set.updateMessage, "vapord 0.8.1 is installed and restarts when its 2 sessions finish.")
    }

    func testPendingUpdateWaitsForRunningJobs() throws {
        func message(_ counts: String) throws -> String? {
            let features = try meta(#"{"features":[],"version":"0.8.0","updatePending":{"version":"0.8.1"},"# + counts + "}")
            return DaemonCapabilitySet(healthVersion: "0.8.0", features: features).updateMessage
        }
        XCTAssertEqual(try message(#""liveSessions":0,"runningJobs":1"#), "vapord 0.8.1 is installed and restarts when its job finishes.")
        XCTAssertEqual(try message(#""liveSessions":1,"runningJobs":3"#),
                       "vapord 0.8.1 is installed and restarts when its session and 3 jobs finish.")
        XCTAssertEqual(try message(#""liveSessions":1"#), "vapord 0.8.1 is installed and restarts when its session finishes.")
        XCTAssertEqual(try message(#""liveSessions":0,"runningJobs":0"#), "vapord 0.8.1 is installed and restarts shortly.")
    }

    func testUnsupportedProtocolNeedsUpdate() throws {
        let features = try meta(#"{"features":[],"version":"2.0.0","daemonProtocol":{"min":3,"max":4}}"#)
        XCTAssertTrue(DaemonCapabilitySet(healthVersion: nil, features: features).needsUpdate)
    }

    func testOldDaemonsFallBackToTheirHealthVersion() throws {
        // No /v2/meta at all (404): version thresholds decide.
        let old = DaemonCapabilitySet(healthVersion: "0.6.4", features: nil)
        XCTAssertTrue(old.supports(.rename))
        XCTAssertFalse(old.supports(.accountDiscovery))
        XCTAssertTrue(old.needsUpdate)
        XCTAssertEqual(old.updateMessage, LocalDaemonDiscovery.updateMessage(for: "0.6.4"))
        XCTAssertFalse(DaemonCapabilitySet(healthVersion: "0.4.0", features: nil).supports(.rename))
        let pinned = DaemonCapabilitySet(healthVersion: String(LocalDaemonDiscovery.pinnedRelease.dropFirst()), features: nil)
        XCTAssertTrue(pinned.supports(.busyDispatch))
        XCTAssertFalse(pinned.needsUpdate)
        // A /v2/meta from before it carried versions lists only the event log: health decides.
        let unversioned = try meta(#"{"host":"mac","features":[{"name":"events","levels":[]}]}"#)
        let mixed = DaemonCapabilitySet(healthVersion: "0.7.1", features: unversioned)
        XCTAssertTrue(mixed.supports(.missions))
        XCTAssertFalse(mixed.supports(.dispatchLimitRecovery))
        XCTAssertTrue(mixed.needsUpdate)
        XCTAssertNil(mixed.pendingVersion)
    }

    func testUpdateCommandUsesTheCLISelfUpdateWhenAvailable() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        let cli = bin.appendingPathComponent("vapor")
        try Data(#"""
        #!/bin/sh
        case "$1 $2" in
          "update --help") exit 0 ;;
          "update --yes") touch "$HOME/updated" ;;
          *) exit 2 ;;
        esac
        """#.utf8).write(to: cli)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-ec", LocalDaemonDiscovery.updateCommand]
        process.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "VAPOR_INSTALL_DIR": bin.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(files.fileExists(atPath: root.appendingPathComponent("updated").path))
        XCTAssertTrue(LocalDaemonDiscovery.updateCommand.contains(LocalDaemonDiscovery.legacyUpdateCommand))
    }

    func testFailedCLIUpdateFallsBackToThePinnedInstaller() throws {
        let command = LocalDaemonDiscovery.updateCommand
        let update = try XCTUnwrap(command.range(of: #""$cli" update --yes"#))
        let fallback = try XCTUnwrap(command.range(of: "vapor update failed; installing the pinned release"))
        let legacy = try XCTUnwrap(command.range(of: LocalDaemonDiscovery.legacyUpdateCommand))
        XCTAssertLessThan(update.lowerBound, fallback.lowerBound)
        XCTAssertLessThan(fallback.lowerBound, legacy.lowerBound)
        XCTAssertTrue(command.contains(#"if [ "$updated" = false ]; then"#))
    }
}
