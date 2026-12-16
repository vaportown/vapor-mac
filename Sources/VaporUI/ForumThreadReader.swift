// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// Keep the host's presentation separate from saved posts, including when the extension
/// supplies panel markup or a post spans multiple pages.
// spec[impl forum.view.documents]
struct ForumThreadReader: View {
    let thread: ForumThread
    let snapshot: ForumSnapshot
    let client: VaporClient?
    let hostId: String?
    let scroll: VaporScrollController
    let postActions: (@MainActor (ForumPost) -> AnyView)?
    let lastReply: ForumReplyReceipt?
    var anchor: ForumThreadPreview.Cursor? = nil

    @State private var index = 0
    @State private var trail: [ForumThreadPreview.Cursor?] = []
    @State private var preview: ForumThreadPreview?
    @State private var failed = false

    var body: some View {
        if trail.isEmpty, let anchor {
            ProgressView().controlSize(.small).onAppear { move(to: [anchor]) }
        } else if trail.isEmpty {
            let pages = snapshot.postPages(for: thread)
            let page = min(index, max(0, pages.count - 1))
            // The snapshot covers at most 100 threads and 200 posts. A project panel
            // can also discard rows for threads outside its window.
            if let client, client.canReadForumThread(thread, hostId: hostId),
               pages.isEmpty || snapshot.posts.count >= 200 || snapshot.threads.count >= 100
                || thread.updatedAt > (pages.last?.last?.createdAt ?? 0) {
                FieldPageButton("Read host pages") { move(to: [nil]) }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .accessibilityIdentifier("vapor.forum.hostPages")
            }
            if pages.count > 1 {
                HStack(spacing: 8) {
                    if page > 0 {
                        previous { move(to: page - 1) }
                    }
                    Text("Page \(page + 1) of \(pages.count)")
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                    if page + 1 < pages.count {
                        next { move(to: page + 1) }
                    }
                }
            }
            if !pages.isEmpty {
                ForEach(pages[page]) { post in
                    card(author: post.authorLabel) {
                        ForumPostBody(source: post.bodyMd)
                        PublicWorkflowLinks(text: post.bodyMd)
                        if let postActions { postActions(post) }
                    }
                }
            }
            if page + 1 < pages.count {
                next(footer: true) { move(to: page + 1) }
            }
            confirmation(visible: pages.isEmpty ? [] : pages[page].map(\.id))
        } else if let client {
            VStack(alignment: .leading, spacing: 10) {
                if anchor == nil {
                    Button("Saved posts") { move(to: []) }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .accessibilityIdentifier("vapor.forum.savedPosts")
                }
                HStack(spacing: 8) {
                    if trail.count > 1 {
                        previous { move(to: Array(trail.dropLast())) }
                    }
                    if let cursor = preview?.next {
                        next { move(to: trail + [cursor]) }
                    }
                }
                if let preview {
                    Text("Read-only preview · Page \(trail.count)")
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                    ForEach(preview.posts) { segment in
                        card(author: segment.author) {
                            // spec[impl markdown.rich.shared]
                            if segment.rendersMarkdown {
                                VaporMarkdown(segment.body, size: 13)
                            } else {
                                Text(verbatim: segment.body)
                                    .font(VaporFont.reading(13)).lineSpacing(3)
                                    .textSelection(.enabled)
                                    .foregroundStyle(VaporTheme.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    if let cursor = preview.next {
                        next(footer: true) { move(to: trail + [cursor]) }
                    } else if trail.count == 1 {
                        // An unanchored response without a cursor looks the same on older hosts.
                        Text("The host offered one page. Older hosts may omit replies.")
                            .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
                    }
                } else if failed {
                    Text(trail.count > 1
                         ? "This page is unavailable. Older hosts and relays may return only the first page."
                         : "The host couldn’t load this page. Return to saved posts and check your connection.")
                        .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.warn)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .task(id: trail) {
                let request = trail
                do {
                    let page = try await client.readForumThread(thread, hostId: hostId, start: request.last ?? nil)
                    try Task.checkCancellation()
                    guard request == trail else { return }
                    if let next = page.next, request.contains(next) { throw VaporClientError.invalidResponse }
                    preview = page
                } catch {
                    if !Task.isCancelled && request == trail { failed = true }
                }
            }
            confirmation(visible: preview?.posts.map(\.id) ?? [])
        }
    }

    @ViewBuilder private func confirmation(visible: [String]) -> some View {
        if let lastReply, lastReply.needsNotice(in: thread, visible: visible) {
            Text(lastReply.savedLocally ? "Reply saved on this device" : "Reply posted")
                .font(VaporFont.regular(12))
                .foregroundStyle(lastReply.savedLocally ? VaporTheme.inkMuted : VaporTheme.ok)
                .accessibilityIdentifier(lastReply.savedLocally ? "vapor.forum.replySaved" : "vapor.forum.replyPosted")
        }
    }

    private func move(to page: Int) {
        index = page
        scroll.scrollToTop(animated: false)
    }

    private func move(to path: [ForumThreadPreview.Cursor?]) {
        preview = nil
        failed = false
        trail = path
        scroll.scrollToTop(animated: false)
    }

    private func previous(_ action: @escaping () -> Void) -> some View {
        FieldPageButton("Previous", action: action)
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .accessibilityIdentifier("vapor.forum.previous")
    }

    private func next(footer: Bool = false, _ action: @escaping () -> Void) -> some View {
        FieldPageButton("Next", action: action)
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .accessibilityIdentifier(footer ? "vapor.forum.nextBelow" : "vapor.forum.next")
    }

    private func card<Body: View>(author: String, @ViewBuilder body: () -> Body) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(VaporTheme.accent).frame(width: 5.5, height: 5.5)
                Text(verbatim: author).font(VaporFont.bold(11.5)).foregroundStyle(VaporTheme.ink)
                Spacer()
            }
            body()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaporTheme.fieldBg))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5))
    }
}
