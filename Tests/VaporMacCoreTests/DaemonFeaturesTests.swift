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
        {"host":"mac","features":[{"name":"events","levels":[]},{"name":"rename","levels":[]},{"name":"history-turn-completion-v1","levels":[]},
         {"name":"local-forum-quotes-v1","levels":[]},{"name":"local-forum-quotes-origin-session-v1","levels":[]},{"name":"sessions-list-read-v1","levels":[]},{"name":"view-subscriptions-v1","levels":[]},{"name":"local-session-input-v1","levels":[]}],
         "log":{"id":"l","head":3,"lost":0},"version":"0.8.0","daemonProtocol":{"min":1,"max":1},
         "updatePending":null,"liveSessions":2}
        """)
        XCTAssertEqual(features.features, ["events", "rename", "history-turn-completion-v1",
                                           "local-forum-quotes-v1", "local-forum-quotes-origin-session-v1", "sessions-list-read-v1", "view-subscriptions-v1", "local-session-input-v1"])
        let set = DaemonCapabilitySet(healthVersion: "0.8.0", features: features)
        for feature in DaemonFeature.allCases { XCTAssertTrue(set.supports(feature), feature.rawValue) }
        XCTAssertFalse(set.needsUpdate)
        XCTAssertNil(set.updateMessage)
    }

    func testUpdateAdviceUsesAdvertisedTurnAndFieldCapabilitiesAcrossTheManagedVersionBoundary() {
        let turn = "history-turn-completion-v1"
        let quotes = "local-forum-quotes-v1"
        let origin = "local-forum-quotes-origin-session-v1"
        for (version, canUpgrade) in [("0.7.14", true), ("0.7.18", true), ("0.7.19", true),
                                     ("0.7.20", true), ("0.7.21-rc.1", true), ("0.7.21", true),
                                     ("0.7.22-rc.1", true), ("0.7.22", true), ("0.7.23", true),
                                     ("0.7.24-rc.1", true), ("0.7.24", true), ("0.7.24+build.1", true),
                                     ("0.7.25-rc.1", true), ("0.7.25-local.1.gabcdef", true),
                                     ("0.7.25", true), ("0.7.25+build.1", true),
                                     ("0.7.26-rc.1", true), ("0.7.26-local.1.gabcdef", true),
                                     ("0.7.26", true), ("0.7.26+build.1", true),
                                     ("0.7.27-rc.1", true), ("0.7.27-local.1.gabcdef", true),
                                     ("0.7.27", true), ("0.7.27+build.1", true),
                                     ("0.7.28-rc.1", true), ("0.7.28-local.1.gabcdef", true),
                                     ("0.7.28", true), ("0.7.28+build.1", true),
                                     ("0.7.29-rc.1", true), ("0.7.29-local.1.gabcdef", true),
                                     ("0.7.29", true), ("0.7.29+build.1", true),
                                     ("0.7.30", true), ("0.7.30+build.1", true),
                                     ("0.7.31-rc.1", true), ("0.7.31-local.1.gabcdef", true),
                                     ("0.7.31", true), ("0.7.31+build.1", true),
                                     ("0.7.32-rc.1", true), ("0.7.32-local.1.gabcdef", true),
                                     ("0.7.32", true), ("0.7.32+build.1", true),
                                     ("0.7.33-rc.1", true), ("0.7.33-local.1.gabcdef", true),
                                     ("0.7.33", true), ("0.7.33+build.1", true),
                                     ("0.7.34-rc.1", true), ("0.7.34-local.1.gabcdef", true),
                                     ("0.7.34", true), ("0.7.34+build.1", true),
                                     ("0.7.35-rc.1", true), ("0.7.35-local.1.gabcdef", true),
                                     ("0.7.35", true), ("0.7.35+build.1", true),
                                     ("0.7.36-rc.1", true), ("0.7.36-local.1.gabcdef", true),
                                     ("0.7.36", true), ("0.7.36+build.1", true),
                                     ("0.7.37-rc.1", true), ("0.7.37-local.1.gabcdef", true),
                                     ("0.7.37", true), ("0.7.37+build.1", true),
                                     ("0.7.38-rc.1", true), ("0.7.38-local.1.gabcdef", true),
                                     ("0.7.38", true), ("0.7.38+build.1", true),
                                     ("0.7.39-rc.1", true), ("0.7.39-local.1.gabcdef", true),
                                     ("0.7.39", true), ("0.7.39+build.1", true),
                                     ("0.7.40-rc.1", true), ("0.7.40-local.1.gabcdef", true),
                                     ("0.7.40", false), ("0.7.40+build.1", false), ("0.7.41", false)] {
            for (features, missing) in [([turn, quotes], "Field"), ([turn, origin], "Field"), ([quotes, origin], "Turn-completion"), ([turn, quotes, origin], "Reviewed Sessions")] {
                let partial = DaemonFeatures(version: version, features: features)
                let set = DaemonCapabilitySet(healthVersion: version, features: partial)
                XCTAssertEqual(set.needsUpdate, canUpgrade, version)
                XCTAssertTrue(set.updateMessage?.contains(canUpgrade ? "Update vapord" : missing) == true, version)
            }
            let complete = DaemonFeatures(version: version, features: [turn, quotes, origin, "sessions-list-read-v1", "view-subscriptions-v1", "local-session-input-v1"])
            let backport = DaemonCapabilitySet(healthVersion: version, features: complete)
            XCTAssertFalse(backport.needsUpdate, version)
            XCTAssertNil(backport.updateMessage, version)
        }
    }

    func testManagedHostMissingOnlySessionInput() {
        let previous = ["history-turn-completion-v1", "local-forum-quotes-v1", "local-forum-quotes-origin-session-v1",
                        "sessions-list-read-v1", "view-subscriptions-v1", "local-session-vapor-approve-v1"]
        let target = String(LocalDaemonDiscovery.pinnedRelease.dropFirst())
        func host(_ version: String, replies: Bool = false, managed: Bool = true, pending: Bool = false) -> DaemonCapabilitySet {
            let meta = DaemonFeatures(version: version, features: previous + (replies ? ["local-session-input-v1"] : []),
                                      updatePending: pending ? .init(version: target) : nil)
            return DaemonCapabilitySet(healthVersion: version, features: meta, managesDefaultHost: managed)
        }

        let earlier = host("0.7.34")
        XCTAssertTrue(earlier.needsUpdate)
        XCTAssertTrue(earlier.updateMessage?.contains("Update vapord") == true)
        for ready in [host(target, replies: true), host("0.7.34", replies: true), host("0.7.34", managed: false)] {
            XCTAssertFalse(ready.needsUpdate)
            XCTAssertNil(ready.updateMessage)
        }
        let staged = host("0.7.34", pending: true)
        XCTAssertFalse(staged.needsUpdate)
        XCTAssertEqual(staged.pendingVersion, target)
        XCTAssertTrue(staged.updateMessage?.contains("installed") == true)
        let unavailable = host(target)
        XCTAssertFalse(unavailable.needsUpdate)
        XCTAssertTrue(unavailable.updateMessage?.contains("Session replies") == true)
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

    func testOtherEndpointsReportStagedAndIncompatibleHostsWithoutOfferingTheLocalInstaller() {
        let staged = DaemonFeatures(version: "0.7.19", features: [], updatePending: .init(version: "0.7.20"))
        let other = DaemonCapabilitySet(healthVersion: "0.7.19", features: staged, managesDefaultHost: false)
        XCTAssertFalse(other.needsUpdate)
        XCTAssertEqual(other.updateMessage, "vapord 0.7.20 is installed and restarts shortly.")

        let changed = DaemonFeatures(version: "0.7.19", daemonProtocol: .init(min: 2, max: 2), features: [])
        let incompatible = DaemonCapabilitySet(healthVersion: "0.7.19", features: changed, managesDefaultHost: false)
        XCTAssertFalse(incompatible.needsUpdate)
        XCTAssertTrue(incompatible.updateMessage?.contains("daemon protocol") == true)
    }

    func testUnsupportedProtocolNeedsUpdate() throws {
        let features = try meta(#"{"features":[],"version":"2.0.0","daemonProtocol":{"min":3,"max":4}}"#)
        XCTAssertTrue(DaemonCapabilitySet(healthVersion: nil, features: features).needsUpdate)
    }

    func testMissionsAndPairedFuelUseDifferentLegacyVersionBoundaries() {
        for (version, missions, fuel) in [
            ("0.7.0-rc.1", false, false), ("0.7.0", true, false), ("0.7.1+build", true, false),
            ("0.7.2-rc.1", true, false), ("0.7.2", true, true), ("0.7.2+build.1", true, true),
            ("0.8.0-beta.1+build", true, false), ("1.0.0", true, true), ("0.7.02", false, false)
        ] {
            let capabilities = DaemonCapabilitySet(healthVersion: version, features: nil)
            XCTAssertEqual(capabilities.supports(.missions), missions, version)
            XCTAssertEqual(capabilities.supports(.pairedFuel), fuel, version)
        }
    }

    func testOldDaemonsFallBackToTheirHealthVersion() throws {
        // No /v2/meta at all (404): version thresholds decide.
        let old = DaemonCapabilitySet(healthVersion: "0.6.4", features: nil)
        XCTAssertFalse(old.supports(.accountDiscovery))
        XCTAssertTrue(old.needsUpdate)
        XCTAssertEqual(old.updateMessage, LocalDaemonDiscovery.updateMessage(for: "0.6.4"))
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
