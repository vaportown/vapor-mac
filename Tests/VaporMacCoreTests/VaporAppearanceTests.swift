// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class VaporAppearanceTests: XCTestCase {
    func testCardLabelsHaveReadableContrastAcrossEveryPalette() {
        func luminance(_ rgb: UInt32) -> Double {
            func channel(_ shift: Int) -> Double {
                let s = Double((rgb >> shift) & 255) / 255
                return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
        }
        for palette in VaporPalette.allCases {
            for dark in [false, true] {
                let p = palette.spec(dark: dark)
                for surface in [p.black, p.dark, p.paper] {
                    for (ink, minimum) in [(p.inkMuted, 4.5), (p.codeInk, 4.5), (p.accent, 4.5), (p.ink, 7.0)] {
                        let a = luminance(ink), b = luminance(surface)
                        XCTAssertGreaterThanOrEqual((max(a, b) + 0.05) / (min(a, b) + 0.05), minimum, palette.rawValue)
                    }
                }
            }
        }
    }

    func testPaletteIdsMatchTheSite() {
        XCTAssertEqual(VaporPalette.allCases.map(\.rawValue), ["catppuccin", "gruvbox", "rose-pine", "tokyo-night", "paper"])
        XCTAssertEqual(VaporAppearanceMode.allCases.map(\.rawValue), ["light", "dark", "system"])
        XCTAssertEqual(VaporAppearancePreference.standard, VaporAppearancePreference(palette: .paper, mode: .system))
    }

    func testSpecsCarryTheSiteBackgroundsAndAccents() {
        // vaportown packages/ui/src/appearance.ts: lightBg/darkBg are `--paper`, accents `--accent`.
        let site: [VaporPalette: (UInt32, UInt32, UInt32, UInt32)] = [
            .catppuccin: (0xeff1f5, 0x1e1e2e, 0x1750bf, 0x92bafa),
            .gruvbox: (0xfbf1c7, 0x282828, 0x065968, 0xa9c1b8),
            .rosePine: (0xfaf4ed, 0x191724, 0x68587a, 0xc4a7e7),
            .tokyoNight: (0xe1e2e7, 0x1a1b26, 0x1d4e90, 0x7aa2f7),
            .paper: (0xf3f2ee, 0x1b1a18, 0xaa3910, 0xf2784b),
        ]
        for (palette, expected) in site {
            XCTAssertEqual(palette.spec(dark: false).paper, expected.0, palette.rawValue)
            XCTAssertTrue([palette.spec(dark: true).dark, palette.spec(dark: true).black].contains(expected.1), palette.rawValue)
            XCTAssertEqual(palette.spec(dark: false).accent, expected.2, palette.rawValue)
            XCTAssertEqual(palette.spec(dark: true).accent, expected.3, palette.rawValue)
        }
    }

    func testDarkSpecsAreDarkAndLightSpecsAreLight() {
        func luminance(_ rgb: UInt32) -> Double {
            Double((rgb >> 16) & 255) * 0.299 + Double((rgb >> 8) & 255) * 0.587 + Double(rgb & 255) * 0.114
        }
        for palette in VaporPalette.allCases {
            let light = palette.spec(dark: false), dark = palette.spec(dark: true)
            XCTAssertGreaterThan(luminance(light.black), luminance(light.ink) + 90, palette.rawValue)
            XCTAssertLessThan(luminance(dark.black), luminance(dark.ink) - 90, palette.rawValue)
        }
    }

    func testModeResolvesAgainstTheSystem() {
        XCTAssertTrue(VaporAppearanceMode.system.isDark(systemDark: true))
        XCTAssertFalse(VaporAppearanceMode.system.isDark(systemDark: false))
        XCTAssertTrue(VaporAppearanceMode.dark.isDark(systemDark: false))
        XCTAssertFalse(VaporAppearanceMode.light.isDark(systemDark: true))
    }

    func testStoredPreferenceRoundTripsAndRejectsBadEntries() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "VaporAppearanceTests.\(UUID().uuidString)"))
        XCTAssertEqual(VaporAppearancePreference.load(from: defaults), .standard)
        let chosen = VaporAppearancePreference(palette: .rosePine, mode: .dark)
        chosen.save(to: defaults)
        XCTAssertEqual(VaporAppearancePreference.load(from: defaults), chosen)

        // The site's JSON shape reads the same.
        XCTAssertEqual(VaporAppearancePreference.parse(Data(#"{"palette":"tokyo-night","mode":"light"}"#.utf8)),
                       VaporAppearancePreference(palette: .tokyoNight, mode: .light))
        XCTAssertEqual(VaporAppearancePreference.parse(Data(#"{"palette":"solarized","mode":"dark"}"#.utf8)), .standard)
        XCTAssertEqual(VaporAppearancePreference.parse(Data("not json".utf8)), .standard)
        XCTAssertEqual(VaporAppearancePreference.parse(Data(repeating: 32, count: 300)), .standard)
        XCTAssertEqual(VaporAppearancePreference.parse(nil), .standard)
    }
}
