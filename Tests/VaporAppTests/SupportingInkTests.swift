// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporUI

@MainActor
final class SupportingInkTests: XCTestCase {
    func testEveryGlyphHasASystemImageWhenTheIconFontIsMissing() {
        for glyph in VaporGlyph.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: glyph.fallbackSymbol, accessibilityDescription: nil), glyph.fallbackSymbol)
        }
    }

    func testVoiceAndPromptActionsKeepTheirIconBoxWithoutTheBundledFont() {
        let regular = VaporFontRegistry.isRegularAvailable
        let bold = VaporFontRegistry.isBoldAvailable
        defer { VaporFontRegistry.setAvailable(regular: regular, bold: bold) }
        VaporFontRegistry.setAvailable(regular: false, bold: false)
        for glyph: VaporGlyph in [.mic, .pause, .check, .apps, .window, .chevronRight, .chevronDown] {
            let icon = NSHostingView(rootView: VaporGlyphIcon(glyph: glyph, size: 14))
            XCTAssertEqual(icon.fittingSize, CGSize(width: 14, height: 14), "\(glyph)")
        }
    }

    func testLabelsPlaceholdersAndIconsUseThePaletteInk() throws {
        let placeholder = NSColor(VaporTheme.inkSubtle)
        for scheme in [ColorScheme.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            let expected = VaporTheme.secondaryInk.resolve(in: environment)
            XCTAssertEqual(VaporTheme.inkMuted.resolve(in: environment), expected)
            XCTAssertEqual(VaporTheme.inkSubtle.resolve(in: environment), expected)
            XCTAssertEqual(expected.opacity, 1)
            XCTAssertEqual(VaporTheme.inactiveInk.resolve(in: environment), VaporTheme.ink.opacity(0.4).resolve(in: environment))
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            var native: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                native = placeholder.usingColorSpace(.sRGB)
            }
            let resolved = try XCTUnwrap(native)
            XCTAssertEqual(resolved.alphaComponent, 1)
            XCTAssertEqual(resolved.redComponent, CGFloat(expected.red), accuracy: 0.001)
            XCTAssertEqual(resolved.greenComponent, CGFloat(expected.green), accuracy: 0.001)
            XCTAssertEqual(resolved.blueComponent, CGFloat(expected.blue), accuracy: 0.001)
        }
    }

    func testResolvedInkHierarchyAcrossEverySurface() {
        for palette in VaporPalette.allCases {
            let colors = VaporThemeColors(palette)
            for dark in [false, true] {
                var environment = EnvironmentValues()
                environment.colorScheme = dark ? .dark : .light
                let ink = colors.ink.resolve(in: environment)
                let secondary = colors.secondaryInk.resolve(in: environment)
                let inactive = colors.inactiveInk.resolve(in: environment)
                let expected = palette.spec(dark: dark).inkMuted
                XCTAssertEqual(secondary.red, Float(expected >> 16) / 255, accuracy: 0.001)
                XCTAssertEqual(secondary.green, Float((expected >> 8) & 255) / 255, accuracy: 0.001)
                XCTAssertEqual(secondary.blue, Float(expected & 255) / 255, accuracy: 0.001)
                XCTAssertEqual(secondary.opacity, 1)
                for surface in [colors.footer, colors.panel, colors.field, colors.rowHover, colors.selection, colors.callout] {
                    let background = surface.resolve(in: environment)
                    let ratio = contrast(secondary, on: background)
                    XCTAssertGreaterThanOrEqual(ratio, 4.5, palette.rawValue)
                    XCTAssertGreaterThan(contrast(ink, on: background), ratio, palette.rawValue)
                    XCTAssertLessThan(contrast(inactive, on: background), ratio, palette.rawValue)
                }
            }
        }
    }

    func testButtonLabelsKeepContrastDuringInteraction() {
        let variants: [VaporButtonVariant] = [.accent, .destructive, .secondary, .inverted, .ghost]
        for palette in VaporPalette.allCases {
            let colors = VaporThemeColors(palette)
            for scheme in [ColorScheme.light, .dark] {
                var environment = EnvironmentValues()
                environment.colorScheme = scheme
                for variant in variants {
                    for hovered in [false, true] {
                        for increased in [false, true] {
                            func paint(_ pressed: Bool, enabled: Bool = true) -> VaporButtonAppearance {
                                VaporButtonAppearance(variant, colors: colors, enabled: enabled, pressed: pressed,
                                                      hovered: hovered, increasedContrast: increased)
                            }
                            let note = "\(palette.rawValue) \(scheme) \(variant), hover \(hovered), contrast \(increased)"
                            let resting = paint(false)
                            let pressed = paint(true)
                            XCTAssertGreaterThan(pressed.width, resting.width, note)
                            for state in [resting, pressed] {
                                let text = state.label.resolve(in: environment)
                                let fill = state.fill.resolve(in: environment)
                                if variant == .ghost, fill.opacity == 0 {
                                    for surface in [colors.panel, colors.field, colors.callout, colors.rowHover] {
                                        XCTAssertGreaterThanOrEqual(contrast(text, on: surface.resolve(in: environment)), 4.5, note)
                                    }
                                } else {
                                    // Resolve an opaque surface rather than ignoring a translucent tint.
                                    XCTAssertEqual(fill.opacity, 1, note)
                                    XCTAssertGreaterThanOrEqual(contrast(text, on: fill), 4.5, note)
                                }
                            }
                            let disabled = paint(true, enabled: false)
                            XCTAssertEqual(disabled.label.resolve(in: environment), colors.inactiveInk.resolve(in: environment))
                            XCTAssertEqual(disabled.width, paint(false, enabled: false).width)
                        }
                    }
                }
            }
        }
    }

    private func contrast(_ ink: Color.Resolved, on surface: Color.Resolved) -> Float {
        func luminance(_ color: Color.Resolved) -> Float {
            0.2126 * color.linearRed + 0.7152 * color.linearGreen + 0.0722 * color.linearBlue
        }
        func blend(_ value: Float, _ background: Float) -> Float {
            value * ink.opacity + background * (1 - ink.opacity)
        }
        let foreground = Color.Resolved(red: blend(ink.red, surface.red), green: blend(ink.green, surface.green),
                                        blue: blend(ink.blue, surface.blue))
        let a = luminance(foreground), b = luminance(surface)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}
