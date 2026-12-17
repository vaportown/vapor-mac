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
    @State private var offset = 0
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
            VaporSmoothScrollView(wheelTargetsViewport: true) {
                VStack(alignment: .leading, spacing: 8) {
                    if current == nil { controls }
                    if let warning { Text(verbatim: warning).font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn) }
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
        .onChange(of: filter.format) { _, _ in filter.offset = 0 }
        .onChange(of: filter.kept) { _, _ in filter.offset = 0 }
        .onChange(of: meaning) { _, _ in filter.offset = 0 }
        .task(id: request) { await load(request) }
        .task(id: pending) { if let pending { await apply(pending) } }
    }

    private var validQuery: Bool {
        query.utf8.count <= 512 && query.split(whereSeparator: \.isWhitespace).count <= 16
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            LinkCaptureControls(source: source, scope: subject) { open($0) }
            if !validQuery { Text("Use up to 16 words and 512 bytes.").font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn) }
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
                        VaporMarkdownPreview(hit.item.title, size: 13, role: .heading).lineLimit(2)
                    }
                    Text(verbatim: [hit.item.source, hit.item.label, hit.page.map { "Page \($0)" }]
                        .compactMap { $0 }.joined(separator: " · ")).lineLimit(1).foregroundStyle(VaporTheme.inkMuted)
                    if !hit.headings.isEmpty {
                        // The index keeps only visible heading text. It omits link targets and code delimiters.
                        Text(verbatim: hit.headings.joined(separator: " › "))
                            .lineLimit(1).foregroundStyle(VaporTheme.secondaryInk)
                    }
                    if !hit.excerpt.isEmpty {
                        VaporMarkdownPreview(hit.excerpt, end: hit.excerptEnd(mode: results.mode)).lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).markdownRowActions()
            .accessibilityIdentifier("vapor.links.item." + hit.item.id)
        }
        HStack {
            if filter.offset > 0 { Button("Previous") { filter.offset -= filter.limit } }
            if results.hits.count == filter.limit { Button("Next") { filter.offset += filter.limit } }
        }
    }

    @ViewBuilder private func confirmation(_ entry: PanelLibrary.Item, change: Change) -> some View {
        if change == .forget {
            Text(entry.kept ? "Remove this link and its pending edits from this conversation?" : "Discard this suggestion?").font(VaporFont.reading(12))
        } else if entry.proposal_for != nil {
            Text("Compare both versions below. Applying replaces the saved title, summary, and Markdown.").font(VaporFont.reading(12))
        } else {
            Text("Review the source and Markdown below before saving this suggestion.").font(VaporFont.reading(12))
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

    /// Preserve the entire Markdown source. Limit preview lines after parsing,
    /// so the compact and expanded reader always use the same destinations.
    static func summary(_ text: String, expanded: Bool) -> (prose: SessionDisplay.Prose, toggle: String?) {
        let prose = SessionDisplay.Prose.turn(text)
        guard text.utf8.count > 220 || text.contains("\n") else { return (prose, nil) }
        if SessionChapters.isExcerpt(text) {
            return (prose, expanded ? "Collapse excerpt" : "Full excerpt")
        }
        return (prose, expanded ? "Collapse summary" : "Full summary")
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
                if !proposal.replaces(original) { Text("The saved version changed. Ask for a new edit.").font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn) }
            } else {
                Text("The saved version isn’t available to compare.").font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn)
            }
        }
        if raw {
            // Review the exact proposal before accepting it. A caption can conceal a different URL.
            Text(verbatim: item.title).font(VaporFont.code(14)).textSelection(.enabled)
            Text(verbatim: item.url).font(VaporFont.code(12)).textSelection(.enabled)
            if !item.summary.isEmpty {
                Text(verbatim: item.summary).font(VaporFont.code(12)).textSelection(.enabled)
            }
        } else {
            VaporMarkdownPreview(item.title, size: 15, role: .heading, selectable: true).textSelection(.enabled)
            MarkdownAddress(source: item.url)
            if !item.summary.isEmpty {
                // spec[impl library.reader.summary]
                let (prose, toggle) = Self.summary(item.summary, expanded: fullSummary)
                if fullSummary {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(SessionChapters.isExcerpt(item.summary) ? "Excerpt" : "✦ Summary")
                            .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
                        VaporMarkdown(prose.source, size: 13)
                    }
                } else {
                    VaporMarkdownPreview(prose.source, size: 13, prefix: prose.prefix, selectable: true)
                        .lineLimit(toggle == nil ? nil : 4).textSelection(.enabled)
                }
                if let label = toggle {
                    Button(label) { fullSummary.toggle() }
                        .accessibilityIdentifier("vapor.links.expand")
                }
            }
        }
        VaporActionRow {
            if item.format == "pdf" {
                Button("Previous page") { page = max(0, index - 1) }.disabled(index == 0)
                Text("Page \(index + 1) of \(pages.count)")
                Button("Next page") { page = index + 1 }.disabled(index + 1 >= pages.count)
            }
            if confirm != .keep {
                Button(raw ? "Read" : "Markdown") { raw.toggle() }
                    .accessibilityIdentifier("vapor.links.source")
            }
        }
        if pages[index].isEmpty {
            Text(item.markdown.isEmpty ? "Only the address is saved. Ask an agent to add the article or a summary." : "No text on this page.").font(VaporFont.reading(12))
        } else if raw {
            Text(verbatim: String(pages[index].prefix(8192 + offset)))
                .font(VaporFont.code(13)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if pages[index].count > offset + 8192 { Button("Show more") { offset += 8192 } }
        } else {
            VaporMarkdown(pages[index])
        }
    }

    private func search() {
        guard validQuery else { return }
        filter.q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        filter.offset = 0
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
        offset = 0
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
                if !Task.isCancelled, request == key { results = rows }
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
