// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

/// One independent release boundary for discovery, setup and metadata.
/// Keep prereleases of the pinned version in the upgrade cases.
enum ManagedHostVersions {
    static let patch = 75
    static let pinned = "0.7.\(patch)"
    static let currentAndNewer = [pinned, pinned + "+build.1", "0.7.\(patch + 1)"]
    static let earlier: [String] = (24..<patch).flatMap { number in
        ["0.7.\(number)", "0.7.\(number)+build.1",
         "0.7.\(number + 1)-rc.1", "0.7.\(number + 1)-local.1.gabcdef"]
    }
}

/// spec[verify naming.compat.features]
final class DaemonFeaturesTests: XCTestCase {
    private func meta(_ json: String) throws -> DaemonFeatures {
        try JSONDecoder().decode(DaemonFeatures.self, from: Data(json.utf8))
    }

    func testNewDaemonIsGatedOnItsMetaFeatureList() throws {
        let features = try meta("""
        {"host":"mac","features":[{"name":"events","levels":[]},{"name":"update","levels":[]},{"name":"history-turn-completion-v1","levels":[]},
         {"name":"local-forum-quotes-v1","levels":[]},{"name":"local-forum-quotes-origin-session-v1","levels":[]},
         {"name":"sessions-list-read-v1","levels":[]},{"name":"view-subscriptions-v1","levels":[]},{"name":"local-session-input-v1","levels":[]},
         {"name":"history-auto-summaries-v1","levels":[]},{"name":"history-auto-summaries-v2","levels":[]},
         {"name":"routing-review-v1","levels":[]},{"name":"notes-v1","levels":[]},{"name":"notes-library-v1","levels":[]},{"name":"links-v1","levels":[]},
         {"name":"paired-session-input-v1","levels":[]},{"name":"paired-session-decisions-v1","levels":[]},
         {"name":"files-preview-person-v1","levels":[]}],
         "log":{"id":"l","head":3,"lost":0},"version":"\(ManagedHostVersions.pinned)","daemonProtocol":{"min":1,"max":1},
         "updatePending":null,"liveSessions":2}
        """)
        XCTAssertEqual(features.features, ["events", "update", "history-turn-completion-v1",
                                           "local-forum-quotes-v1", "local-forum-quotes-origin-session-v1",
                                           "sessions-list-read-v1", "view-subscriptions-v1", "local-session-input-v1",
                                           "history-auto-summaries-v1", "history-auto-summaries-v2", "routing-review-v1",
                                           "notes-v1", "notes-library-v1", "links-v1",
                                           "paired-session-input-v1", "paired-session-decisions-v1", "files-preview-person-v1"])
        // Local features advertised by the pinned host in events_v2.rs. A newly required feature must
        // be present in the release that the installer actually supplies.
        XCTAssertEqual(features.version, String(LocalDaemonDiscovery.pinnedRelease.dropFirst()))
        XCTAssertTrue(DaemonCapabilitySet.requiredFeatures.isSubset(of: Set(features.features)))
        let set = DaemonCapabilitySet(healthVersion: features.version, features: features)
        for feature in DaemonFeature.allCases { XCTAssertTrue(set.supports(feature), feature.rawValue) }
        XCTAssertFalse(set.needsUpdate)
        XCTAssertNil(set.updateMessage)
    }

    func testUpdateAdviceUsesAdvertisedTurnAndFieldCapabilitiesAcrossTheManagedVersionBoundary() async {
        let turn = "history-turn-completion-v1"
        let quotes = "local-forum-quotes-v1"
        let origin = "local-forum-quotes-origin-session-v1"
        var older = ["0.7.14", "0.7.18", "0.7.19", "0.7.20", "0.7.21-rc.1", "0.7.21",
                     "0.7.22-rc.1", "0.7.22", "0.7.23", "0.7.24-rc.1"]
        older += ManagedHostVersions.earlier
        let current = ManagedHostVersions.currentAndNewer
        let versions = older + current
        let complete = [turn, quotes, origin, "sessions-list-read-v1", "view-subscriptions-v1",
                        "local-session-input-v1", "history-auto-summaries-v1",
                        "history-auto-summaries-v2", "routing-review-v1"]
        // Every release adds four spellings. Compute each independent feature
        // combination once across all versions and check the results in order.
        let cases: [([String], String?)] = [
            ([turn, quotes], "Field"), ([turn, origin], "Field"),
            ([quotes, origin], "Turn-completion"), ([turn, quotes, origin], "Reviewed Sessions"),
            (complete, nil)
        ]
        typealias Batch = (Int, [(Bool, String?)])
        let results = await withTaskGroup(of: Batch.self) { group in
            for (index, (features, _)) in cases.enumerated() {
                group.addTask {
                    (index, versions.map { version in
                        let meta = DaemonFeatures(version: version, features: features)
                        let set = DaemonCapabilitySet(healthVersion: version, features: meta)
                        return (set.needsUpdate, set.updateMessage)
                    })
                }
            }
            var batches = [Batch]()
            for await batch in group { batches.append(batch) }
            return batches.sorted { $0.0 < $1.0 }
        }
        XCTAssertEqual(results.map(\.0), Array(cases.indices))
        for (index, rows) in results {
            XCTAssertEqual(rows.count, versions.count)
            for (offset, (needsUpdate, message)) in rows.enumerated() {
                let version = versions[offset]
                if let missing = cases[index].1 {
                    let canUpgrade = offset < older.count
                    XCTAssertEqual(needsUpdate, canUpgrade, version)
                    XCTAssertTrue(message?.contains(canUpgrade ? "Update vapord" : missing) == true, version)
                } else {
                    XCTAssertFalse(needsUpdate, version)
                    XCTAssertNil(message, version)
                }
            }
        }
    }

    func testManagedHostMissingOnlyAutomaticSummaries() {
        let previous = ["history-turn-completion-v1", "local-forum-quotes-v1", "local-forum-quotes-origin-session-v1",
                        "sessions-list-read-v1", "view-subscriptions-v1", "local-session-input-v1"]
        func host(_ version: String, managed: Bool = true, pending: Bool = false) -> DaemonCapabilitySet {
            let meta = DaemonFeatures(version: version, features: previous,
                                      updatePending: pending ? .init(version: ManagedHostVersions.pinned) : nil, liveSessions: 1)
            return DaemonCapabilitySet(healthVersion: version, features: meta, managesDefaultHost: managed)
        }

        let old = host("0.7.40")
        XCTAssertTrue(old.needsUpdate)
        XCTAssertTrue(old.updateMessage?.contains("Finish active sessions and jobs") == true)
        let staged = host("0.7.40", pending: true)
        XCTAssertFalse(staged.needsUpdate)
        XCTAssertTrue(staged.updateMessage?.contains("session finishes") == true)
        let custom = host("0.7.40", managed: false)
        XCTAssertFalse(custom.needsUpdate)
        XCTAssertNil(custom.updateMessage)
        for version in [ManagedHostVersions.pinned, "0.8.0"] {
            let unavailable = host(version)
            XCTAssertFalse(unavailable.needsUpdate)
            XCTAssertEqual(unavailable.updateMessage, "Automatic session summaries are unavailable on this host.")
        }
    }

    // spec[verify naming.compat.features]
    func testOlderSummarySettingsRemainAvailableDuringAnIntelligenceUpdate() {
        let prior = ["history-turn-completion-v1", "local-forum-quotes-v1", "local-forum-quotes-origin-session-v1",
                     "sessions-list-read-v1", "view-subscriptions-v1", "local-session-input-v1", "history-auto-summaries-v1"]
        let summaries = "history-auto-summaries-v2", routing = "routing-review-v1"
        let target = ManagedHostVersions.pinned
        func host(_ version: String, _ extra: [String], managed: Bool = true, pending: Bool = false) -> DaemonCapabilitySet {
            let meta = DaemonFeatures(version: version, features: prior + extra,
                                      updatePending: pending ? .init(version: target) : nil, liveSessions: 1)
            return DaemonCapabilitySet(healthVersion: version, features: meta, managesDefaultHost: managed)
        }

        for advertised in [[], [summaries], [routing]] {
            let old = host("0.7.74", advertised)
            XCTAssertTrue(old.needsUpdate)
            XCTAssertTrue(old.features?.features.contains(DaemonCapabilitySet.automaticSummaries) == true)
            let staged = host("0.7.74", advertised, pending: true)
            XCTAssertFalse(staged.needsUpdate)
            XCTAssertTrue(staged.updateMessage?.contains("session finishes") == true)
            let custom = host("0.7.74", advertised, managed: false)
            XCTAssertFalse(custom.needsUpdate)
            XCTAssertNil(custom.updateMessage)
            let missing = host(target, advertised)
            XCTAssertFalse(missing.needsUpdate)
            XCTAssertTrue(missing.updateMessage?.contains(advertised.contains(summaries) ? "Routing" : "Summary model") == true)
        }
        let backport = host("0.7.74", [summaries, routing])
        XCTAssertFalse(backport.needsUpdate)
        XCTAssertNil(backport.updateMessage)
    }

    func testManagedHostMissingOnlySessionInput() {
        let previous = ["history-turn-completion-v1", "local-forum-quotes-v1", "local-forum-quotes-origin-session-v1",
                        "sessions-list-read-v1", "view-subscriptions-v1", "local-session-vapor-approve-v1",
                        "history-auto-summaries-v1", "history-auto-summaries-v2", "routing-review-v1"]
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
