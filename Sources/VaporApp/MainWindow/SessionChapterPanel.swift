// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Read projected summaries for the selected local task, expanding only the chosen chapter.
struct SessionChapterPanel: View {
    let request: SessionChapterRequest
    let updatedAt: UInt64
    var load: (SessionChapterRequest) async throws -> SessionChapters? = Self.read
    @State private var result: SessionChapters?
    @State private var expanded: Int?
    @State private var failed = false
    @State private var unavailable = false
    @State private var retry = 0

    private struct ReadKey: Hashable {
        let request: SessionChapterRequest
        let updatedAt: UInt64
        let retry: Int
    }

    private static func read(_ request: SessionChapterRequest) async throws -> SessionChapters? {
        let bytes = try await CloudHostLinker.runInstalledCLI(arguments: ["history", "chapters", "--query-stdin"],
            input: try JSONEncoder().encode(request), endpoint: .defaultLocal, timeout: .seconds(45))
        return try request.read(bytes)
    }

    private var key: ReadKey {
        var copy = request
        copy.expand = expanded
        return ReadKey(request: copy, updatedAt: updatedAt, retry: retry)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let result {
                SessionChapterList(result: result, expanded: $expanded, refresh: { retry += 1 })
            }
            if unavailable {
                Text("Chapter history is unavailable for this session.")
                    .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            }
            if failed || unavailable {
                Button("Reload chapter history") { expanded = nil; retry += 1 }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            }
        }
        .foregroundStyle(VaporTheme.ink)
        .task(id: key) {
            let read = key
            failed = false
            unavailable = false
            do {
                let page = try await load(read.request)
                try Task.checkCancellation()
                if let prior = result, let page, prior.trailSessionID != page.trailSessionID {
                    expanded = nil
                }
                result = page
                unavailable = page == nil
                if let expanded, page?.chapters.contains(where: { $0.first == expanded }) != true {
                    self.expanded = nil
                }
            } catch {
                if !Task.isCancelled {
                    failed = true
                    result = nil
                }
            }
        }
    }

}


struct SessionChapterList: View {
    let result: SessionChapters
    @Binding var expanded: Int?
    var refresh: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(result.source == .activity ? "Recorded activity" : "Chapter summaries")
                    .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
                Spacer()
                if let refresh {
                    Button(action: refresh) { Image(systemName: "arrow.clockwise").frame(width: 28, height: 28) }
                        .buttonStyle(.plain)
                        .help("Reload chapter history")
                        .accessibilityLabel("Reload chapter history")
                }
            }
            ForEach(result.chapters, id: \.first) { chapter in
                let open = expanded == chapter.first
                Button {
                    expanded = open ? nil : chapter.first
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        VaporGlyphIcon(glyph: open ? .chevronDown : .chevronRight, size: 12)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(chapterLabel(chapter, current: chapter.first == result.chapters.last?.first))
                                .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                            Text(verbatim: chapter.summary).font(VaporFont.regular(13))
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(open ? "Hide turn summaries" : "Show turn summaries")
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                if open {
                    if let turns = chapter.turns {
                        ForEach(turns, id: \.turn) { turn in turnRow(turn, latest: false) }.padding(.leading, 19)
                    } else { ProgressView().controlSize(.small).padding(.leading, 19) }
                }
            }
            if let latest = result.latest,
               !result.chapters.contains(where: { $0.first == expanded && $0.turns?.contains(where: { $0.exchangeID == latest.exchangeID }) == true }) {
                turnRow(latest, latest: true)
            }
            if let pending = result.pendingFrom {
                Text("Awaiting summaries from turn \(pending).")
                    .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chapterLabel(_ chapter: SessionChapters.Chapter, current: Bool) -> String {
        let range = chapter.first == chapter.last ? "Turn \(chapter.first)" : "Turns \(chapter.first)–\(chapter.last)"
        return current ? "Current chapter · " + range : range
    }

    private func turnRow(_ turn: SessionChapters.Turn, latest: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(latest ? "Latest turn · \(turn.turn)" : "Turn \(turn.turn)")
                .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            Text(verbatim: turn.summary).font(VaporFont.regular(13)).textSelection(.enabled)
        }
    }
}
