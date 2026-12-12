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
    @State private var confirmDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if itemID != nil || message != nil {
                VaporFormGroup("Shared with Vapor") {
                    if let item {
                        let occupied = item.capture != nil && draft.body.capture != nil && item.id != draft.appliedShareID
                        if let capture = item.capture {
                            CapturePreview(capture: capture).id(item.id).privacySensitive()
                            if occupied { Text("Remove the draft attachment to add this file.").font(IOSType.meta) }
                        } else {
                            Text(verbatim: String(item.body.prefix(1200))).lineLimit(5)
                        }
                        if let email = store.accountEmail {
                            Text("Add to your draft for \(email).").font(IOSType.meta)
                        }
                        Button("Add to draft") { accept(item.id) }.buttonStyle(.ios(.primary))
                            .disabled(occupied)
                            .accessibilityIdentifier("vapor.share.add")
                    }
                    if let message {
                        Text(message).font(IOSType.meta)
                        Button("Try again", action: refresh).buttonStyle(.ios(.secondary))
                    }
                    if itemID != nil, itemID != draft.appliedShareID {
                        Button("Discard shared item") { confirmDiscard = true }.buttonStyle(.ios(.secondary))
                    }
                }
            }
        }
        .onAppear(perform: refresh)
        .onChange(of: phase) { _, value in if value == .active { refresh() } }
        .confirmationDialog("Discard this shared item from this device?", isPresented: $confirmDiscard) {
            Button("Discard shared item", role: .destructive, action: discard)
            Button("Cancel", role: .cancel) {}
        }
    }

    private func refresh() {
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

    private func discard() {
        guard store.currentDraft === draft, let scope = draft.shareDestination, let itemID,
              itemID != draft.appliedShareID else { return }
        do {
            try inbox.discard(itemID, for: scope)
            refresh()
        } catch { message = "This item could not be removed. Try again." }
    }
}
