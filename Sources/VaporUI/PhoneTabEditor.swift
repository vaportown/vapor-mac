// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(iOS)
import SwiftUI
import VaporMacCore

/// Capture the exact order when the person taps Edit. A handoff that
/// arrives or disappears during the edit must not be overwritten.
struct PhoneTabOptions: View {
    let reading: FieldForumReading
    let tab: ConversationPanel.Tab
    let current: () -> Bool
    @State private var edit: Edit?

    struct Edit: Identifiable {
        let id = UUID()
        let panel: ConversationPanel
        let tab: ConversationPanel.Tab
        let position: Int
    }

    var body: some View {
        // Editing a label or its position leaves the underlying page and
        // any unsaved Forum comment in place.
        Button {
            guard current(), let panel = reading.tabs, reading.tab == tab,
                  let position = panel.tabs.firstIndex(of: tab) else { return }
            edit = Edit(panel: panel, tab: tab, position: position)
        } label: {
            VaporGlyphIcon(glyph: .ellipsis, size: 16)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Edit " + tab.title + " tab")
        .accessibilityIdentifier("vapor.panel.edit")
        .sheet(item: $edit) { draft in
            PhoneTabEditor(edit: draft) { result in
                guard current(), !reading.folded, !reading.choosingApp,
                      reading.tabs == draft.panel, reading.tab == draft.tab else { return false }
                reading.chooseOnPhone(result)
                return true
            }
        }
    }
}

private struct PhoneTabEditor: View {
    let edit: PhoneTabOptions.Edit
    let save: (ConversationPanel) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var pinned: Bool
    @State private var position: Int
    @State private var stale = false
    @FocusState private var focus: String?

    init(edit: PhoneTabOptions.Edit, save: @escaping (ConversationPanel) -> Bool) {
        self.edit = edit
        self.save = save
        _title = State(initialValue: edit.tab.title)
        _pinned = State(initialValue: edit.tab.isPinned)
        _position = State(initialValue: edit.position)
    }

    var body: some View {
        let next = edit.panel.editingOnPhone(edit.tab, title: title, pinned: pinned, position: position)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Edit tab").font(VaporFont.bold(18))
                Spacer()
                Button("Cancel") { dismiss() }
                    .accessibilityIdentifier("vapor.panel.cancel")
                Button("Save") {
                    guard let next else { return }
                    if save(next) { dismiss() } else { stale = true }
                }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                .accessibilityIdentifier("vapor.panel.save")
                .disabled(next == nil || stale)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("Tab name").font(VaporFont.bold(14))
                        Spacer()
                        Button("Clear") { title = ""; focus = "name" }
                            .accessibilityLabel("Clear tab name")
                            .accessibilityIdentifier("vapor.panel.clear")
                            .disabled(title.isEmpty)
                    }
                    TextField("Tab name", text: $title)
                        .accessibilityIdentifier("vapor.panel.name")
                        .autocorrectionDisabled()
                        .vaporFormField("name", focus: $focus, inset: 8, radius: 6)
                        .onSubmit { focus = nil }
                    if stale {
                        Text("The tabs changed. Cancel and open the tab again.")
                    } else if focus == "name" || next == nil {
                        // Keep the scroll content the same height when the
                        // first letter enables Save under the open keyboard.
                        Text("Tab names use up to 64 characters on one line.")
                            .foregroundStyle(next == nil ? VaporTheme.ink : VaporTheme.inkMuted)
                            .accessibilityIdentifier("vapor.panel.name-guidance")
                    }
                    HStack {
                        Button(pinned ? "Unpin tab" : "Pin tab") { pinned.toggle() }
                            .accessibilityIdentifier("vapor.panel.pin")
                        Text(pinned ? "Pinned" : "Unpinned").foregroundStyle(VaporTheme.inkMuted)
                    }
                    Text("Tab \(position + 1) of \(edit.panel.tabs.count)")
                        .accessibilityIdentifier("vapor.panel.position")
                    HStack {
                        Button("Move earlier") { position -= 1 }
                            .disabled(position == 0)
                            .accessibilityIdentifier("vapor.panel.earlier")
                        Button("Move later") { position += 1 }
                            .disabled(position + 1 >= edit.panel.tabs.count)
                            .accessibilityIdentifier("vapor.panel.later")
                    }
                    Text("Pinned tabs stay on this iPhone while you’re connected. Unpinned tabs close when you leave the conversation.")
                        .foregroundStyle(VaporTheme.inkMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDismissesKeyboard(.interactively)
            if focus != nil { VaporFormKeyboard { focus = nil } }
        }
        .padding()
        .foregroundStyle(VaporTheme.ink)
        .background(VaporTheme.panelBg)
        .font(VaporFont.regular(14))
        .buttonStyle(VaporActionButtonStyle(compact: true))
    }
}
#endif
