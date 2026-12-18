// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

package struct ConversationPanelSource: Sendable {
    package let host: String
    package let generation: UInt64
    let apps: any NativeAppsServing
    let request: @MainActor @Sendable (FieldSubject, ConversationPanel?) async throws -> ConversationPanel

    @MainActor package func read(_ subject: FieldSubject) async throws -> ConversationPanel {
        try await request(subject, nil)
    }

    package init(host: String, generation: UInt64,
                 apps: any NativeAppsServing = NativeAppsClient(),
                 request: @escaping @MainActor @Sendable (FieldSubject, ConversationPanel?) async throws -> ConversationPanel) {
        self.host = host
        self.generation = generation
        self.apps = apps
        self.request = request
    }
}

package extension EnvironmentValues {
    @Entry var conversationPanelSource: ConversationPanelSource?
}

public extension EnvironmentValues {
    @Entry var conversationShowsBrowser = false
}

extension ConversationPanel.App {
    var icon: VaporGlyph {
        switch self {
        case .forum: .forum
        case .browser: .globe
        case .music: .play
        case .links: .external
        case .files: .folder
        case .notes: .file
        case .custom: .apps
        }
    }
}

// spec[impl field.tab.several]
package struct ConversationTabs: View {
    let tabs: [ConversationPanel.Tab]
    let selected: String?
    let choose: (ConversationPanel.Tab) -> Void

    @FocusState private var focused: String?

    package init(tabs: [ConversationPanel.Tab], selected: String?, choose: @escaping (ConversationPanel.Tab) -> Void) {
        self.tabs = tabs
        self.selected = selected
        self.choose = choose
    }

    package var body: some View {
        let ids = tabs.map(\.id)
        // AppKit can hide the children of a horizontal scroll area even when
        // every tab fits. Expose the buttons directly until scrolling is needed.
        ViewThatFits(in: .horizontal) {
            strip(ids).fixedSize(horizontal: true, vertical: false)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) { strip(ids) }
                    .scrollIndicators(.hidden)
                    .onChange(of: ids) { _, current in
                        if let target = focused ?? selected, current.contains(target) {
                            proxy.scrollTo(target, anchor: .center)
                        }
                    }
                    .onChange(of: focused ?? selected, initial: true) { _, id in
                        if let id { proxy.scrollTo(id, anchor: .center) }
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: PanelChoice.rowHeight(36))
        .onChange(of: ids) { _, current in
            if let focused, !current.contains(focused) { self.focused = nil }
        }
    }

    private func strip(_ ids: [String]) -> some View {
        HStack(spacing: 4) {
            ForEach(tabs) { tab in
                FieldPageButton(panelChoice: PanelChoice(id: tab.id, enabledIDs: ids,
                                                         axis: .horizontal, focus: $focused)) {
                    choose(tab)
                } label: {
                    HStack(spacing: 4) {
                        VaporGlyphIcon(glyph: tab.app.icon, size: 13).accessibilityHidden(true)
                        Text(verbatim: tab.title).font(VaporFont.regular(12)).lineLimit(1)
                        #if os(iOS)
                        if tab.layoutOnly {
                            VaporGlyphIcon(glyph: .external, size: 11).accessibilityHidden(true)
                        }
                        #endif
                        if tab.isPinned { VaporGlyphIcon(glyph: .pin, size: 10).accessibilityHidden(true) }
                    }
                    .padding(.horizontal, 8).frame(minWidth: 44, minHeight: PanelChoice.rowHeight(30))
                    .background(selected == tab.id ? VaporTheme.fieldBg : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: tab.layoutOnly ? tab.title + ", layout only" : tab.title))
                .accessibilityAddTraits(selected == tab.id ? .isSelected : [])
                .accessibilityIdentifier("vapor.panel.tab." + tab.id)
                .id(tab.id)
            }
        }
        .padding(.horizontal, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Panel tabs")
    }
}

// spec[impl app.panel.discovery]
struct PanelAppChoices: View {
    let browser: Bool
    var notes = false
    #if os(macOS)
    var layoutShare: AnyView?
    @Environment(\.panelLibrary) private var library
    private var links: Bool { library?.links == true }
    private var files: Bool { library != nil }
    #else
    var offered: ConversationPanel.App?
    var installed: ((NativeApp) -> Void)?
    @Environment(\.phoneApps) private var phoneApps
    #endif
    let add: (ConversationPanel.App) -> Void

    @FocusState private var focused: String?
    @State private var scroll = VaporScrollController()
    @State private var space = UUID()

    var body: some View {
        let apps = ConversationPanel.App.builtIns
        #if os(macOS)
        let available = apps.filter { app in
            app == .forum || (app == .notes && notes) || (browser && app == .browser)
                || (links && app == .links) || (files && (app == .music || app == .files))
        }.map(\.rawValue)
        #else
        // spec[impl app.panel.vocabulary]
        let available = apps.map(\.rawValue)
        #endif
        let scrollSpace = space
        let currentFocus = focused
        VaporSmoothScrollView(controller: scroll) {
            VStack(alignment: .leading, spacing: 6) {
                #if os(macOS)
                layoutShare
                #endif
                ForEach(apps, id: \.rawValue) { app in
                    let enabled = available.contains(app.rawValue)
                    let choice = PanelChoice(id: app.rawValue, enabledIDs: available, axis: .vertical, focus: $focused)
                    FieldPageButton(panelChoice: choice) { add(app) } label: {
                        HStack(spacing: 8) {
                            VaporGlyphIcon(glyph: app.icon, size: 15).accessibilityHidden(true)
                            Text(verbatim: app.rawValue.capitalized).font(VaporFont.bold(13))
                            Spacer()
                            #if os(iOS)
                            if offered == app { Text("Shared by Mac").foregroundStyle(VaporTheme.accent) }
                            #else
                            if !enabled { Text("Unavailable here").foregroundStyle(VaporTheme.inkMuted) }
                            #endif
                        }
                        .frame(minHeight: PanelChoice.rowHeight(32))
                        .contentShape(Rectangle())
                    }
                    .disabled(!enabled)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("vapor.panel.app." + app.rawValue)
                    .onGeometryChange(for: CGRect.self) { proxy in
                        currentFocus == app.rawValue ? proxy.frame(in: .named(scrollSpace)) : .zero
                    } action: { frame in
                        if !frame.isEmpty { scroll.reveal(top: frame.minY, bottom: frame.maxY) }
                    }
                }
                #if os(iOS)
                if let installed { PhoneInstalledApps(choose: installed).environment(\.phoneApps, phoneApps) }
                #endif
                if let docs = URL(string: "https://github.com/vaportown/vapor-spec/blob/main/FIELD.md#ask-an-agent-for-a-reusable-app") {
                    Link("Ask an agent to create a custom app. Read the guide.", destination: docs)
                        .foregroundStyle(VaporTheme.accent)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: PanelChoice.rowHeight(22))
                        .accessibilityIdentifier("vapor.panel.docs")
                }
            }
            .font(VaporFont.regular(12))
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .coordinateSpace(name: scrollSpace)
        }
        .onChange(of: available) { _, ids in
            if let focused, !ids.contains(focused) { self.focused = nil }
        }
    }
}

/// The host owns the opaque pin. Filtering and reading the installed app's
/// items happens on this device, with no app data in the panel response.
// spec[impl app.panel.custom]
struct PinnedNativeApp: View {
    let target: String
    var client: any NativeAppsServing = NativeAppsClient()
    @State private var pinned: NativeAppsModel?
    @State private var draft = UUID()
    private var app: NativeApp? { pinned?.app }
    @State private var search = ""
    @State private var limit = 40
    @State private var refresh = 0
    @State private var failed = false

    static func resolve(_ target: String, in snapshot: NativeAppsSnapshot) -> NativeApp? {
        let exact = snapshot.apps.filter { SessionIdentity.same($0.id, target) }
        if !exact.isEmpty { return exact.count == 1 ? exact.first : nil }
        let matches = snapshot.apps.filter { SessionIdentity.same($0.view.id, target) }
        return matches.count == 1 ? matches.first : nil
    }

    var body: some View {
        Group {
            if let pinned, pinned.page == .item {
                NativeAppsPage(model: pinned)
                    .preference(key: VaporFieldDrafts.self,
                                value: pinned.values == NativeAppValues() && !pinned.busy ? [] : [draft])
                    .onChange(of: pinned.values) { draft = UUID() }
            } else {
                reader
            }
        }
        .task(id: refresh) {
            let snapshot = try? await client.perform(.list, revision: nil)
            guard !Task.isCancelled else { return }
            #if os(iOS)
            // A different installation with the same design cannot replace
            // the person's local phone selection.
            let id: String? = target
            #else
            let id = snapshot.flatMap { Self.resolve(target, in: $0) }?.id
            #endif
            pinned = snapshot.flatMap { snapshot in id.flatMap { NativeAppsModel(pin: $0, snapshot: snapshot, client: client) } }
            failed = pinned == nil
        }
    }

    private var reader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(verbatim: app?.view.name ?? "On this device").font(VaporFont.bold(13)).lineLimit(1)
                Spacer()
                if let pinned {
                    Button("Add item") {
                        search = ""
                        limit = 40
                        pinned.editItem()
                    }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .accessibilityIdentifier("vapor.panel.app.add")
                }
                Button("Refresh") { pinned = nil; failed = false; refresh &+= 1 }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            }
            if let app {
                TextField("Search this app", text: $search).textFieldStyle(.plain).padding(6)
                    .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
                    .onChange(of: Data(search.utf8)) { limit = 40 }
                let rows = app.groups(matching: search).flatMap { group in
                    group.items.map { (title: group.title, item: $0) }
                }
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if rows.isEmpty { Text(search.isEmpty ? "No items yet." : "No matches.") }
                        ForEach(Array(rows.prefix(limit).enumerated()), id: \.element.item.id) { index, row in
                            if !row.title.isEmpty && (index == 0 || rows[index - 1].title != row.title) {
                                Text(verbatim: row.title).foregroundStyle(VaporTheme.inkMuted)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                VaporMarkdown(row.item.values.title, size: 13, isTitle: true)
                                ForEach(app.view.fields, id: \.self) { field in
                                    let text = row.item.values[field]
                                    if field != app.view.layout.group && !text.isEmpty {
                                        NativeAppFieldText(field: field, value: text).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .textSelection(.enabled)
                        }
                        if rows.count > limit {
                            VaporPageFooter("More items", limit: $limit, step: 40)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(Data(search.utf8))
            } else if failed {
                Text("This app isn’t available on this device.").font(VaporFont.reading(12))
            } else {
                Text("Opening app…")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .font(VaporFont.regular(12))
        .privacySensitive()
    }
}
