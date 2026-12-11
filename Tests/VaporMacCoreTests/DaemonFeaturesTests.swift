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
        {"host":"mac","features":[{"name":"events","levels":[]},{"name":"rename","levels":[]},{"name":"history-turn-completion-v1","levels":[]}],
         "log":{"id":"l","head":3,"lost":0},"version":"0.8.0","daemonProtocol":{"min":1,"max":1},
         "updatePending":null,"liveSessions":2}
        """)
        XCTAssertEqual(features.features, ["events", "rename", "history-turn-completion-v1"])
        let set = DaemonCapabilitySet(healthVersion: "0.8.0", features: features)
        for feature in DaemonFeature.allCases { XCTAssertTrue(set.supports(feature), feature.rawValue) }
        XCTAssertFalse(set.needsUpdate)
        XCTAssertNil(set.updateMessage)
    }

    func testTurnCompletionUsesTheAdvertisedCapabilityForUpdateAdvice() throws {
        // A backport does not need replacement, and installing our pin can only
        // help a host that is older than that release.
        for (version, canUpgrade) in [("0.7.14", true), ("0.7.18-rc.1", true),
                                     ("0.7.18", false), ("0.7.19", false)] {
            let missing = DaemonFeatures(version: version, features: ["history-chapters-v1"])
            let present = DaemonFeatures(version: version, features: ["history-turn-completion-v1"])
            let set = DaemonCapabilitySet(healthVersion: version, features: missing)
            XCTAssertEqual(set.needsUpdate, canUpgrade, version)
            XCTAssertTrue(set.updateMessage?.contains(canUpgrade ? "Update vapord" : "unavailable") == true, version)
            let backport = DaemonCapabilitySet(healthVersion: version, features: present)
            XCTAssertFalse(backport.needsUpdate, version)
            XCTAssertNil(backport.updateMessage, version)
        }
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

}
