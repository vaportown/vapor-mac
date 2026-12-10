// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporUI

@MainActor
final class LocalModelSettingsFlagTests: XCTestCase {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "LocalModelSettingsFlagTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    // spec[verify settings.local-models.hidden]
    func testSettingsHideTheModelListByDefault() throws {
        try withDefaults { XCTAssertFalse(LocalModelSettings.showsInternalList(in: $0)) }
    }

    func testInternalFlagShowsTheList() throws {
        try withDefaults { defaults in
            defaults.set(true, forKey: "VaporShowLocalModels")
            XCTAssertTrue(LocalModelSettings.showsInternalList(in: defaults))
            defaults.set(false, forKey: LocalModelSettings.internalFlag)
            XCTAssertFalse(LocalModelSettings.showsInternalList(in: defaults))
        }
    }

    // Only the settings views read the flag. Nothing in the app reads it to decide whether to start
    // the ML socket or which speech model dictation uses.
    func testOnlySettingsViewsReadTheFlag() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
        let allowed: Set<String> = ["VaporUI/LocalModelSettings.swift", "VaporApp/SettingsView.swift",
                                    "VaporIOS/IOSSettingsView.swift"]
        var readers: Set<String> = []
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains("showsInternalList") || text.contains("VaporShowLocalModels") {
                readers.insert(String(url.path.dropFirst(root.path.count + 1)))
            }
        }
        XCTAssertEqual(readers, allowed)
    }
}
