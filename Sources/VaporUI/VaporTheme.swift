// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import os
import SwiftUI
#if os(macOS)
import AppKit
#endif
import VaporMacCore
import enum VaporUITokens.VaporTypeface

// MARK: - Cross-Platform Monospace Font Registry (Zero AppKit/UIKit Imports)

public enum VaporFontRegistry {
    public static let regularPostScriptName = VaporSurfaceTokens.fontRegular
    public static let boldPostScriptName = VaporSurfaceTokens.fontBold

    private struct AvailabilityState: Sendable {
        var hasRegular = false
        var hasBold = false
    }

    private static let state = OSAllocatedUnfairLock(initialState: AvailabilityState())

    public static func setAvailable(regular: Bool, bold: Bool) {
        state.withLock { s in
            s.hasRegular = regular
            s.hasBold = bold
        }
    }

    public static var isRegularAvailable: Bool {
        state.withLock { $0.hasRegular }
    }

    public static var isBoldAvailable: Bool {
        state.withLock { $0.hasBold }
    }
}

// spec[impl ui.design.site-and-app] spec[impl ui.tokens.single-source]
/// Interface labels and headings use regular and bold. Explanations use
/// reading. Commands, paths, and original source use code. A weight or
/// the space available to a view never changes its role.
public enum VaporFont {
    public static func regular(_ size: CGFloat) -> Font {
        VaporAppearanceModel.shared.interfaceFace.font(size: size, relativeTo: .body, inheriting: hostRegular(size))
    }

    public static func reading(_ size: CGFloat) -> Font {
        VaporAppearanceModel.shared.readingFace.font(size: size, relativeTo: .body, inheriting: .system(size: size))
    }

    public static func code(_ size: CGFloat) -> Font {
        code(size, inheriting: hostRegular(size))
    }

    public static func code(_ size: CGFloat, inheriting host: Font) -> Font {
        VaporAppearanceModel.shared.typography.code.font(size: size, relativeTo: .body, inheriting: host)
    }

    // The bundled face is also the source of private-use icons.
    static func hostRegular(_ size: CGFloat) -> Font {
        if VaporFontRegistry.isRegularAvailable {
            return .custom(VaporFontRegistry.regularPostScriptName, size: size)
        }
        return .system(size: size, weight: .regular, design: .monospaced)
    }

    public static func bold(_ size: CGFloat) -> Font {
        if let name = VaporAppearanceModel.shared.interfaceFace.registeredPostScriptName {
            return .custom(name, size: size, relativeTo: .body).weight(.semibold)
        }
        if VaporFontRegistry.isBoldAvailable {
            return .custom(VaporFontRegistry.boldPostScriptName, size: size)
        }
        return .system(size: size, weight: .semibold, design: .monospaced)
    }
}

extension VaporTextRole {
    func font(_ size: CGFloat) -> Font {
        switch self {
        case .ui: VaporFont.regular(size)
        case .reading: VaporFont.reading(size)
        case .code: VaporFont.code(size)
        }
    }
}

// MARK: - Verified OpenMono Nerd Font Glyphs (Mirrors vapor.town @vaportown/ui NERD_GLYPHS)

/// The icon set, drawn from the bundled OpenMono Nerd font so every icon shares one weight
/// and grid. Codicons throughout; an Octicon only where Codicons has no equivalent. Every
/// code point here is verified present in the bundled font.
public enum VaporGlyph: String, Sendable, CaseIterable {
    // Navigation and chrome
    case gear = "\u{EB51}"         // cod-settings_gear: settings
    case search = "\u{EA6D}"       // cod-search
    case send = "\u{EAA1}"         // cod-arrow_up: dispatch
    case refresh = "\u{EB37}"      // cod-refresh
    case folder = "\u{EA83}"       // cod-folder: project
    case branch = "\u{EA68}"       // cod-git_branch: worktree
    // Task state marks
    // (needs you uses `warning`)
    case stateWorking = "\u{EA71}"   // cod-circle_filled
    case stateLaunching = "\u{EBB5}" // cod-circle_large
    case stateReady = "\u{EABC}"     // cod-circle_outline
    // Existing set
    case add = "\u{EA60}"          // cod-add
    case ellipsis = "\u{EA7C}"     // cod-ellipsis
    case check = "\u{EAB2}"        // cod-check
    case close = "\u{EA76}"        // cod-close
    case chevronDown = "\u{EAB4}"  // cod-chevron_down
    case chevronRight = "\u{EAB6}" // cod-chevron_right
    case chevronLeft = "\u{EAB5}"  // cod-chevron_left
    case key = "\u{F43D}"          // oct-key
    case pause = "\u{EAD1}"        // cod-debug_pause
    case stop = "\u{EAD7}"         // cod-debug_stop: interrupt a working session
    case play = "\u{EB2C}"         // cod-play
    case trash = "\u{EA81}"        // cod-trash
    case warning = "\u{EA6C}"      // cod-warning
    case error = "\u{EA87}"        // cod-error
    case pass = "\u{EBA4}"         // cod-pass
    case info = "\u{EA74}"         // cod-info
    case terminal = "\u{EA85}"     // cod-terminal
    case external = "\u{EB14}"     // cod-link_external
    case copy = "\u{EBCC}"         // cod-copy
    case file = "\u{EA7B}"         // cod-file
    case image = "\u{F4E5}"        // oct-image: an attached picture
    case paperclip = "\u{F4FB}"    // oct-paperclip: attach
    // Main window & Unified cross-platform surfaces
    case globe = "\u{EB01}"        // cod-globe: Vapor Browser
    case history = "\u{EA82}" // cod-history
    case edit = "\u{EA73}"         // cod-edit: rename
    case pin = "\u{EBA0}"          // cod-pinned: a pinned session
    case archive = "\u{EA98}"      // cod-archive: archived sessions
    case plug = "\u{EBE2}"         // cod-plug: extensions
    case window = "\u{EB7F}"       // cod-window: the main window
    case apps = "\u{EAE6}"         // cod-extensions: Apps
    case mic = "\u{EC12}"          // cod-mic: hold-to-speak live dictation
    case forum = "\u{EA6B}"        // cod-comment_discussion: Forum workspace
    case pulse = "\u{EB30}"        // cod-pulse: Pool / quotas
    case server = "\u{EB50}"       // cod-server: Mac hosts
    case sparkle = "\u{EC10}"      // cod-sparkle: Bonsai / local ML
}

extension VaporGlyph {
    /// A system font has no matching glyph at these private-use code points.
    var fallbackSymbol: String {
        switch self {
        case .gear: "gearshape"
        case .search: "magnifyingglass"
        case .send: "arrow.up"
        case .refresh: "arrow.clockwise"
        case .folder: "folder"
        case .branch: "arrow.triangle.branch"
        case .stateWorking: "circle.fill"
        case .stateLaunching: "circle.dotted"
        case .stateReady: "circle"
        case .add: "plus"
        case .ellipsis: "ellipsis"
        case .check: "checkmark"
        case .close: "xmark"
        case .chevronDown: "chevron.down"
        case .chevronRight: "chevron.right"
        case .chevronLeft: "chevron.left"
        case .key: "key"
        case .pause: "pause.fill"
        case .stop: "stop.fill"
        case .play: "play.fill"
        case .trash: "trash"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.circle"
        case .pass: "checkmark.circle"
        case .info: "info.circle"
        case .terminal: "terminal"
        case .external: "arrow.up.right.square"
        case .copy: "doc.on.doc"
        case .file: "doc"
        case .image: "photo"
        case .paperclip: "paperclip"
        case .globe: "globe"
        case .history: "clock.arrow.circlepath"
        case .edit: "pencil"
        case .pin: "pin"
        case .archive: "archivebox"
        case .plug: "puzzlepiece.extension"
        case .window: "macwindow"
        case .apps: "square.grid.2x2"
        case .mic: "mic"
        case .forum: "bubble.left.and.bubble.right"
        case .pulse: "waveform.path.ecg"
        case .server: "server.rack"
        case .sparkle: "sparkles"
        }
    }
}

public struct VaporGlyphIcon: View {
    public init(glyph: VaporGlyph, size: CGFloat = 13) { self.glyph = glyph; self.size = size }
    public let glyph: VaporGlyph
    var size: CGFloat = 13

    public var body: some View {
        if glyph == .ellipsis {
            // Identical circles on whole-point centers avoid uneven font hinting.
            let diameter = max(2, (size / 5).rounded())
            HStack(spacing: diameter) {
                Circle().frame(width: diameter, height: diameter)
                Circle().frame(width: diameter, height: diameter)
                Circle().frame(width: diameter, height: diameter)
            }
            .accessibilityHidden(true)
        } else if VaporFontRegistry.isRegularAvailable {
            Text(glyph.rawValue)
                .font(.custom(VaporFontRegistry.regularPostScriptName, size: size))
                .lineLimit(1)
        } else {
            Image(systemName: glyph.fallbackSymbol)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
        }
    }
}

// MARK: - vapor.town Warm-Neutral Swiss-Grid Obsidian Design Tokens

public enum VaporTheme {
    private static func color(_ rgb: UInt32) -> Color {
        Color(.sRGB, red: Double((rgb >> 16) & 255) / 255,
              green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    /// Compact iPhone sheets can scale 393 layout points to 377 screen points.
    /// Allow for scaling and pixel rounding so each target retains 44 points.
    public static let sheetTouch: CGFloat = 48

    /// Leave a point for pixel rounding when a button follows wrapped text.
    /// The painted label can stay compact inside the full touch area.
    public static let actionTouch: CGFloat = 45

    // MARK: - Surface Palette
    // The person's vapor.town palette (`VaporAppearanceModel`), named after the site's tokens.
    // Each color resolves to the palette's light or dark value when drawn.

    private static var current: VaporThemeColors { VaporAppearanceModel.shared.colors }

    /// Primary panel surface (`--black`)
    public static var panelBg: Color { current.panel }
    /// Footer bar, the deepest surface (`--page`)
    public static var footerBg: Color { current.footer }
    /// Recessed search/dispatch input & control pill fill (`--dark`)
    public static var fieldBg: Color { current.field }
    /// Recessed inset callout box (`--surface-overlay`)
    public static var calloutBg: Color { current.callout }
    /// Flat row hover fill (`--paper`)
    public static var rowHover: Color { current.rowHover }
    /// Active tab / selected pill fill (`--light`)
    public static var tabActiveBg: Color { current.selection }
    /// Keycap fill (`--dark`)
    public static var keycapBg: Color { current.keycap }
    /// Elevated floating custom menu surface (`--paper`)
    public static var menuBg: Color { current.menu }

    // MARK: - Structural Rules (ink alpha ramp)

    public static var hoverFill: Color { ink.opacity(0.06) }
    public static var pressFill: Color { ink.opacity(0.11) }
    public static var panelRim: Color { ink.opacity(0.12) }
    public static var menuRim: Color { ink.opacity(0.14) }
    public static var focusRing: Color { ink.opacity(0.24) }
    /// Keep the cursor distinct from a warning rim and from a hovered row.
    public static var selectionRing: Color { ink.opacity(0.85) }
    public static var keycapStroke: Color { ink.opacity(0.13) }

    /// Crisp horizontal section divider (ink @ 10%)
    public static var rule: Color { ink.opacity(0.10) }
    /// Subtle inset row hairline (ink @ 6%)
    public static var ruleSubtle: Color { ink.opacity(0.06) }
    /// Meter track background (ink @ 8%)
    public static var meterTrack: Color { ink.opacity(0.08) }

    // MARK: - Ink Hierarchy (`--ink-light`)

    /// Primary ink
    public static var ink: Color { current.ink }
    /// Opaque secondary text, paired with the authored palette surfaces.
    static var secondaryInk: Color { current.secondaryInk }
    static var codeInk: Color { current.codeInk }
    /// Use for supporting labels, hints, placeholders, and actionable icons.
    public static var inkMuted: Color { secondaryInk }
    /// Compatibility spelling for supporting content. Prefer inkMuted for new labels.
    public static var inkSubtle: Color { inkMuted }
    /// Reserved for disabled controls and decorative marks.
    public static var inactiveInk: Color { current.inactiveInk }

    // MARK: - Semantic Accents

    /// Rex status blue (`#3b82f6`)
    public static let rexBlue = color(VaporSurfaceTokens.rexBlue)
    /// The palette's accent (`--accent`)
    public static var accent: Color { current.accent }
    /// Ink on an accent fill (`--accent-ink`)
    public static var accentInk: Color { current.accentInk }
    public static var ok: Color { current.ok }
    public static var warn: Color { current.warn }
    public static var err: Color { current.err }

    #if os(macOS)
    /// The panel and ink for AppKit (window backgrounds, scrollers).
    public static var panelNSColor: NSColor { current.panelNS }
    public static var inkNSColor: NSColor { current.inkNS }
    #endif

    // MARK: - 6-Slot Perceptual Provider Color Space (3 Active + 3 Reserved Future Slots)
    // Calibrated in perceptual OKLCH (~60° hue spacing on `#141414` obsidian, orthogonal to ok/warn/err).

    /// Slot 1 — Claude warm clay-terracotta (`#e57b4e`)
    public static let claude = color(VaporSurfaceTokens.claude)
    /// Slot 2 — Codex glacier cyan-sky (`#38bdf8`, cleanly distinct from status emerald `#2fa36b`)
    public static let codex = color(VaporSurfaceTokens.codex)
    /// Slot 3 — Antigravity cosmic iris-violet (`#9482ff`)
    public static let antigravity = color(VaporSurfaceTokens.antigravity)
    /// Slot 4 (Reserved Future A) — Rose-orchid (`#e879d8`)
    public static let providerSlot4 = color(VaporSurfaceTokens.provider4)
    /// Slot 5 (Reserved Future B) — Citron-chartreuse (`#b8d84e`)
    public static let providerSlot5 = color(VaporSurfaceTokens.provider5)
    /// Slot 6 (Reserved Future C) — Seafoam aqua-teal (`#2dd4bf`)
    public static let providerSlot6 = color(VaporSurfaceTokens.provider6)

    // MARK: - Compact Raycast-Grade Panel Dimensions

    public static let panelWidth: CGFloat = 396
    public static let panelHeight: CGFloat = 516
    public static let panelCornerRadius: CGFloat = 12
    public static let bottomBarHeight: CGFloat = 32
    public static let horizontalMargin: CGFloat = 12

    public static func color(for slot: ProviderPaletteSlot) -> Color {
        switch slot {
        case .slot1Claude: return claude
        case .slot2Codex: return codex
        case .slot3Antigravity: return antigravity
        case .slot4ReservedA: return providerSlot4
        case .slot5ReservedB: return providerSlot5
        case .slot6ReservedC: return providerSlot6
        }
    }

    public static func providerColor(_ provider: ProviderKind) -> Color {
        color(for: ProviderPaletteSlot.slot(for: provider))
    }

    public static func providerGlyph(_ provider: ProviderKind) -> String {
        switch provider {
        case .claude: return "C"
        case .codex: return "X"
        case .antigravity: return "A"
        case .unknown(let raw):
            return raw.first.map { String($0).uppercased() } ?? "?"
        }
    }

    public static func quotaColor(for fraction: Double) -> Color {
        if fraction >= 0.90 {
            return err
        } else if fraction >= 0.72 {
            return warn
        } else {
            return ok
        }
    }

    /// Formats a relative timestamp, returning `"now"` for <10s and delegating to `DurationFormatter` otherwise.
    public static func relativeTime(since timestampSecs: UInt64, nowSecs: UInt64) -> String {
        if nowSecs <= timestampSecs || (nowSecs - timestampSecs) < 10 {
            return "now"
        }
        return DurationFormatter.formatElapsed(since: timestampSecs, nowSecs: nowSecs)
    }
}

// MARK: - Structural Hairlines

public struct VaporHairline: View {
    public init(subtle: Bool = false) { self.subtle = subtle }
    public var subtle: Bool = false

    public var body: some View {
        Rectangle()
            .fill(subtle ? VaporTheme.ruleSubtle : VaporTheme.rule)
            .frame(height: 0.5)
    }
}

// MARK: - Section headings

public struct VaporSectionHeader<Trailing: View>: View {
    public let title: String
    public var dotColor: Color? = nil
    @ViewBuilder var trailing: () -> Trailing

    public init(
        _ title: String,
        dotColor: Color? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.dotColor = dotColor
        self.trailing = trailing
    }

    public var body: some View {
        HStack(spacing: 5) {
            if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5, height: 5)
            }

            #if os(iOS)
            Text(verbatim: title)
                .font(VaporFont.bold(12))
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityHeading(.h2)
            #else
            Text(title.uppercased())
                .font(VaporFont.regular(10))
                .tracking(0.8)
                .foregroundStyle(VaporTheme.inkSubtle)
                .accessibilityAddTraits(.isHeader)
                .accessibilityHeading(.h2)
            #endif

            Spacer(minLength: 4)

            trailing()
        }
        .padding(.top, 9)
        .padding(.bottom, 4)
    }
}

extension VaporSectionHeader where Trailing == EmptyView {
    public init(_ title: String, dotColor: Color? = nil) {
        self.init(title, dotColor: dotColor) {
            EmptyView()
        }
    }
}

// MARK: - Compact Provider Monogram (`18×18pt`, `4.5pt` radius, Regular weight)

public struct VaporProviderBadge: View {
    public init(provider: ProviderKind, compact: Bool = false) { self.provider = provider; self.compact = compact }
    public let provider: ProviderKind
    public var compact: Bool = true

    public var body: some View {
        let tint = VaporTheme.providerColor(provider)
        let dim: CGFloat = compact ? 20 : 24
        let iconSize: CGFloat = compact ? 12.5 : 15
        let radius: CGFloat = compact ? 5 : 6
        VaporProviderIcon(provider: provider, size: iconSize, tint: tint)
            .frame(width: dim, height: dim)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(tint.opacity(0.13))
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(tint.opacity(0.28), lineWidth: 0.5)
            )
    }
}

// MARK: - Precision Swiss-Grid Usage Meter (`3pt` architectural bar with 25/50/75% ticks)

public struct VaporPrecisionMeter: View {
    public init(title: String, window: QuotaWindow, nowSecs: UInt64) { self.title = title; self.window = window; self.nowSecs = nowSecs }
    public let title: String
    public let window: QuotaWindow
    public let nowSecs: UInt64

    public var body: some View {
        let fraction = window.clampedFractionUsed
        let barColor = VaporTheme.quotaColor(for: fraction)

        HStack(spacing: 7) {
            Text(title)
                .font(VaporFont.regular(10.5))
                .foregroundStyle(VaporTheme.inkSubtle)
                .frame(width: 18, alignment: .leading)

            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(VaporTheme.meterTrack)

                    if fraction > 0 {
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(barColor)
                            .frame(width: max(3, w * fraction))
                    }

                    // Crisp Swiss-grid quartile notch hairlines at 25%, 50%, 75%
                    ForEach([0.25, 0.50, 0.75], id: \.self) { mark in
                        Rectangle()
                            .fill(VaporTheme.panelBg.opacity(0.65))
                            .frame(width: 1, height: 3.5)
                            .offset(x: w * mark)
                    }
                }
            }
            .frame(height: 3.5)

            Text("\(Int(window.percentUsed.rounded()))%")
                .font(VaporFont.regular(10.5))
                .monospacedDigit()
                .foregroundStyle(fraction >= 0.90 ? VaporTheme.err : VaporTheme.inkMuted)
                .frame(width: 30, alignment: .trailing)

            if let resetsAt = window.resetsAtSecs {
                Text(DurationFormatter.formatResetCountdown(resetsAtSecs: resetsAt, nowSecs: nowSecs))
                    .font(VaporFont.regular(10.5))
                    .monospacedDigit()
                    .foregroundStyle(VaporTheme.inkSubtle)
                    .frame(width: 46, alignment: .trailing)
            } else {
                Spacer()
                    .frame(width: 46)
            }
        }
    }
}

// MARK: - Inline Usage Meter (one account row holds both windows)

/// A quota window in ~70pt: label, a short bar and the percent used. A spent window says
/// when it resets instead; the row's hover card has both numbers.
public struct VaporMiniMeter: View {
    public init(title: String, window: QuotaWindow, nowSecs: UInt64) { self.title = title; self.window = window; self.nowSecs = nowSecs }
    public let title: String
    public let window: QuotaWindow
    public let nowSecs: UInt64

    public var body: some View {
        let fraction = window.clampedFractionUsed
        let barColor = VaporTheme.quotaColor(for: fraction)
        let value = AccountPresentation.meterText(window, now: nowSecs)
        let spent = AccountPresentation.isExhausted(window, now: nowSecs)

        HStack(spacing: 4) {
            Text(title)
                .font(VaporFont.regular(10))
                .foregroundStyle(VaporTheme.inkSubtle)

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(VaporTheme.meterTrack)
                if fraction > 0 {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(barColor)
                        .frame(width: max(2.5, 30 * fraction))
                }
            }
            .frame(width: 30, height: 3.5)

            Text(value)
                .font(VaporFont.regular(10))
                .monospacedDigit()
                .foregroundStyle(spent ? VaporTheme.err : VaporTheme.inkMuted)
                .lineLimit(1)
                .frame(minWidth: 26, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) window \(spent ? "used up, " : "")\(value)")
    }
}

// MARK: - Individual Crisp Keycaps (`VaporKeycap` & `VaporKeycapGroup`, matches vapor.town Kbd)

/// One keycap of a shortcut. A shortcut is drawn from its `KeyChord`, so its keycaps come
/// in the one order Vapor writes them.
public struct VaporKeycap: View {
    public let cap: KeyChord.Cap
    public var highlighted: Bool = false

    public init(_ cap: KeyChord.Cap, highlighted: Bool = false) {
        self.cap = cap
        self.highlighted = highlighted
    }

    public var body: some View {
        let fg = highlighted ? VaporTheme.ink : VaporTheme.inkMuted
        Group {
            if let symbolName {
                Image(systemName: symbolName)
                    .font(.system(size: 8.5, weight: .regular))
            } else {
                Text(cap.symbol)
                    .font(VaporFont.regular(10))
            }
        }
        .foregroundStyle(fg)
        .frame(minWidth: 16, minHeight: 16)
        .padding(.horizontal, symbolName != nil ? 3 : 5)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(highlighted ? VaporTheme.tabActiveBg : VaporTheme.keycapBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(
                    highlighted ? VaporTheme.focusRing : VaporTheme.keycapStroke,
                    lineWidth: 0.5
                )
        )
    }

    /// The system symbol drawn for a modifier or Return, which read better than their text.
    private var symbolName: String? {
        switch cap {
        case .command: return "command"
        case .control: return "control"
        case .option: return "option"
        case .shift: return "shift"
        case .key("↩"): return "return"
        case .key: return nil
        }
    }
}

/// The keycaps of one shortcut, or of several keys shown side by side.
public struct VaporKeycapGroup: View {
    public let caps: [KeyChord.Cap]
    public var highlighted: Bool = false

    public init(_ chord: KeyChord, highlighted: Bool = false) {
        self.caps = chord.caps
        self.highlighted = highlighted
    }

    /// Keys that each act alone, such as the two arrows that browse.
    public init(_ chords: [KeyChord], highlighted: Bool = false) {
        self.caps = chords.flatMap(\.caps)
        self.highlighted = highlighted
    }

    public var body: some View {
        HStack(spacing: 2.5) {
            ForEach(Array(caps.enumerated()), id: \.offset) { _, cap in
                VaporKeycap(cap, highlighted: highlighted)
            }
        }
    }
}

/// A shortcut beside what it does, as the hint rows at the foot of a window show them.
public struct VaporShortcutHint: View {
    public let keys: [KeyChord]
    public let label: String

    public init(_ chord: KeyChord, label: String) {
        self.keys = [chord]
        self.label = label
    }

    public init(keys: [KeyChord], label: String) {
        self.keys = keys
        self.label = label
    }

    public var body: some View {
        HStack(spacing: 5) {
            VaporKeycapGroup(keys)
                .fixedSize()
            Text(label)
                .font(VaporFont.regular(10.5))
                .foregroundStyle(VaporTheme.inkSubtle)
                .lineLimit(1)
                .fixedSize()
        }
    }
}

// MARK: - Tool Icon Button (`28×28pt`, `6pt` continuous radius, OpenMonoNerd glyphs)

public struct VaporToolButtonStyle: ButtonStyle {
    /// The button's width and height.
    public var side: CGFloat = 28

    public init(side: CGFloat = 28) { self.side = side }
    public func makeBody(configuration: Configuration) -> some View {
        VaporToolButtonBody(configuration: configuration, side: side)
    }

    private struct VaporToolButtonBody: View {
        let configuration: Configuration
        let side: CGFloat
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .foregroundStyle(foregroundColor)
                .frame(width: side, height: side)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(backgroundColor)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .onHover { hovering in
                    isHovered = hovering
                }
        }

        private var foregroundColor: Color {
            guard isEnabled else { return VaporTheme.inactiveInk }
            return (isHovered || configuration.isPressed) ? VaporTheme.ink : VaporTheme.inkMuted
        }

        private var backgroundColor: Color {
            guard isEnabled else { return .clear }
            if configuration.isPressed { return VaporTheme.pressFill }
            if isHovered { return VaporTheme.rowHover }
            return .clear
        }
    }
}

// MARK: - Action buttons

public enum VaporButtonVariant: Sendable {
    case destructive
    case secondary
    case inverted
    case accent
    case ghost
}

/// Keep the label and fill together. Tinting a surface with its own label
/// color can make small text hard to read, especially while pressing.
struct VaporButtonAppearance {
    let label, fill, outline: Color
    let width: CGFloat

    init(_ variant: VaporButtonVariant, colors: VaporThemeColors, enabled: Bool,
         pressed: Bool, hovered: Bool, increasedContrast: Bool) {
        guard enabled else {
            label = colors.inactiveInk
            fill = colors.callout
            outline = colors.ink.opacity(0.06)
            width = 0.75
            return
        }
        let edge: CGFloat = increasedContrast ? 1.5 : 0.75
        let emphasis: CGFloat = pressed ? 2 : (hovered ? 1 : 0)
        switch variant {
        case .accent, .inverted:
            label = variant == .accent ? colors.accentInk : colors.panel
            fill = variant == .accent ? colors.accent : colors.ink
            outline = label
            width = (increasedContrast ? 1 : 0) + emphasis
        case .destructive:
            label = colors.err
            fill = colors.field
            outline = colors.err
            width = edge + emphasis
        case .secondary, .ghost:
            label = colors.ink
            let plain = variant == .ghost
            fill = pressed ? colors.selection : (hovered ? colors.rowHover : (plain ? .clear : colors.field))
            outline = increasedContrast || hovered || pressed ? colors.secondaryInk : colors.ink.opacity(0.18)
            width = plain && !hovered && !pressed ? 0 : edge + emphasis
        }
    }
}

private struct VaporButtonSurface: ViewModifier {
    let variant: VaporButtonVariant
    let radius: CGFloat
    let pressed: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let paint = VaporButtonAppearance(variant, colors: VaporAppearanceModel.shared.colors,
                                          enabled: enabled, pressed: pressed, hovered: hovered,
                                          increasedContrast: contrast == .increased)
        content
            .foregroundStyle(paint.label)
            .background(shape.fill(paint.fill))
            .overlay(shape.strokeBorder(paint.outline, lineWidth: paint.width))
            .onHover { hovered = $0 }
    }
}

public extension View {
    func vaporButtonSurface(_ variant: VaporButtonVariant, radius: CGFloat, pressed: Bool) -> some View {
        modifier(VaporButtonSurface(variant: variant, radius: radius, pressed: pressed))
    }
}

public struct VaporActionButtonStyle: ButtonStyle {
    public init(variant: VaporButtonVariant = .secondary, compact: Bool = false) { self.variant = variant; self.compact = compact }
    public var variant: VaporButtonVariant = .secondary
    public var compact: Bool = false

    public func makeBody(configuration: Configuration) -> some View {
        VaporActionButtonBody(
            configuration: configuration,
            variant: variant,
            compact: compact
        )
    }

    private struct VaporActionButtonBody: View {
        let configuration: Configuration
        let variant: VaporButtonVariant
        let compact: Bool

        // The iPhone uses the iOS design system's sizes (Sources/VaporIOS/IOSDesign.swift): 14pt bold
        // labels and 44pt touch targets, including around a 36pt compact label.
        #if os(iOS)
        private var font: Font { VaporFont.bold(compact ? 13 : 14) }
        private static let radius: CGFloat = 8
        private static let inset: CGFloat = 14
        private static let compactInset: CGFloat = 12
        private static let minHeight: CGFloat = 44
        private static let compactMinHeight: CGFloat = 36
        private static let verticalInset: CGFloat = 0
        private static let compactVerticalInset: CGFloat = 0
        #else
        private var font: Font { VaporFont.regular(compact ? 11 : 11.5) }
        private static let radius: CGFloat = 5.5
        private static let inset: CGFloat = 10
        private static let compactInset: CGFloat = 8
        private static let minHeight: CGFloat = 0
        private static let compactMinHeight: CGFloat = 0
        private static let verticalInset: CGFloat = 5.5
        private static let compactVerticalInset: CGFloat = 3.5
        #endif

        var body: some View {
            configuration.label
                .font(font)
                .padding(.horizontal, compact ? Self.compactInset : Self.inset)
                .padding(.vertical, compact ? Self.compactVerticalInset : Self.verticalInset)
                .frame(minHeight: compact ? Self.compactMinHeight : Self.minHeight)
                .vaporButtonSurface(variant, radius: Self.radius, pressed: configuration.isPressed)
                #if os(iOS)
                .frame(minWidth: VaporTheme.actionTouch, minHeight: VaporTheme.actionTouch)
                .contentShape(Rectangle())
                #else
                .contentShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
                #endif
        }
    }
}

// MARK: - Mono Chip (`11pt` OpenMonoNerd-Regular, `4.5pt` continuous radius)

public struct VaporMonoChip: View {
    public init(text: String, tint: Color? = nil) { self.text = text; self.tint = tint }
    public let text: String
    public var tint: Color? = nil

    public var body: some View {
        let fg = tint ?? VaporTheme.inkMuted
        let fill = tint.map { $0.opacity(0.12) } ?? VaporTheme.fieldBg
        let stroke = tint.map { $0.opacity(0.26) } ?? VaporTheme.rule

        Text(text)
            .font(VaporFont.regular(11))
            .foregroundStyle(fg)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(fill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .strokeBorder(stroke, lineWidth: 0.5)
            )
    }
}

// MARK: - Mini Segmented Control (`11pt` OpenMonoNerd-Regular, zero stock blue)

public struct VaporMiniSegmentedOption<ID: Hashable>: Identifiable {
    public let id: ID
    public let label: String
    public let provider: ProviderKind?
    public let accessibilityId: String?

    public init(id: ID, label: String, provider: ProviderKind? = nil, accessibilityId: String? = nil) {
        self.id = id
        self.label = label
        self.provider = provider
        self.accessibilityId = accessibilityId
    }
}

public struct VaporMiniSegmented<ID: Hashable>: View {
    public init(selection: Binding<ID>, options: [VaporMiniSegmentedOption<ID>], navigationSelection: ID? = nil) {
        self._selection = selection
        self.options = options
        self.navigationSelection = navigationSelection
    }
    @Binding var selection: ID
    private let navigationSelection: ID?

    /// The displayed order can fall back while a requested option loads.
    /// Arrows continue from the request unless that option disappeared.
    var navigationIndex: Int? {
        if let navigationSelection, let index = options.firstIndex(where: { $0.id == navigationSelection }) {
            return index
        }
        return options.firstIndex { $0.id == selection }
    }
    public let options: [VaporMiniSegmentedOption<ID>]
    @Environment(\.layoutDirection) private var direction

    public var body: some View {
        // Keep the label and the gap between controls. Give space back
        // from both sides of each label before a pane would clip the row.
        ViewThatFits(in: .horizontal) {
            strip(inset: 8)
            strip(inset: 5)
        }
        .modifier(VaporSelectorFocus { key in
            let current = navigationIndex
            guard let next = VaporSelectorKeys.index(key, from: current, count: options.count,
                                                     rtl: direction == .rightToLeft) else { return false }
            if next != current { select(options[next].id) }
            return true
        })
    }

    private func select(_ id: ID) {
        let previous = selection
        selection = id
        VaporHaptics.selectionChanged(from: previous, to: id)
    }

    private func strip(inset: CGFloat) -> some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                SegmentPill(
                    option: option,
                    inset: inset,
                    isSelected: selection == option.id
                ) {
                    select(option.id)
                }
            }
        }
        .padding(2)
        .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(VaporTheme.rule, lineWidth: 0.5)
        )
        .fixedSize()
    }

    private struct SegmentPill: View {
        let option: VaporMiniSegmentedOption<ID>
        let inset: CGFloat
        let isSelected: Bool
        let action: () -> Void
        @State private var isHovered = false

        var body: some View {
            Button(action: action) {
                HStack(spacing: 5) {
                    if let provider = option.provider {
                        VaporProviderIcon(
                            provider: provider,
                            size: 11.5,
                            tint: isSelected ? VaporTheme.providerColor(provider) : VaporTheme.providerColor(provider).opacity(0.75)
                        )
                    }
                    Text(option.label)
                        .font(VaporFont.regular(11))
                        .foregroundStyle(foregroundColor)
                }
                .padding(.horizontal, inset)
                .padding(.vertical, 3.5)
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                #endif
                .background(
                    isSelected ? VaporTheme.tabActiveBg : (isHovered ? VaporTheme.hoverFill : Color.clear),
                    in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .modifier(OptionalAccessibilityIdentifier(id: option.accessibilityId))
            .onHover { hovering in
                isHovered = hovering
            }
        }

        private var foregroundColor: Color {
            if isSelected { return VaporTheme.ink }
            if isHovered { return VaporTheme.ink.opacity(0.84) }
            return VaporTheme.inkMuted
        }
    }
}

private struct OptionalAccessibilityIdentifier: ViewModifier {
    public let id: String?

    func body(content: Content) -> some View {
        if let id {
            content.accessibilityIdentifier(id)
        } else {
            content
        }
    }
}

// MARK: - Custom Matte Toggle Style (Zero Stock Blue)

public struct VaporToggleStyle: ToggleStyle {
    public var expands: Bool

    public init(expands: Bool = true) {
        self.expands = expands
    }

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public func makeBody(configuration: Configuration) -> some View {
        #if os(iOS)
        // The compact track is a status indicator. The label and the space
        // between it and the track are part of the same touch target.
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 8) {
                configuration.label
                if expands { Spacer(minLength: 0) }
                track(configuration.isOn)
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(configuration).toggleStyle(.switch)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityActivationPoint(.center)
        }
        #else
        HStack(spacing: 8) {
            configuration.label
            if expands {
                Spacer()
            }
            Button {
                configuration.isOn.toggle()
            } label: {
                track(configuration.isOn)
            }
            .buttonStyle(.plain)
        }
        #endif
    }

    private func track(_ isOn: Bool) -> some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule()
                .fill(trackFill(isOn: isOn))
                .frame(width: 30, height: 16)
                .overlay(Capsule().strokeBorder(isOn ? VaporTheme.accent.opacity(0.50) : VaporTheme.rule, lineWidth: 0.5))
            Circle()
                .fill(isEnabled ? VaporTheme.ink : VaporTheme.inactiveInk)
                .frame(width: 12, height: 12)
                .padding(2)
        }
        .animation(VaporMotion.animation(VaporMotion.toggle, reduceMotion: reduceMotion), value: isOn)
    }

    private func trackFill(isOn: Bool) -> Color {
        guard isEnabled else { return VaporTheme.calloutBg }
        return isOn ? VaporTheme.accent : VaporTheme.fieldBg
    }
}

// MARK: - Subpage Bottom Bar (`32pt` tall, Raycast-grade obsidian footer)

public struct VaporSubpageBottomBar: View {
    public init(leftLabel: String, onBack: @escaping () -> Void) { self.leftLabel = leftLabel; self.onBack = onBack }
    public let leftLabel: String
    public let onBack: () -> Void

    public var body: some View {
        VStack(spacing: 0) {
            VaporHairline()
            HStack(spacing: 8) {
                Text(leftLabel)
                    .font(VaporFont.regular(11))
                    .foregroundStyle(VaporTheme.inkSubtle)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button(action: onBack) {
                    HStack(spacing: 5) {
                        Text("Back")
                            .font(VaporFont.regular(11))
                            .foregroundStyle(VaporTheme.inkMuted)
                        VaporKeycapGroup(VaporShortcut.escape)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, VaporTheme.horizontalMargin)
            .frame(height: VaporTheme.bottomBarHeight)
            .background(VaporTheme.footerBg)
        }
    }
}
