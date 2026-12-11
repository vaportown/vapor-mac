// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// Assign a new scope ID whenever the selected profile, device identity, or account changes.
@MainActor
public struct ScopedSessionsView: View {
    let scopeID: UUID
    let open: ScopedSessionsOpener

    public init(scopeID: UUID, open: @escaping ScopedSessionsOpener) {
        self.scopeID = scopeID
        self.open = open
    }

    public var body: some View {
        ScopedSessionsContent(scope: scopeID, open: open).id(scopeID)
    }
}

@MainActor
private struct ScopedSessionsContent: View {
    @State private var display: ScopedSessionsDisplay
    @State private var request = UUID()
    @State private var scroll = VaporScrollController()
    @FocusState private var focused: String?
    let open: ScopedSessionsOpener

    init(scope: UUID, open: @escaping ScopedSessionsOpener) {
        _display = State(initialValue: ScopedSessionsDisplay(scope: scope))
        self.open = open
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Sessions").font(VaporFont.bold(22)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Refresh") {
                    display.stop()
                    request = UUID()
                }
                .buttonStyle(VaporActionButtonStyle(compact: true))
                .accessibilityIdentifier("scoped-sessions-refresh")
            }
            switch display.state {
            case .loading: message("Loading sessions…")
            case .offline: message("Disconnected")
            case .unavailable: message("Sessions view unavailable")
            case .page:
                if display.rows.isEmpty {
                    message("No sessions in this view")
                } else {
                    rows
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { referenceActions; Spacer(); pageActions }
                        VStack(alignment: .leading, spacing: 8) { referenceActions; pageActions }
                    }
                    if let status = display.statusMessage {
                        Text(status).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.secondaryInk)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VaporTheme.panelBg)
        .foregroundStyle(VaporTheme.ink)
        .task(id: request) { await display.read(using: open) }
        .onDisappear { display.stop() }
    }

    private func message(_ text: LocalizedStringKey) -> some View {
        Text(text).font(VaporFont.regular(14)).foregroundStyle(VaporTheme.secondaryInk)
            .accessibilityIdentifier("scoped-sessions-state")
    }

    private var rows: some View {
        VaporSmoothScrollView(controller: scroll) {
            VStack(spacing: 3) {
                ForEach(display.rows) { row in
                    Button {
                        display.select(row.id)
                        focused = row.id
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.name).font(VaporFont.bold(15)).fixedSize(horizontal: false, vertical: true)
                            Text([row.project, row.status.displayLabel, row.mode == .live ? "Live" : "Saved"]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.secondaryInk)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .background(display.selected == row.id ? VaporTheme.accent.opacity(0.15) : .clear,
                                    in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focused($focused, equals: row.id)
                    .accessibilityAddTraits(display.selected == row.id ? [.isSelected] : [])
                    .accessibilityIdentifier("scoped-sessions-row-" + row.id)
                    .background {
                        if display.selected == row.id {
                            GeometryReader { proxy in
                                Color.clear.preference(key: SelectedSessionFrameKey.self,
                                                       value: proxy.frame(in: .named("scopedSessionsRows")))
                            }
                        }
                    }
                }
            }
            .coordinateSpace(name: "scopedSessionsRows")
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

    @ViewBuilder private var pageActions: some View {
        if display.total > 50 {
            HStack(spacing: 8) {
                Button("Previous") { display.page(display.offset >= 50 ? display.offset - 50 : 0) }
                    .disabled(display.offset == 0).accessibilityIdentifier("scoped-sessions-previous")
                Text("\(Int(display.offset) + 1)–\(Int(display.offset) + display.rows.count) of \(display.total)")
                    .font(VaporFont.regular(12))
                Button("Next") { display.page(display.offset + 50) }.disabled(display.offset + 50 >= display.total)
                    .accessibilityIdentifier("scoped-sessions-next")
            }
            .buttonStyle(VaporActionButtonStyle(compact: true))
        }
    }
}
