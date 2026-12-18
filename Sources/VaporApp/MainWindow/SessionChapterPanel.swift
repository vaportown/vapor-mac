// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Read projected summaries for the selected local task, expanding only the chosen chapter.
struct SessionChapterPanel: View {
    let request: SessionChapterRequest
    let updatedAt: UInt64
    let summary: SessionSummary?
    var check: SessionSummaryCache.ReaderCheck?
    var fallbackTitle: String?
    var load: (SessionChapterRequest) async throws -> SessionChapters? = Self.read
    @State private var result: SessionChapters?
    @State private var confirmedTrail: String?
    @State private var conversationChanged = false
    @State private var displayedHead: SessionSummary.Head?
    @State private var expanded: Int?
    @State private var failed = false
    @State private var unavailable = false
    @State private var retry = 0
    @State private var reading = false

    private struct ReadKey: Equatable {
        let request: SessionChapterRequest
        let updatedAt: UInt64
        let retry: Int
        let head: SessionSummary.Head?
    }

    @concurrent static func read(_ request: SessionChapterRequest) async throws -> SessionChapters? {
        try Task.checkCancellation()
        let bytes = try await CloudHostLinker.runInstalledCLI(arguments: ["history", "chapters", "--query-stdin"],
            input: try JSONEncoder().encode(request), endpoint: .defaultLocal, timeout: .seconds(45))
        try Task.checkCancellation()
        return try request.read(bytes)
    }

    private var key: ReadKey {
        var copy = request
        copy.expand = expanded
        return ReadKey(request: copy, updatedAt: updatedAt, retry: retry, head: summary?.head)
    }

    private func project(_ page: SessionChapters?, head: SessionSummary.Head?) -> SessionChapterDisplay {
        SessionChapterDisplay(summary: summary, history: page, displayedHead: head, request: request)
    }

    // spec[impl session.timeline.chapter-reader] spec[impl session.timeline.live-history]
    // A verified batch puts the title in the session header. When only
    // the detail read can verify the conversation, keep its title here.
    private func currentTitle(in page: SessionChapters) -> String? {
        guard !request.tracksSummary, page.source == .summaries,
              let title = page.current?.title.map(TaskPresentation.oneLine),
              title != fallbackTitle.map(TaskPresentation.oneLine) else { return nil }
        return title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let display = project(result, head: displayedHead)
            if let history = display.history {
                SessionChapterList(result: history, request: request, expanded: $expanded, preview: display.preview,
                                   currentTitle: currentTitle(in: history), reply: summary?.replyExcerpt)
            } else if !conversationChanged && (display.chapter != nil || display.preview != nil || summary?.replyExcerpt != nil) {
                CurrentChapterText(display: display, request: request, reply: summary?.replyExcerpt)
            }
            if failed || unavailable {
                let unavailableText = expanded == nil
                    ? "Chapter history is unavailable for this session."
                    : "Earlier chapters are catching up."
                Text(failed ? "Couldn’t load chapter history." : unavailableText)
                    .font(VaporFont.reading(11)).foregroundStyle(VaporTheme.inkMuted)
                Button("Retry chapter history") {
                    // A malformed page or a replaced conversation needs a fresh overview.
                    if failed { expanded = nil }
                    retry += 1
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            }
        }
        .foregroundStyle(VaporTheme.ink)
        .privacySensitive()
        .environment(\.originalReadRevision, check?.eligible == true ? check?.revision : nil)
        // Returning to a row must not replay a tick that happened elsewhere.
        .onChange(of: check?.revision) { previous, _ in
            guard previous != nil, check?.eligible == true, !reading else { return }
            // The batch covers one collapsed chapter. Corrections to earlier
            // summaries and expanded turns can leave the latest chapter intact.
            if !request.tracksSummary || summary == nil || failed || unavailable ||
                expanded != nil || (result?.chapters.count ?? 0) > 1 {
                retry &+= 1
            }
        }
        .task(id: key) {
            let read = key
            reading = true
            defer { if key == read { reading = false } }
            let priorTurn = result?.pendingTurn?.turn
            if displayedHead != read.head {
                result = nil
                displayedHead = nil
            }
            failed = false
            unavailable = false
            do {
                let reply = try await load(read.request)
                try Task.checkCancellation()
                guard read == key else { return }
                // A Mission without a native facet depends on the first receipt
                // for this selection, including across reloads and expansions.
                if let confirmedTrail, let reply, confirmedTrail != reply.trailSessionID {
                    throw SessionChapterRequest.ReadFailure.conversationChanged
                }
                let page = project(reply, head: read.head).history
                if let page {
                    confirmedTrail = page.trailSessionID
                    conversationChanged = false
                    if let priorTurn, page.source == .summaries,
                       page.latestTurn?.turn ?? 0 >= priorTurn, page.pendingTurn?.turn != priorTurn, NSApp.isActive {
                        if let latest = page.latestTurn, SessionChapters.isStatus(latest.summary) {
                            AccessibilityNotification.Announcement(latest.summary).post()
                        } else {
                            AccessibilityNotification.Announcement("Turn \(priorTurn) summary ready").post()
                        }
                    }
                }
                result = page
                displayedHead = read.head
                unavailable = page == nil
                if page == nil {
                    // The compact batch can arrive before the corresponding history.
                    // Retain the requested number only. Retry still reads all text anew.
                    expanded = summary?.earlierChapterToRetry(read.request.expand, from: reply)
                }
            } catch {
                if !Task.isCancelled, key == read {
                    // Wait for a confirmed page or a new selection before
                    // reusing the compact row after a conversation change.
                    if case SessionChapterRequest.ReadFailure.conversationChanged = error {
                        conversationChanged = true
                    }
                    failed = true
                    result = nil
                    displayedHead = nil
                }
            }
        }
    }
}

struct SessionChapterList: View {
    let result: SessionChapters
    var request: SessionChapterRequest?
    @Binding var expanded: Int?
    let preview: SessionChapters.PendingTurn?
    var currentTitle: String?
    var reply: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 5) {
                let generated = result.latestTurn.map { SessionChapters.isGenerated($0.summary) } != false
                    && result.current.map { SessionChapters.isGenerated($0.summary) } != false
                if result.source == .summaries && generated { SummaryMark() }
                Text(result.source == .activity ? "Recorded activity" : (generated ? "Chapter summaries" : "Chapter history"))
            }
            .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
            if let current = result.current {
                let latest = result.latestTurn
                // For one recorded turn the outcome includes every chapter count.
                let repeatsCounts = result.source == .activity && current.last == 1 && latest != nil
                if !repeatsCounts { chapterRow(current, current: true) }
                if let reply {
                    LastReply(text: reply)
                } else if let latest {
                    turnRow(latest, label: result.source == .summaries ? "Latest turn" : "Latest activity")
                        .environment(\.latestSharedTurn, result.source == .summaries ? result : nil)
                }
            }
            // The visible batch is the lifetime of an original excerpt. If it
            // expires or is withdrawn, an older detail reply must not revive it.
            if let pending = result.pendingTurn, pending == preview {
                OriginalTurn(turn: pending)
            } else if let pending = result.pendingFrom {
                Text("No summary yet for turn \(pending).")
                    .font(VaporFont.reading(11)).foregroundStyle(VaporTheme.inkMuted)
            }
            if result.chapters.count > 1 {
                Text("Previous chapters")
                    .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
                    .accessibilityAddTraits(.isHeader)
                ForEach(result.chapters.dropLast().reversed(), id: \.first) { chapter in
                    chapterRow(chapter, current: false)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func chapterRow(_ chapter: SessionChapters.Chapter, current: Bool) -> some View {
        let open = expanded == chapter.first
        let canExpand = !current || chapter.last > chapter.first
        VStack(alignment: .leading, spacing: 4) {
            if canExpand {
                Button {
                    expanded = open ? nil : chapter.first
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        VaporGlyphIcon(glyph: open ? .chevronDown : .chevronRight, size: 11)
                        VaporMarkdownPreview(chapterLabel(chapter, current: current), size: 11, role: .title, ink: VaporTheme.inkMuted)
                    }
                    .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                    .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .markdownRowActions()
                .help(open ? "Hide turn summaries" : "Show turn summaries")
                .accessibilityIdentifier("vapor.chapter.\(chapter.first)")
                .accessibilityValue(open ? "Expanded" : "Collapsed")
            } else {
                VaporMarkdownPreview(chapterLabel(chapter, current: current), size: 11, role: .title, ink: VaporTheme.inkMuted)
                    .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            }
            SessionSummaryBody(text: chapter.summary)
            if canExpand && open {
                if chapter.turns != nil {
                    ForEach(result.expandedTurns(for: chapter), id: \.turn) { turn in
                        turnRow(turn)
                    }
                    .padding(.leading, 17)
                } else {
                    ProgressView().controlSize(.small).padding(.leading, 17)
                }
            }
        }
    }

    private func turnRow(_ turn: SessionChapters.Turn, label: String = "Turn") -> some View {
        TurnText(turn: turn, label: label, original: result.source == .summaries
                 ? request?.original(turn, trail: result.trailSessionID) : nil)
    }

    private func chapterLabel(_ chapter: SessionChapters.Chapter, current: Bool) -> String {
        let range = chapter.first == chapter.last ? "Turn \(chapter.first)" : "Turns \(chapter.first)–\(chapter.last)"
        let title = current ? currentTitle ?? "Current chapter" : chapter.title
        return [title, range].compactMap { $0 }.joined(separator: " · ")
    }
}

/// A host may serve one chapter per visible session without serving the
/// complete history. Keep the same chapter and latest-turn order in both cases.
struct CurrentChapterText: View {
    let display: SessionChapterDisplay
    var request: SessionChapterRequest?
    var reply: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let chapter = display.chapter, let latest = display.latest {
                HStack(spacing: 5) {
                    if SessionChapters.isGenerated(chapter.summary) && SessionChapters.isGenerated(latest.summary) {
                        SummaryMark()
                    }
                    Text("Current chapter")
                }
                .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                SessionSummaryBody(text: chapter.summary)
                if reply == nil { TurnText(turn: latest, label: "Latest turn", original: request?.original(latest)) }
            }
            if let reply { LastReply(text: reply) }
            if let pending = display.preview { OriginalTurn(turn: pending) }
        }
        .privacySensitive()
    }
}

// spec[impl summary.final.fallback]
private struct LastReply: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Latest reply").font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            VaporMarkdown(text, size: 13)
        }
        .privacySensitive()
    }
}

private struct OriginalTurn: View {
    let turn: SessionChapters.PendingTurn

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Summarizing turn \(turn.turn)")
                .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            if !turn.request.isEmpty { excerpt(turn.request, label: "Request") }
            if !turn.response.isEmpty { excerpt(turn.response, label: "Response") }
        }
        .accessibilityElement(children: .contain)
    }

    private func excerpt(_ text: String, label: String) -> some View {
        VaporMarkdown(text, size: 12)
            .modifier(SummaryShimmer(active: true))
            // spec[impl summary.pending.accessible]
            // The selectable text supplies its own value. Name its group separately.
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
    }
}

/// Use the same host status, quotation label, and authored body in
/// history, the current chapter, and the original reply disclosure.
struct SessionSummaryBody: View {
    let text: String

    var body: some View {
        if SessionChapters.isStatus(text) {
            Text(verbatim: text).font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.inkMuted).textSelection(.enabled)
        } else if SessionChapters.isExcerpt(text) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Excerpt").font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                VaporMarkdown(SessionDisplay.Prose.turn(text).source, size: 13)
            }
        } else {
            VaporMarkdown(text, size: 13)
        }
    }
}

private struct TurnText: View {
    let turn: SessionChapters.Turn
    var label: String = "Turn"
    var original: OriginalTurnRequest?

    var body: some View {
        let title = "\(label) \(turn.turn)"
        if original == nil && SessionChapters.isStatus(turn.summary) {
            Text(verbatim: title + " · " + turn.summary)
                .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
        } else if let original {
            OriginalReplyView(request: original, label: title, summary: turn.summary)
                .id(original.identity + [Data(turn.summary.utf8)])
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                SessionSummaryBody(text: turn.summary)
                PanelFileChips(turn.summary)
            }
        }
    }
}

private struct SummaryMark: View {
    var body: some View {
        Text("✦").foregroundStyle(VaporTheme.accent).accessibilityHidden(true)
    }
}
