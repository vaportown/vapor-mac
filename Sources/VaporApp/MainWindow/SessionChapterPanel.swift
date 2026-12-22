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
    @State private var expanded: SessionChapterPosition?
    @State private var failed = false
    @State private var unavailable = false
    @State private var retry = 0
    @State private var compactBehind = false
    @State private var retrySummary: (head: SessionSummary.Head?, load: @MainActor () async -> Bool)?
    @State private var reading = false
    @State private var rejectedOverview: ReadKey?

    private struct ReadKey: Equatable {
        let request: SessionChapterRequest
        let position: SessionChapterPosition?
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
        ReadKey(request: request, position: expanded, updatedAt: updatedAt, retry: retry, head: summary?.head)
    }

    private func project(_ page: SessionChapters?, head: SessionSummary.Head?) -> SessionChapterDisplay {
        SessionChapterDisplay(summary: summary, history: page, displayedHead: head, request: request)
    }

    // The request has already checked the selected session and conversation.
    // Only a rejected digest that could be newer warrants a compact recheck.
    static func compactMayLag(_ summary: SessionSummary?, behind page: SessionChapters?) -> Bool {
        guard let summary, summary.pendingTurn == nil, let page, page.source == .summaries,
              let turn = page.latestTurn, SessionIdentity.same(summary.selection.trailID, page.trailSessionID)
        else { return false }
        return !summary.hasDigest || turn.turn >= summary.latest.turn
    }

    private var recheckCompact: Bool {
        request.tracksSummary && (summary == nil || (compactBehind && displayedHead == summary?.head))
    }

    // spec[impl session.timeline.chapter-reader] spec[impl session.timeline.live-history]
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let display = project(result, head: displayedHead)
            if display.history != nil || (!conversationChanged &&
                (display.chapter != nil || display.preview != nil || display.pendingFrom != nil || summary?.replyExcerpt != nil)) {
                let compact = CurrentChapterText(display: display, fallbackTitle: fallbackTitle, request: request,
                                                 reply: LastReply(summary, request: request))
                SessionChapterList(result: display.history, request: request, expanded: $expanded, preview: display.preview,
                                   currentTitle: display.currentTitle(excluding: fallbackTitle), reply: compact.reply,
                                   fallback: display.history == nil ? compact : nil)
            }
            if failed || unavailable {
                let unavailableText = expanded == nil
                    ? "Chapter history is unavailable for this session."
                    : "Earlier chapters are catching up."
                let checking = recheckCompact && check?.checkingSummary == true
                let issue = failed ? "Couldn’t load chapter history." : unavailableText
                Text(checking ? "Checking chapter history…" : issue)
                    .font(VaporFont.reading(11)).foregroundStyle(VaporTheme.inkMuted)
                Button("Retry chapter history") {
                    if recheckCompact {
                        guard let retry = check?.retry else { return }
                        retrySummary = (summary?.head, retry)
                    }
                    // A malformed page or a replaced conversation needs a fresh overview.
                    if failed { expanded = nil }
                    retry += 1
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .disabled(reading || (recheckCompact && check?.retry == nil))
            }
        }
        .foregroundStyle(VaporTheme.ink)
        .privacySensitive()
        .environment(\.originalReadRevision, check?.eligible == false ? nil : (check?.revision ?? 0))
        // Returning to a row must not replay a tick that happened elsewhere.
        .onChange(of: check?.revision) { previous, _ in
            guard previous != nil, check?.eligible == true, !reading else { return }
            // The batch covers one collapsed chapter. Corrections to earlier
            // summaries and expanded turns can leave the latest chapter intact.
            if !request.tracksSummary || summary == nil || failed || unavailable ||
                expanded != nil || (result?.chapters.count ?? 0) > 1 || result?.earlier?.isEmpty == false {
                retry &+= 1
            }
        }
        .task(id: key) {
            let read = key
            guard rejectedOverview != read else { return }
            rejectedOverview = nil
            reading = true
            defer { if key == read { reading = false } }
            let priorTurn = result?.pendingTurn?.turn
            if displayedHead != read.head {
                result = nil
                displayedHead = nil
            }
            do {
                if let retrySummary {
                    self.retrySummary = nil
                    if retrySummary.head == read.head {
                        guard await retrySummary.load() else { return }
                        try Task.checkCancellation()
                        guard read == key else { return }
                    }
                }
                failed = false
                unavailable = false
                compactBehind = false
                let query = try read.request.localHistory(expanding: read.position)
                let reply = try await load(query)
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
                    compactBehind = Self.compactMayLag(summary, behind: reply)
                    // The compact batch can arrive before the corresponding history.
                    // Retain the requested number only. Retry still reads all text anew.
                    let first = query.earlier == nil ? query.expand : nil
                    expanded = summary?.earlierChapterToRetry(first, from: reply).map { SessionChapterPosition($0) }
                }
            } catch SessionChapterRequest.ReadFailure.earlierBusy {
                // Preserve only the verified source and first turn. Retry must
                // not fall back to the same number in the current conversation.
                guard !Task.isCancelled, key == read else { return }
                result = nil
                displayedHead = nil
                unavailable = true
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
                    if read.position?.earlier != nil {
                        // Retire the old source immediately. Clearing the
                        // selection must not itself send an automatic read.
                        reading = false
                        rejectedOverview = ReadKey(request: read.request, position: nil,
                            updatedAt: read.updatedAt, retry: read.retry, head: read.head)
                        expanded = nil
                    }
                }
            }
        }
    }
}

@MainActor private func summaryGap(_ turn: Int) -> some View {
    Text("No summary yet for turn \(turn).")
        .font(VaporFont.reading(11)).foregroundStyle(VaporTheme.inkMuted)
}

struct SessionChapterList: View {
    let result: SessionChapters?
    var request: SessionChapterRequest?
    @Binding var expanded: SessionChapterPosition?
    let preview: SessionChapters.PendingTurn?
    var currentTitle: String?
    var reply: LastReply?
    var fallback: CurrentChapterText?
    @State private var showPrevious = false

    // A correction can reuse a range. Different UTF-8 offsets must not inherit
    // the previous selection, link disclosure or text layout.
    private struct ChapterText: Hashable {
        let range: ClosedRange<Int>
        let bytes: Data
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let activity = result.flatMap { page in
                page.latestTurn.flatMap { RecordedSessionActivity($0, source: page.source) }
            }
            let needsLabel = result?.source == .activity && (activity == nil || reply != nil)
            if let result, needsLabel || result.earlier?.isEmpty == false {
                HStack(spacing: 5) {
                    if result.earlier?.isEmpty == false, let provider = result.currentProvider {
                        Text(verbatim: provider.displayName)
                    }
                    if needsLabel { Text("Recorded activity") }
                }
                .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            }
            // A new reply retires the history page until its read completes.
            // Keep the current paragraph at the same position in both layouts.
            if let current = result?.current ?? fallback?.display.chapter {
                let latest = result?.latestTurn ?? fallback?.display.latest
                let repeatsCounts = result?.source == .activity && current.last == 1 && latest != nil
                let repeatsTurn = result?.source != .activity &&
                    (SessionIdentity.same(current.summary, latest?.summary) || SessionIdentity.same(current.summary, reply?.text))
                // A full page keeps its expansion control even if the text repeats.
                if !repeatsCounts && (!repeatsTurn || (result != nil && current.first < current.last)) {
                    let emptyTotals = result?.source == .activity && current.first == 1 && current.last > 1 &&
                        current.summary == "\(current.last) finished turns with 0 usage records and 0 tool actions recorded."
                    chapterRow(current, current: true, showsSummary: !repeatsTurn && !emptyTotals)
                }
            }
            if let result {
                history(result, activity: activity)
            } else if let fallback {
                fallback.turns
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // spec[impl session.timeline.chapter-reader] spec[impl summary.final.fallback]
    @ViewBuilder private func history(_ result: SessionChapters, activity: RecordedSessionActivity?) -> some View {
        if result.current != nil {
            // A reply excerpt replaces activity for the same turn. With a
            // verified chapter it belongs to a later turn. Keep the last
            // summary here because expandedTurns omits that separate row.
            if let latest = result.latestTurn, result.source == .summaries || reply == nil {
                let label = result.source == .activity ? "Latest activity" : (reply == nil ? "Latest turn" : "Turn")
                turnRow(latest, label: label, activity: activity)
                    .vaporListRow("latest.\(latest.turn).\(latest.exchangeID)")
                    .environment(\.latestSharedTurn, result.source == .summaries && reply == nil ? result : nil)
            }
            if let reply { reply.vaporListRow(reply.rowID) }
        }
        // The visible batch is the lifetime of an original excerpt. If it
        // expires or is withdrawn, an older detail reply must not revive it.
        if let pending = result.pendingTurn, pending == preview {
            OriginalTurn(turn: pending)
        } else if let pending = result.pendingFrom {
            summaryGap(pending).accessibilityIdentifier("vapor.chapter.gap")
        }
        if result.chapters.count > 1 || result.earlier?.isEmpty == false {
            let readingPrevious = expanded.map { $0.earlier != nil || $0.first != result.current?.first } ?? false
            let shown = showPrevious || readingPrevious
            SessionReaderButton(title: "Previous chapters", expanded: shown) {
                showPrevious = !shown
                if readingPrevious { expanded = nil }
            }
            .accessibilityIdentifier("vapor.chapter.previous")
            if shown {
                ForEach(result.chapters.dropLast().reversed(), id: \.first) { chapter in
                    chapterRow(chapter, current: false)
                }
                // spec[impl session.timeline.one-across-harnesses]
                // Previous chapters already read newest first. Continue in
                // that order across each verified change of conversation.
                ForEach((result.earlier ?? []).reversed(), id: \.trail) { source in
                    HStack(spacing: 5) {
                        Text(verbatim: source.name)
                        if source.source == .activity { Text("· Recorded activity") }
                        VaporHairline(subtle: true)
                    }
                    .font(VaporFont.bold(12)).foregroundStyle(VaporTheme.inkMuted)
                    .accessibilityAddTraits(.isHeader)
                    ForEach(source.chapters.reversed(), id: \.first) { chapter in
                        chapterRow(chapter, current: false, earlier: source)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func chapterRow(_ chapter: SessionChapters.Chapter, current: Bool,
                            earlier: SessionChapters.Earlier? = nil, showsSummary: Bool = true) -> some View {
        let position = SessionChapterPosition(chapter.first, earlier: earlier?.trail)
        let open = expanded == position
        let id = earlier.map { "vapor.chapter.earlier.\($0.trail).\(chapter.first)" } ?? "vapor.chapter.\(chapter.first)"
        let canExpand = !current || chapter.last > chapter.first
        // Give the latest result the single accent. History, excerpts and
        // activity-only pages keep their own source cues.
        let context = current && (fallback?.hasSummaryPair ?? (generated(chapter)
            && result?.latestTurn.map { SessionChapters.isGenerated($0.summary) } == true))
        VStack(alignment: .leading, spacing: result == nil ? 10 : 4) {
            if let fallback {
                fallback.label
            } else if canExpand {
                let label = chapterLabel(chapter, current: current)
                let control = Button {
                    expanded = open ? nil : position
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        VaporGlyphIcon(glyph: open ? .chevronDown : .chevronRight, size: 11)
                            .accessibilityHidden(true)
                        if earlier == nil {
                            if !context && generated(chapter) { SummaryMark() }
                            VaporMarkdownPreview(label, size: 11, role: .title, ink: VaporTheme.inkMuted)
                        } else {
                            Text(verbatim: label)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                    .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .markdownRowActions()
                .help(turnHelp(open: open, source: earlier?.source ?? result?.source))
                .accessibilityIdentifier(id)
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                // Give the generated heading a stable spoken name with or
                // without the icon font. Keep authored Markdown and summary
                // marks accessible through their own labels.
                if current, currentTitle == nil, context {
                    control.accessibilityLabel(Text(verbatim: label))
                } else {
                    control
                }
            } else {
                HStack(spacing: 5) {
                    if !context && generated(chapter) { SummaryMark() }
                    VaporMarkdownPreview(chapterLabel(chapter, current: current), size: 11, role: .title, ink: VaporTheme.inkMuted)
                }
                .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            }
            if let earlier {
                earlierText(chapter.summary, source: earlier)
            } else if showsSummary {
                let text = SessionSummaryBody(text: chapter.summary, context: context)
                if current {
                    // The compact heading and history control have different heights.
                    text.id(ChapterText(range: chapter.first...chapter.last, bytes: Data(chapter.summary.utf8)))
                        .vaporListRow("\(id).summary.\(chapter.last)")
                } else {
                    text
                }
            }
            if let result, canExpand && open {
                if chapter.turns != nil {
                    ForEach(earlier == nil ? result.expandedTurns(for: chapter) : (chapter.turns ?? []), id: \.turn) { turn in
                        if let earlier {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Turn \(turn.turn)").font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                                earlierText(turn.summary, source: earlier)
                            }
                            .vaporListRow("\(id).turn.\(turn.turn)")
                        } else {
                            turnRow(turn, activity: RecordedSessionActivity(turn, source: result.source))
                                .vaporListRow("\(id).turn.\(turn.turn)")
                        }
                    }
                    .padding(.leading, 17)
                } else {
                    ProgressView().controlSize(.small).padding(.leading, 17)
                }
            }
        }
        .vaporListRow(id)
    }

    /// A summary from an earlier source has no actions on the current
    /// conversation. Even a path or a link in the text stays literal.
    private func earlierText(_ text: String, source: SessionChapters.Earlier) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if source.source == .summaries && SessionChapters.isGenerated(text) { SummaryMark() }
            Text(verbatim: text).font(VaporFont.reading(13))
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    @ViewBuilder private func turnRow(_ turn: SessionChapters.Turn, label: String = "Turn",
                                      activity: RecordedSessionActivity?) -> some View {
        if let activity {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: activity.title)
                    .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.ink)
                if let counts = activity.counts {
                    Text(verbatim: counts)
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            TurnText(turn: turn, label: label, original: result?.source == .summaries
                     ? request?.original(turn, trail: result?.trailSessionID) : nil,
                     marked: result?.source == .summaries && SessionChapters.isGenerated(turn.summary))
        }
    }

    private func generated(_ chapter: SessionChapters.Chapter) -> Bool {
        result?.source == .summaries && SessionChapters.isGenerated(chapter.summary)
    }

    private func turnHelp(open: Bool, source: SessionChapters.Source?) -> String {
        if source == .activity { return open ? "Hide activity" : "Show activity" }
        return open ? "Hide turn summaries" : "Show turn summaries"
    }

    private func chapterLabel(_ chapter: SessionChapters.Chapter, current: Bool) -> String {
        let range = chapter.first == chapter.last ? "Turn \(chapter.first)" : "Turns \(chapter.first)–\(chapter.last)"
        if current && result?.source == .activity { return range }
        let title = current ? currentTitle ?? "Current chapter" : chapter.title
        return [title, range].compactMap { $0 }.joined(separator: " · ")
    }
}

/// A host may serve one chapter per visible session without serving the
/// complete history. Keep the same chapter and latest-turn order in both cases.
struct CurrentChapterText: View {
    let display: SessionChapterDisplay
    var fallbackTitle: String?
    var request: SessionChapterRequest?
    var reply: LastReply?

    private var repeated: Bool {
        guard let chapter = display.chapter, let latest = display.latest else { return false }
        return SessionIdentity.same(chapter.summary, latest.summary) || SessionIdentity.same(chapter.summary, reply?.text)
    }

    fileprivate var hasSummaryPair: Bool {
        guard let chapter = display.chapter, let latest = display.latest else { return false }
        return SessionChapters.isGenerated(chapter.summary) && SessionChapters.isGenerated(latest.summary)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let chapter = display.chapter, !repeated {
                label
                SessionSummaryBody(text: chapter.summary, context: hasSummaryPair)
            }
            turns
        }
        .privacySensitive()
    }

    fileprivate var label: some View {
        HStack(spacing: 5) {
            if let chapter = display.chapter, !hasSummaryPair && SessionChapters.isGenerated(chapter.summary) {
                SummaryMark()
            }
            Text(display.currentTitle(excluding: fallbackTitle) ?? "Current chapter").lineLimit(1)
        }
        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
    }

    @ViewBuilder fileprivate var turns: some View {
        if let latest = display.latest {
            TurnText(turn: latest, label: reply == nil ? "Latest turn" : "Turn", original: request?.original(latest),
                     marked: SessionChapters.isGenerated(latest.summary))
                .vaporListRow("latest.\(latest.turn).\(latest.exchangeID)")
        }
        if let reply { reply.vaporListRow(reply.rowID) }
        if let pending = display.preview {
            OriginalTurn(turn: pending)
        } else if let first = display.pendingFrom {
            summaryGap(first)
        }
    }
}

// spec[impl summary.final.fallback]
struct LastReply: View {
    fileprivate let text: String
    fileprivate let rowID: String
    private let original: OriginalTurnRequest?
    private struct Conversation: Hashable {
        let host: Data
        let selection: SessionSummaryRequest.Selection
    }
    private let conversation: Conversation

    init?(_ summary: SessionSummary?, request: SessionChapterRequest?) {
        guard let summary, let reply = summary.replyTurn else { return nil }
        text = reply.summary
        rowID = "latest.\(reply.turn).\(reply.exchangeID)"
        original = request?.originalReply(summary)
        conversation = Conversation(host: Data(summary.hostID.utf8), selection: summary.selection)
    }

    var body: some View {
        if let original {
            OriginalReplyView(request: original, label: "Latest reply", summary: text, isExcerpt: true)
                .environment(\.latestSharedTurn, nil)
                .id(original.identity + [Data(text.utf8)])
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text("Latest reply").font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                VaporMarkdown.replyExcerpt(text, size: 13, row: Data(rowID.utf8)).id(conversation)
            }
            .privacySensitive()
        }
    }
}

private struct OriginalTurn: View {
    let turn: SessionChapters.PendingTurn

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !turn.request.isEmpty {
                VaporConversationRequest { excerpt(turn.request, label: "Request", request: true) }
            }
            Text("Summarizing turn \(turn.turn)")
                .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            if !turn.response.isEmpty { excerpt(turn.response, label: "Response") }
        }
        .accessibilityElement(children: .contain)
        .vaporListRow("pending.\(turn.turn).\(turn.exchangeID)")
    }

    private func excerpt(_ text: String, label: String, request: Bool = false) -> some View {
        VaporMarkdown(text, size: 13)
            .fittingRequest(request)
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
    var context = false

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
            VaporMarkdown(text, size: context ? 12 : 13, ink: context ? VaporTheme.inkMuted : VaporTheme.ink)
        }
    }
}

private struct TurnText: View {
    let turn: SessionChapters.Turn
    var label: String = "Turn"
    var original: OriginalTurnRequest?
    var marked = false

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
                HStack(spacing: 5) {
                    if marked { SummaryMark() }
                    Text(title).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                }
                SessionSummaryBody(text: turn.summary)
                PanelFileChips(turn.summary)
            }
        }
    }
}

private struct SummaryMark: View {
    var body: some View {
        Text("✦").foregroundStyle(VaporTheme.accent).accessibilityLabel("Summary")
    }
}
