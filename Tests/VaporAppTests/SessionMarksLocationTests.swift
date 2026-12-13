// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

/// No render, replay, journey, or test may read or write the person's marks file.
final class SessionMarksLocationTests: XCTestCase {
    private let renderRuns: [[String]] = [
        ["Vapor", "--render-marketing", "/tmp/out"],
        ["Vapor", "--render-snapshots", "/tmp/out"],
    ]

    /// Each mode the app can start in, decided with the test switch off, so the answers
    /// are the app's and not the test runner's.
    func testEachLaunchModeGetsTheRightFile() {
        let real = URL(fileURLWithPath: "/real/session-marks.json")
        func resolve(_ arguments: [String], _ environment: [String: String]) -> String? {
            SessionMarksFile.location(arguments: arguments, environment: environment, isTesting: false, defaultURL: { real })?.path
        }
        for arguments in renderRuns {
            XCTAssertNil(resolve(arguments, [:]))
            XCTAssertNil(resolve(arguments, ["VAPOR_MAC_MARKS_PATH": "/tmp/marks.json"]))
        }
        XCTAssertNil(resolve(["Vapor"], ["VAPOR_MAC_MENU_BAR_JOURNEY": "/tmp/out"]))
        XCTAssertNil(resolve(["Vapor"], ["VAPOR_MAC_STATE_PATH": "/tmp/state.json"]))
        XCTAssertEqual(resolve(["Vapor"], ["VAPOR_MAC_STATE_PATH": "/tmp/state.json", "VAPOR_MAC_MARKS_PATH": "/tmp/m.json"]), "/tmp/m.json")
        XCTAssertEqual(resolve(["Vapor"], [:]), real.path, "only a plain run uses the real file")
        XCTAssertNil(SessionMarksFile.location(arguments: ["Vapor"], environment: [:], isTesting: true, defaultURL: { real }))
    }

    @MainActor
    func testAByteOnlyLocalHostChangeRefreshesTheMarksIndex() {
        let store = PoolStore(environment: ["VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false)
        let row = TaskRecord(id: "same", prompt: "", title: "Session", provider: .codex, cwd: "", project: "",
                             rexSession: "", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 1)
        func select(_ id: String) {
            store.state.hosts = [HostSummary(hostId: id, name: "Studio", online: true,
                                             lastSeenSecs: 1, projectCount: 0, activeTasks: 1)]
        }
        store.state.tasks = [row]
        let model = MainWindowModel(defaults: nil)
        select("caf\u{e9}")
        store.marks.archive(row)
        XCTAssertTrue(store.marks.isArchived(row))
        XCTAssertTrue(model.layout(store).isEmpty)
        select("cafe\u{301}")
        XCTAssertFalse(store.marks.isArchived(row))
        XCTAssertEqual(model.layout(store).sessions.map(\.id), ["same"])
        XCTAssertTrue(SessionIdentity.same(store.marks.localHostId, "cafe\u{301}"))
    }

    @MainActor
    func testRendererStoresKeepTheirMarksInMemory() {
        let real = SessionMarksFile.defaultURL()
        let marketing = MarketingRenderer.makeStore(nowSecs: 1_765_000_000, accounts: [], tasks: [])
        let snapshot = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, page: .pool, tasks: [])
        let plain = PoolStore(environment: ["VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false)
        for store in [marketing, snapshot, plain] {
            XCTAssertNil(store.marks.fileURL)
            XCTAssertNotEqual(store.marks.fileURL?.standardizedFileURL, real.standardizedFileURL)
        }
        for store in [marketing, snapshot] {
            XCTAssertFalse(store.allowConnections)
            XCTAssertTrue(store.hasDaemonURLEnvOverride)
            // Neither a locally installed Rex bundle nor an old Browser version belongs in a replay.
            store.refreshRexInstalled()
            XCTAssertEqual(store.rexAppURL?.lastPathComponent, "rex")
            guard case .running(let version, _, _) = store.browserStatus else {
                return XCTFail("Expected a synthetic Browser")
            }
            XCTAssertEqual(version, LocalBrowserDiscovery.pinnedVersion)
            store.refreshDaemonFeatures()
            XCTAssertNil(store.daemonFeaturesTask)
        }
        // A change in a render store writes nothing anywhere.
        let task = TaskRecord(id: "t", prompt: "", title: "t", provider: .claude, cwd: "/w", project: "api",
                              rexSession: "", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 1)
        marketing.marks.archive(task)
        marketing.marks.noteProjects(in: [task])
        XCTAssertTrue(marketing.marks.isArchived(task))
        XCTAssertNil(marketing.marks.fileURL)
    }
}
