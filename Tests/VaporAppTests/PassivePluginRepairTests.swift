// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
import VaporMacCore
@testable import VaporApp

@MainActor
final class PassivePluginRepairTests: XCTestCase {
    func testLaunchRepairsTheLocalManifestWithoutRequestingAServiceRestart() {
        var effects: [String] = []
        let actions = PoolStore.LocalResetActions(configure: {
            effects.append("repair")
            return true
        }, restart: { effects.append("restart"); return 0 }, signIn: { _ in XCTFail("Unexpected sign-in") })
        let store = PoolStore(environment: ["VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false,
                              connectionModeOverride: .local(.defaultLocal), localResetActions: actions)
        XCTAssertTrue(store.ensureBuiltInPluginsConfigured())
        XCTAssertEqual(effects, ["repair"])
    }
}
