// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// Device-only entries are available even if the host is offline or does not keep history.
public struct VaporDraftHistory: View {
    private let draft: CurrentPromptDraft
    private let canEdit: () -> Bool
    @State private var expanded: CurrentPromptDraft.Previous?

    public init(draft: CurrentPromptDraft, canEdit: @escaping () -> Bool) {
        self.draft = draft
        self.canEdit = canEdit
    }

    public var body: some View {
        ForEach(CurrentPromptDraft.Previous.allCases, id: \.self) { kind in
            if let preview = draft.previous(kind) {
                let item = preview.body
                let sent = kind == .submitted
                let open = expanded == kind
                #if os(iOS)
                let minimum: CGFloat = 44
                #else
                let minimum: CGFloat = open ? 22 : 44
                #endif
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        expanded = open ? nil : kind
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(sent ? "Last sent" : "Unsent draft")
                                Spacer()
                                VaporGlyphIcon(glyph: open ? .chevronDown : .chevronRight, size: 16)
                            }
                            .foregroundStyle(VaporTheme.inkMuted)
                            .font(VaporFont.regular(12))
                            if !open && !item.text.isEmpty {
                                VaporMarkdownPreview(item.text, size: 14)
                                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            }
                            ForEach(item.attachments.indices, id: \.self) { index in
                                Text(verbatim: item.attachments[index].displayName).lineLimit(1)
                            }
                            if item.capture != nil { Text("Includes a capture") }
                        }
                        .multilineTextAlignment(.leading)
                        .font(VaporFont.regular(14))
                        .foregroundStyle(VaporTheme.ink)
                        .frame(maxWidth: .infinity, minHeight: minimum, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .markdownRowActions()
                    .accessibilityIdentifier(sent ? "vapor.composer.history.submitted" : "vapor.composer.history.draft")
                    .accessibilityHint(open ? "Collapse preview" : "Read without changing your prompt")
                    if open {
                        if !item.text.isEmpty { VaporMarkdown(item.text, size: 14) }
                        Button(sent ? "Use a copy" : "Use draft") {
                            guard canEdit(), draft.use(preview) else { return }
                            expanded = nil
                        }
                        .accessibilityIdentifier(sent ? "vapor.composer.history.useSubmitted" : "vapor.composer.history.useDraft")
                        .buttonStyle(VaporActionButtonStyle())
                        .help("Open in the editor and keep your current draft. Nothing is sent.")
                        .disabled(!canEdit() || draft.hasMarkedText || draft.hasUnfinishedSpeech)
                        #if os(iOS)
                        .historyFrame(sent ? .submitted : .draft)
                        #endif
                    }
                    VaporHairline(subtle: true)
                }
            }
        }
    }
}
