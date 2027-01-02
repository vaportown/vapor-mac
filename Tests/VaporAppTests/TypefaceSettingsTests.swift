// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import AppKit
import CoreText
import SwiftUI
import XCTest
@testable import VaporUI

@MainActor
final class TypefaceSettingsTests: XCTestCase {
    // spec[verify ui.design.site-and-app]
    func testPhoneInterfaceAndReadingStartProportionalWithoutOverwritingCodeOrOtherChoices() throws {
        let suite = "VaporPhoneTypefaces." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = VaporAppearanceModel(defaults: defaults)
        XCTAssertEqual(model.phoneFace(for: .ui), .plexSans)
        XCTAssertEqual(model.phoneFace(for: .reading), .plexSans)
        XCTAssertEqual(model.phoneFace(for: .code), .host)
        XCTAssertEqual(model.interfaceFace, .host)
        model.setTypeface(.plexMono, for: .ui)
        model.setTypeface(.plexSerif, for: .reading)
        let restored = VaporAppearanceModel(defaults: defaults)
        XCTAssertEqual(restored.phoneFace(for: .ui), .plexMono)
        XCTAssertEqual(restored.phoneFace(for: .reading), .plexSerif)
        XCTAssertEqual(restored.phoneFace(for: .code), .host)
        restored.setTypeface(.host, for: .ui)
        XCTAssertEqual(restored.phoneFace(for: .ui), .plexSans)
        XCTAssertEqual(restored.phoneFace(for: .reading), .plexSerif)
        XCTAssertNil(defaults.string(forKey: VaporTextRole.ui.defaultsKey))
    }

    // spec[verify ui.design.site-and-app] spec[verify ui.tokens.single-source]
    func testPreparingReadingTypeKeepsAChangeMadeDuringLaunch() async throws {
        let suite = "VaporTypefaceSettingsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("plexSerif", forKey: VaporTextRole.reading.defaultsKey)
        let model = VaporAppearanceModel(defaults: defaults)
        let selected = try XCTUnwrap(model.readingFace.postScriptName)
        let preparation = model.prepareReadingFont()
        model.setTypeface(.plexMono, for: .reading)
        await preparation.value

        // Asking the registry to resolve the face here would register it in the test.
        let font = CTFontCreateWithName(selected as CFString, 11, nil)
        XCTAssertEqual(CTFontCopyPostScriptName(font) as String, selected)
        let resource = try XCTUnwrap(CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL)
        XCTAssertEqual(resource.lastPathComponent, "IBMPlexSerif-Regular.otf")
        XCTAssertEqual(model.readingFace, .plexMono)
        XCTAssertEqual(defaults.string(forKey: VaporTextRole.reading.defaultsKey), "plexMono")
        XCTAssertEqual(model.typography.ui, .host)
        XCTAssertEqual(model.typography.code, .host)
    }

    func testNativeSettingsPersistEachRoleAndRestoreHostDefaults() throws {
        let suite = "VaporTypefaceSettingsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("unavailable", forKey: VaporTextRole.reading.defaultsKey)
        let model = VaporAppearanceModel(defaults: defaults)
        XCTAssertEqual(model.typography.reading, .host)
        XCTAssertEqual(model.readingFace.registeredPostScriptName, "IBMPlexSans")
        XCTAssertEqual(model.typography.ui, .host)
        XCTAssertEqual(model.typography.code, .host)
        XCTAssertEqual(model.sourceFontName, VaporFontRegistry.regularPostScriptName)
        XCTAssertEqual(model.interfaceFontName, VaporFontRegistry.regularPostScriptName)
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
        XCTAssertEqual(restored.interfaceFontName, "IBMPlexSans")
        XCTAssertEqual(restored.sourceFontName, "IBMPlexMono")
        for (face, expected) in [
            (restored.typography.ui, "IBMPlexSans"),
            (restored.typography.reading, "IBMPlexSerif-Regular"),
            (restored.typography.code, "IBMPlexMono"),
        ] {
            let name = try XCTUnwrap(face.registeredPostScriptName)
            XCTAssertEqual(name, expected)
            XCTAssertEqual(NSFont(name: name, size: 13)?.fontName, expected)
        }
        try press("ui.host")
        XCTAssertNil(defaults.object(forKey: VaporTextRole.ui.defaultsKey))
        XCTAssertEqual(model.typography.reading, .plexSerif)
        XCTAssertEqual(model.readingFace, .plexSerif)
        try press("reading.host")
        XCTAssertNil(defaults.object(forKey: VaporTextRole.reading.defaultsKey))
        XCTAssertEqual(model.readingFace, .plexSans)
        XCTAssertEqual(model.typography.code, .plexMono)
        XCTAssertEqual(model.preference, initialPalette)
    }
}
