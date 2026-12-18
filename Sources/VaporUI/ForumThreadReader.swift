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
    var matches: SavedForumMatches? = nil
    var anchor: ForumThreadPreview.Cursor? = nil
    var onInvalidRead: (() -> Void)? = nil

    @State private var visiblePages = 1
    @State private var showAll = false
    @State private var readingHost = false
    @State private var previews: [ForumThreadPreview] = []
    @State private var formattedDocuments = 0
    @State private var visited: Set<ForumThreadPreview.Cursor> = []
    @State private var attempt = 0
    @State private var failed = false

    var body: some View {
        if !readingHost && anchor == nil {
            let filtering = matches != nil && !showAll
            let pages = snapshot.postPages(for: thread, matches: filtering ? matches : nil)
            let visible = pages.prefix(visiblePages)
            if matches != nil {
                HStack(spacing: 8) {
                    Text(filtering ? (pages.isEmpty ? "Matching posts unavailable" : "Matching posts") : "Saved posts")
                        .font(VaporFont.bold(13))
                        .foregroundStyle(VaporTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    FieldPageButton(filtering ? "All saved posts" : "Show matches") {
                        visiblePages = 1
                        showAll.toggle()
                        scroll.scrollToTop(animated: false)
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .accessibilityIdentifier("vapor.forum.toggleMatches")
                }
            }
            // The snapshot covers at most 100 threads and 200 posts. A project panel
            // can also discard rows for threads outside its window.
            if !filtering, let client, client.canReadForumThread(thread, hostId: hostId),
               pages.isEmpty || snapshot.posts.count >= 200 || snapshot.threads.count >= 100
                || thread.updatedAt > (pages.last?.last?.createdAt ?? 0) {
                FieldPageButton("Read host pages") { useHost(true) }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .accessibilityIdentifier("vapor.forum.hostPages")
            }
            ForEach(visible.flatMap { $0 }) { post in
                card(author: post.authorLabel) {
                    ForumPostBody(source: post.bodyMd)
                    PublicWorkflowLinks(text: post.bodyMd)
                    if let postActions { postActions(post) }
                }
            }
            if visiblePages < pages.count {
                VaporPageFooter("More posts", limit: $visiblePages, step: 1)
                    .accessibilityIdentifier("vapor.forum.nextBelow")
            }
            confirmation(visible: visible.flatMap { $0.map(\.id) })
        } else if let client {
            VStack(alignment: .leading, spacing: 10) {
                if anchor == nil {
                    Button("Saved posts") { useHost(false) }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .accessibilityIdentifier("vapor.forum.savedPosts")
                }
                if let last = previews.last {
                    Text("Read-only preview")
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                    // A long post may continue in another page. Its two
                    // read-only segments have the same post identifier.
                    ForEach(Array(previews.enumerated()), id: \.offset) { _, preview in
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
                    }
                    if let next = last.next {
                        let documents = previews.lazy.flatMap(\.posts).filter(\.rendersMarkdown).count
                        VaporNextPage("More replies", id: next,
                                      failure: "This page is unavailable. Older hosts and relays may return only the first page.",
                                      automatic: formattedDocuments == documents) {
                            try await append(client, from: next)
                        }
                        .accessibilityIdentifier("vapor.forum.nextBelow")
                    } else if previews.count == 1 {
                        Text("The host offered one page. Older hosts may omit replies.")
                            .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
                    }
                } else if failed {
                    Text("This page is unavailable. Try loading it again.")
                        .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn)
                    Button("Retry") { failed = false; attempt &+= 1 }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .onPreferenceChange(FormattedDocumentCount.self) { [count = $formattedDocuments] in
                count.wrappedValue = $0
            }
            .task(id: attempt) {
                guard previews.isEmpty, !failed else { return }
                // Only a continuation can pass an error to the inline retry button.
                try? await append(client, from: anchor)
            }
            confirmation(visible: previews.flatMap { $0.posts.map(\.id) })
        }
    }

    private func append(_ client: VaporClient, from start: ForumThreadPreview.Cursor?) async throws {
        let token = attempt
        func current() -> Bool {
            !Task.isCancelled && token == attempt && !failed && (readingHost || anchor != nil)
                && (previews.isEmpty ? anchor : previews.last?.next) == start
        }
        guard current() else { return }
        do {
            let first = anchor == nil && previews.count == 1 ? previews.first : nil
            let page = try await client.readForumThread(thread, hostId: hostId, start: start, firstPage: first)
            guard current() else { return }
            if let next = page.next, next == start || visited.contains(next) { throw VaporClientError.invalidResponse }
            if let start { visited.insert(start) }
            previews.append(page)
        } catch {
            guard current() else { return }
            if VaporClientError.canRetryRead(error) || error is ForumThreadPreview.RepeatedFirstPage {
                if !previews.isEmpty { throw error }
            } else {
                scroll.scrollToTop(animated: false)
                onInvalidRead?()
            }
            previews = []
            formattedDocuments = 0
            visited = []
            failed = true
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

    private func useHost(_ value: Bool) {
        attempt &+= 1
        previews = []
        formattedDocuments = 0
        visited = []
        failed = false
        readingHost = value
        scroll.scrollToTop(animated: false)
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
