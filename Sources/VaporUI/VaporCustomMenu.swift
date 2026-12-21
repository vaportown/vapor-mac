// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import CoreText
import Observation
import SwiftUI
import VaporMacCore

// MARK: - Custom Rex-Native Floating Menu System (Cross-Platform macOS + iOS, Zero Stock Chrome)

public struct VaporMenuItem: Identifiable {
    public let id: String
    public let title: String
    public var subtitle: String?
    /// Muted context shown at the trailing edge (a path, a count); it gives way to the title.
    public var detail: String?
    /// Keep a key chord intact so it has the same keycaps as its command.
    public var shortcut: KeyChord?
    public var providerIcon: ProviderKind?
    public var dotColor: Color?
    public var glyph: VaporGlyph?
    public var isSelected: Bool
    /// A menu can mix options with commands. Only options declare selection state.
    fileprivate let isOption: Bool
    public var isDestructive: Bool
    public var isDividerBefore: Bool
    public var accessibilityId: String?
    public let action: @MainActor () -> Void

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        detail: String? = nil,
        shortcut: KeyChord? = nil,
        providerIcon: ProviderKind? = nil,
        dotColor: Color? = nil,
        glyph: VaporGlyph? = nil,
        isSelected: Bool? = nil,
        isDestructive: Bool = false,
        isDividerBefore: Bool = false,
        accessibilityId: String? = nil,
        action: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.detail = detail
        self.shortcut = shortcut
        self.providerIcon = providerIcon
        self.dotColor = dotColor
        self.glyph = glyph
        self.isSelected = isSelected ?? false
        self.isOption = isSelected != nil
        self.isDestructive = isDestructive
        self.isDividerBefore = isDividerBefore
        self.accessibilityId = accessibilityId
        self.action = action
    }
}

public struct VaporMenuPresentation {
    package let instance = UUID()
    public let id: String
    public let anchorRect: CGRect
    public let minWidth: CGFloat
    public let maxWidth: CGFloat
    public let alignment: HorizontalAlignment
    public let items: [VaporMenuItem]
    public var search: VaporMenuSearch?

    public init(
        id: String,
        anchorRect: CGRect,
        minWidth: CGFloat,
        maxWidth: CGFloat,
        alignment: HorizontalAlignment,
        items: [VaporMenuItem],
        search: VaporMenuSearch? = nil
    ) {
        self.id = id
        self.anchorRect = anchorRect
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.alignment = alignment
        self.items = items
        self.search = search
    }
}

public struct VaporMenuSearch {
    public let placeholder: String
    public let emptyText: String
    public let items: @MainActor (String) -> [VaporMenuItem]

    public init(
        placeholder: String,
        emptyText: String,
        items: @escaping @MainActor (String) -> [VaporMenuItem]
    ) {
        self.placeholder = placeholder
        self.emptyText = emptyText
        self.items = items
    }
}

/// A hover card or tooltip drawn on the root overlay layer, above every pane and scroll
/// view, so nothing can clip or cover it.
public struct VaporHoverCardPresentation {
    public let id: String
    /// The hovered view's frame in the `vaporPanel` coordinate space.
    public let anchorRect: CGRect
    public let prefersAbove: Bool
    public let interactive: Bool
    public let content: AnyView
    #if os(macOS)
    fileprivate var keyDown: (@MainActor (NSEvent) -> Bool)?
    #endif
}

/// Root-level coordinator for custom floating selectors, action menus and hover cards on
/// macOS and iOS. Everything that floats goes through here: a floating view drawn inside
/// its own pane is clipped by scroll views and covered by later siblings.
@MainActor
@Observable
public final class VaporOverlayCoordinator {
    public var activeMenu: VaporMenuPresentation?
    public var modelPickerAnchor: CGRect = .zero
    public private(set) var modelPicker: VaporSessionModelPicker?
    public private(set) var hoverCard: VaporHoverCardPresentation?
    /// The overlay host's own view, so hover anchors can be measured against it directly.
    @ObservationIgnored public let hostHandle = VaporViewHandle()
    /// Commands run after dismissal. A retained row must not treat Escape or
    /// a newer presentation of the same menu as an invocation.
    @ObservationIgnored package private(set) var invokingMenu: UUID?
    public var keyboardContextMenuID: String?
    public var highlightedIndex: Int?
    public var query: String = "" {
        didSet {
            guard query != oldValue, let menu = activeMenu, let search = menu.search else { return }
            visibleItems = search.items(query)
            highlightedIndex = visibleItems.isEmpty ? nil : 0
        }
    }
    public private(set) var visibleItems: [VaporMenuItem] = []

    public var isMenuOpen: Bool { activeMenu != nil || modelPicker != nil || hoverCard?.interactive == true }

    public func showModelPicker(preference: Binding<SessionModelPreference>, sourceFrame: CGRect? = nil,
                                openLocal: (@MainActor () -> Void)? = nil,
                                checkSupport: @escaping @MainActor () async -> Bool?) {
        dismiss()
        modelPicker = VaporSessionModelPicker(preference: preference, sourceFrame: sourceFrame, openLocal: openLocal, checkSupport: checkSupport)
    }

    @ObservationIgnored public var onSearchMenuDismiss: (() -> Void)?
    public private(set) var keyboardMoves = 0
    @ObservationIgnored var restoreTrigger: (@MainActor () -> Void)?
    @ObservationIgnored private var focusedSelector: UUID?

    func selectorFocus(_ id: UUID, active: Bool) {
        if active { focusedSelector = id }
        else if focusedSelector == id { focusedSelector = nil }
    }

    public init() {}

    public func isOpen(id: String) -> Bool {
        activeMenu?.id == id
    }

    public func toggle(
        id: String,
        anchorRect: CGRect,
        minWidth: CGFloat = 156,
        maxWidth: CGFloat = 280,
        alignment: HorizontalAlignment = .leading,
        items: [VaporMenuItem],
        search: VaporMenuSearch? = nil
    ) {
        if activeMenu?.id == id {
            dismiss()
            return
        }
        open(
            id: id,
            anchorRect: anchorRect,
            minWidth: minWidth,
            maxWidth: maxWidth,
            alignment: alignment,
            items: items,
            search: search
        )
    }

    public func open(
        id: String,
        anchorRect: CGRect,
        minWidth: CGFloat = 156,
        maxWidth: CGFloat = 280,
        alignment: HorizontalAlignment = .leading,
        items: [VaporMenuItem],
        search: VaporMenuSearch? = nil
    ) {
        guard !items.isEmpty || search != nil else {
            dismiss()
            return
        }
        restoreTrigger = nil
        activeMenu = nil
        query = ""
        modelPicker = nil
        hoverCard = nil
        visibleItems = items
        activeMenu = VaporMenuPresentation(
            id: id,
            anchorRect: anchorRect,
            minWidth: minWidth,
            maxWidth: maxWidth,
            alignment: alignment,
            items: items,
            search: search
        )
        highlightedIndex = items.firstIndex(where: \.isSelected) ?? (items.isEmpty ? nil : 0)
    }

    public func showHoverCard(id: String, anchorRect: CGRect, prefersAbove: Bool, interactive: Bool = false, content: AnyView) {
        guard !isMenuOpen else { return }
        hoverCard = VaporHoverCardPresentation(
            id: id, anchorRect: anchorRect, prefersAbove: prefersAbove, interactive: interactive, content: content
        )
    }

    /// Hides the card only if it is still this one: the pointer may already be on the next.
    public func hideHoverCard(id: String) {
        if hoverCard?.id == id {
            hoverCard = nil
        }
    }

    public func dismiss() {
        let hadSearch = activeMenu?.search != nil
        hoverCard = nil
        activeMenu = nil
        modelPicker = nil
        highlightedIndex = nil
        visibleItems = []
        query = ""
        let restore = restoreTrigger
        restoreTrigger = nil
        if let restore { restore() }
        else if hadSearch { onSearchMenuDismiss?() }
    }

    public func moveHighlight(delta: Int) {
        guard activeMenu != nil, !visibleItems.isEmpty else { return }
        let count = visibleItems.count
        let current = highlightedIndex ?? (delta > 0 ? -1 : 0)
        let next = (current + delta + count) % count
        highlightedIndex = next
        keyboardMoves &+= 1
    }

    @discardableResult
    public func commitHighlighted() -> Bool {
        guard activeMenu != nil,
              let idx = highlightedIndex,
              visibleItems.indices.contains(idx) else {
            return activeMenu?.search != nil
        }
        invoke(visibleItems[idx])
        return true
    }

    fileprivate func invoke(_ item: VaporMenuItem) {
        guard let instance = activeMenu?.instance else { return }
        dismiss()
        let previous = invokingMenu
        invokingMenu = instance
        defer { invokingMenu = previous }
        item.action()
    }

    #if os(macOS)
    /// The keyboard handler belongs to this presentation and retires with
    /// it. A pinned card need not move the window's native text responder.
    package func showInteractiveCard(id: String, anchorRect: CGRect, content: AnyView,
                                     keyDown: @escaping @MainActor (NSEvent) -> Bool) {
        guard !isMenuOpen else { return }
        hoverCard = VaporHoverCardPresentation(id: id, anchorRect: anchorRect, prefersAbove: false,
                                               interactive: true, content: content, keyDown: keyDown)
    }

    /// Called by window monitors after menu handling and before any background shortcut.
    public func routesToControl(_ event: NSEvent) -> Bool {
        if isMenuOpen { return true }
        guard focusedSelector != nil,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        return [36, 76, 49, 115, 119, 123, 124, 125, 126].contains(event.keyCode)
    }

    public func handleKeyDown(_ event: NSEvent) -> Bool {
        guard isMenuOpen, (event.window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        if hoverCard?.keyDown?(event) == true { return true }
        let flags = event.modifierFlags
        var modifiers: EventModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if modelPicker != nil, modifiers == .command, event.charactersIgnoringModifiers == "." {
            return handleHardwareKey(".", modifiers: modifiers)
        }
        let key: KeyEquivalent
        switch event.keyCode {
        case 53: key = .escape
        case 125: key = .downArrow
        case 126: key = .upArrow
        case 123: key = .leftArrow
        case 124: key = .rightArrow
        case 115: key = .home
        case 119: key = .end
        case 49: key = .space
        case 36, 76: key = .return
        default: return false
        }
        return handleHardwareKey(key, modifiers: modifiers)
    }
    #endif

    /// The menu owns plain navigation. The search field owns editing and spaces.
    /// A modified Return must never submit a draft beneath an open menu.
    public func handleHardwareKey(_ key: KeyEquivalent, modifiers: EventModifiers = []) -> Bool {
        let modifiers = modifiers.selectionModifiers
        if key == .escape, isMenuOpen { dismiss(); return true }
        guard modelPicker != nil || activeMenu != nil else { return false }
        if let picker = modelPicker, modifiers == .command, key == "." {
            if !picker.highlightsLocal { picker.toggleUltra() }
            return true
        }
        guard modifiers.isEmpty else { return key == .return }
        if let picker = modelPicker {
            switch key {
            case .downArrow: picker.move(1)
            case .upArrow: picker.move(-1)
            case .home, .end: picker.moveToEdge(last: key == .end)
            case .rightArrow: if !picker.highlightsLocal { picker.enter(picker.highlighted) }
            case .leftArrow: _ = picker.back()
            case .return, .space: if picker.commitHighlight() { dismiss() }
            default: return false
            }
            return true
        }
        switch key {
        case .downArrow: moveHighlight(delta: 1)
        case .upArrow: moveHighlight(delta: -1)
        case .home, .end:
            guard activeMenu?.search == nil else { return false }
            highlightedIndex = key == .home ? visibleItems.indices.first : visibleItems.indices.last
            keyboardMoves &+= 1
        case .leftArrow, .rightArrow:
            return activeMenu?.search == nil
        case .return, .space:
            if key == .space, activeMenu?.search != nil { return false }
            _ = commitHighlighted()
        default: return false
        }
        return true
    }
}

#if os(iOS)
// MARK: - Coordinate-Space Frame Capture

private struct VaporFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

#endif

/// Nested pages use the window's keyboard route. Standalone pages own their overlay.
@MainActor
struct VaporPageMenu: DynamicProperty {
    let id: String
    @Environment(VaporOverlayCoordinator.self) private var window: VaporOverlayCoordinator?
    @State private var local = VaporOverlayCoordinator()

    init(_ id: String) { self.id = id }

    var coordinator: VaporOverlayCoordinator { window ?? local }

    @ViewBuilder var overlay: some View {
        if window == nil { VaporMenuOverlayHost(coordinator: local) }
    }

    func dismiss() {
        if coordinator.isOpen(id: id) { coordinator.dismiss() }
    }
}

/// Custom matte selector/menu trigger button shared by macOS and iOS.
public struct VaporMenuTrigger<Label: View>: View {
    public let id: String
    public let coordinator: VaporOverlayCoordinator
    public var minWidth: CGFloat
    public var maxWidth: CGFloat
    public var alignment: HorizontalAlignment
    public var accessibilityId: String?
    public var search: VaporMenuSearch?
    public let items: () -> [VaporMenuItem]
    @ViewBuilder public let label: (_ isOpen: Bool, _ isHovered: Bool) -> Label

    @State private var trigger = VaporViewHandle()
    @State private var isHovered = false

    public init(
        id: String,
        coordinator: VaporOverlayCoordinator,
        minWidth: CGFloat = 156,
        maxWidth: CGFloat = 280,
        alignment: HorizontalAlignment = .leading,
        accessibilityId: String? = nil,
        search: VaporMenuSearch? = nil,
        items: @escaping () -> [VaporMenuItem],
        @ViewBuilder label: @escaping (_ isOpen: Bool, _ isHovered: Bool) -> Label
    ) {
        self.id = id
        self.coordinator = coordinator
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.alignment = alignment
        self.accessibilityId = accessibilityId
        self.search = search
        self.items = items
        self.label = label
    }

    private var isOpen: Bool {
        coordinator.isOpen(id: id)
    }

    private func toggle() {
        guard let anchorRect = trigger.bounds(in: coordinator.hostHandle) else { return }
        coordinator.toggle(
            id: id,
            anchorRect: anchorRect,
            minWidth: minWidth,
            maxWidth: maxWidth,
            alignment: alignment,
            items: items(),
            search: search
        )
    }

    public var body: some View {
        Button(action: toggle) {
            label(isOpen, isHovered)
                .background(VaporViewHandleReader(handle: trigger))
        }
        .buttonStyle(.plain)
        .vaporMenuKeys(coordinator, open: toggle)
        .onHover { hovering in
            isHovered = hovering
        }
        .modifier(VaporOptionalAccessibilityId(id: accessibilityId))
    }
}

private struct VaporOptionalAccessibilityId: ViewModifier {
    let id: String?

    func body(content: Content) -> some View {
        if let id {
            content.accessibilityIdentifier(id)
        } else {
            content
        }
    }
}

// MARK: - Secondary-Click (macOS) & Long-Press (iOS) Custom Context Menu

#if os(macOS)
private struct VaporRightClickCatcher: NSViewRepresentable {
    let host: VaporViewHandle
    let keyboardRequested: Bool
    let open: @MainActor (CGRect, Bool) -> Void

    func makeNSView(context: Context) -> RightClickCatcherView {
        RightClickCatcherView()
    }

    func updateNSView(_ nsView: RightClickCatcherView, context: Context) {
        nsView.host = host
        nsView.open = open
        if keyboardRequested {
            DispatchQueue.main.async { [weak nsView] in nsView?.present() }
        }
    }

    final class RightClickCatcherView: NSView {
        weak var host: VaporViewHandle?
        var open: (@MainActor (CGRect, Bool) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else {
                return nil
            }
            return super.hitTest(point)
        }

        override func rightMouseDown(with event: NSEvent) {
            guard event.window === window else { return }
            present(at: event.locationInWindow)
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) { rightMouseDown(with: event) }
            else { super.mouseDown(with: event) }
        }

        // A scroll document has its own SwiftUI host. Resolve the anchor against
        // the overlay at the moment of the request, without tracking every row
        // through the window's coordinate space on every scroll frame.
        func present(at point: CGPoint? = nil) {
            guard let host = host?.view, window != nil, host.window === window else { return }
            let rect: CGRect
            if let point {
                rect = CGRect(origin: host.convert(point, from: nil), size: .zero)
            } else {
                rect = convert(bounds, to: host)
                guard !rect.isEmpty else { return }
            }
            let y = host.isFlipped ? rect.minY - host.bounds.minY : host.bounds.maxY - rect.maxY
            let size = point == nil ? rect.size : CGSize(width: 1, height: 1)
            open?(CGRect(origin: CGPoint(x: rect.minX - host.bounds.minX, y: y), size: size), point == nil)
        }
    }
}
#endif

public extension View {
    /// Attaches a custom Rex-native context menu using `VaporOverlayCoordinator` (zero stock `.contextMenu`).
    func vaporContextMenu(
        id: String,
        coordinator: VaporOverlayCoordinator,
        minWidth: CGFloat = 156,
        touchActions: (() -> Void)? = nil,
        items: @escaping () -> [VaporMenuItem]
    ) -> some View {
        modifier(VaporContextMenuModifier(id: id, coordinator: coordinator, minWidth: minWidth, touchActions: touchActions, items: items))
    }
}

private struct VaporContextMenuModifier: ViewModifier {
    let id: String
    let coordinator: VaporOverlayCoordinator
    let minWidth: CGFloat
    let touchActions: (() -> Void)?
    let items: () -> [VaporMenuItem]

    #if os(macOS)
    func body(content: Content) -> some View {
        content.overlay(
            VaporRightClickCatcher(host: coordinator.hostHandle, keyboardRequested: coordinator.keyboardContextMenuID == id) { anchor, keyboard in
                if keyboard {
                    guard coordinator.keyboardContextMenuID == id else { return }
                    coordinator.keyboardContextMenuID = nil
                }
                coordinator.open(id: id, anchorRect: anchor, minWidth: minWidth, maxWidth: keyboard ? 280 : 220,
                                 alignment: .leading, items: items())
            }
        )
    }
    #else
    @State private var rowRect: CGRect = .zero
    @State private var row = VaporViewHandle()

    func body(content: Content) -> some View {
        let base = content
            .background {
                if touchActions == nil { VaporViewHandleReader(handle: row) }
            }
            .background(
                GeometryReader { geo in
                    Color.clear
                        .preference(
                            key: VaporFramePreferenceKey.self,
                            value: geo.frame(in: .named("vaporPanel"))
                        )
                }
            )
            .onPreferenceChange(VaporFramePreferenceKey.self) { rect in
                if rect != .zero && rect != rowRect {
                    rowRect = rect
                }
            }
            .onChange(of: coordinator.keyboardContextMenuID == id ? rowRect : .zero, initial: true) { _, anchor in
                guard !anchor.isEmpty else { return }
                coordinator.keyboardContextMenuID = nil
                if let touchActions { touchActions(); return }
                coordinator.open(id: id, anchorRect: row.bounds(in: coordinator.hostHandle) ?? anchor, minWidth: minWidth, items: items())
            }

        if let touchActions {
            base.simultaneousGesture(LongPressGesture(minimumDuration: 0.42).onEnded { _ in
                touchActions()
                VaporHaptics.actionsRevealed()
            }).simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { drag in
                if SessionRowGesture.opensActions(startX: drag.startLocation.x,
                                                  horizontal: drag.translation.width,
                                                  vertical: drag.translation.height) {
                    touchActions()
                }
            })
        } else {
            base.simultaneousGesture(LongPressGesture(minimumDuration: 0.42).onEnded { _ in
                coordinator.open(id: id, anchorRect: row.bounds(in: coordinator.hostHandle) ?? rowRect, minWidth: minWidth, maxWidth: 240,
                                 alignment: .leading, items: items())
                if coordinator.isOpen(id: id) { VaporHaptics.actionsRevealed() }
            })
        }
    }
    #endif
}

// MARK: - CoreText Cross-Platform Typographic Width Measurement

private enum VaporMenuTypography {
    static func measureWidth(_ text: String, size: CGFloat) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let ctFont: CTFont
        if let name = VaporAppearanceModel.shared.typography.ui.registeredPostScriptName {
            ctFont = CTFontCreateWithName(name as CFString, size, nil)
        } else if VaporFontRegistry.isRegularAvailable {
            ctFont = CTFontCreateWithName(VaporFontRegistry.regularPostScriptName as CFString, size, nil)
        } else {
            ctFont = CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil)
                ?? CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
        }
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): ctFont,
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        return CGFloat(ceil(max(0, width)))
    }
}

// MARK: - Hover Cards

/// A weak reference to the platform view behind a SwiftUI view.
public final class VaporViewHandle {
    #if os(macOS)
    public weak var view: NSView?
    #else
    public weak var view: UIView?
    #endif
    public init() {}

    /// Document and overlay can have different SwiftUI roots. Read their native
    /// coordinates on activation, including a scroll since the last layout.
    @MainActor package func bounds(in overlay: VaporViewHandle) -> CGRect? {
        guard let view, let host = overlay.view, view.window != nil, view.window === host.window,
              !view.bounds.isEmpty else { return nil }
        let rect = view.convert(view.bounds, to: host)
        #if os(macOS)
        let y = host.isFlipped ? rect.minY - host.bounds.minY : host.bounds.maxY - rect.maxY
        #else
        let y = rect.minY - host.bounds.minY
        #endif
        return CGRect(x: rect.minX - host.bounds.minX, y: y, width: rect.width, height: rect.height)
    }
}

#if os(macOS)
struct VaporViewHandleReader: NSViewRepresentable {
    let handle: VaporViewHandle
    func makeNSView(context: Context) -> NSView {
        let view = PassthroughView()
        handle.view = view
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { handle.view = nsView }

    private final class PassthroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#else
struct VaporViewHandleReader: UIViewRepresentable {
    let handle: VaporViewHandle
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        handle.view = view
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) { handle.view = uiView }
}
#endif

extension View {
    package func vaporMenuAnchor(_ handle: VaporViewHandle) -> some View {
        background(VaporViewHandleReader(handle: handle))
    }
}

private struct VaporHoverAnchorKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

public extension View {
    /// Shows `card` next to this view while `isPresented`, on the coordinator's root overlay
    /// layer. Use this for every tooltip-like card instead of an `.overlay`, which a scroll
    /// view clips and a later sibling covers.
    func vaporHoverCard<Card: View>(
        id: String,
        coordinator: VaporOverlayCoordinator,
        isPresented: Bool,
        prefersAbove: Bool = false,
        @ViewBuilder card: @escaping () -> Card
    ) -> some View {
        modifier(VaporHoverCardModifier(
            id: id, coordinator: coordinator, isPresented: isPresented,
            prefersAbove: prefersAbove, card: card
        ))
    }
}

private struct VaporHoverCardModifier<Card: View>: ViewModifier {
    let id: String
    let coordinator: VaporOverlayCoordinator
    let isPresented: Bool
    let prefersAbove: Bool
    let card: () -> Card

    @State private var handle = VaporViewHandle()

    func body(content: Content) -> some View {
        content
            .background {
                if isPresented {
                    GeometryReader { geo in
                        Color.clear.preference(key: VaporHoverAnchorKey.self, value: geo.frame(in: .named("vaporPanel")))
                    }
                    .background(VaporViewHandleReader(handle: handle))
                    .onPreferenceChange(VaporHoverAnchorKey.self) { rect in
                        guard isPresented, !rect.isEmpty else { return }
                        let anchor = handle.bounds(in: coordinator.hostHandle) ?? rect
                        coordinator.showHoverCard(id: id, anchorRect: anchor, prefersAbove: prefersAbove, content: AnyView(card()))
                    }
                }
            }
            .onChange(of: isPresented) { _, shown in
                if !shown { coordinator.hideHoverCard(id: id) }
            }
            .onDisappear { coordinator.hideHoverCard(id: id) }
    }
}

/// Places one card beside its anchor: on the preferred side when it fits, otherwise the
/// other, and always inside the container.
private struct VaporAnchoredCardLayout: Layout {
    let anchor: CGRect
    let prefersAbove: Bool
    var gap: CGFloat = 4
    var inset: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let card = subviews.first else { return }
        let size = card.sizeThatFits(.unspecified)
        let fitsAbove = anchor.minY - inset >= size.height + gap
        let fitsBelow = bounds.height - anchor.maxY - inset >= size.height + gap
        let above = prefersAbove ? (fitsAbove || !fitsBelow) : (!fitsBelow && fitsAbove)
        let rawY = above ? anchor.minY - gap - size.height : anchor.maxY + gap
        let y = min(max(inset, rawY), max(inset, bounds.height - size.height - inset))
        let rawX = anchor.midX - size.width / 2
        let x = min(max(inset, rawX), max(inset, bounds.width - size.width - inset))
        card.place(
            at: CGPoint(x: bounds.minX + x, y: bounds.minY + y),
            anchor: .topLeading,
            proposal: ProposedViewSize(size)
        )
    }
}

// MARK: - Root Floating Overlay Host

public struct VaporMenuOverlayHost: View {
    #if os(iOS)
    @FocusState private var modelKeyboardFocus: Bool
    @FocusState private var menuKeyboardFocus: Bool
    #endif
    public let coordinator: VaporOverlayCoordinator

    #if os(iOS)
    fileprivate static let rowHeight: CGFloat = 44
    fileprivate static let searchHeight: CGFloat = 45
    fileprivate static let titleSize: CGFloat = 16
    #else
    fileprivate static let rowHeight: CGFloat = 28
    fileprivate static let searchHeight: CGFloat = 33
    fileprivate static let titleSize: CGFloat = 12
    #endif
    fileprivate static let verticalPadding: CGFloat = 4
    fileprivate static let dividerHeight: CGFloat = 0.5 + 2 * verticalPadding
    private static let maxMenuHeight: CGFloat = 236
    private static let maxSearchMenuHeight: CGFloat = 320
    fileprivate static let emptyRowHeight: CGFloat = 30
    private static let edgeInset: CGFloat = 8
    private static let anchorGap: CGFloat = 4

    public init(coordinator: VaporOverlayCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            menuLayer
            if let picker = coordinator.modelPicker {
                #if os(macOS)
                Color.clear.contentShape(Rectangle()).onTapGesture { coordinator.dismiss() }
                VaporAnchoredCardLayout(anchor: picker.sourceFrame ?? coordinator.modelPickerAnchor, prefersAbove: false) {
                    VaporSessionModelPanel(picker: picker, dismiss: coordinator.dismiss).frame(width: 240)
                }
                #else
                ZStack(alignment: .bottom) {
                    Color.black.opacity(0.24).contentShape(Rectangle()).onTapGesture { coordinator.dismiss() }
                    VaporSessionModelPanel(picker: picker, dismiss: coordinator.dismiss)
                        .frame(maxWidth: 350).padding(8)
                }
                .focusable()
                .focused($modelKeyboardFocus)
                .onAppear { modelKeyboardFocus = true }
                .onKeyPress { press in
                    coordinator.handleHardwareKey(press.key, modifiers: press.modifiers) ? .handled : .ignored
                }
                #endif
            }
            // Above everything, and never while a menu is open: the menu is what the person
            // is looking at then.
            if let card = coordinator.hoverCard, coordinator.activeMenu == nil, coordinator.modelPicker == nil {
                if card.interactive {
                    Color.clear.contentShape(Rectangle()).onTapGesture { coordinator.dismiss() }
                }
                VaporAnchoredCardLayout(anchor: card.anchorRect, prefersAbove: card.prefersAbove) {
                    card.content
                }
                .allowsHitTesting(card.interactive)
                .transition(.opacity)
            }
        }
        .background(VaporViewHandleReader(handle: coordinator.hostHandle))
        .animation(.easeOut(duration: 0.08), value: coordinator.hoverCard?.id)
    }

    private var menuLayer: some View {
        GeometryReader { container in
            if let menu = coordinator.activeMenu {
                ZStack(alignment: .topLeading) {
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            coordinator.dismiss()
                        }

                    let layout = computeLayout(for: menu, in: container.size)

                    VaporFloatingMenuSurface(
                        menu: menu,
                        coordinator: coordinator,
                        width: layout.width,
                        maxHeight: layout.height,
                        needsScroll: layout.needsScroll
                    )
                    .offset(x: layout.origin.x, y: layout.origin.y)
                    .transition(
                        .asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.97, anchor: layout.scaleAnchor)),
                            removal: .opacity
                        )
                    )
                }
                .frame(width: container.size.width, height: container.size.height, alignment: .topLeading)
                #if os(iOS)
                .focusable()
                .focused($menuKeyboardFocus)
                .onAppear {
                    if menu.search == nil { menuKeyboardFocus = true }
                }
                .onKeyPress { press in
                    coordinator.handleHardwareKey(press.key, modifiers: press.modifiers) ? .handled : .ignored
                }
                #endif
            }
        }
        .animation(.easeOut(duration: 0.10), value: coordinator.activeMenu?.id)
        #if os(macOS)
        // The dismiss surface stays mounted during the fade. Release the next click immediately.
        .allowsHitTesting(coordinator.activeMenu != nil)
        #endif
    }

    private struct MenuLayout {
        let origin: CGPoint
        let width: CGFloat
        let height: CGFloat
        let needsScroll: Bool
        let scaleAnchor: UnitPoint
    }

    private func computeLayout(for menu: VaporMenuPresentation, in containerSize: CGSize) -> MenuLayout {
        let items = coordinator.visibleItems
        let widthLimit = min(menu.maxWidth, max(0, containerSize.width - Self.edgeInset * 2))
        let minimum = items.isEmpty ? max(140, menu.minWidth) : menu.minWidth
        var width = menu.search == nil ? min(minimum, widthLimit) : widthLimit
        var dividerCount = 0
        for (offset, item) in items.enumerated() {
            if offset > 0 && item.isDividerBefore { dividerCount += 1 }
            // A search field uses the full width. Other menus can stop measuring once full.
            guard width < widthLimit else { continue }
            let titleWidth = VaporMenuTypography.measureWidth(item.title, size: Self.titleSize)
            let subWidth: CGFloat = item.subtitle.map {
                VaporMenuTypography.measureWidth($0, size: 12) + 18
            } ?? 0
            let detailWidth: CGFloat = item.shortcut.map {
                CGFloat($0.caps.count) * 27 + 12
            } ?? item.detail.map {
                VaporMenuTypography.measureWidth($0, size: 10.5) + 12
            } ?? 0
            let leadingWidth: CGFloat = (item.providerIcon != nil || item.dotColor != nil || item.glyph != nil) ? 28 : 0
            let trailingCheckWidth: CGFloat = item.isSelected ? 22 : 6
            let rowWidth = ceil(titleWidth + subWidth + detailWidth + leadingWidth + trailingCheckWidth + 34)
            width = min(widthLimit, max(width, rowWidth))
        }
        let rowsHeight = items.isEmpty
            ? Self.emptyRowHeight
            : CGFloat(items.count) * Self.rowHeight + CGFloat(dividerCount) * Self.dividerHeight
        let chromeHeight = Self.verticalPadding * 2 + (menu.search != nil ? Self.searchHeight : 0)
        let contentHeight = rowsHeight + chromeHeight
        let heightLimit = min(menu.search != nil ? Self.maxSearchMenuHeight : Self.maxMenuHeight,
                              max(0, containerSize.height - 2 * Self.edgeInset))
        let height = min(contentHeight, heightLimit)
        let needsScroll = contentHeight > heightLimit

        let rawX: CGFloat = switch menu.alignment {
        case .trailing:
            menu.anchorRect.maxX - width
        case .center:
            menu.anchorRect.midX - width / 2
        default:
            menu.anchorRect.minX
        }
        let clampedX = min(
            max(Self.edgeInset, rawX),
            max(Self.edgeInset, containerSize.width - width - Self.edgeInset)
        )

        let spaceBelow = containerSize.height - menu.anchorRect.maxY - Self.edgeInset
        let openBelow = spaceBelow >= height + Self.anchorGap || menu.anchorRect.minY < height + Self.anchorGap

        let rawY: CGFloat = openBelow
            ? menu.anchorRect.maxY + Self.anchorGap
            : menu.anchorRect.minY - height - Self.anchorGap
        let clampedY = min(
            max(Self.edgeInset, rawY),
            max(Self.edgeInset, containerSize.height - height - Self.edgeInset)
        )

        let scaleAnchor: UnitPoint = openBelow
            ? (menu.alignment == .trailing ? .topTrailing : .topLeading)
            : (menu.alignment == .trailing ? .bottomTrailing : .bottomLeading)

        return MenuLayout(
            origin: CGPoint(x: clampedX, y: clampedY),
            width: width,
            height: height,
            needsScroll: needsScroll,
            scaleAnchor: scaleAnchor
        )
    }
}

private struct VaporFloatingMenuSurface: View {
    let menu: VaporMenuPresentation
    let coordinator: VaporOverlayCoordinator
    let width: CGFloat
    let maxHeight: CGFloat
    let needsScroll: Bool

    @FocusState private var isSearchFocused: Bool
    @State private var scrollController = VaporScrollController()

    var body: some View {
        VStack(spacing: 0) {
            if let search = menu.search {
                searchField(search)
                VaporHairline(subtle: true)
            }

            if needsScroll {
                VaporSmoothScrollView(controller: scrollController) {
                    itemsStack
                }
                .onChange(of: menu.instance, initial: true) { revealHighlightedRow() }
                .onChange(of: coordinator.keyboardMoves) { revealHighlightedRow() }
                .onChange(of: coordinator.query) { revealHighlightedRow() }
                .frame(height: max(0, maxHeight - (menu.search != nil ? VaporMenuOverlayHost.searchHeight : 0)))
            } else {
                itemsStack
            }
        }
        .frame(width: width)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(VaporTheme.menuBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(VaporTheme.menuRim, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .shadow(color: Color.black.opacity(0.45), radius: 14, x: 0, y: 6)
        .compositingGroup()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.menu.\(menu.id)")
    }

    private func revealHighlightedRow() {
        guard let index = coordinator.highlightedIndex else { return }
        let items = coordinator.visibleItems
        guard items.indices.contains(index) else { return }
        let rowHeight = VaporMenuOverlayHost.rowHeight
        var top = CGFloat(index) * rowHeight
        for item in items.prefix(index + 1).dropFirst() where item.isDividerBefore {
            top += VaporMenuOverlayHost.dividerHeight
        }
        scrollController.reveal(top: top, bottom: top + rowHeight + 2 * VaporMenuOverlayHost.verticalPadding)
    }

    private func searchField(_ search: VaporMenuSearch) -> some View {
        HStack(spacing: 7) {
            VaporGlyphIcon(glyph: .search, size: 12)
                .foregroundStyle(VaporTheme.inkSubtle)
            TextField(
                search.placeholder,
                text: Binding(
                    get: { coordinator.query },
                    set: { coordinator.query = $0 }
                )
            )
            .textFieldStyle(.plain)
            .font(VaporFont.regular(VaporMenuOverlayHost.titleSize))
            .foregroundStyle(VaporTheme.ink)
            .focused($isSearchFocused)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            #endif
            .accessibilityIdentifier("vapor.menu.\(menu.id).search")
        }
        .padding(.horizontal, 11)
        .frame(height: VaporMenuOverlayHost.searchHeight - 1)
        .task(id: menu.instance) {
            await Task.yield()
            if !Task.isCancelled, coordinator.activeMenu?.instance == menu.instance {
                isSearchFocused = true
            }
        }
    }

    @ViewBuilder
    private var itemsStack: some View {
        let items = coordinator.visibleItems
        VStack(alignment: .leading, spacing: 0) {
            if items.isEmpty, let search = menu.search {
                Text(search.emptyText)
                    .font(VaporFont.regular(11.5))
                    .foregroundStyle(VaporTheme.inkSubtle)
                    .padding(.horizontal, 9)
                    .frame(height: VaporMenuOverlayHost.emptyRowHeight)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if item.isDividerBefore && index > 0 {
                    VaporHairline()
                        .padding(.horizontal, 8)
                        .padding(.vertical, VaporMenuOverlayHost.verticalPadding)
                }

                VaporMenuRow(
                    item: item,
                    isHighlighted: coordinator.highlightedIndex == index
                ) {
                    guard coordinator.activeMenu?.instance == menu.instance,
                          coordinator.visibleItems.indices.contains(index),
                          coordinator.visibleItems[index].id == item.id else { return }
                    coordinator.invoke(item)
                    if item.isOption, !item.isSelected, !item.isDestructive {
                        VaporHaptics.selectionChanged(from: menu.items.first(where: \.isSelected)?.id, to: item.id)
                    }
                } onHoverChange: { hovering in
                    // Leaving a row must not erase a keyboard move or allow Return through.
                    if hovering, coordinator.activeMenu?.instance == menu.instance,
                       coordinator.visibleItems.indices.contains(index),
                       coordinator.visibleItems[index].id == item.id {
                        coordinator.highlightedIndex = index
                    }
                }
            }
        }
        .padding(.vertical, VaporMenuOverlayHost.verticalPadding)
        .padding(.horizontal, 4)
    }
}

private struct VaporMenuRow: View {
    let item: VaporMenuItem
    let isHighlighted: Bool
    let onSelect: () -> Void
    let onHoverChange: (Bool) -> Void

    var body: some View {
        Button(action: onSelect) {
            ViewThatFits(in: .horizontal) {
                rowContent(showsDetail: true)
                rowContent(showsDetail: false)
            }
            .padding(.horizontal, 9)
            .frame(height: VaporMenuOverlayHost.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(rowFill)
            )
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(item.isSelected ? .isSelected : [])
        .onHover(perform: onHoverChange)
        .help(item.shortcut?.labelling(item.title) ?? item.detail.map { "\(item.title) (\($0))" } ?? item.title)
        .modifier(VaporOptionalAccessibilityId(id: item.accessibilityId))
    }

    private func rowContent(showsDetail: Bool) -> some View {
        HStack(spacing: 8) {
            if let provider = item.providerIcon {
                VaporProviderIcon(provider: provider, size: 13.5)
                    .frame(width: 19, alignment: .center)
            } else if let dotColor = item.dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                    .frame(width: 19, alignment: .center)
            } else if let glyph = item.glyph {
                // A solid stop square needs less ink than a line drawing.
                VaporGlyphIcon(glyph: glyph, size: glyph == .stop ? 12 : (VaporFontRegistry.isRegularAvailable ? 20 : 16))
                    .foregroundStyle(iconColor)
                    .frame(width: 19, alignment: .center)
            }

            Text(item.title)
                .font(VaporFont.regular(VaporMenuOverlayHost.titleSize))
                .foregroundStyle(titleColor)
                .lineLimit(1)
                .truncationMode(.middle)
                .fixedSize(horizontal: showsDetail, vertical: false)

            if let subtitle = item.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(VaporFont.regular(10))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .fill(VaporTheme.fieldBg)
                    )
            }

            Spacer(minLength: 6)

            if showsDetail, let shortcut = item.shortcut {
                VaporKeycapGroup(shortcut, highlighted: isHighlighted)
                    .fixedSize()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(shortcut.spoken)
            } else if showsDetail, let detail = item.detail, !detail.isEmpty {
                Text(detail)
                    .font(VaporFont.regular(10.5))
                    .foregroundStyle(VaporTheme.inkSubtle)
                    .lineLimit(1)
                    .fixedSize()
            }

            if item.isSelected {
                VaporGlyphIcon(glyph: .check, size: 13)
                    .foregroundStyle(VaporTheme.ink)
            }
        }
    }

    private var titleColor: Color {
        if item.isDestructive {
            return VaporTheme.err
        }
        return isHighlighted || item.isSelected ? VaporTheme.ink : VaporTheme.ink.opacity(0.88)
    }

    private var iconColor: Color {
        if item.isDestructive {
            return VaporTheme.err
        }
        return isHighlighted ? VaporTheme.ink : VaporTheme.inkMuted
    }

    private var rowFill: Color {
        guard isHighlighted else { return .clear }
        return item.isDestructive ? VaporTheme.err.opacity(0.14) : VaporTheme.rowHover
    }
}
