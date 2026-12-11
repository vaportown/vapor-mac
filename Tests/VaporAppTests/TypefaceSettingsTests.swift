// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporUI

@MainActor
final class TypefaceSettingsTests: XCTestCase {
    func testNativeSettingsPersistEachRoleAndRestoreHostDefaults() throws {
        let suite = "VaporTypefaceSettingsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("unavailable", forKey: VaporTextRole.reading.defaultsKey)
        let model = VaporAppearanceModel(defaults: defaults)
        XCTAssertEqual(model.typography.reading, .host)
        let initialPalette = model.preference
        let frame = NSRect(x: 0, y: 0, width: 390, height: 560)
        let host = NSHostingView(rootView: VaporAppearancePicker(model: model).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        func element(_ item: Any, _ id: String) -> AnyObject? {
            let node = item as AnyObject
            if node.accessibilityIdentifier?() == id { return node }
            for child in node.accessibilityChildrenInNavigationOrder?() ?? node.accessibilityChildren?() ?? [] {
                if let found = element(child, id) { return found }
            }
            return nil
        }
        func press(_ id: String) throws {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let button = try XCTUnwrap(element(host, "vapor.appearance.type." + id), id)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, id)
        }

        try press("ui.plexSans")
        try press("reading.plexSerif")
        try press("code.plexMono")
        let restored = VaporAppearanceModel(defaults: defaults)
        XCTAssertEqual(restored.typography, model.typography)
        XCTAssertEqual(restored.typography.ui.registeredPostScriptName, "IBMPlexSans-Regular")
        XCTAssertEqual(restored.typography.reading.registeredPostScriptName, "IBMPlexSerif-Regular")
        XCTAssertEqual(restored.typography.code.registeredPostScriptName, "IBMPlexMono-Regular")
        try press("ui.host")
        XCTAssertNil(defaults.object(forKey: VaporTextRole.ui.defaultsKey))
        XCTAssertEqual(model.typography.reading, .plexSerif)
        XCTAssertEqual(model.typography.code, .plexMono)
        XCTAssertEqual(model.preference, initialPalette)
    }
}
