// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

struct PromptHistoryImportSettings: View {
    let store: PoolStore
    var body: some View {
        if store.allowConnections, store.connectionMode == .local(.defaultLocal),
           store.daemonFeatures?.features.contains("history-hybrid-v1") == true,
           store.state.hosts.count == 1, let host = store.state.hosts.first?.hostId {
            ImportForm(model: store.promptHistoryImport, host: host, client: store.client)
        }
    }
}

private struct ImportForm: View {
    @Bindable var model: PromptHistoryImport
    let host: String
    let client: VaporClient
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                expanded.toggle()
            } label: {
                HStack {
                    Text("Prompt history on this Mac").font(VaporFont.regular(14))
                    Spacer()
                    VaporGlyphIcon(glyph: expanded ? .chevronDown : .chevronRight, size: 14)
                        .foregroundStyle(VaporTheme.inkMuted).accessibilityHidden(true)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded { form }
        }
        .onChange(of: host) { _, _ in model.reset() }
        .accessibilityIdentifier("vapor.settings.prompt-history")
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Choose dates to add past prompts from local sessions to search.")
            DatePicker("From", selection: $model.firstDay, in: ...Date(), displayedComponents: .date)
                .disabled(model.busy)
            DatePicker("Through", selection: $model.lastDay, in: model.firstDay...max(Date(), model.firstDay), displayedComponents: .date)
                .disabled(model.busy)
            switch model.phase(for: host) {
            case .idle: previewButton
            case .previewing: Text("Checking local sessions…")
            case .reviewing(_, let counts):
                Text(counts.changes == 1 ? "One proposed change to search history." : "\(counts.changes) proposed changes to search history.")
                unavailable(counts)
                if counts.changes > 0 {
                    Button("Import this date range") {
                        Task { await model.apply(on: host, run: runImport) }
                    }.buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                } else { previewButton }
            case .importing: Text("Importing local prompts. You can close Settings.")
            case .finished(_, let counts):
                Text(counts.changes == 1 ? "Updated one history entry." : "Updated \(counts.changes) history entries.")
                unavailable(counts)
                previewButton
            case .failed(_, let applying):
                Text(applying ? "Couldn’t confirm the import. Preview again to check which entries still need updating."
                              : "Couldn’t preview local history. Check that this Mac has the current Vapor host and CLI.")
                previewButton
            }
        }
        .font(VaporFont.regular(13))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 6)
    }

    private func runImport(_ window: PromptHistoryImport.Window, _ apply: Bool) async throws -> Data {
        try await CloudHostLinker.importPromptHistory(window, apply: apply, client: client)
    }

    private var previewButton: some View {
        Button("Preview import") {
            guard let window = PromptHistoryImport.Window(host: host, from: model.firstDay, through: model.lastDay, now: Date()) else { return }
            Task { await model.preview(window, run: runImport) }
        }.buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true)).disabled(model.busy)
    }

    @ViewBuilder private func unavailable(_ counts: PromptHistoryImport.Counts) -> some View {
        if counts.unavailable == 1 {
            Text("One entry is temporarily unavailable.")
        } else if counts.unavailable > 1 {
            Text("\(counts.unavailable) entries are temporarily unavailable.")
        }
    }
}
