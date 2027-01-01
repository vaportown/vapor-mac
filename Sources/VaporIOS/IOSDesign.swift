// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import VaporMacCore
import VaporUI

// MARK: - Vapor iOS design system
//
// One rule: the iPhone app draws its own chrome from Vapor tokens. It never uses system navigation bars,
// toolbars, `.searchable`, bordered/glass button styles or system-font controls, because iOS 26 renders all
// of those as Liquid Glass, which fights Vapor’s flat controls.
//
//  - Surface:  flat `panelBg`; groups sit on `fieldBg` with a 0.5pt `rule` stroke. No blur, shadow or glass.
//  - Type:     OpenMono for headings, controls, and metadata. Plex Sans for messages and explanations.
//  - Layout:   16pt gutters, 44pt minimum touch targets, 8pt radius for controls, 10pt for groups.
//  - Color:    ink for primary text, accent only for the one primary action and selection, err for destructive.
//  - Buttons:  primary (accent tint), secondary (field fill + rule), ghost (text only), destructive.
//  - Chrome:   IOSHeader on screens, IOSSheetHeader on full-pane flows, IOSTabBar at the bottom.

enum IOSMetric {
    static let gutter: CGFloat = 16
    static let touch: CGFloat = 44
    static let sheetTouch = VaporTheme.sheetTouch
    static let controlRadius: CGFloat = 8
    static let groupRadius: CGFloat = 10
    static let headerHeight: CGFloat = 52

    // The bundled font paints a plus 0.6 em wide. The fallback image uses
    // its frame in points, so both sizes produce an 18 pt mark on a 44 pt button.
    static func iconSize(_ glyph: VaporGlyph) -> CGFloat {
        guard VaporFontRegistry.isRegularAvailable else { return 18 }
        switch glyph {
        case .mic: return 22
        case .chevronDown, .chevronRight: return 24
        case .play: return 26
        default: return 30
        }
    }
}

enum IOSType {
    static var title: Font { VaporFont.bold(IOSHomeStyle.title) }
    static var headline: Font { VaporFont.bold(IOSHomeStyle.reading) }
    static var body: Font { VaporFont.regular(IOSHomeStyle.label) }
    static var reading: Font { VaporFont.reading(IOSHomeStyle.reading) }
    static var code: Font { VaporFont.code(IOSHomeStyle.code) }
    static var caption: Font { VaporFont.reading(IOSHomeStyle.detail) }
    static var bodyBold: Font { VaporFont.bold(IOSHomeStyle.label) }
    static var meta: Font { VaporFont.regular(IOSHomeStyle.detail) }
    static var micro: Font { VaporFont.regular(11.5) }
}

extension View {
    /// Apply inside the label so the entire visible target receives the tap.
    func iosTouchTarget(minHeight: CGFloat = IOSMetric.touch, minWidth: CGFloat = IOSMetric.touch) -> some View {
        frame(minWidth: max(minWidth, IOSMetric.touch), minHeight: max(minHeight, IOSMetric.touch))
            .contentShape(Rectangle())
    }
}

// MARK: Buttons

enum IOSButtonVariant { case primary, secondary, ghost, destructive }

struct IOSButtonStyle: ButtonStyle {
    var variant: IOSButtonVariant = .secondary
    /// Compact rows keep the same touch area around the smaller button.
    var compact = false
    var fill = false
    var minimumTouch: CGFloat = IOSMetric.touch
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous)
        configuration.label
            .font(variant == .ghost ? IOSType.body : IOSType.bodyBold)
            .foregroundStyle(isEnabled ? foreground : VaporTheme.inactiveInk)
            .padding(.horizontal, variant == .ghost ? 8 : 14)
            .frame(minHeight: compact ? 36 : IOSMetric.touch)
            .frame(maxWidth: fill ? .infinity : nil)
            .background(shape.fill(isEnabled ? background(configuration.isPressed) : VaporTheme.calloutBg))
            .overlay(shape.strokeBorder(isEnabled ? stroke : VaporTheme.ruleSubtle, lineWidth: 0.75))
            .iosTouchTarget(minHeight: minimumTouch, minWidth: minimumTouch)
    }

    private var foreground: Color {
        switch variant {
        case .primary: VaporTheme.accent
        case .secondary, .ghost: VaporTheme.ink
        case .destructive: VaporTheme.err
        }
    }

    private func background(_ pressed: Bool) -> Color {
        switch variant {
        case .primary: VaporTheme.accent.opacity(pressed ? 0.28 : 0.14)
        case .secondary: pressed ? VaporTheme.pressFill : VaporTheme.fieldBg
        case .ghost: pressed ? VaporTheme.hoverFill : .clear
        case .destructive: VaporTheme.err.opacity(pressed ? 0.22 : 0.10)
        }
    }

    private var stroke: Color {
        switch variant {
        case .primary: VaporTheme.accent.opacity(0.40)
        case .secondary: VaporTheme.rule
        case .ghost: .clear
        case .destructive: VaporTheme.err.opacity(0.32)
        }
    }
}

extension ButtonStyle where Self == IOSButtonStyle {
    static func ios(_ variant: IOSButtonVariant = .secondary, compact: Bool = false, fill: Bool = false) -> IOSButtonStyle {
        IOSButtonStyle(variant: variant, compact: compact, fill: fill)
    }
}

/// A flat 44x44 icon target. No capsule, no glass: the glyph is the control.
/// spec[impl ui.button.icon]
struct IOSIconButton: View {
    let glyph: VaporGlyph
    let label: String
    var tint: Color = VaporTheme.ink
    let action: () -> Void

    @Environment(VaporOverlayCoordinator.self) private var tooltips: VaporOverlayCoordinator?
    @State private var tipID = UUID().uuidString
    @State private var held = false
    @State private var hovered = false

    var body: some View {
        let button = Button {
            held = false
            action()
        } label: {
            VaporGlyphIcon(glyph: glyph, size: IOSMetric.iconSize(glyph))
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .foregroundStyle(tint)
                .frame(width: IOSMetric.touch, height: IOSMetric.touch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        if let tooltips {
            button
                .highPriorityGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in held = true })
                .onHover { hovered = $0 }
                .vaporHoverCard(id: tipID, coordinator: tooltips, isPresented: held || hovered) {
                    Text(label)
                        .font(IOSType.meta)
                        .foregroundStyle(VaporTheme.ink)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(VaporTheme.rule))
                        .accessibilityIdentifier("vapor.icon.tooltip")
                }
                .task(id: held) {
                    guard held else { return }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    held = false
                }
        } else {
            button.accessibilityShowsLargeContentViewer {
                VStack {
                    VaporGlyphIcon(glyph: glyph, size: 36)
                    Text(label)
                }
            }
        }
    }
}

struct IOSBackButton: View {
    let action: () -> Void
    var body: some View {
        VaporActionLabel(.back).button(perform: action)
            .buttonStyle(.ios(.ghost))
    }
}

// MARK: Chrome

/// Screen header: leading content, left-aligned title, trailing actions, hairline below.
struct IOSHeader<Leading: View, Trailing: View>: View {
    let title: String
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    heading.fixedSize()
                    Spacer(minLength: 0)
                    trailing()
                }
                VStack(alignment: .leading, spacing: 2) {
                    heading
                    HStack(spacing: 4) {
                        Spacer(minLength: 0)
                        trailing()
                    }
                }
                .padding(.top, 6)
            }
            .padding(.leading, IOSMetric.gutter)
            .padding(.trailing, IOSMetric.gutter - 10)
            .frame(minHeight: IOSMetric.headerHeight)
            VaporHairline()
        }
        .background(VaporTheme.panelBg)
    }

    private var heading: some View {
        HStack(spacing: 8) {
            leading()
            Text(title)
                .font(IOSType.title)
                .foregroundStyle(VaporTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        }
    }
}

extension IOSHeader where Leading == EmptyView {
    init(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.init(title: title, leading: { EmptyView() }, trailing: trailing)
    }
}

extension IOSHeader where Leading == EmptyView, Trailing == EmptyView {
    init(_ title: String) { self.init(title: title, leading: { EmptyView() }, trailing: { EmptyView() }) }
}

/// Keep the title between the controls so long titles wrap without covering a button.
struct IOSSheetHeader<Action: View>: View {
    let title: String
    let cancelTitle: String
    let onCancel: () -> Void
    var minimumTouch: CGFloat = IOSMetric.touch
    @ViewBuilder var action: () -> Action

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    cancel
                    Spacer(minLength: 0)
                    heading
                    Spacer(minLength: 0)
                    action()
                }
                // Keep both actions above the editor when Larger Text leaves no
                // room for a title between them.
                VStack(spacing: 2) {
                    heading
                    HStack(spacing: 6) {
                        cancel
                        Spacer(minLength: 0)
                        action()
                    }
                }
                .padding(.top, 6)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: IOSMetric.headerHeight)
            VaporHairline()
        }
        .background(VaporTheme.panelBg)
    }

    private var heading: some View {
        Text(title)
            .font(IOSType.headline)
            .foregroundStyle(VaporTheme.ink)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var cancel: some View {
        if cancelTitle == "Back" {
            IOSBackButton(action: onCancel)
        } else {
            Button(cancelTitle, action: onCancel)
                .buttonStyle(IOSButtonStyle(variant: .ghost, minimumTouch: minimumTouch))
        }
    }
}

/// Flat search field in Vapor type. Replaces `.searchable`.
struct IOSSearchField: View {
    let prompt: String
    @Binding var text: String
    var focus: FocusState<Bool>.Binding
    var scope = "ios.sessions"
    let onFinish: () -> Void
    @State private var composing = false

    var body: some View {
        HStack(spacing: 0) {
            VaporGlyphIcon(glyph: .search, size: 13).foregroundStyle(VaporTheme.inkSubtle).accessibilityHidden(true)
                .padding(.trailing, 8)
            TextField("", text: $text, prompt: Text(prompt).foregroundStyle(VaporTheme.inkSubtle))
                .font(IOSType.body)
                .foregroundStyle(VaporTheme.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityLabel(prompt)
                .accessibilityAddTraits(.isSearchField)
                .focused(focus)
                .onSubmit(onFinish)
                .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidChangeNotification)) { event in
                    guard focus.wrappedValue, let field = event.object as? UITextField, field.isFirstResponder else { return }
                    composing = field.markedTextRange != nil
                }
                .onChange(of: focus.wrappedValue) { _, _ in composing = false }
                .onKeyPress(.escape, phases: .down) { key in
                    guard focus.wrappedValue, !composing, key.modifiers.isEmpty else { return .ignored }
                    onFinish()
                    return .handled
                }
                .accessibilityAction(.escape, onFinish)
                .iosTouchTarget()
                .onTapGesture { focus.wrappedValue = true }
                .accessibilityIdentifier(scope + ".search")
            if !text.isEmpty {
                IOSIconButton(glyph: .close, label: "Clear search", tint: VaporTheme.inkMuted) { text = "" }
                    .accessibilityIdentifier(scope + ".clear")
            }
            if focus.wrappedValue {
                IOSIconButton(glyph: .chevronDown, label: "Show results", action: onFinish)
                    .accessibilityHint("Hide the keyboard and keep the search.")
                    .accessibilityIdentifier(scope + ".results")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, text.isEmpty && !focus.wrappedValue ? 12 : 0)
        .frame(minHeight: IOSMetric.touch)
        .background {
            RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous)
                .fill(VaporTheme.fieldBg)
                .contentShape(RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous))
                .onTapGesture { focus.wrappedValue = true }
                .accessibilityHidden(true)
        }
        .overlay(RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous)
            .strokeBorder(focus.wrappedValue ? VaporTheme.focusRing : VaporTheme.rule, lineWidth: 0.75)
            .allowsHitTesting(false))
        .padding(.horizontal, IOSMetric.gutter)
        .padding(.vertical, 8)
    }
}

/// The sheet uses the same live actions for keys, VoiceOver, and taps.
/// A removed command cannot transfer Return to a different command.
struct IOSActionList: View {
    let items: [VaporMenuItem]
    let close: () -> Void
    @State private var selection: String?
    @FocusState private var focused: Bool

    @State private var scroll = VaporScrollController()

    var body: some View {
        VaporSmoothScrollView(controller: scroll) {
            VStack(spacing: 0) {
                ForEach(items) { item in
                    IOSActionRow(title: item.title, tint: item.isDestructive ? VaporTheme.err : VaporTheme.ink,
                                 minimumHeight: IOSMetric.sheetTouch, action: item.action)
                        .background {
                            if selection == item.id {
                                GeometryReader { bounds in
                                    VaporTheme.pressFill.preference(key: SelectedSessionFrameKey.self,
                                                                    value: bounds.frame(in: .named("iosActions")))
                                }
                            }
                        }
                        .accessibilityAddTraits(selection == item.id ? .isSelected : [])
                }
            }
            .coordinateSpace(name: "iosActions")
            .onPreferenceChange(SelectedSessionFrameKey.self) { frame in
                if !frame.isEmpty { scroll.reveal(top: frame.minY, bottom: frame.maxY) }
            }
        }
        .focusable()
        .focused($focused)
        .onAppear { focused = true }
        .onChange(of: items.map(\.id), initial: true) { _, ids in
            guard !ids.isEmpty else { close(); return }
            if let selection, !ids.contains(selection) { self.selection = nil }
        }
        .onKeyPress { key in
            guard focused, key.modifiers.intersection([.shift, .command, .control, .option]).isEmpty else { return .ignored }
            switch key.key {
            case .escape: close()
            case .upArrow, .downArrow:
                let next = SpatialNavigation.move(rows: items.map { [$0.id] }, current: selection,
                                                  direction: key.key == .upArrow ? .up : .down, preferredColumn: nil)
                selection = next?.id
            case .return:
                guard let item = items.first(where: { $0.id == selection }) else { return .ignored }
                item.action()
            default: return .ignored
            }
            return .handled
        }
        .accessibilityAction(.escape, close)
    }
}

// MARK: Grouped content

/// A titled group of rows on `fieldBg`. Rows are 44pt minimum; callers insert `IOSRowDivider` between them.
struct IOSGroup<Content: View>: View {
    var title: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title.uppercased())
                    .font(IOSType.micro)
                    .tracking(1.2)
                    .foregroundStyle(VaporTheme.inkSubtle)
                    .padding(.horizontal, 4)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: 0, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: IOSMetric.groupRadius, style: .continuous).fill(VaporTheme.fieldBg))
                .overlay(RoundedRectangle(cornerRadius: IOSMetric.groupRadius, style: .continuous)
                    .strokeBorder(VaporTheme.rule, lineWidth: 0.5))
        }
    }
}

struct IOSRowDivider: View {
    var body: some View { VaporHairline(subtle: true).padding(.leading, 14) }
}

/// A label/value row for groups. `value` is trailing; `tint` colors it for status.
struct IOSValueRow: View {
    let label: String
    let value: String
    var tint: Color = VaporTheme.ink

    var body: some View {
        HStack(spacing: 12) {
            Text(label).font(IOSType.body).foregroundStyle(VaporTheme.inkMuted)
            Spacer(minLength: 8)
            Text(value).font(IOSType.body).foregroundStyle(tint).lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: IOSMetric.touch)
    }
}

/// A tappable row for groups with a trailing chevron.
struct IOSActionRow: View {
    let title: String
    var tint: Color = VaporTheme.ink
    var detail: String?
    var chevron = false
    var minimumHeight: CGFloat = IOSMetric.touch
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).font(IOSType.bodyBold).foregroundStyle(tint)
                Spacer(minLength: 8)
                if let detail { Text(detail).font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted) }
                if chevron {
                    VaporGlyphIcon(glyph: .chevronRight, size: 12)
                        .foregroundStyle(VaporTheme.inkSubtle)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .iosTouchTarget(minHeight: minimumHeight)
        }
        .buttonStyle(.plain)
    }
}

/// Sessions, Logins, and Computers share setup and recovery. Actions specific
/// to the list stay with its owner so a refresh never changes the selected computer.
struct IOSListPlaceholder: View {
    let store: IOSPoolStore
    let state: CompanionListPlaceholder
    var startSession: (() -> Void)?
    var openArchive: (() -> Void)?

    var body: some View {
        VaporSmoothScrollView {
            content.padding(IOSMetric.gutter)
        }
        .refreshable {
            if state == .accessRequired { await store.recheckAccess() }
            else { store.refreshAll() }
        }
    }

    @ViewBuilder private var content: some View {
        switch state {
        case .accessRequired:
            IOSAccessRecovery(store: store)
        case .ambiguousMacs:
            VaporStatusCard(title: "Computer list unavailable", message: "Vapor couldn’t identify each computer. Refresh the list to try again.") {
                VaporActionLabel(.refresh, target: "computers").button { store.refreshAll() }.buttonStyle(.ios(.secondary))
            }
        case .syncing:
            VaporStatusCard(title: "Connecting to your computers", message: "Waiting for the latest list from Cloud Relay.")
        case .disconnected:
            VaporStatusCard(title: "Connection lost", message: "Check your network and try again.") {
                VaporActionLabel(.reconnect).button { store.reconnect() }.buttonStyle(.ios(.primary))
            }
        case .unpaired:
            VStack(spacing: 12) {
                VaporStatusCard(title: CompanionStorePolicy.noMacsTitle, message: CompanionStorePolicy.noMacsMessage)
                    .accessibilityIdentifier("ios.sessions.noMacs")
                IOSDesktopHelp()
            }
        case .offline(let canSwitch):
            VStack(spacing: 12) {
                VaporStatusCard(
                    title: canSwitch ? "Selected computer unavailable" : "No computers online",
                    message: canSwitch ? "Choose an online computer to continue." : CompanionStorePolicy.offlineMessage
                ) {
                    if canSwitch && store.state.hosts.count == 1 {
                        Button("Show all computers") { store.selectHost(nil) }.buttonStyle(.ios(.primary))
                    } else if !canSwitch {
                        VaporActionLabel(.refresh).button { store.refreshAll() }.buttonStyle(.ios(.secondary))
                    }
                }
                .accessibilityIdentifier("ios.macs.offline")
                if !canSwitch { IOSDesktopHelp() }
            }
        case .archived:
            VaporStatusCard(title: "No open sessions", message: "Archived sessions stay available to read or restore.") {
                if let openArchive { Button("Archived sessions", action: openArchive).buttonStyle(.ios(.secondary)) }
            }
        case .emptySessions:
            VaporStatusCard(title: "No sessions yet", message: "Send a prompt to your computer. Open the session here to follow its progress.") {
                if let startSession { Button("New session", action: startSession).buttonStyle(.ios(.primary)) }
            }
        case .emptyPool:
            VaporStatusCard(title: "No logins yet", message: "Add a login on your computer to see how much usage you have left.")
        }
    }
}

// MARK: Tab bar

/// Bottom tabs: icon over label, 50pt tall, active tab in ink with an accent rule on top.
struct IOSTabBar: View {
    private static let destinations: [VaporSurfaceTab] = [.sessions, .pool, .forum, .settings]
    let selected: VaporSurfaceTab
    let sessions: Int
    let needsYou: Int
    let select: (VaporSurfaceTab) -> Void
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var landscape: Bool { verticalSizeClass == .compact }
    private var tabLayout: AnyLayout {
        landscape ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 2))
    }

    var body: some View {
        VStack(spacing: 0) {
            VaporHairline()
            HStack(spacing: 0) {
                ForEach(Self.destinations, id: \.self) { tab in tabButton(tab) }
            }
            .frame(height: landscape ? IOSMetric.touch : 50)
        }
        .background(VaporTheme.footerBg.ignoresSafeArea(edges: .bottom))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isTabBar)
        .accessibilityIdentifier("vapor.compact.modeBar")
    }

    private func tabButton(_ tab: VaporSurfaceTab) -> some View {
        let isSelected = selected == tab
        let badge = tab.badge(sessions: sessions, needsYou: needsYou)
        return Button {
            select(tab)
            VaporHaptics.selectionChanged(from: selected, to: tab)
        } label: {
            tabLayout {
                // Keep the icon and label centered as the count gains digits.
                VaporGlyphIcon(glyph: tab.glyph, size: VaporFontRegistry.isRegularAvailable ? 26 : 20)
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)
                    .overlay(alignment: .topTrailing) {
                        if let text = badge.text {
                            Text(text)
                                .font(VaporFont.bold(9.5))
                                .monospacedDigit()
                                .foregroundStyle(badge.attention ? VaporTheme.panelBg : VaporTheme.ink)
                                .padding(.horizontal, 4)
                                .frame(minWidth: 15, minHeight: 15)
                                .background(Capsule().fill(badge.attention ? VaporTheme.warn : VaporTheme.tabActiveBg))
                                .offset(x: 12)
                        }
                    }
                Text(tab.title).font(VaporFont.regular(11)).lineLimit(1)
            }
            // Bound only the persistent tab strip. A long press magnifies
            // its label while the rest of the screen follows Dynamic Type.
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .foregroundStyle(isSelected ? VaporTheme.ink : VaporTheme.inkMuted)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                Rectangle().fill(isSelected ? VaporTheme.accent : .clear).frame(height: 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityShowsLargeContentViewer {
            VStack {
                VaporGlyphIcon(glyph: tab.glyph, size: 36)
                Text(tab.title)
                if badge.text != nil { Text(badge.description) }
            }
        }
        .accessibilityLabel(tab.title)
        .accessibilityValue(badge.description)
        .accessibilityIdentifier("vapor.compact.tab.\(tab.rawValue)")
    }
}
