// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

struct ForumPostSessionActions: View {
    let post: ForumPost
    let store: PoolStore
    let menus: VaporOverlayCoordinator

    private var confirmation: ForumSessionConfirmation? {
        guard let confirmation = store.forumSessionConfirmation,
              confirmation.target.postID == post.id, confirmation.target.threadID == post.threadId else { return nil }
        return confirmation
    }

    private var unavailable: Bool {
        store.startingForumSession || store.forumUpdateFailed || store.forumConnection != store.currentForumConnection
    }

    var startMenuItem: VaporMenuItem {
        // A menu can stay open while the person changes Macs.
        let origin = store.forumConnection
        let visit = store.forumActionVisit
        return VaporMenuItem(id: "start", title: "Start a session from this post", accessibilityId: "vapor.forum.start") {
            guard !unavailable, origin == store.currentForumConnection, visit == store.forumActionVisit else { return }
            store.requestForumSession(from: post)
        }
    }

    var body: some View {
        if let confirmation {
            VStack(alignment: .leading, spacing: 8) {
                Text("Start a session in \(confirmation.target.project)?")
                    .font(VaporFont.bold(12))
                Text("Vapor will choose a harness and use fuel to work from this post.")
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.inkMuted)
                HStack {
                    Button("Cancel") { store.cancelForumSession(confirmation) }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    Button("Start session") {
                        Task { await store.confirmForumSession(confirmation) }
                    }
                    .disabled(unavailable)
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .accessibilityIdentifier("vapor.forum.start.confirm")
                }
            }
            .onDisappear { store.cancelForumSession(confirmation) }
        } else {
            HStack {
                Spacer()
                VaporMenuTrigger(id: "forum-post-\(post.id)", coordinator: menus, minWidth: 220, alignment: .trailing,
                                 accessibilityId: "vapor.forum.post.menu", items: {
                    [startMenuItem]
                }) { _, _ in
                    VaporGlyphIcon(glyph: .ellipsis, size: 16)
                        .frame(width: 28, height: 24)
                }
                .accessibilityLabel("Post actions")
                .disabled(unavailable)
            }
        }
    }
}
