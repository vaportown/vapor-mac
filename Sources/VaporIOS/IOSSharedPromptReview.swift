// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Views are recreated on a pairing change. The containing app chooses the destination.
struct IOSSharedPromptReview: View {
    let store: IOSPoolStore
    let draft: CurrentPromptDraft
    let inbox: PromptShareInbox
    @Environment(\.scenePhase) private var phase
    @State private var itemID: UUID?
    @State private var item: PromptShareInbox.Item?
    @State private var message: String?
    @State private var pendingDiscard: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if itemID != nil || message != nil {
                VaporFormGroup("Shared with Vapor") {
                    if let item {
                        let occupied = item.capture != nil && draft.body.capture != nil && item.id != draft.appliedShareID
                        if let capture = item.capture {
                            CapturePreview(capture: capture).id(item.id).privacySensitive()
                            if occupied { Text("Remove the draft attachment to add this file.").font(IOSType.caption) }
                        } else if item.kind == .link {
                            MarkdownAddress(source: item.body, size: 14, compact: true).lineLimit(5)
                        } else {
                            // Review exactly what will be inserted in the editor.
                            Text(verbatim: String(item.body.prefix(1200))).font(VaporFont.code(13)).lineLimit(5)
                        }
                        if let email = store.accountEmail {
                            Text("Add to your draft for \(email).").font(IOSType.caption)
                        }
                        Button("Add to draft") { accept(item.id) }.buttonStyle(.ios(.primary))
                            .disabled(occupied)
                            .accessibilityIdentifier("vapor.share.add")
                    }
                    if let message {
                        Text(message).font(IOSType.caption)
                        Button("Try again", action: refresh).buttonStyle(.ios(.secondary))
                    }
                    if let itemID, itemID != draft.appliedShareID {
                        Button("Discard shared item") { pendingDiscard = itemID }.buttonStyle(.ios(.secondary))
                    }
                }
            }
        }
        .onAppear(perform: refresh)
        .onChange(of: phase) { _, value in if value == .active { refresh() } }
        .confirmationDialog("Discard this shared item from this device?", isPresented: Binding(
            get: { pendingDiscard != nil },
            set: { if !$0 { pendingDiscard = nil } }
        ), presenting: pendingDiscard) { id in
            Button("Discard shared item", role: .destructive) { discard(id) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func refresh() {
        pendingDiscard = nil
        itemID = nil
        item = nil
        message = nil
        guard store.currentDraft === draft, let scope = draft.shareDestination else { return }
        do {
            itemID = try PromptShareTransfer.next(in: inbox, draft: draft)
            if let itemID { item = try inbox.read(itemID, for: scope) }
        } catch { message = "The shared item could not be read. Unlock this device and try again." }
    }

    private func accept(_ id: UUID) {
        guard store.currentDraft === draft else { return }
        do {
            try PromptShareTransfer.append(id, from: inbox, to: draft)
            refresh()
        } catch { message = "The transfer is unfinished. Your selection stays on this device. Try adding it again." }
    }

    private func discard(_ id: UUID) {
        guard store.currentDraft === draft, itemID == id else { return }
        do {
            try PromptShareTransfer.discard(id, from: inbox, draft: draft)
            refresh()
        } catch { message = "This item could not be removed. Try again." }
    }
}
