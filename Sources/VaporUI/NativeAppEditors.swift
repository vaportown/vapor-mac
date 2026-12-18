// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

extension NativeAppsPage {
    @ViewBuilder func compare(_ conflict: NativeAppsModel.Conflict) -> some View {
        explanation(conflict.canKeep
                ? "Another window made changes. Keep your draft to edit it before saving."
                : "The saved version changed or was removed. Copy any text you want to keep.")
        if conflict.canKeep {
            Button("Keep my draft") { model.finishComparison(keepDraft: true) }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted))
        }
        caption("Your draft")
        Text(verbatim: conflict.draft).font(VaporFont.code(14)).textSelection(.enabled)
        if let saved = conflict.saved {
            VaporHairline(subtle: true)
            caption("Saved version")
            Text(verbatim: saved).font(VaporFont.code(14)).textSelection(.enabled)
        }
        Button("Discard my draft") { model.finishComparison(keepDraft: false) }
            .buttonStyle(VaporActionButtonStyle(variant: .destructive))
    }

    @ViewBuilder func itemEditor(_ app: NativeApp) -> some View {
        labeled(app.view.itemLabel, .title) {
            TextField("Title", text: $model.values.title).font(VaporFont.code(14))
                .onSubmit { saveItem(app) }
                .accessibilityIdentifier("vapor.apps.item.title")
        }
        ForEach(app.view.inputs, id: \.self) { field in
            labeled(field.label, .field(field)) {
                let binding = Binding(get: { model.values[field] }, set: { model.values[field] = $0 })
                if field == .note {
                    TextField("Optional", text: binding, axis: .vertical).lineLimit(2...14).font(VaporFont.code(14))
                } else {
                    TextField(field == .date ? "YYYY-MM-DD" : field == .url ? "https://" : "Optional", text: binding)
                        .font(field == .url ? VaporFont.code(14) : VaporFont.regular(14))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(field == .url ? .URL : .default)
                        #endif
                }
            }
        }
        if model.item != nil {
            Button("Delete item", action: model.confirmDeletion)
                .buttonStyle(VaporActionButtonStyle(variant: .destructive))
        }
    }

    func saveItem(_ app: NativeApp) {
        let values = model.values.trimmed
        guard !values.title.isEmpty else { return }
        let id = model.editingID
        Task { await model.apply(.save(app: app.id, id: id, values: values)) }
    }

    @ViewBuilder func designEditor(_ app: NativeApp) -> some View {
        if let draft = Binding($model.draft) {
            labeled("App name", .name) { TextField("Name", text: draft.name) }
            labeled("Item name", .itemLabel) { TextField("Item", text: draft.itemLabel) }
            caption("Layout")
            VStack(spacing: 0) {
                ForEach(NativeAppDesign.Layout.allCases, id: \.self) { layout in
                    Button { draft.wrappedValue.layout = layout } label: {
                        HStack {
                            Text(layout.label)
                            Spacer()
                            if draft.wrappedValue.layout == layout {
                                VaporGlyphIcon(glyph: .check, size: 14).foregroundStyle(VaporTheme.accent)
                            }
                        }
                        .frame(minHeight: PanelChoice.rowHeight(38)).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(draft.wrappedValue.layout == layout ? .isSelected : [])
                    .accessibilityIdentifier("vapor.apps.layout.\(layout.rawValue)")
                    VaporHairline(subtle: true)
                }
            }
            caption("Show with the title")
            ForEach(NativeAppDesign.Field.allCases, id: \.self) { field in
                Toggle(field.label, isOn: Binding(
                    get: { draft.wrappedValue.fields.contains(field) },
                    set: { show in
                        draft.wrappedValue.fields.removeAll { $0 == field }
                        if show { draft.wrappedValue.fields.append(field) }
                    }
                )).toggleStyle(VaporToggleStyle())
            }
            if !app.mine { explanation("Changes apply to your copy. Choose Suggest edits to send changes to the publisher.") }
            VaporHairline(subtle: true)
            Button("Edit source", action: model.editSource)
                .buttonStyle(VaporActionButtonStyle())
            if !app.history.isEmpty {
                Button("History", action: model.history).buttonStyle(VaporActionButtonStyle())
            }
            Button("Delete app", action: model.confirmDeletion)
                .buttonStyle(VaporActionButtonStyle(variant: .destructive))
        }
    }

    @ViewBuilder var sourceEditor: some View {
        explanation("Edit the name, item name, layout, or fields. Keep the ID and version.")
        labeled("Design", .source) {
            TextField("Design", text: $model.source, axis: .vertical)
                .lineLimit(12...48).autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .font(VaporFont.code(12.5))
        }
    }

    @ViewBuilder func history(_ app: NativeApp) -> some View {
        explanation("Most recent first. Restoring a design keeps your items.")
        ForEach(Array(app.history.enumerated()), id: \.offset) { index, design in
            designSummary(design)
            Button("Restore design") {
                Task { await model.apply(.restore(app: app.id, index: index)) }
            }.buttonStyle(VaporActionButtonStyle())
            VaporHairline(subtle: true)
        }
    }

    @ViewBuilder func deletion(_ app: NativeApp) -> some View {
        let item = model.page == .deleteItem ? model.item : nil
        if let item {
            Text(verbatim: "Delete “\(item.values.title)” from this app?").font(VaporFont.reading(13))
        } else {
            Text(verbatim: "Delete “\(app.view.name)” and all its items from this device?").font(VaporFont.reading(13))
        }
        HStack(spacing: 10) {
            Button("Cancel", action: model.back).buttonStyle(VaporActionButtonStyle())
            Button("Delete") {
                Task {
                    if let item { await model.apply(.deleteItem(app: app.id, id: item.id)) }
                    else if model.page == .deleteApp { await model.apply(.deleteApp(app: app.id)) }
                }
            }.buttonStyle(VaporActionButtonStyle(variant: .destructive))
        }
    }

    func designSummary(_ design: NativeAppDesign) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(verbatim: design.name).font(VaporFont.bold(17))
            caption("\(design.itemLabel) · \(design.layout.label) · v\(design.version)")
            caption(design.value(.fields))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 10))
    }

    func choices(_ changes: [NativeAppDesign.Change], design: NativeAppDesign,
                 conflicts: [NativeAppDesign.Change]) -> some View {
        ForEach(changes, id: \.self) { change in
            Toggle(isOn: Binding(
                get: { model.selected.contains(change) },
                set: { if $0 { model.selected.insert(change) } else { model.selected.remove(change) } }
            )) {
                Text(verbatim: "\(change.label) · \(design.value(change))")
            }
            .toggleStyle(VaporToggleStyle())
            .disabled(conflicts.contains(change))
        }
    }

    // spec[impl app.revision.update]
    @ViewBuilder func review(_ info: NativeAppReview) -> some View {
        designSummary(info.definition)
        explanation(info.explanation)
        if !info.conflicts.isEmpty {
            Text(verbatim: "Keeping your edits to " + info.conflicts.map { $0.label.lowercased() }.joined(separator: ", ") + ".")
                .font(VaporFont.reading(13)).foregroundStyle(VaporTheme.warn)
        }
        if info.kind == .proposal {
            choices(info.changes, design: info.definition, conflicts: info.conflicts)
        } else if !info.changes.isEmpty {
            ForEach(info.changes, id: \.self) { change in
                Text(verbatim: "\(change.label) · \(info.definition.value(change))")
            }
        }
        HStack(spacing: 10) {
            Button(info.confirm) { Task { await model.accept() } }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                .disabled(info.kind == .proposal && model.selected.isEmpty)
                .accessibilityIdentifier("vapor.apps.confirm")
            Button(model.details ? "Hide details" : "Details") { model.details.toggle() }
                .buttonStyle(VaporActionButtonStyle())
        }
        if model.details {
            VaporHairline(subtle: true)
            caption(info.kind == .suggest || info.kind == .proposal ? "Contributor" : "Publisher")
            selectable(info.publisher)
            caption("SHA-256")
            selectable(info.digest)
            caption("Design")
            if let json = try? info.definition.source { selectable(json) }
        }
    }

    private func selectable(_ text: String) -> some View {
        Text(verbatim: text).font(VaporFont.code(12)).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private extension NativeAppReview {
    var explanation: String {
        switch kind {
        case .share:
            "Anyone with the file can reuse and share this design. Your items stay here. Only the publisher can share a new version."
        case .suggest:
            "The file contains the selected edits for this version. Your other changes and items stay here."
        case .add:
            "This app starts empty on your device. You can edit your copy and share the original design."
        case .update:
            "Updating keeps your items, favorites, and personal edits. You can share the new design."
        case .proposal:
            "Choose which edits to keep in your draft. Share the app when you want to send a new version."
        }
    }

    var confirm: String {
        switch kind {
        case .share: "Share app"
        case .suggest: "Share edits"
        case .add: "Add app"
        case .update: "Update app"
        case .proposal: "Apply edits"
        }
    }
}
