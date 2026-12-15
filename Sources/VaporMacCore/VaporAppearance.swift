// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The color palettes vapor.town offers (packages/ui/src/appearance.ts in vaportown), with the
/// same ids, so a palette reads the same on the site and in the apps.
public enum VaporPalette: String, CaseIterable, Codable, Sendable {
    case catppuccin
    case gruvbox
    case rosePine = "rose-pine"
    case tokyoNight = "tokyo-night"
    case paper

    public var label: String {
        switch self {
        case .catppuccin: return "Catppuccin"
        case .gruvbox: return "Gruvbox"
        case .rosePine: return "Rosé Pine"
        case .tokyoNight: return "Tokyo Night"
        case .paper: return "Paper"
        }
    }

    /// The site's tokens for this palette (apps/web/public/styles/vapor-foundation.css).
    public func spec(dark: Bool) -> VaporPaletteSpec {
        switch (self, dark) {
        case (.paper, false):
            return VaporPaletteSpec(page: 0xd6d4cd, black: 0xe3e1da, dark: 0xe6e4de, paper: 0xf3f2ee, light: 0xebe9e3,
                                    overlay: 0xf7f6f2, ink: 0x171614, inkMuted: 0x4e4b45, codeInk: 0x7c2636, accent: 0xaa3910,
                                    accentInk: 0xffffff, ok: 0x16643d, warn: 0x7e4f00, err: 0xb52d22)
        case (.paper, true):
            return VaporPaletteSpec(page: 0x0d0d0c, black: 0x131312, dark: 0x1b1a18, paper: 0x23221f, light: 0x2a2925,
                                    overlay: 0x181715, ink: 0xf2f0ec, inkMuted: 0xb2aea5, codeInk: 0xe3a8b3, accent: 0xf2784b,
                                    accentInk: 0x131312, ok: 0x4cc38a, warn: 0xe6b34b, err: 0xf47e73)
        case (.catppuccin, false):
            return VaporPaletteSpec(page: 0xdce0e8, black: 0xe2e6ee, dark: 0xe6e9ef, paper: 0xeff1f5, light: 0xe8ebf1,
                                    overlay: 0xf5f7fa, ink: 0x3a3c50, inkMuted: 0x4c4f63, codeInk: 0x742bd6, accent: 0x1750bf,
                                    accentInk: 0xffffff, ok: 0x267217, warn: 0x875200, err: 0xbc0e34)
        case (.catppuccin, true):
            return VaporPaletteSpec(page: 0x11111b, black: 0x181825, dark: 0x1e1e2e, paper: 0x242538, light: 0x2b2d42,
                                    overlay: 0x1b1b2a, ink: 0xdbe1f7, inkMuted: 0xb2b8cf, codeInk: 0xf5c2e7, accent: 0x92bafa,
                                    accentInk: 0x11111b, ok: 0xa6e3a1, warn: 0xf9e2af, err: 0xf38ba8)
        case (.gruvbox, false):
            return VaporPaletteSpec(page: 0xe3d4aa, black: 0xede0b7, dark: 0xf2e5bc, paper: 0xfbf1c7, light: 0xf5e9bf,
                                    overlay: 0xfdf6d8, ink: 0x393533, inkMuted: 0x524942, codeInk: 0x833666, accent: 0x065968,
                                    accentInk: 0xfbf1c7, ok: 0x575b07, warn: 0x855200, err: 0x9d0006)
        case (.gruvbox, true):
            return VaporPaletteSpec(page: 0x17191a, black: 0x1d2021, dark: 0x282828, paper: 0x32302f, light: 0x3a3634,
                                    overlay: 0x222425, ink: 0xf0e5c7, inkMuted: 0xc7baa3, codeInk: 0xe5a6b8, accent: 0xa9c1b8,
                                    accentInk: 0x1d2021, ok: 0xb8bb26, warn: 0xfabd2f, err: 0xfc7b6b)
        case (.rosePine, false):
            return VaporPaletteSpec(page: 0xebe2da, black: 0xefe6de, dark: 0xf4ede8, paper: 0xfaf4ed, light: 0xfffaf3,
                                    overlay: 0xfffaf3, ink: 0x44405e, inkMuted: 0x58546d, codeInk: 0x99425b, accent: 0x68587a,
                                    accentInk: 0xfffaf3, ok: 0x266680, warn: 0x8c5709, err: 0x9c435d)
        case (.rosePine, true):
            return VaporPaletteSpec(page: 0x13111c, black: 0x191724, dark: 0x1f1d2e, paper: 0x252236, light: 0x2b2840,
                                    overlay: 0x1e1b2c, ink: 0xe0def4, inkMuted: 0xb2afc6, codeInk: 0xebbcba, accent: 0xc4a7e7,
                                    accentInk: 0x191724, ok: 0x9ccfd8, warn: 0xf6c177, err: 0xf085a3)
        case (.tokyoNight, false):
            return VaporPaletteSpec(page: 0xc8cddf, black: 0xcfd4e3, dark: 0xd5d9e6, paper: 0xe1e2e7, light: 0xd8dce9,
                                    overlay: 0xe8eaef, ink: 0x1c3161, inkMuted: 0x3a456c, codeInk: 0x662eb0, accent: 0x1d4e90,
                                    accentInk: 0xffffff, ok: 0x33541f, warn: 0x6c4f22, err: 0xad1a46)
        case (.tokyoNight, true):
            return VaporPaletteSpec(page: 0x11121a, black: 0x16161e, dark: 0x1a1b26, paper: 0x202334, light: 0x272b40,
                                    overlay: 0x191b27, ink: 0xc0caf5, inkMuted: 0xa9b1d6, codeInk: 0xc4a7f9, accent: 0x7aa2f7,
                                    accentInk: 0x16161e, ok: 0x9ece6a, warn: 0xe0af68, err: 0xf7768e)
        }
    }
}

/// One palette in one mode, named after the site's CSS variables (`--page`, `--black`, ...).
public struct VaporPaletteSpec: Equatable, Sendable {
    public let page, black, dark, paper, light, overlay: UInt32
    public let ink, inkMuted, codeInk: UInt32
    public let accent, accentInk, ok, warn, err: UInt32
}

public enum VaporAppearanceMode: String, CaseIterable, Codable, Sendable {
    case light
    case dark
    case system

    public var label: String {
        switch self {
        case .light: return "Light"
        case .dark: return "Dark"
        case .system: return "System"
        }
    }

    /// Whether the palette's dark tokens apply, given the system's appearance.
    public func isDark(systemDark: Bool) -> Bool {
        switch self {
        case .light: return false
        case .dark: return true
        case .system: return systemDark
        }
    }
}

/// The palette and mode a person picked on this device. Stored in the same JSON shape as the
/// site's `vapor-design-palette-v1` entry; it is never synced.
public struct VaporAppearancePreference: Codable, Equatable, Sendable {
    public var palette: VaporPalette
    public var mode: VaporAppearanceMode

    public init(palette: VaporPalette, mode: VaporAppearanceMode) {
        self.palette = palette
        self.mode = mode
    }

    /// The site's default.
    public static let standard = VaporAppearancePreference(palette: .paper, mode: .system)
    public static let defaultsKey = "vapor.appearance.v1"

    /// Reads a stored entry, falling back to the default for anything missing, oversized or unknown.
    public static func parse(_ data: Data?) -> VaporAppearancePreference {
        guard let data, data.count <= 256,
              let value = try? JSONDecoder().decode(VaporAppearancePreference.self, from: data)
        else { return .standard }
        return value
    }

    public static func load(from defaults: UserDefaults = .standard) -> VaporAppearancePreference {
        parse(defaults.data(forKey: defaultsKey))
    }

    public func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
