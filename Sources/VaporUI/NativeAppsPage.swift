// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

// spec[impl app.native.local+3]
public struct NativeAppsPage: View {
    @Bindable var model: NativeAppsModel
    private let account: SpacesAccount?
    @State private var showsSpaces = false
    private let close: (() -> Void)?
    @Environment(\.scenePhase) private var scenePhase
    @State private var libraryPosition = VaporListPosition()
    @State private var itemPosition = VaporListPosition()
    private static let pageSize = 60
    @State private var visible = Self.pageSize
    @FocusState var focus: Input?
    enum Input: Hashable { case name, title, field(NativeAppDesign.Field), itemLabel, source, search }

    private struct Source: Equatable {
        let model: ObjectIdentifier
        let visit: UUID?
        let app: Data?
    }

    private var position: VaporListPosition? {
        switch model.page {
        case .library: libraryPosition
        case .app: itemPosition
        default: nil
        }
    }

    public init(model: NativeAppsModel, account: SpacesAccount? = nil, close: (() -> Void)? = nil) {
        self.model = model
        self.account = account
        self.close = close
    }

    public var body: some View {
        Group {
            if showsSpaces {
                SpacesView(model: SpacesModel(account: account), apps: model) { showsSpaces = false }
                    .id(account?.visit)
            } else {
                personalApps
            }
        }
        .onChange(of: account?.visit) { showsSpaces = false }
        .onChange(of: Source(model: ObjectIdentifier(model), visit: account?.visit,
                             app: model.activeID.map { Data($0.utf8) })) { old, new in
            if old.visit != new.visit || old.model != new.model { libraryPosition = VaporListPosition() }
            itemPosition = VaporListPosition()
            visible = Self.pageSize
        }
        .onDisappear { showsSpaces = false }
    }

    private var appLayout: some View {
        GeometryReader { size in
            let margin: VaporPageMargin = size.size.width < 420 ? .compact : .regular
            VStack(spacing: 0) {
                if model.conflict == nil {
                    bar.vaporPageMargin(margin)
                } else {
                    Text("Review changes").font(VaporFont.bold(16))
                        .accessibilityAddTraits(.isHeader)
                        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                        .vaporPageMargin(margin)
                }
                VaporHairline(subtle: true)
                if let problem = model.error {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: problem).font(VaporFont.reading(13)).foregroundStyle(VaporTheme.err)
                            .accessibilityIdentifier("vapor.apps.error")
                        Button("Reload apps") { Task { await model.reload() } }
                            .buttonStyle(VaporActionButtonStyle(compact: true))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .vaporPageMargin(margin).padding(.vertical, 10)
                }
                let list = position
                VaporSmoothScrollView(controller: list?.controller, initialOffsetY: list?.controller.verticalOffset ?? 0) {
                    VStack(alignment: .leading, spacing: 16) {
                        if let conflict = model.conflict { compare(conflict) } else { content }
                    }
                    .frame(maxWidth: 620, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .vaporPageMargin(margin)
                    .padding(.vertical, 18)
                    .vaporListDocument(list)
                }
                .id(model.page)
                .id(model.conflict != nil)
                .id(list.map(ObjectIdentifier.init))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                #if os(iOS)
                if focus != nil { VaporFormKeyboard { focus = nil } }
                #endif
            }
            .disabled(model.busy)
            #if os(iOS)
            .vaporBackSwipe(width: size.size.width, perform: goBack)
            .accessibilityAction(.escape, goBack)
            #endif
        }
    }

    private var personalApps: some View {
        appLayout
            .background(VaporTheme.panelBg)
            .foregroundStyle(VaporTheme.ink)
            .font(VaporFont.regular(14))
            .privacySensitive()
            .task { await model.load() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active, model.page == .library, !model.busy {
                    Task { await model.load() }
                }
            }
            .modifier(NativeAppFiles(model: model))
            .onChange(of: model.page) { updateFocus() }
            .onChange(of: Data(model.search.utf8)) { resetItemSearch() }
            .onChange(of: model.conflict) { focus = nil }
    }

    private func updateFocus() {
        switch model.page {
        case .create: focus = .name
        case .item where model.editingID == nil: focus = .title
        default: focus = nil
        }
    }

    private func resetItemSearch() {
        visible = Self.pageSize
        // Keep the input mounted while typing. A save can also change
        // the query while the item list is detached.
        if model.page == .app, itemPosition.controller.visibleBounds != nil {
            itemPosition.resetSearch()
        } else {
            itemPosition = VaporListPosition()
        }
    }

    private var title: String {
        switch model.page {
        case .library: "Apps"
        case .create: "New app"
        case .app: model.app?.view.name ?? "App"
        case .item: model.editingID == nil ? "Add item" : "Edit item"
        case .design: "Edit app"
        case .source: "Edit source"
        case .history: "History"
        case .choices: "Suggest edits"
        case .review:
            switch model.review?.kind {
            case .add: "Open app"
            case .update: "Update app"
            case .proposal: "Suggested edits"
            case .suggest: "Suggest edits"
            case .share, nil: "Share"
            }
        case .deleteApp: "Delete app"
        case .deleteItem: "Delete item"
        }
    }

    private func goBack() {
        guard !model.busy else { return }
        if model.page == .library { close?() } else { model.back() }
    }

    private var bar: some View {
        HStack(spacing: 10) {
            if model.page != .library || close != nil {
                Button(action: goBack) {
                    VaporGlyphIcon(glyph: .chevronLeft, size: 14)
                        .frame(width: hitSize, height: hitSize).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")
                .accessibilityIdentifier("vapor.apps.back")
            }
            Text(verbatim: title).font(VaporFont.bold(16))
                .lineLimit(2).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            if model.busy {
                Text("Working…").font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
            } else if model.page == .app {
                Button("Share") { Task { await model.previewShare() } }
                    .buttonStyle(VaporActionButtonStyle())
                    .accessibilityIdentifier("vapor.apps.share")
            } else if model.page == .item, let app = model.app {
                Button("Save", action: { saveItem(app) })
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                    .disabled(model.values.trimmed.title.isEmpty)
                    .accessibilityIdentifier("vapor.apps.item.save")
            } else if model.page == .design || model.page == .source {
                Button("Save") { Task { await model.saveDesign() } }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                    .accessibilityIdentifier("vapor.apps.design.save")
            }
        }
        .frame(minHeight: 50)
    }

    private var hitSize: CGFloat {
        #if os(iOS)
        44
        #else
        32
        #endif
    }

    @ViewBuilder private var content: some View {
        switch model.page {
        case .library:
            if let snapshot = model.snapshot { library(snapshot.apps) }
            Button { showsSpaces = true } label: {
                HStack(spacing: 12) {
                    Text("Spaces").font(VaporFont.bold(14))
                    Spacer()
                    explanation("Share items with friends")
                    VaporGlyphIcon(glyph: .chevronRight, size: 12).foregroundStyle(VaporTheme.inkMuted)
                }
                .padding(.vertical, 12).frame(minHeight: PanelChoice.rowHeight(0)).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("vapor.apps.spaces")
        case .create:
            labeled("App name", .name) {
                TextField("Name", text: $model.name)
                    .onSubmit(create)
                    .accessibilityIdentifier("vapor.apps.name")
            }
            Button("Create app", action: create)
                .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                .disabled(trimmedName.isEmpty)
                .accessibilityIdentifier("vapor.apps.create")
        case .review:
            if let info = model.review { review(info) }
        default:
            if let app = model.app { appContent(app) }
        }
    }

    @ViewBuilder private func appContent(_ app: NativeApp) -> some View {
        switch model.page {
        case .app: items(app)
        case .item: itemEditor(app)
        case .design: designEditor(app)
        case .source: sourceEditor
        case .history: history(app)
        case .choices:
            explanation("Choose the changes to send to the publisher. Your items stay here.")
            choices(app.edits, design: app.view, conflicts: [])
            Button("Review") { Task { await model.previewShare(suggest: true) } }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                .disabled(model.selected.isEmpty)
        case .deleteApp, .deleteItem:
            deletion(app)
        case .library, .create, .review: EmptyView()
        }
    }

    private var trimmedName: String { model.name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func create() {
        let name = trimmedName
        if !name.isEmpty { Task { await model.apply(.create(name: name)) } }
    }

    @ViewBuilder private func library(_ apps: [NativeApp]) -> some View {
        HStack(spacing: 10) {
            Button("New app", action: model.newApp)
                .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                .accessibilityIdentifier("vapor.apps.new")
            Button("Open app") { model.choosingFile = true }
                .buttonStyle(VaporActionButtonStyle())
                .accessibilityIdentifier("vapor.apps.open")
        }
        if apps.isEmpty {
            explanation("Name an app or open a file from a friend. Your items stay on this device.")
        }
        VStack(spacing: 0) {
            ForEach(apps) { app in
                Button {
                    libraryPosition.remember(app.id)
                    model.show(app.id)
                } label: {
                    HStack(spacing: 12) {
                        VaporGlyphIcon(glyph: .apps, size: 17).foregroundStyle(VaporTheme.inkMuted)
                        Text(verbatim: app.view.name).font(VaporFont.bold(14)).multilineTextAlignment(.leading)
                        Spacer()
                        caption(String(app.items.count))
                        VaporGlyphIcon(glyph: .chevronRight, size: 12).foregroundStyle(VaporTheme.inkMuted)
                    }.padding(.vertical, 15).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("vapor.apps.row")
                .vaporListRow(app.id)
                VaporHairline(subtle: true)
            }
        }
    }

    @ViewBuilder private func items(_ app: NativeApp) -> some View {
        HStack(spacing: 10) {
            Button("Add item") { model.editItem() }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                .accessibilityIdentifier("vapor.apps.add")
            Button("Edit app", action: model.editDesign)
                .buttonStyle(VaporActionButtonStyle())
                .accessibilityIdentifier("vapor.apps.edit")
        }
        if !app.edits.isEmpty {
            Button("Suggest edits", action: model.chooseChanges).buttonStyle(VaporActionButtonStyle())
        }
        if app.items.isEmpty {
            explanation("Add your first item. Only you can see it here.")
        } else {
            if app.items.count >= 8 || !model.search.isEmpty {
                TextField("Find an item", text: $model.search)
                    .vaporFormField(.search, focus: $focus, inset: 10, radius: 8)
            }
            let groups = app.groups(matching: model.search)
            let total = groups.reduce(0) { $0 + $1.items.count }
            let depth = returningDepth(groups)
            if total == 0 { explanation("No matching items.") }
            ForEach(Self.prefix(groups, count: depth)) { group in
                if !group.title.isEmpty { Text(verbatim: group.title).font(VaporFont.bold(14)) }
                if app.view.layout == .cards {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 205), spacing: 10, alignment: .topLeading)], alignment: .leading, spacing: 10) {
                        ForEach(group.items) { item in
                            row(item, in: app).padding(12)
                                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                } else {
                    VStack(spacing: 0) {
                        ForEach(group.items) { item in
                            row(item, in: app).padding(.vertical, 12)
                            VaporHairline(subtle: true)
                        }
                    }
                }
            }.onAppear { if depth > visible { visible = depth } }
            if total > depth {
                VaporPageFooter("More items", limit: $visible, step: Self.pageSize)
                    .id(Data(model.search.utf8))
            }
        }
    }

    // Reloading from another window can push the edited item beyond the
    // previous page. Include its group and row on the very first measurement.
    private func returningDepth(_ groups: [NativeApp.Group]) -> Int {
        guard let id = itemPosition.returningID else { return visible }
        var previous = 0
        for group in groups {
            if let index = group.items.firstIndex(where: { $0.id.utf8.elementsEqual(id) }) {
                return max(visible, ((previous + index) / Self.pageSize + 1) * Self.pageSize)
            }
            previous += group.items.count
        }
        return visible
    }

    private struct Rows: Identifiable {
        let id: String
        let title: String
        let items: ArraySlice<NativeAppItem>
    }

    private static func prefix(_ groups: [NativeApp.Group], count: Int) -> [Rows] {
        var remaining = count
        var result: [Rows] = []
        for group in groups where remaining > 0 {
            let rows = group.items.prefix(remaining)
            result.append(Rows(id: group.id, title: group.title, items: rows))
            remaining -= rows.count
        }
        return result
    }

    private func row(_ item: NativeAppItem, in app: NativeApp) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                itemPosition.remember(item.id)
                model.editItem(item)
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    VaporMarkdownPreview(item.values.title, size: 14, role: .heading)
                    ForEach(app.view.fields, id: \.self) { field in
                        let value = item.values[field]
                        if !value.isEmpty && field != app.view.layout.group {
                            NativeAppFieldText(field: field, value: value, compact: true)
                                .foregroundStyle(VaporTheme.inkMuted).lineLimit(4)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: PanelChoice.rowHeight(0), alignment: .leading)
                .multilineTextAlignment(.leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .markdownRowActions()
            .accessibilityIdentifier("vapor.apps.item." + item.id)
            Button {
                Task { await model.apply(.favorite(app: app.id, id: item.id, favorite: !item.favorite)) }
            } label: {
                VaporGlyphIcon(glyph: .pin, size: 15)
                    .foregroundStyle(item.favorite ? VaporTheme.accent : VaporTheme.inkMuted)
                    .frame(width: hitSize, height: hitSize).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.favorite ? "Remove favorite" : "Favorite")
        }
        .vaporListRow(item.id)
    }

    func explanation(_ text: String) -> some View {
        Text(verbatim: text).font(VaporFont.reading(13))
            .foregroundStyle(VaporTheme.inkMuted).fixedSize(horizontal: false, vertical: true)
    }

    func caption(_ text: String) -> some View {
        Text(verbatim: text).font(VaporFont.regular(13))
            .foregroundStyle(VaporTheme.inkMuted).fixedSize(horizontal: false, vertical: true)
    }

    func labeled<Control: View>(_ label: String, _ key: Input, @ViewBuilder input: () -> Control) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            caption(label)
            input().vaporFormField(key, focus: $focus, inset: 11, radius: 8)
                .accessibilityLabel(Text(verbatim: label))
        }
    }
}

/// A note is authored prose. A Link field stores one exact destination,
/// including any punctuation. Group names and other metadata stay literal.
// spec[impl markdown.rich.shared] spec[impl markdown.link.target-shown]
struct NativeAppFieldText: View {
    let field: NativeAppDesign.Field
    let value: String
    var compact = false

    var body: some View {
        switch field {
        case .note:
            if compact {
                VaporMarkdownPreview(value, size: 13, ink: VaporTheme.inkMuted)
            } else {
                VaporMarkdown(value)
            }
        case .url:
            MarkdownAddress(source: value, compact: compact)
        case .author, .tag, .date:
            Text(verbatim: value).font(VaporFont.regular(13))
        }
    }
}
