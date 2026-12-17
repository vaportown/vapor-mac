// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporCoreBindings
import VaporMacCore

extension SpacesView {
    @ViewBuilder func list(_ space: SpaceDetail) -> some View {
        let design = apps.snapshot?.app(model.choices.designID)?.view
        HStack(spacing: 8) {
            if !space.archived {
                action("Add item", .inverted) { model.show(.compose) }
                    .accessibilityIdentifier("vapor.spaces.add")
            }
            action("People") { model.show(.people) }
            action("View") { model.show(.design) }
        }
        if space.archived { explanation("This space is archived. Members can read it.") }
        if let design { caption("Your view · \(design.name)") }
        if space.items.count > 5 || !model.search.isEmpty {
            field("Search", $model.search, "Find an item")
        }
        if space.items.isEmpty {
            explanation("No items yet.")
        } else {
            let page = itemPage(model.groups(space, design: design))
            if page.groups.isEmpty { explanation("No matching items.") }
            ForEach(page.groups, id: \.key) { group in
                if let field = design?.layout.group {
                    heading(group.key.isEmpty ? "No \(field.rawValue)" : group.key)
                }
                ForEach(group.value) { item in
                    itemRow(item, design: design)
                    if design?.layout != .cards { VaporHairline(subtle: true) }
                }
            }.onAppear { if page.limit > model.visibleItems { model.visibleItems = page.limit } }
            if page.more {
                VaporPageFooter("More items", limit: $model.visibleItems, step: SpacesModel.pageSize)
                    .id(Data(model.search.utf8))
            }
        }
    }

    // Slice the already-authorized snapshot in display order. A refresh in
    // the reader can put more than a page of new items ahead of this row.
    private func itemPage(_ groups: [(key: String, value: [SpaceItem])])
        -> (groups: [(key: String, value: ArraySlice<SpaceItem>)], limit: Int, more: Bool) {
        let step = SpacesModel.pageSize
        var limit = model.visibleItems
        if let id = model.itemPosition.returningID,
           let row = groups.lazy.flatMap(\.value).enumerated().first(where: { $0.element.id.utf8.elementsEqual(id) }) {
            limit = max(limit, (row.offset / step + 1) * step)
        }
        var result: [(String, ArraySlice<SpaceItem>)] = []
        var count = 0
        for group in groups {
            if count < limit { result.append((group.key, group.value.prefix(limit - count))) }
            count += group.value.count
            if count > limit { break }
        }
        return (result, limit, count > limit)
    }

    private func itemRow(_ item: SpaceItem, design: NativeAppDesign?) -> some View {
        let favorite = model.choices.favorites.contains(item.id)
        return HStack(alignment: .top, spacing: 8) {
            Button {
                model.itemPosition.remember(item.id)
                model.show(.item(item.id))
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    VaporMarkdownPreview(item.values.title, size: 15, role: .heading)
                    ForEach(design?.fields ?? [.author, .note, .tag], id: \.self) { field in
                        if !item.value(field).isEmpty {
                            NativeAppFieldText(field: field, value: item.value(field), compact: true)
                                .lineLimit(2).foregroundStyle(VaporTheme.inkMuted)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .markdownRowActions()
            .multilineTextAlignment(.leading)
            .accessibilityIdentifier("vapor.spaces.item")
            Button { model.customize(favorite: item.id) } label: {
                VaporGlyphIcon(glyph: .pin, size: 15)
                    .foregroundStyle(favorite ? VaporTheme.accent : VaporTheme.inkMuted)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(favorite ? "Remove favorite" : "Favorite")
        }
        .padding(design?.layout == .cards ? 12 : 0)
        .background(design?.layout == .cards ? VaporTheme.fieldBg : Color.clear, in: RoundedRectangle(cornerRadius: 10))
        .vaporListRow(item.id)
    }

    // spec[impl shared-space.reader]
    @ViewBuilder func reader(_ item: SpaceItem, in space: SpaceDetail) -> some View {
        caption("\(space.name) · \(item.authorLabel) · Revision \(item.revision)")
        values(item.values)
        if !space.archived {
            HStack(spacing: 10) {
                if item.author == space.me {
                    action("Edit") { model.show(.edit(item.id)) }
                }
                if item.author == space.me || space.owner {
                    action("Delete", .destructive) { model.prepare(.delete(item)) }
                }
            }
        }
        VaporHairline(subtle: true)
        explanation("Share this address with other members.")
        copyable(SpaceAddress(space: space.id, item: item.id).text, label: "Copy address")
    }

    @ViewBuilder func editor(_ item: SpaceItem?) -> some View {
        if let saved = model.changedItem {
            heading("Latest version")
            values(saved.values)
            VaporHairline(subtle: true)
            heading("Your draft")
        }
        if item == nil, model.draft == NativeAppValues(), apps.snapshot?.apps.contains(where: { !$0.items.isEmpty }) == true {
            action("Copy from Apps") { model.show(.copy(nil)) }
        }
        field("Title", $model.draft.title, "Up to 120 characters", role: .code)
        field("Note", $model.draft.note, "Optional, up to 1,500 characters", lines: 12, role: .code)
        field("Link", $model.draft.url, "https://", role: .code)
        field("Date", $model.draft.date, "YYYY-MM-DD")
        field("Tag", $model.draft.tag, "Optional, up to 40 characters")
        let values = model.draft.trimmed
        action("Review", .inverted) {
            model.prepare(item.map { .edit($0, values) } ?? .add(values))
        }
        .disabled(!valid(values.title, 120) || values.note.utf16.count > 1500 || values.tag.utf16.count > 40
                  || values.url.utf16.count > 1024 || values.date.utf16.count > 10)
        .accessibilityIdentifier("vapor.spaces.review")
    }

    // spec[impl shared-space.post.preview]
    // Review the source of every contribution, including link captions
    // and destinations. Only the reader interprets the Markdown.
    @ViewBuilder func values(_ fields: NativeAppValues, reviewing: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if reviewing {
                Text(verbatim: markdownSource(source: fields.title)).font(VaporFont.code(14))
            } else {
                VaporMarkdown(fields.title, size: 15, isTitle: true)
            }
            ForEach(NativeAppDesign.Field.allCases, id: \.self) { field in
                if field != .author, !fields[field].isEmpty {
                    caption(field.label)
                    if reviewing {
                        Text(verbatim: markdownSource(source: fields[field])).font(VaporFont.code(13))
                    } else {
                        NativeAppFieldText(field: field, value: fields[field]).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder func copyFromApps(_ id: String?) -> some View {
        explanation("Choose one item. Review every field before posting a copy.")
        if let app = apps.snapshot?.app(id) {
            ForEach(app.items) { item in
                row(subtitle: "", run: { model.copy(item.values) }) {
                    VaporMarkdownPreview(item.values.title, size: 15, role: .heading)
                }
                .markdownRowActions()
            }
        } else {
            ForEach(apps.snapshot?.apps ?? []) { app in
                if !app.items.isEmpty { row(app.view.name, "") { model.show(.copy(app.id)) } }
            }
        }
    }

    @ViewBuilder func designs(_ space: SpaceDetail) -> some View {
        let designs = apps.snapshot?.apps ?? []
        heading("Your view")
        explanation("Your view and favorites stay on this device. Open any item to read all its fields.")
        let selected = apps.snapshot?.app(model.choices.designID)
        row("Built-in list", selected == nil ? "Selected" : "") {
            model.customize()
            model.show(.list)
        }
        ForEach(designs) { app in
            row(app.view.name, app.id == selected?.id ? "Selected" : app.view.layout.label) {
                model.customize(design: app.id)
                model.show(.list)
            }
        }
        if !space.offers.isEmpty {
            VaporHairline(subtle: true)
            heading("Offered designs")
            ForEach(space.offers) { offer in
                row("Review design", "From \(offer.authorLabel)") {
                    Task { await model.previewOffer(offer, apps: apps) }
                }
            }
        }
        if !space.archived && !designs.isEmpty {
            VaporHairline(subtle: true)
            heading("Offer a design")
            explanation("Members can choose to install it. Your personal items stay here.")
            ForEach(designs) { app in
                row(app.view.name, "Version \(app.view.version)") {
                    Task { await model.previewDesign(app, apps: apps) }
                }
            }
        }
    }
}
