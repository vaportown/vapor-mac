// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporUI

extension VaporSceneView {
    // spec[impl ui.design.site-and-app] spec[impl ui.tokens.single-source]
    func useVaporAppearance(scheme: ColorScheme? = nil, contrast: ColorSchemeContrast? = nil) {
        let selected = VaporAppearanceModel.shared
        let artist = VaporSceneArtist(
            scheme: scheme ?? (effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light),
            contrast: contrast ?? (NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? .increased : .standard)
        )
        makeArtwork = artist.draw
        palette = VaporSceneAppearance(
            interface: selected.interfaceFontName, reading: selected.readingFontName, source: selected.sourceFontName,
            paper: VaporTheme.panelNSColor, card: NSColor(VaporTheme.calloutBg),
            field: NSColor(VaporTheme.fieldBg), selection: NSColor(VaporTheme.tabActiveBg),
            ink: VaporTheme.inkNSColor, muted: NSColor(VaporTheme.inkMuted),
            accent: NSColor(VaporTheme.accent), accentInk: NSColor(VaporTheme.accentInk),
            activity: NSColor(VaporTheme.rexBlue), symbols: VaporFontRegistry.regularPostScriptName
        )
    }
}
