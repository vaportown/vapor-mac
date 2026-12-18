// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// One transient search on the foreground share. Returning from a result
/// restores the filter and scroll offset. Closing search restores the reader.
// spec[impl library.reader.search]
struct IOSReadingSearch: View {
    let reader: NearbyReading.Reader
    let offer: NearbyReading.Offer
    let opening: UUID
    let current: @MainActor () -> Bool
    let close: () -> Void
    @Environment(\.scenePhase) private var phase
    @FocusState private var editing: Bool
    @State private var query = NearbyReading.Query()
    @State private var matches: (NearbyReading.Query, NearbyReading.Matches)?
    @State private var selected: NearbyReading.Matches.Hit?
    @State private var scroll = VaporScrollController()
    @State private var limit = 24

    private var active: Bool { phase == .active && current() && reader.opening == opening }

    var body: some View {
        VStack(spacing: 8) {
            if let selected, let article = reader.article {
                HStack {
                    Button("Results") { self.selected = nil }
                        .buttonStyle(.ios(.secondary))
                        .accessibilityIdentifier("ios.links.backToResults")
                    Spacer()
                    Text(title(selected)).font(IOSType.headline)
                }
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(verbatim: offer.title).font(IOSType.title)
                        let pages = article.markdown.components(separatedBy: "\u{c}")
                        if pages.indices.contains(selected.id) {
                            let page = pages[selected.id]
                            if !query.text.isEmpty, !page.hasPrefix(selected.excerpt) {
                                VaporMarkdownPreview(selected.excerpt, size: 14)
                                    .padding(10).background(VaporTheme.calloutBg)
                            }
                            IOSReadingPage(source: page, pdf: offer.pdf)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                HStack {
                    Text(offer.pdf ? "Search this PDF on iPhone" : "Search this article on iPhone")
                        .font(IOSType.headline)
                    Spacer()
                    Button("Back", action: close).buttonStyle(.ios(.secondary))
                        .accessibilityIdentifier("ios.links.closeSearch")
                }
                IOSSearchField(prompt: "Find in text", text: $query.text, focus: $editing, scope: "ios.links") {
                    editing = false
                }.padding(.horizontal, -IOSMetric.gutter)
                VaporSmoothScrollView(controller: scroll, initialOffsetY: scroll.verticalOffset) {
                    VStack(alignment: .leading, spacing: 10) {
                        choices
                        if let (submitted, results) = matches, submitted == query {
                            Text(label(results.mode)).font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                                .accessibilityIdentifier("ios.links.mode")
                            if results.hits.isEmpty {
                                Text("No matches. Try another phrase or filter.").font(IOSType.reading)
                            }
                            ForEach(results.hits.prefix(limit)) { hit in
                                Button {
                                    guard active, submitted == query else { return }
                                    editing = false
                                    selected = hit
                                } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(title(hit)).font(IOSType.headline)
                                        if hit.excerpt.isEmpty {
                                            Text("No saved text").font(IOSType.caption)
                                        } else {
                                            VaporMarkdownPreview(hit.excerpt, size: 14).lineLimit(3)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 8)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.ios(.secondary, fill: true))
                                .accessibilityIdentifier("ios.links.hit.\(hit.id + 1)")
                            }
                            if limit < results.hits.count {
                                Button("More pages") { limit += 24 }
                                    .buttonStyle(.ios(.secondary, fill: true))
                            }
                        } else {
                            Text("Searching…").font(IOSType.caption)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .task(id: query) { [query] in
            guard active, !Task.isCancelled else { return }
            matches = nil
            limit = 24
            scroll = VaporScrollController()
            if !query.text.isEmpty {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            guard active, let results = await reader.search(query, opening: opening), active,
                  query == self.query, !Task.isCancelled else { return }
            matches = (query, results)
        }
    }

    @ViewBuilder private var choices: some View {
        HStack {
            choice("Text", id: "text", selected: !query.meaning) { query.meaning = false }
            choice("Meaning", id: "meaning", selected: query.meaning) { query.meaning = true }
        }
        if offer.pdf {
            HStack {
                choice("All", id: "all", selected: query.filter == .all) { query.filter = .all }
                choice("With text", id: "withText", selected: query.filter == .text) { query.filter = .text }
                choice("No text", id: "blank", selected: query.filter == .blank) {
                    query.text = ""
                    query.filter = .blank
                }
            }
        }
    }

    private func choice(_ title: String, id: String, selected: Bool, _ choose: @escaping () -> Void) -> some View {
        Button(title) { editing = false; choose() }
            .buttonStyle(.ios(selected ? .primary : .secondary, fill: true))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("ios.links." + id)
    }

    private func title(_ hit: NearbyReading.Matches.Hit) -> String {
        offer.pdf ? "Page \(hit.id + 1)" : "Article"
    }

    private func label(_ mode: NearbyReading.Matches.Mode) -> String {
        switch mode {
        case .pages: return offer.pdf ? "Shared pages" : "Shared article"
        case .meaning: return "Closest passages by meaning"
        case .fallback: return "Meaning search unavailable for this text. Showing text matches."
        case .text: return "Text matches"
        }
    }
}
