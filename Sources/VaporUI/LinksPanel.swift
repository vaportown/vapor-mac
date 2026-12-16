// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import SwiftUI
import VaporMacCore

// spec[impl library.reader.open] spec[impl library.reader.markdown]
package struct LinksPanel: View {
    let source: PanelLibrary
    let subject: FieldSubject
    @State private var current: String?
    @State private var entry: PanelLibrary.Item?
    @State private var original: PanelLibrary.Item?
    @State private var results: PanelLibrary.Result?
    @State private var query = ""
    @State private var filter = PanelLibrary.Filter()
    @State private var meaning = false
    @State private var nextOffset: Int?
    @State private var visiblePages = 1
    @State private var page = 0
    @State private var showingOriginal = false
    @State private var fullSummary = false
    @State private var raw = false
    @State private var reload = 0
    @State private var confirm: Change?
    @State private var pending: Change?
    @State private var warning: String?

    private enum Change { case keep, forget }
    private struct Load: Hashable {
        let id: String?
        let revision: Int
        let filter: PanelLibrary.Filter
        let meaning: Bool
    }

    package init(source: PanelLibrary, subject: FieldSubject, target: String?) {
        self.source = source
        self.subject = subject
        _current = State(initialValue: target)
    }

    private var request: Load { Load(id: current, revision: reload, filter: filter, meaning: meaning) }

    package var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VaporActionRow(spacing: 6) {
                if current != nil {
                    Button("All links") { open(nil) }
                        .accessibilityIdentifier("vapor.links.back")
                } else {
                    TextField("Search links", text: $query).frame(minWidth: 104)
                        .textFieldStyle(.plain).padding(6)
                        .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
                        .onSubmit { search() }
                    Button("Search") { search() }.disabled(!validQuery)
                }
                if let entry, confirm == nil {
                    if !entry.kept {
                        Button("Review…") { raw = true; showingOriginal = false; confirm = .keep }
                            .disabled(entry.proposal_for != nil && original.map(entry.replaces) != true)
                            .accessibilityIdentifier("vapor.links.review")
                    }
                    Button("Forget…") { confirm = .forget }
                }
                Button("Refresh") { reload += 1 }
            }
            VaporSmoothScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if current == nil { controls }
                    if let warning { Text(verbatim: warning).foregroundStyle(VaporTheme.warn) }
                    if let entry {
                        if let confirm { confirmation(entry, change: confirm) }
                        reader(entry)
                    } else if let results, current == nil {
                        list(results)
                    } else if warning == nil {
                        Text(current == nil ? "Finding saved links…" : "Opening link…")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 6)
            }
            .id(request)
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .font(VaporFont.regular(12)).padding(10).privacySensitive()
        .disabled(pending != nil)
        .onChange(of: page) { visiblePages = 1 }
        .onChange(of: showingOriginal) { visiblePages = 1 }
        .task(id: request) { await load(request) }
        .task(id: pending) { if let pending { await apply(pending) } }
    }

    private var validQuery: Bool {
        query.utf8.count <= 512 && query.split(whereSeparator: \.isWhitespace).count <= 16
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            LinkCaptureControls(source: source, scope: subject) { open($0) }
            if !validQuery { Text("Use up to 16 words and 512 bytes.").foregroundStyle(VaporTheme.warn) }
            VaporActionRow {
                VaporMiniSegmented(selection: $filter.format, options: [
                    .init(id: nil, label: "All"), .init(id: "article", label: "Articles"), .init(id: "pdf", label: "PDFs")
                ])
                VaporMiniSegmented(selection: $filter.kept, options: [
                    .init(id: nil, label: "All"), .init(id: true, label: "Saved"), .init(id: false, label: "Suggestions")
                ])
            }
            VaporActionRow {
                VaporMiniSegmented(selection: $meaning, options: [
                    .init(id: false, label: "Text"), .init(id: true, label: "Meaning")
                ])
                if !filter.q.isEmpty, let results {
                    Text(results.mode == "semantic" ? "Semantic matches" : meaning ? "Text results only" : "Text matches")
                        .foregroundStyle(VaporTheme.inkMuted)
                }
            }
        }
    }

    @ViewBuilder private func list(_ results: PanelLibrary.Result) -> some View {
        if results.hits.isEmpty { Text(filter.q.isEmpty ? "No links in this view." : "No matches.") }
        ForEach(Array(results.hits.enumerated()), id: \.offset) { _, hit in
            Button { open(hit.item.id, page: (hit.page ?? 1) - 1) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        VaporGlyphIcon(glyph: hit.item.format == "pdf" ? .file : .external, size: 12)
                        Text(verbatim: hit.item.title).font(VaporFont.bold(13)).lineLimit(2)
                    }
                    Text(verbatim: [hit.item.source, hit.item.label, hit.page.map { "Page \($0)" }]
                        .compactMap { $0 }.joined(separator: " · ")).lineLimit(1).foregroundStyle(VaporTheme.inkMuted)
                    if !hit.headings.isEmpty {
                        Text(verbatim: hit.headings.joined(separator: " › ")).lineLimit(1).foregroundStyle(VaporTheme.secondaryInk)
                    }
                    if !hit.excerpt.isEmpty { Text(verbatim: hit.excerpt).lineLimit(2) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("vapor.links.item." + hit.item.id)
        }
        if let nextOffset {
            let key = request
            VaporNextPage("More links", id: nextOffset, failure: "Couldn’t load more links.") {
                do {
                    var next = key.filter
                    next.offset = nextOffset
                    let page = try await source.find(subject, filter: next, semantic: key.meaning)
                    guard !Task.isCancelled, request == key, self.nextOffset == nextOffset else { return }
                    guard page.mode == results.mode else { throw VaporClientError.invalidResponse }
                    let combined = results.appending(page)
                    self.results = combined
                    self.nextOffset = page.hits.count == next.limit && combined.hits.count > results.hits.count
                        ? nextOffset + next.limit : nil
                } catch {
                    guard !Task.isCancelled, request == key else { return }
                    if VaporClientError.canRetryRead(error) { throw error }
                    self.results = nil
                    self.nextOffset = nil
                    warning = "Couldn’t verify the saved links. Refresh to check this host."
                }
            }
        }
    }

    @ViewBuilder private func confirmation(_ entry: PanelLibrary.Item, change: Change) -> some View {
        if change == .forget {
            Text(entry.kept ? "Remove this link and its pending edits from this conversation?" : "Discard this suggestion?")
        } else if entry.proposal_for != nil {
            Text("Compare both versions below. Applying replaces the saved title, summary, and Markdown.")
        } else {
            Text("Review the source and Markdown below before saving this suggestion.")
        }
        HStack {
            Button("Cancel") { confirm = nil; showingOriginal = false }
                .accessibilityIdentifier("vapor.links.cancel")
            Button(change == .forget ? "Forget link" : entry.proposal_for == nil ? "Save link" : "Apply changes") {
                pending = change
            }
            .buttonStyle(VaporActionButtonStyle(variant: change == .forget ? .destructive : .secondary, compact: true))
            .accessibilityIdentifier("vapor.links.confirm")
        }
    }

    /// Host extracts quote source sentences. Only a generated summary gets a star.
    static func summary(_ text: String, expanded: Bool) -> (display: String, toggle: String?) {
        let compact = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let expandable = compact.count > 220 || text.contains("\n")
        let preview = String(compact.prefix(220)) + (compact.count > 220 ? "…" : "")
        let excerpt = SessionChapters.isExcerpt(text)
        let display = (excerpt ? "" : "✦ ") + (expanded ? text : preview)
        guard expandable else { return (display, nil) }
        if excerpt { return (display, expanded ? "Collapse excerpt" : "Full excerpt") }
        return (display, expanded ? "Collapse summary" : "Full summary")
    }

    @ViewBuilder private func reader(_ proposal: PanelLibrary.Item) -> some View {
        let item = showingOriginal ? original ?? proposal : proposal
        let pages = item.format == "pdf" ? item.markdown.components(separatedBy: "\u{c}") : [item.markdown]
        let index = min(page, pages.count - 1)
        if proposal.proposal_for != nil {
            if let original {
                VaporMiniSegmented(selection: $showingOriginal, options: [
                    .init(id: false, label: "Proposed edit"), .init(id: true, label: "Saved version")
                ]).onChange(of: showingOriginal) { _, _ in fullSummary = false }
                if !proposal.replaces(original) { Text("The saved version changed. Ask for a new edit.").foregroundStyle(VaporTheme.warn) }
            } else {
                Text("The saved version isn’t available to compare.").foregroundStyle(VaporTheme.warn)
            }
        }
        Text(verbatim: item.title).font(VaporFont.bold(15))
        Text(verbatim: item.url).foregroundStyle(VaporTheme.inkMuted).textSelection(.enabled)
        if !item.summary.isEmpty {
            let summary = Self.summary(item.summary, expanded: fullSummary)
            Text(verbatim: summary.display).textSelection(.enabled)
            if let label = summary.toggle { Button(label) { fullSummary.toggle() } }
        }
        VaporActionRow {
            if item.format == "pdf" {
                Button("Previous page") { page = max(0, index - 1) }.disabled(index == 0)
                Text("Page \(index + 1) of \(pages.count)")
                Button("Next page") { page = index + 1 }.disabled(index + 1 >= pages.count)
            }
            if confirm != .keep {
                Button(raw ? "Read" : "Markdown") { raw.toggle() }
            }
        }
        ForEach(index..<min(pages.count, index + visiblePages), id: \.self) { position in
            if position > index {
                VaporHairline(subtle: true)
                Text("Page \(position + 1) of \(pages.count)").foregroundStyle(VaporTheme.inkMuted)
            }
            if pages[position].isEmpty {
                Text(item.markdown.isEmpty ? "Only the address is saved. Ask an agent to add the article or a summary." : "No text on this page.")
            } else if raw {
                RawLinkPage(text: pages[position]).id(item.id)
            } else {
                VaporMarkdown(pages[position])
            }
        }
        if index + visiblePages < pages.count {
            VaporPageFooter("More pages", limit: $visiblePages, step: 1)
        }
    }

    private struct RawLinkPage: View {
        let text: String
        @State private var limit = 8_192

        var body: some View {
            Text(verbatim: String(text.prefix(limit)))
                .font(VaporFont.reading(13)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if text.count > limit { VaporPageFooter("More text", limit: $limit, step: 8_192) }
        }
    }

    private func search() {
        guard validQuery else { return }
        filter.q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        reload += 1
    }

    private func open(_ id: String?, page: Int = 0) {
        entry = nil
        original = nil
        confirm = nil
        current = id
        self.page = page
    }

    private func load(_ key: Load) async {
        entry = nil
        original = nil
        results = nil
        showingOriginal = false
        confirm = nil
        warning = nil
        nextOffset = nil
        visiblePages = 1
        fullSummary = false
        do {
            if let id = key.id {
                let value = try await source.read(subject, id: id)
                var saved: PanelLibrary.Item?
                if let target = value.proposal_for {
                    saved = try? await source.read(subject, id: target)
                }
                guard !Task.isCancelled, request == key else { return }
                raw = !value.kept
                original = saved
                entry = value
            } else {
                let rows = try await source.find(subject, filter: key.filter, semantic: key.meaning)
                if !Task.isCancelled, request == key {
                    results = rows
                    nextOffset = rows.hits.count == key.filter.limit ? key.filter.limit : nil
                }
            }
        } catch {
            if !Task.isCancelled, request == key { warning = "Couldn’t open the saved links. Check this host or refresh." }
        }
    }

    private func apply(_ action: Change) async {
        guard let entry else { pending = nil; return }
        defer { pending = nil }
        do {
            let saved = try await source.apply(subject, item: entry, original: original, forget: action == .forget)
            guard !Task.isCancelled else { return }
            open(saved?.id)
            reload += 1
        } catch {
            guard !Task.isCancelled else { return }
            open(current)
            warning = "Couldn’t confirm the change. Refresh and review the latest version before retrying."
        }
    }
}
#endif
