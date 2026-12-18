// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

@MainActor
@Observable
public final class VaporSessionModelPicker {
    public private(set) var tier: SessionModelChoice?
    public private(set) var highlighted: SessionModelChoice
    private(set) var highlightsLocal = false
    // The settings button and the composer can share one overlay. Only a
    // picker opened in settings overrides the live composer anchor.
    let sourceFrame: CGRect?
    let openLocal: (@MainActor () -> Void)?
    public let preference: Binding<SessionModelPreference>
    public private(set) var supportsSelection: Bool?
    @ObservationIgnored private let checkSupport: @MainActor () async -> Bool?

    public init(preference: Binding<SessionModelPreference>, sourceFrame: CGRect? = nil,
                openLocal: (@MainActor () -> Void)? = nil,
                checkSupport: @escaping @MainActor () async -> Bool?) {
        self.preference = preference
        self.sourceFrame = sourceFrame
        self.openLocal = openLocal
        self.checkSupport = checkSupport
        let current = preference.wrappedValue.choice
        tier = SessionModelChoice.roots.first { $0.children.contains(current) }
        highlighted = current
    }

    public func refreshSupport() async {
        let support = await checkSupport()
        if !Task.isCancelled { supportsSelection = support }
    }

    var choices: [SessionModelChoice] { tier?.children ?? SessionModelChoice.roots }

    func move(_ delta: Int) {
        let list = choices
        let count = list.count + (openLocal == nil ? 0 : 1)
        guard let current = list.firstIndex(of: highlighted) else { return }
        let index = highlightsLocal ? list.count : current
        for offset in 1...count {
            let next = (index + offset * delta + count) % count
            if next == list.count { highlightsLocal = true; return }
            let choice = list[next]
            if canChoose(choice) {
                highlight(choice)
                return
            }
        }
    }

    func moveToEdge(last: Bool) {
        let options = choices.filter { canChoose($0) }
        if openLocal != nil && (last || options.isEmpty) { highlightsLocal = true; return }
        if let choice = last ? options.last : options.first { highlight(choice) }
    }

    func enter(_ choice: SessionModelChoice) {
        guard let first = choice.children.first(where: { canChoose($0) }) else { return }
        tier = choice
        highlight(choice.children.contains(preference.wrappedValue.choice) ? preference.wrappedValue.choice : first)
    }

    @discardableResult func back() -> Bool {
        guard let tier else { return false }
        self.tier = nil
        highlight(tier)
        return true
    }

    func canChoose(_ choice: SessionModelChoice) -> Bool {
        supportsSelection != false || (choice == .auto && !preference.wrappedValue.ultra)
    }

    func select(_ choice: SessionModelChoice) -> Bool {
        guard canChoose(choice) else { return false }
        preference.wrappedValue.choice = choice
        return true
    }

    func commitHighlight() -> Bool {
        if highlightsLocal, let openLocal { openLocal(); return true }
        return select(highlighted)
    }

    var canToggleUltra: Bool {
        let current = preference.wrappedValue
        return current.ultra || supportsSelection != false
    }

    func toggleUltra() {
        if canToggleUltra { preference.wrappedValue.ultra.toggle() }
    }
}

/// Both native composers use the same tier drill-down and footer. The root overlay
/// anchors the sheet at the bottom so all controls remain reachable on a phone.
struct VaporSessionModelPanel: View {
    let picker: VaporSessionModelPicker
    let dismiss: () -> Void

    #if os(macOS)
    private let rowHeight: CGFloat = 30
    #else
    private let rowHeight = VaporTheme.sheetTouch
    @State private var scroll = VaporScrollController()
    #endif

    var body: some View {
        #if os(iOS)
        ViewThatFits(in: .vertical) {
            contents().fixedSize(horizontal: false, vertical: true)
            VaporSmoothScrollView(controller: scroll) {
                contents(in: scroll).coordinateSpace(name: "modelChoices")
            }
        }
        .task { await picker.refreshSupport() }
        #else
        contents().task { await picker.refreshSupport() }
        #endif
    }

    private func contents(in viewport: VaporScrollController? = nil) -> some View {
        VStack(spacing: 0) {
            HStack {
                if picker.tier != nil {
                    Button { _ = picker.back() } label: {
                        Label("Back", systemImage: "chevron.backward")
                            .frame(minWidth: rowHeight, minHeight: rowHeight)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("vapor.model.back")
                }
                Spacer()
                Text(picker.tier?.label ?? "Model").font(VaporFont.regular(15))
                Spacer()
                Button(action: dismiss) {
                    Text("Done")
                        .frame(minWidth: rowHeight, minHeight: rowHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("vapor.model.done")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .frame(minHeight: rowHeight)
            Divider()
            ForEach(picker.choices, id: \.self) { choice in
                HStack(spacing: 0) {
                    Button {
                        let previous = picker.preference.wrappedValue.choice
                        if picker.select(choice) {
                            VaporHaptics.selectionChanged(from: previous, to: picker.preference.wrappedValue.choice)
                            dismiss()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if let provider = choice.provider {
                                VaporProviderIcon(provider: provider, size: 16, tint: VaporTheme.providerColor(provider))
                            }
                            Text(choice.label)
                            Spacer()
                            if choice == picker.preference.wrappedValue.choice { Image(systemName: "checkmark") }
                        }
                        .frame(minHeight: rowHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!picker.canChoose(choice))
                    .accessibilityLabel(Text(verbatim: choice.label))
                    .accessibilityIdentifier("vapor.model.\(choice.rawValue)")
                    .accessibilityAddTraits(choice == picker.preference.wrappedValue.choice ? .isSelected : [])
                    if !choice.children.isEmpty {
                        Button { picker.enter(choice) } label: {
                            Image(systemName: "chevron.forward").frame(width: rowHeight, height: rowHeight).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!picker.canChoose(choice))
                        .help("Show \(choice.label) models")
                        .accessibilityLabel("Show \(choice.label) models")
                        .accessibilityIdentifier("vapor.model.expand.\(choice.rawValue)")
                    }
                }
                .padding(.leading, 16).padding(.trailing, choice.children.isEmpty ? 16 : 0)
                .background(!picker.highlightsLocal && picker.highlighted == choice ? VaporTheme.rowHover : .clear)
                .onHover { hovering in if hovering && picker.canChoose(choice) { picker.highlight(choice) } }
                #if os(iOS)
                .background {
                    // ViewThatFits can measure both layouts during a tier change. Only
                    // the scrolling document owns the named coordinate space and offset.
                    if let viewport, picker.highlighted == choice {
                        Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .named("modelChoices")) } action: { frame in
                            guard !frame.isEmpty, frame.minY.isFinite, frame.maxY.isFinite else { return }
                            viewport.reveal(top: frame.minY, bottom: frame.maxY)
                        }
                    }
                }
                #endif
            }
            Divider()
            if picker.supportsSelection == false {
                Text("Update Vapor on this host to choose a model or use Ultra.")
                    .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
                    .padding(.horizontal, 16).padding(.top, 8)
            }
            Toggle("Ultra", isOn: Binding(get: { picker.preference.wrappedValue.ultra }, set: { value in
                if value != picker.preference.wrappedValue.ultra { picker.toggleUltra() }
            }))
            .toggleStyle(VaporToggleStyle())
            .disabled(!picker.canToggleUltra)
            .accessibilityIdentifier("vapor.model.ultra")
            .help(VaporShortcut.toggleUltra.labelling("Toggle Ultra"))
            .padding(.horizontal, 16).frame(minHeight: 48)
            if let openLocal = picker.openLocal {
                Divider()
                Button {
                    dismiss()
                    openLocal()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "cpu").accessibilityHidden(true)
                        Text("On this Mac")
                        Spacer(minLength: 4)
                        Text("Offline").font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 38)
                    .background(picker.highlightsLocal ? VaporTheme.rowHover : .clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("On this Mac")
                .accessibilityHint("Open a separate chat that works offline after setup.")
                .accessibilityIdentifier("vapor.model.local")
                .onHover { if $0 { picker.highlightLocal() } }
            }
        }
        .font(VaporFont.regular(13))
        .foregroundStyle(VaporTheme.ink)
        .background(RoundedRectangle(cornerRadius: 12).fill(VaporTheme.panelBg))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(VaporTheme.panelRim) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.model.picker")
    }
}

private extension VaporSessionModelPicker {
    func highlightLocal() { highlightsLocal = true }
    func highlight(_ choice: SessionModelChoice) {
        highlightsLocal = false
        highlighted = choice
    }
}
