// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporUI

struct ForumSessionTableProposal: View {
    let model: MainWindowModel
    let proposal: SessionTableLayout.Proposal
    @State private var reviewing = false

    var body: some View {
        if reviewing {
            SessionTableProposalReview(model: model, proposal: proposal, close: { reviewing = false })
        } else {
            Button("Review session table edit…") { reviewing = true }
                .buttonStyle(VaporActionButtonStyle(compact: true))
                .disabled(!model.canEditSessionTable)
                .accessibilityIdentifier("vapor.forum.reviewTableEdit")
        }
    }
}

struct SessionTableProposalReview: View {
    let model: MainWindowModel
    /// A Forum post supplies a parsed proposal. The Sessions table accepts a pasted batch.
    let proposal: SessionTableLayout.Proposal?
    let close: () -> Void
    @State private var source = ""
    @State private var pending: SessionTableLayout.Proposal?
    @State private var review: MainWindowModel.TableEditReview?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review session table edit").font(VaporFont.bold(16))
            if proposal == nil && review == nil {
                Text("Paste a Sessions edit batch from your chat.")
                TextEditor(text: $source)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 80, maxHeight: 120)
                    .accessibilityLabel("Session table edit JSON")
                    .accessibilityIdentifier("vapor.tableEdit.source")
                Button("Preview") {
                    if let edit = SessionTableLayout.Proposal(json: source) ?? .inPost(source) {
                        preview(edit)
                    } else {
                        message = "Enter a Sessions revision 1 batch with up to three column edits."
                    }
                }
                .disabled(source.isEmpty)
                .accessibilityIdentifier("vapor.tableEdit.preview")
            }
            if let review {
                if review.before == review.after {
                    Text("Your table already matches this edit.")
                } else {
                    Text("Changes on this Mac").font(VaporFont.bold(12))
                    change("Session heading", review.before.name, review.after.name)
                    change("Status heading", review.before.status, review.after.status)
                    change(review.before.showsProject ? "Project heading" : "Project heading (hidden)",
                           review.before.project, review.after.project)
                    if review.before.showsProject != review.after.showsProject {
                        change("Project column", "Visible", "Hidden")
                    }
                }
            }
            if let message { Text(message).foregroundStyle(VaporTheme.inkMuted) }
            HStack {
                Button("Cancel", action: close)
                Spacer()
                if let pending, let review, review.before != review.after {
                    Button("Apply to my table") {
                        if model.applyTableEdit(pending, reviewed: review) {
                            close()
                        } else {
                            preview(pending)
                            if self.review != nil { message = "Your columns changed. Review the updated preview." }
                        }
                    }
                    .accessibilityIdentifier("vapor.tableEdit.apply")
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(VaporFont.regular(12))
        .foregroundStyle(VaporTheme.ink)
        .background(VaporTheme.panelBg)
        .buttonStyle(VaporActionButtonStyle(compact: true))
        .onAppear { if let proposal { preview(proposal) } }
    }

    private func preview(_ edit: SessionTableLayout.Proposal) {
        pending = edit
        review = model.reviewTableEdit(edit)
        message = review == nil ? "This version of Vapor cannot edit your saved columns." : nil
    }

    @ViewBuilder private func change(_ property: String, _ before: String, _ after: String) -> some View {
        if before != after {
            VStack(alignment: .leading, spacing: 2) {
                Text(property).foregroundStyle(VaporTheme.inkMuted)
                Text(verbatim: "\(before) → \(after)").fixedSize(horizontal: false, vertical: true)
            }.accessibilityElement(children: .combine)
        }
    }
}
