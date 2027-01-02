// Copyright 2027 XTE Industries LLC
// SPDX-License-Identifier: MIT

#if os(iOS)
import SwiftUI
import UIKit

/// spec[impl ui.button.icon]
public struct VaporMobileIcon: View {
    let glyph: VaporGlyph
    let label: String
    let tint: Color
    let caption: Font
    let side: CGFloat
    let action: () -> Void

    public init(glyph: VaporGlyph, label: String, tint: Color = VaporTheme.ink, caption: Font,
                side: CGFloat? = nil, action: @escaping () -> Void) {
        self.glyph = glyph
        self.label = label
        self.tint = tint
        self.caption = caption
        self.side = side ?? VaporTheme.actionTouch
        self.action = action
    }

    // The bundled font paints a plus 0.6 em wide. The fallback image uses
    // its frame in points, so both sizes produce an 18 pt mark on a 44 pt button.
    public nonisolated static func iconSize(_ glyph: VaporGlyph) -> CGFloat {
        guard VaporFontRegistry.isRegularAvailable else { return 18 }
        switch glyph {
        case .mic: return 22
        case .chevronDown, .chevronRight: return 24
        case .play: return 26
        default: return 30
        }
    }

    @Environment(VaporOverlayCoordinator.self) private var tooltips: VaporOverlayCoordinator?
    @State private var tipID = UUID().uuidString
    @State private var held = false
    @State private var hovered = false

    public var body: some View {
        let button = Button {
            held = false
            action()
        } label: {
            VaporGlyphIcon(glyph: glyph, size: Self.iconSize(glyph))
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .foregroundStyle(tint)
                .frame(width: side, height: side)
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
                        .font(caption)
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

/// Keep the query, the keyboard and any marked text local to this field.
/// A submit or an accessibility escape reveals results and keeps the filter.
public struct VaporMobileSearch: View {
    let prompt: String
    @Binding var text: String
    let focus: FocusState<Bool>.Binding
    let scope: String
    let font: Font
    let caption: Font
    let onFinish: () -> Void
    @State private var composing = false

    public init(prompt: String, text: Binding<String>, focus: FocusState<Bool>.Binding,
                scope: String, font: Font, caption: Font, onFinish: @escaping () -> Void) {
        self.prompt = prompt
        _text = text
        self.focus = focus
        self.scope = scope
        self.font = font
        self.caption = caption
        self.onFinish = onFinish
    }

    public var body: some View {
        HStack(spacing: 0) {
            VaporGlyphIcon(glyph: .search, size: 13).foregroundStyle(VaporTheme.inkSubtle).accessibilityHidden(true)
                .padding(.trailing, 8)
            TextField("", text: $text, prompt: Text(prompt).foregroundStyle(VaporTheme.inkMuted))
                .font(font)
                .textFieldStyle(.plain)
                .foregroundStyle(VaporTheme.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityLabel(prompt)
                .accessibilityAddTraits(.isSearchField)
                .focused(focus)
                .onSubmit(onFinish)
                .submitScope()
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
                .frame(minWidth: VaporTheme.actionTouch, minHeight: VaporTheme.actionTouch)
                .contentShape(Rectangle())
                .onTapGesture { focus.wrappedValue = true }
                .accessibilityIdentifier(scope + ".search")
            if !text.isEmpty {
                VaporMobileIcon(glyph: .close, label: "Clear search", tint: VaporTheme.inkMuted, caption: caption) { text = "" }
                    .disabled(composing)
                    .accessibilityIdentifier(scope + ".clear")
            }
            if focus.wrappedValue {
                VaporMobileIcon(glyph: .chevronDown, label: "Show results", caption: caption, action: onFinish)
                    .accessibilityHint("Hide the keyboard and keep the search.")
                    .accessibilityIdentifier(scope + ".results")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, text.isEmpty && !focus.wrappedValue ? 12 : 0)
        .frame(minHeight: VaporTheme.actionTouch)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(VaporTheme.fieldBg)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onTapGesture { focus.wrappedValue = true }
                .accessibilityHidden(true)
        }
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(focus.wrappedValue ? VaporTheme.accent : VaporTheme.rule, lineWidth: 0.75)
            .allowsHitTesting(false))
    }
}
#endif
