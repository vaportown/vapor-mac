// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore

/// Assign a new scope ID whenever the selected profile, device identity, or account changes.
@MainActor
public struct ScopedSessionsView: View {
    let scopeID: UUID
    let initialLayout: ScopedSessionsLayoutSource
    let layoutPicker: ScopedSessionsLayoutPicker?
    let openFuel: ScopedFuelOpener?
    let disclosure: ScopedFuelDisclosure?
    let field: ScopedFuelField?
    let open: ScopedSessionsOpener

    public init(scopeID: UUID, initialLayout: ScopedSessionsLayoutSource = .shipped,
                layoutPicker: ScopedSessionsLayoutPicker? = nil, openFuel: ScopedFuelOpener? = nil, field: ScopedFuelField? = nil, disclosure: ScopedFuelDisclosure? = nil,
                open: @escaping ScopedSessionsOpener) {
        self.scopeID = scopeID
        self.initialLayout = initialLayout
        self.layoutPicker = layoutPicker
        self.openFuel = openFuel
        self.disclosure = disclosure
        self.field = field
        self.open = open
    }

    public var body: some View {
        ScopedSessionsContent(scope: scopeID, initialLayout: initialLayout, layoutPicker: layoutPicker, openFuel: openFuel, field: field, disclosure: disclosure, open: open).id(scopeID)
    }
}

/// A native window can host its document picker outside the transient authorized reader.
@MainActor
public struct ScopedSessionsLayoutPicker {
    public let choose: () -> Void
    public let restore: () -> Void
    public init(choose: @escaping () -> Void, restore: @escaping () -> Void) {
        self.choose = choose
        self.restore = restore
    }
}

@MainActor
private struct ScopedSessionsContent: View {
    @State private var display: ScopedSessionsDisplay
    private struct LayoutRequest {
        let source: ScopedSessionsLayoutSource
        let id = UUID()
    }

    @State private var request: UUID?
    @State private var presentation = ScopedSessionsPresentation()
    @State private var layoutRequest: LayoutRequest
    @State private var choosingLayout = false
    @State private var editing = false
    @State private var edit = ""
    @State private var reviewed: ScopedFuelPresentation?
    @State private var activeFuel = false
    @State private var invalidEdit = false
    private let scope: UUID
    private let initialLayout: ScopedSessionsLayoutSource
    private let layoutPicker: ScopedSessionsLayoutPicker?
    private let openFuel: ScopedFuelOpener?
    private let disclosure: ScopedFuelDisclosure?
    private let field: ScopedFuelField?
    @State private var scroll = VaporScrollController()
    @State private var rowHeights: [Int: CGFloat] = [:]
    @FocusState private var focused: String?
    let open: ScopedSessionsOpener

    init(scope: UUID, initialLayout: ScopedSessionsLayoutSource, layoutPicker: ScopedSessionsLayoutPicker?, openFuel: ScopedFuelOpener?, field: ScopedFuelField?, disclosure: ScopedFuelDisclosure?,
         open: @escaping ScopedSessionsOpener) {
        self.scope = scope
        self.initialLayout = initialLayout
        self.layoutPicker = layoutPicker
        self.openFuel = openFuel
        self.disclosure = disclosure
        self.field = field
        _display = State(initialValue: ScopedSessionsDisplay(scope: scope))
        _layoutRequest = State(initialValue: LayoutRequest(source: initialLayout))
        self.open = open
    }

    var body: some View {
        if activeFuel, let openFuel, let layout = presentation.layout {
            ScopedFuelView(instance: scope, revision: layout.revision, open: openFuel, field: field, disclosure: disclosure) {
                activeFuel = false
                request = UUID()
            }
        } else {
            table
        }
    }

    private var table: some View {
        ZStack(alignment: .topLeading) {
            // A new viewport would start above the currently authorized rows.
            // Keep the original clip and keep handling changes to the grant.
            sessionList
                .opacity(editing ? 0 : 1)
                .disabled(editing)
                .allowsHitTesting(!editing)
                .accessibilityHidden(editing)
            if editing { proposal }
        }
        .padding(.vertical, VaporPageMargin.regular.rawValue)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VaporTheme.panelBg)
        .foregroundStyle(VaporTheme.ink)
        .modifier(ScopedDocumentImporter(enabled: layoutPicker == nil, choosing: $choosingLayout) { url in
            layoutRequest = LayoutRequest(source: .file(url))
        })
        .onChange(of: initialLayout) { _, source in layoutRequest = LayoutRequest(source: source) }
        .task(id: layoutRequest.id) {
            let wasReady = presentation.layout != nil
            await presentation.replace(with: layoutRequest.source)
            if !Task.isCancelled, !wasReady, presentation.layout != nil { request = UUID() }
        }
        .task(id: request) {
            if request != nil { await display.read(using: open) }
        }
        .onChange(of: display.window == nil) { _, cleared in
            if cleared { rowHeights = [:] }
        }
        .onDisappear { display.stop() }
    }

    private var sessionList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(presentation.layout?.title ?? "Sessions").font(VaporFont.bold(22)).accessibilityAddTraits(.isHeader)
                if display.state == .loading, display.window != nil {
                    Text("Loading…").font(VaporFont.regular(12)).foregroundStyle(VaporTheme.secondaryInk)
                }
                Spacer()
                if presentation.layout != nil, display.state == .offline || display.state == .unavailable {
                    Button("Retry") { request = UUID() }
                        .buttonStyle(VaporActionButtonStyle(compact: true))
                        .accessibilityIdentifier("scoped-sessions-retry")
                }
            }.vaporPageMargin()
            if let layout = presentation.layout {
                switch display.state {
                case .offline: message("Disconnected")
                case .unavailable: message("Sessions view unavailable")
                case .loading, .page:
                    if let window = display.window, !window.range.isEmpty {
                        rows(layout, window: window)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) { referenceActions; Spacer(); pageActions(window) }
                            VStack(alignment: .leading, spacing: 8) { referenceActions; pageActions(window) }
                        }.vaporPageMargin().disabled(display.state == .loading)
                        if let status = display.statusMessage {
                            Text(status).font(VaporFont.reading(12)).foregroundStyle(VaporTheme.secondaryInk).vaporPageMargin()
                        }
                    } else {
                        message(display.state == .loading ? "Loading sessions…" : "No sessions in this view")
                    }
                }
            }
            if presentation.rejected {
                Text(presentation.layout == nil ? "Layout unavailable." : "Could not apply this layout.")
                    .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.secondaryInk)
                    .accessibilityIdentifier("scoped-sessions-layout-error").vaporPageMargin()
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { layoutActions }
                VStack(alignment: .leading, spacing: 8) { layoutActions }
            }
            .buttonStyle(VaporActionButtonStyle(compact: true))
            .vaporPageMargin()
        }
    }

    @ViewBuilder
    private var layoutActions: some View {
        Button("Open layout…") {
            if let layoutPicker { layoutPicker.choose() } else { choosingLayout = true }
        }
        .accessibilityIdentifier("scoped-sessions-open-layout")
        if openFuel != nil, let layout = presentation.layout {
            Button("Review layout edit…") {
                edit = ScopedFuelPresentation.document(revision: layout.revision)
                reviewed = nil
                invalidEdit = false
                editing = true
            }.accessibilityIdentifier("scoped-fuel-edit")
        }
        if (presentation.layout != nil && !presentation.isShipped) || presentation.rejected {
            Button("Restore shipped layout") {
                layoutPicker?.restore()
                layoutRequest = LayoutRequest(source: .shipped)
            }
            .accessibilityIdentifier("scoped-sessions-restore-layout")
        }
    }

    private var proposal: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Review Sessions layout").font(VaporFont.bold(18)).accessibilityAddTraits(.isHeader)
                if let current = reviewed {
                    Text("Replace the table with a Fuel chart. You can return to your table at any time.").font(VaporFont.reading(13))
                    Button("Apply Fuel chart") {
                        guard current.instance == scope, current.generation == layoutRequest.id,
                              presentation.layout == current.layout else {
                            reviewed = nil
                            invalidEdit = true
                            return
                        }
                        editing = false
                        display.stop()
                        request = nil
                        activeFuel = true
                    }.accessibilityIdentifier("scoped-fuel-apply")
                } else {
                    TextEditor(text: $edit).font(VaporFont.code(14)).frame(minHeight: 84, maxHeight: 160)
                        .accessibilityLabel("Proposed edit")
                    Button("Review proposal") {
                        guard let layout = presentation.layout else { return }
                        reviewed = ScopedFuelPresentation(source: edit, layout: layout, instance: scope, generation: layoutRequest.id)
                        invalidEdit = reviewed == nil
                    }.accessibilityIdentifier("scoped-fuel-review")
                    if invalidEdit { Text("This proposal could not be applied to the current table.").font(VaporFont.reading(13)) }
                }
                Button("Cancel") { editing = false }
                    .accessibilityIdentifier("scoped-fuel-cancel")
            }
            .buttonStyle(VaporActionButtonStyle(compact: true))
            .vaporPageMargin()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func message(_ text: LocalizedStringKey) -> some View {
        Text(text).font(VaporFont.reading(14)).foregroundStyle(VaporTheme.secondaryInk)
            .accessibilityIdentifier("scoped-sessions-state").vaporPageMargin()
    }

    private func rows(_ layout: ScopedSessionsLayout, window: ScopedSessionsDisplay.Window) -> some View {
        GeometryReader { proxy in
            let compact = proxy.size.width - 2 * VaporPageMargin.regular.rawValue < CGFloat(layout.columns.count) * 124
            VStack(alignment: .leading, spacing: 6) {
                if !compact {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(layout.columns) { column in
                            Text(column.label).font(VaporFont.bold(12)).foregroundStyle(VaporTheme.secondaryInk)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityAddTraits(.isHeader)
                        }
                    }
                    .padding(.horizontal, 10).vaporPageMargin()
                }
                GeometryReader { viewport in
                    tableBody(layout, compact: compact, window: window, height: viewport.size.height)
                }
                    // Keep the last authorized row reachable by scrolling on
                    // displays tall enough to show an entire grant at once.
                    .frame(maxHeight: window.total > 50 ? 47 * 45 : .infinity)
            }
        }
    }

    private func value(_ column: ScopedSessionsLayout.Column, row: ScopedSessionRow) -> String {
        switch column.field {
        case .name: return row.name
        case .status: return row.mode == .saved ? row.status.displayLabel + " · Saved" : row.status.displayLabel
        case .project: return row.project ?? "—"
        }
    }

    private struct Heights: PreferenceKey {
        static let defaultValue: [Int: CGFloat] = [:]
        static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
            value.merge(nextValue()) { _, latest in latest }
        }
    }

    // A placeholder reserves the old geometry until the SDK authorizes the
    // new rows. It holds no session names, identifiers, actions, or references.
    private func space(_ range: Range<Int>) -> some View {
        let height = ScopedSessionsDisplay.Window.space(range, rowHeights)
        return Color.clear.frame(height: max(1, height - 3)).accessibilityHidden(true)
    }

    private func tableBody(_ layout: ScopedSessionsLayout, compact: Bool,
                           window: ScopedSessionsDisplay.Window, height: CGFloat) -> some View {
        let start = window.range.lowerBound
        let end = window.range.upperBound
        // Explicit Next, Previous and Reopen enter at the requested grant.
        // Reserve only geometry above it so the wheel can still move back.
        let initialY = ScopedSessionsDisplay.Window.space(0..<start, rowHeights)
        return VaporSmoothScrollView(controller: scroll, initialOffsetY: initialY) {
            VStack(spacing: 3) {
                if start > 0 {
                    space(0..<start)
                }
                if display.state == .loading { space(window.range) }
                ForEach(Array(display.rows.enumerated()), id: \.element.id) { index, row in
                    Button {
                        display.select(row.id)
                        focused = row.id
                    } label: {
                        let cells = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                                            : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
                        cells {
                            ForEach(layout.columns) { column in
                                VStack(alignment: .leading, spacing: 1) {
                                    if compact {
                                        Text(column.label).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.secondaryInk)
                                    }
                                    Group {
                                        if column.field == .name {
                                            VaporMarkdownPreview(row.name, size: 14, role: .heading)
                                        } else {
                                            Text(verbatim: value(column, row: row)).font(VaporFont.regular(13))
                                        }
                                    }
                                    .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .background(display.selected == row.id ? VaporTheme.accent.opacity(0.15) : .clear,
                                    in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focused($focused, equals: row.id)
                    .markdownRowActions()
                    .accessibilityLabel(Text(verbatim: layout.columns.map { $0.label + ", " + value($0, row: row) }
                        .joined(separator: ". ")))
                    .accessibilityAddTraits(display.selected == row.id ? [.isSelected] : [])
                    .accessibilityIdentifier("scoped-sessions-row-" + row.id)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(key: Heights.self, value: [start + index: proxy.size.height])
                            if display.selected == row.id {
                                Color.clear.preference(key: SelectedSessionFrameKey.self,
                                                       value: proxy.frame(in: .named("scopedSessionsRows")))
                            }
                        }
                    }
                }
                if end < window.total {
                    space(end..<window.extent)
                }
            }
            // A short final page still lands at the top. Without this minimum,
            // the clip would show empty space above one or two remaining rows.
            .frame(minHeight: start > 0 && window.range.count < 50 ? initialY + height : nil, alignment: .top)
            .vaporPageMargin()
            .coordinateSpace(name: "scopedSessionsRows")
            .onPreferenceChange(Heights.self) { heights in
                if !heights.isEmpty { rowHeights.merge(heights) { _, latest in latest } }
            }
            .onPreferenceChange(SelectedSessionFrameKey.self) { frame in
                if frame != .zero { scroll.reveal(top: frame.minY, bottom: frame.maxY) }
            }
            .onChange(of: focused) { _, id in
                if let id, id != display.selected { display.select(id) }
            }
            .onChange(of: display.selected, initial: true) { _, id in
                focused = id
            }
        }
        .id(window.navigation)
        .onChange(of: editing, initial: true) {
            guard !editing else { scroll.onScroll = nil; return }
            scroll.onScroll = { [weak reader = display, heights = _rowHeights] bounds, height, forward in
                reader?.moved(visible: bounds, height: height, forward: forward, heights: heights.wrappedValue)
            }
        }
        .onDisappear { scroll.onScroll = nil }
    }

    private var referenceActions: some View {
        HStack(spacing: 8) {
            Button("Save reference") { display.save() }.disabled(display.selected == nil)
                .accessibilityIdentifier("scoped-sessions-save")
            Button("Reopen reference") { display.reopen() }.disabled(display.reference == nil)
                .accessibilityIdentifier("scoped-sessions-reopen")
        }
        .buttonStyle(VaporActionButtonStyle(compact: true))
    }

    @ViewBuilder private func pageActions(_ window: ScopedSessionsDisplay.Window) -> some View {
        if window.total > 50 {
            HStack(spacing: 8) {
                Button("Previous") { display.page(display.offset >= 50 ? display.offset - 50 : 0) }
                    .disabled(display.offset == 0).accessibilityIdentifier("scoped-sessions-previous")
                Text("\(window.range.lowerBound + 1)–\(window.range.upperBound) of \(window.total)")
                    .font(VaporFont.regular(12))
                Button("Next") { display.page(display.offset + 50) }.disabled(display.offset + 50 >= display.total)
                    .accessibilityIdentifier("scoped-sessions-next")
            }
            .buttonStyle(VaporActionButtonStyle(compact: true))
        }
    }
}

struct ScopedDocumentImporter: ViewModifier {
    let enabled: Bool
    @Binding var choosing: Bool
    var contentTypes: [UTType] = [.json]
    let selected: (URL) -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.fileImporter(isPresented: $choosing, allowedContentTypes: contentTypes) { result in
                if case let .success(url) = result { selected(url) }
            }
        } else { content }
    }
}
