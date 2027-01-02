// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import Observation
import SwiftUI
import VaporMacCore
import struct VaporUITokens.VaporTypography
import enum VaporUITokens.VaporTypeface
#if os(iOS)
import UIKit
#else
import AppKit
import CoreText
#endif

/// The palette and mode in use on this device. `VaporTheme` reads its colors from here, and
/// SwiftUI observes the read, so every view redraws when the person picks another palette.
/// The choice is kept in `UserDefaults` and never synced.
public final class VaporAppearanceModel: Observable, @unchecked Sendable {
    public static let shared = VaporAppearanceModel()

    private let registrar = ObservationRegistrar()
    private let lock = NSLock()
    private let defaults: UserDefaults
    private var stored: VaporAppearancePreference
    private var resolved: VaporThemeColors
    private var storedTypography: VaporTypography

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let preference = VaporAppearancePreference.load(from: defaults)
        stored = preference
        resolved = VaporThemeColors(preference.palette)
        var typography = VaporTypography()
        for role in VaporTextRole.allCases {
            if let raw = defaults.string(forKey: role.defaultsKey), let face = VaporTypeface(rawValue: raw) {
                typography[keyPath: role.keyPath] = face
            }
        }
        storedTypography = typography
    }

    public var preference: VaporAppearancePreference {
        get {
            registrar.access(self, keyPath: \.preference)
            return lock.withLock { stored }
        }
        set {
            guard newValue != lock.withLock({ stored }) else { return }
            registrar.withMutation(of: self, keyPath: \.preference) {
                lock.withLock {
                    stored = newValue
                    resolved = VaporThemeColors(newValue.palette)
                }
            }
            newValue.save(to: defaults)
            applyToApplication()
        }
    }

    var typography: VaporTypography {
        registrar.access(self, keyPath: \.typography)
        return lock.withLock { storedTypography }
    }

    // Keep the stored default separate from a person's explicit choice.
    // spec[impl ui.design.site-and-app]
    var readingFace: VaporTypeface {
        let face = typography.reading
        return face == .host ? .plexSans : face
    }

    /// The default on a phone or tablet is proportional. Keep the stored
    /// role intact so an explicit choice still wins and reset stays local.
    // spec[impl ui.design.site-and-app]
    var interfaceFace: VaporTypeface {
        #if os(iOS)
        return phoneFace(for: .ui)
        #else
        return typography.ui
        #endif
    }

    func phoneFace(for role: VaporTextRole) -> VaporTypeface {
        let selected = typography[keyPath: role.keyPath]
        guard selected == .host else { return selected }
        return role.phoneDefault
    }

    /// Native editors need the same registered face for measurement,
    /// typing, restored drafts, and the placeholders drawn by the host.
    public var interfaceFontName: String {
        interfaceFace.registeredPostScriptName ?? VaporFontRegistry.regularPostScriptName
    }

    public var sourceFontName: String {
        typography.code.registeredPostScriptName ?? VaporFontRegistry.regularPostScriptName
    }

    /// Native text layout falls back to the system reading face if registration fails.
    public var readingFontName: String? {
        readingFace.registeredPostScriptName
    }

    func setTypeface(_ face: VaporTypeface, for role: VaporTextRole) {
        guard typography[keyPath: role.keyPath] != face else { return }
        registrar.withMutation(of: self, keyPath: \.typography) {
            lock.withLock {
                storedTypography[keyPath: role.keyPath] = face
                if face == .host { defaults.removeObject(forKey: role.defaultsKey) }
                else { defaults.set(face.rawValue, forKey: role.defaultsKey) }
            }
        }
    }

    var colors: VaporThemeColors {
        registrar.access(self, keyPath: \.preference)
        return lock.withLock { resolved }
    }

    /// `nil` follows the system.
    public var colorScheme: ColorScheme? {
        switch preference.mode {
        case .light: return .light
        case .dark: return .dark
        case .system: return nil
        }
    }

    #if os(macOS)
    // spec[impl ui.design.site-and-app] spec[impl ui.tokens.single-source]
    /// Core Text reads the font's language metadata on the first draw. Prepare
    /// the chosen reading face while the Mac app starts, before a reply arrives.
    @discardableResult
    package func prepareReadingFont() -> Task<Void, Never> {
        let face = readingFace
        return Task.detached(priority: .userInitiated) {
            guard let name = face.registeredPostScriptName else { return }
            let font = CTFontCreateWithName(name as CFString, 13, nil)
            _ = CTFontCopySupportedLanguages(font)
        }
    }

    /// The mode as an AppKit appearance: windows, menus and title bars follow it.
    public var appearance: NSAppearance? {
        switch preference.mode {
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        case .system: return nil
        }
    }
    #endif

    /// Applies the mode to the whole app. On iOS SwiftUI applies it with `preferredColorScheme`.
    public func applyToApplication() {
        #if os(macOS)
        let appearance = appearance
        DispatchQueue.main.async { NSApplication.shared.appearance = appearance }
        #endif
    }
}

enum VaporTextRole: String, CaseIterable {
    case ui, reading, code

    var defaultsKey: String { "vapor.typography.v1.\(rawValue)" }

    var phoneDefault: VaporTypeface {
        switch self {
        case .ui, .reading: .plexSans
        case .code: .host
        }
    }

    var keyPath: WritableKeyPath<VaporTypography, VaporTypeface> {
        switch self {
        case .ui: \.ui
        case .reading: \.reading
        case .code: \.code
        }
    }
}

/// One palette's colors. Each resolves to the palette's light or dark tokens when it is drawn.
struct VaporThemeColors: Sendable {
    let secondaryInk, codeInk: Color
    var inactiveInk: Color { ink.opacity(0.40) }
    let panel, footer, field, callout, rowHover, selection, keycap, menu: Color
    let ink, accent, accentInk, ok, warn, err: Color
    #if os(macOS)
    let panelNS, inkNS: NSColor
    #endif

    init(_ palette: VaporPalette) {
        func role(_ value: @escaping @Sendable (VaporPaletteSpec) -> UInt32) -> PlatformColor {
            PlatformColor.dynamic { dark in value(palette.spec(dark: dark)) }
        }
        panel = Color(platform: role { $0.black })
        footer = Color(platform: role { $0.page })
        field = Color(platform: role { $0.dark })
        callout = Color(platform: role { $0.overlay })
        rowHover = Color(platform: role { $0.paper })
        selection = Color(platform: role { $0.light })
        keycap = Color(platform: role { $0.dark })
        menu = Color(platform: role { $0.paper })
        secondaryInk = Color(platform: role { $0.inkMuted })
        ink = Color(platform: role { $0.ink })
        codeInk = Color(platform: role { $0.codeInk })
        accent = Color(platform: role { $0.accent })
        accentInk = Color(platform: role { $0.accentInk })
        ok = Color(platform: role { $0.ok })
        warn = Color(platform: role { $0.warn })
        err = Color(platform: role { $0.err })
        #if os(macOS)
        panelNS = role { $0.black }
        inkNS = role { $0.ink }
        #endif
    }
}

#if os(iOS)
typealias PlatformColor = UIColor
#else
typealias PlatformColor = NSColor
#endif

extension PlatformColor {
    static func rgb(_ value: UInt32, alpha: CGFloat = 1) -> PlatformColor {
        PlatformColor(red: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255,
                      blue: CGFloat(value & 255) / 255, alpha: alpha)
    }

    /// A color that takes its value from the light or dark appearance it is drawn in.
    static func dynamic(_ value: @escaping @Sendable (Bool) -> UInt32) -> PlatformColor {
        #if os(iOS)
        return UIColor { traits in .rgb(value(traits.userInterfaceStyle == .dark)) }
        #else
        return NSColor(name: nil) { appearance in
            .rgb(value(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua))
        }
        #endif
    }
}

extension Color {
    init(platform color: PlatformColor) {
        #if os(iOS)
        self.init(uiColor: color)
        #else
        self.init(nsColor: color)
        #endif
    }
}

extension View {
    /// Applies the person's palette and mode. Put it on the root of each window or scene.
    public func vaporAppearance(_ model: VaporAppearanceModel = .shared) -> some View {
        modifier(VaporAppearanceModifier(model: model))
    }
}

private struct VaporAppearanceModifier: ViewModifier {
    let model: VaporAppearanceModel

    func body(content: Content) -> some View {
        #if os(iOS)
        content.preferredColorScheme(model.colorScheme)
        #else
        // AppKit hosts take the mode from `NSApp.appearance`; reading the preference here
        // redraws the hierarchy when the palette changes.
        let _ = model.preference
        content
        #endif
    }
}
