// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import SwiftUI
import VaporMacCore

/// Searching goes to this conversation's Mac only on submit. Keep the host's
/// read-only thread preview, with its page validation, for distant matches.
// spec[impl forum.page.search]
package struct ForumPostFinder: View {
    let scope: FieldSubject
    let client: VaporClient?
    let snapshot: ForumSnapshot
    let search: @Sendable (String, Bool) async throws -> ForumPostSearch
    @State private var phrase: String
    @State private var meaning = false
    @State private var attempt = 0
    @State private var results: ForumPostSearch?
    @State private var selected: ForumPostSearch.Hit?
    @State private var failure: String?
    @State private var pending = false
    @State private var scroll = VaporScrollController()

    package init(scope: FieldSubject, client: VaporClient?, snapshot: ForumSnapshot, phrase: String = "",
                 search: @escaping @Sendable (String, Bool) async throws -> ForumPostSearch) {
        self.scope = scope
        self.client = client
        self.snapshot = snapshot
        _phrase = State(initialValue: phrase)
        self.search = search
    }

    private func title(_ hit: ForumPostSearch.Hit) -> some View {
        VaporMarkdownPreview(hit.title, size: 13, role: .heading, end: hit.titleMayBeClipped ? .unverified : .complete)
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let results, let selected {
                HStack(spacing: 6) {
                    Button("Results") { self.selected = nil; scroll.scrollToTop(animated: false) }
                    title(selected).lineLimit(1)
                }
                VaporSmoothScrollView(controller: scroll) {
                    ForumThreadReader(thread: results.thread(selected), snapshot: snapshot, client: client,
                                      hostId: scope.host, scroll: scroll, postActions: nil, lastReply: nil,
                                      anchor: selected.cursor) {
                        guard self.selected?.id == selected.id else { return }
                        reset()
                        failure = "This post is unavailable. Search again for current matches."
                    }
                    .id(selected.id)
                }
            } else {
                HStack(spacing: 6) {
                    TextField("Search posts", text: $phrase)
                        .textFieldStyle(.plain).padding(6)
                        .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                        .onSubmit { submit() }
                    Button("Find") { submit() }.disabled(!valid || pending)
                        .accessibilityIdentifier("vapor.forum.find")
                }
                VaporActionRow {
                    VaporMiniSegmented(selection: $meaning, options: [
                        .init(id: false, label: "Text"), .init(id: true, label: "Meaning",
                                                              accessibilityId: "vapor.forum.meaning")
                    ])
                    if let results {
                        if meaning && results.mode == "lexical" { Text("Text matches only") }
                        if results.partial { Text("Partial results") }
                    }
                }
                VaporSmoothScrollView(controller: scroll) {
                    VStack(alignment: .leading, spacing: 8) {
                        if phrase.utf8.count > 512 {
                            Text("Use up to 512 bytes.").font(VaporFont.reading(12))
                        } else if pending {
                            Text("Searching posts…")
                        } else if let failure {
                            Text(failure).font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn)
                        } else if let results {
                            if results.hits.isEmpty { Text("No matching posts.") }
                            ForEach(results.hits) { hit in
                                Button {
                                    selected = hit
                                    scroll.scrollToTop(animated: false)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        title(hit).lineLimit(2)
                                        // The host takes a window, then folds whitespace. Even a short result can end mid-link.
                                        VaporMarkdownPreview(hit.snippet, size: 13, end: .unverified).lineLimit(3)
                                    }
                                    .padding(7).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).markdownRowActions()
                                .accessibilityIdentifier("vapor.forum.match." + hit.id)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .privacySensitive()
        .font(VaporFont.regular(12)).padding(10)
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .onChange(of: phrase) { _, _ in reset() }
        .onChange(of: meaning) { _, _ in reset() }
        .task(id: attempt) {
            guard pending else { return }
            let token = attempt
            do {
                let value = try await search(phrase, meaning)
                guard !Task.isCancelled, token == attempt else { return }
                results = value
            } catch {
                guard !Task.isCancelled, token == attempt else { return }
                failure = "Couldn’t search posts on this Mac. Return to Forum to filter loaded discussions."
            }
            pending = false
        }
    }

    private var valid: Bool { !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && phrase.utf8.count <= 512 }

    private func reset() {
        pending = false
        failure = nil
        attempt += 1
        results = nil
        selected = nil
    }

    private func submit() {
        guard valid, !pending else { return }
        reset()
        pending = true
        scroll.scrollToTop(animated: false)
    }
}
#endif
