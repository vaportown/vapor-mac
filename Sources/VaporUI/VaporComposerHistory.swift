// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

#if os(iOS)
/// Bounds in the writing document. A request disappears when its control closes or loses focus.
public enum VaporHistoryFrame: PreferenceKey {
    public enum Control: Sendable { case field, search, draft, submitted }
    public static let defaultValue: [Control: CGRect] = [:]
    public static func reduce(value: inout [Control: CGRect], nextValue: () -> [Control: CGRect]) {
        value.merge(nextValue()) { _, next in next }
    }
}

extension View {
    func historyFrame(_ control: VaporHistoryFrame.Control) -> some View {
        background {
            GeometryReader { geometry in
                let frame = geometry.frame(in: .named("iosPromptDocument"))
                Color.clear.preference(key: VaporHistoryFrame.self, value: [control: frame])
            }
        }
    }
}
#endif

/// Browsing keeps its own search field and has no binding to the unsent writing.
public struct VaporComposerHistory: View {
    public typealias Loader = @MainActor (ComposerHistoryFilter, String?) async throws -> ComposerHistoryPage
    private let records: [TaskRecord]
    private let load: Loader?
    public typealias Prepare = @MainActor () async throws -> ComposerSearchPreparation
    private let prepare: Prepare?
    @AppStorage("vapor.composer.search.similar-meaning") private var includeSimilarMeaning = false
    @State private var usedVectors = false
    @State private var refiningMeaning = false
    @State private var cursorRequestedMeaning = false
    private let menus: VaporOverlayCoordinator
    private let slot: (String) -> Int?
    private let close: (() -> Void)?
    private let showsHeading: Bool

    #if os(iOS)
    @FocusState private var searching: Bool
    private let controlHeight: CGFloat = 44
    // Keep room for search, filters, the source hint, and a four-line match
    // while device search replaces the previous results with a loading hint.
    private var searchHeight: CGFloat { controlHeight * 6 }
    #else
    private let controlHeight: CGFloat = 28
    #endif
    @State private var filter = ComposerHistoryFilter()
    @State private var time = HistoryDays.any
    @State private var firstDate = Date()
    @State private var lastDate = Date()
    @State private var items: [ComposerHistoryItem] = []
    @State private var projects: [String] = []
    @State private var cursor: String?
    @State private var requestedCursor: String?
    @State private var visited = Set<String>()
    @State private var madeProgress = true
    @State private var readyFor: ComposerHistoryFilter?
    @State private var failed = false
    @State private var loading = false
    @State private var retry = 0
    @State private var deviceOnly = false
    @State private var expanded: String?
    @State private var visibleCount = 25
    @State private var devicePage: ComposerHistoryPage?
    @State private var deviceRequest: DeviceRequest?

    public init(records: [TaskRecord], menus: VaporOverlayCoordinator, slot: @escaping (String) -> Int?,
                close: (() -> Void)? = nil, prepare: Prepare? = nil, load: Loader? = nil, showsHeading: Bool = true) {
        self.records = records
        self.menus = menus
        self.slot = slot
        self.close = close
        self.showsHeading = showsHeading
        self.load = load
        self.prepare = prepare
    }

    private enum HistoryDays: String, CaseIterable {
        case any = "Any time", today = "Today", yesterday = "Yesterday", week = "Last 7 days",
             month = "Last 30 days", custom = "Date range"
    }

    private struct Request: Equatable {
        let filter: ComposerHistoryFilter
        let cursor: String?
        let retry: Int
    }

    // Device search ranks prompts by text and creation time. A status update
    // can reorder the session list without changing any search result. Keep
    // the displayed page and scroll position until its inputs change.
    struct DeviceRequest: Equatable, Sendable {
        private struct Prompt: Equatable, Sendable {
            let identity: String
            let session: String?
            let provider: ProviderKind
            let account: String?
            let project: String
            let created: UInt64
            let text: String

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.identity == rhs.identity && lhs.created == rhs.created && lhs.provider == rhs.provider
                    && SessionIdentity.same(lhs.session, rhs.session) && SessionIdentity.same(lhs.account, rhs.account)
                    && lhs.project.utf8.elementsEqual(rhs.project.utf8) && lhs.text.utf8.elementsEqual(rhs.text.utf8)
            }
        }

        let filter: ComposerHistoryFilter
        private let prompts: [Prompt]
        let limit: Int

        init(filter: ComposerHistoryFilter, records: [TaskRecord], limit: Int) {
            self.filter = filter
            self.limit = limit
            prompts = records.map {
                Prompt(identity: $0.hostIdentity, session: $0.sessionId, provider: $0.provider, account: $0.accountId,
                       project: $0.project, created: $0.createdAtSecs, text: $0.prompt)
            }.sorted { $0.identity < $1.identity }
        }
    }

    public var body: some View {
        let local = load == nil || deviceOnly
        let deviceSearch = local && filter.query.utf8.count <= 256
            ? DeviceRequest(filter: filter, records: records, limit: records.count) : nil
        let device = deviceRequest == deviceSearch && deviceSearch != nil ? devicePage : nil
        let shown = local ? Array((device?.items ?? []).prefix(visibleCount)) : (readyFor == filter ? items : [])
        let availableProjects = local ? (device?.projects ?? []) : projects
        VStack(alignment: .leading, spacing: 10) {
            if showsHeading {
                HStack {
                    Text(filter.query.isEmpty ? "Recent prompts" : "Search results")
                        .font(VaporFont.regular(15))
                    Spacer()
                    if let close {
                        Button(action: close) {
                            HStack(spacing: 3) {
                                VaporGlyphIcon(glyph: .chevronLeft, size: 11)
                                Text("Back")
                            }
                        }
                            .accessibilityLabel("Back to sessions")
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    }
                }
            }
            let searchLabel = local ? "Search prompts" : "Search prompts and summaries"
            TextField(searchLabel, text: $filter.query)
                .font(VaporFont.regular(controlHeight >= 44 ? 16 : 13))
                .textFieldStyle(.plain)
                .padding(8)
                .frame(minHeight: controlHeight)
                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel(Text(searchLabel))
                .accessibilityIdentifier("vapor.composer.history.search")
                #if os(iOS)
                .focused($searching)
                // Reveal the whole tap target on open. Once focused, reserve
                // the first result too, above the software keyboard.
                .historyFrame(.field)
                #endif
            HStack(spacing: 12) {
                VaporMenuTrigger(id: "composer-history-project", coordinator: menus, items: {
                    [VaporMenuItem(id: "all", title: "All projects", isSelected: filter.project == nil) { filter.project = nil }]
                    + availableProjects.map { project in
                        VaporMenuItem(id: "project/" + project, title: project, isSelected: filter.project == project) { filter.project = project }
                    }
                }) { _, _ in filterLabel(filter.project ?? "All projects") }
                VaporMenuTrigger(id: "composer-history-days", coordinator: menus, items: {
                    HistoryDays.allCases.map { days in
                        VaporMenuItem(id: days.rawValue, title: days.rawValue, isSelected: time == days) {
                            time = days
                            updateRange()
                        }
                    }
                }) { _, _ in filterLabel(time.rawValue) }
                Spacer(minLength: 0)
            }
            if !local, let prepare {
                Toggle("Include similar wording", isOn: $includeSimilarMeaning)
                    .toggleStyle(.switch)
                    .font(VaporFont.regular(12))
                    .help("Combine text matching with this Mac’s local embedding model.")
                    .accessibilityIdentifier("vapor.composer.history.meaning")
                if filter.similarMeaning {
                    ComposerSearchPreparationView(prepare: prepare) {
                        requestedCursor = nil
                        retry += 1
                    }
                }
                if filter.similarMeaning && !filter.query.isEmpty && readyFor == filter && !failed {
                    if refiningMeaning { hint("Searching for similar wording…") }
                    else { hint(usedVectors ? "Matched by text and meaning on this Mac." : "This search used text matching.") }
                }
            }
            if time == .custom {
                DatePicker("From", selection: $firstDate, displayedComponents: .date)
                    .onChange(of: firstDate) { _, new in
                        if lastDate < new { lastDate = new }
                        updateRange()
                    }
                DatePicker("Through", selection: $lastDate, in: firstDate..., displayedComponents: .date)
                    .onChange(of: lastDate) { _, _ in updateRange() }
            }
            if filter.query.utf8.count > 256 {
                hint("Shorten your search to 256 bytes.")
            } else if !local, failed, shown.isEmpty, cursor == nil {
                hint("The host’s prompt history is unavailable.")
                HStack {
                    Button("Retry") { requestedCursor = nil; retry += 1 }.buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    if !records.isEmpty {
                        Button("Search available sessions") { deviceOnly = true }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    }
                }
            } else if shown.isEmpty {
                if (local && device == nil) || (!local && (loading || readyFor != filter)) {
                    hint("Loading history…")
                } else if !local && cursor != nil {
                    hint("No matches yet. Continue searching older prompts.")
                } else if !filter.query.isEmpty || filter.project != nil || time != .any {
                    hint("No matches for these filters.")
                } else if !local && prepare != nil {
                    hint("To add past prompts, open Prompt history on this Mac in General settings.")
                } else {
                    hint("No previous prompts here yet.")
                }
            }
            if local, !shown.isEmpty { hint("From sessions available on this device") }
            ForEach(shown) { row in
                VStack(alignment: .leading, spacing: 5) {
                    Button {
                        expanded = expanded == row.id ? nil : row.id
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                if let project = row.project, !project.isEmpty { VaporProjectChip(name: project, slot: slot(project)) }
                                if row.kind != .prompt { Text(row.kind.label) }
                                Spacer()
                                Text(Date(timeIntervalSince1970: Double(row.startedAtSecs)), format: .dateTime.month(.abbreviated).day().year())
                                VaporGlyphIcon(glyph: expanded == row.id ? .chevronDown : .chevronRight, size: 12)
                                    .accessibilityHidden(true)
                            }.font(VaporFont.regular(10.5)).foregroundStyle(VaporTheme.inkMuted)
                            if expanded != row.id {
                                VaporMarkdownPreview(row.excerpt, size: 13)
                                    .multilineTextAlignment(.leading).lineLimit(4)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: controlHeight, alignment: .leading)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                     .markdownRowActions()
                     #if os(iOS)
                     .accessibilityLabel(historyLabel(row))
                     .accessibilityValue(expanded == row.id ? "Expanded" : "Collapsed")
                     #endif
                     .accessibilityHint(expanded == row.id ? "Collapse excerpt" : "Read the available excerpt")
                    if expanded == row.id { VaporMarkdown(row.excerpt, size: 13) }
                    VaporHairline(subtle: true)
                }
            }
            if local, let device, device.items.count > visibleCount {
                VaporPageFooter("More prompts", limit: $visibleCount, step: 25)
            } else if !local, let cursor, readyFor == filter {
                VaporPageFooter("More prompts", id: madeProgress ? cursor : nil, loading: loading,
                                error: failed ? "Couldn’t read more prompts from this Mac." : nil) {
                    guard !loading, self.cursor == cursor, readyFor == filter else { return }
                    if requestedCursor == cursor { retry += 1 } else { requestedCursor = cursor }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(iOS)
        .frame(minHeight: searching ? searchHeight : nil, alignment: .top)
        .background(alignment: .top) {
            if searching { Color.clear.frame(height: searchHeight).historyFrame(.search) }
        }
        #endif
        .onChange(of: prepare != nil && !local && includeSimilarMeaning, initial: true) { _, enabled in
            filter.similarMeaning = enabled
        }
        .onChange(of: filter) { _, _ in
            requestedCursor = nil
            expanded = nil
            visibleCount = 25
            failed = false
        }
        .task(id: deviceSearch) {
            guard let deviceSearch else {
                deviceRequest = nil
                devicePage = nil
                return
            }
            // Rank the device's tracked sessions once per query. Growing the
            // visible prefix must not remove the rows while another task runs.
            if !deviceSearch.filter.query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            }
            let work = Task.detached(priority: .userInitiated) { [records] in
                deviceSearch.filter.available(on: records, limit: deviceSearch.limit)
            }
            let page = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            devicePage = page
            deviceRequest = deviceSearch
        }
        // The same host can reconnect while this search stays open. Withdraw its
        // results offline and start again on page one without losing the query.
        .task(id: local ? nil : Request(filter: filter, cursor: requestedCursor, retry: retry)) {
            guard !Task.isCancelled else { return }
            guard !local, let load else {
                items = []
                projects = []
                cursor = nil
                requestedCursor = nil
                readyFor = nil
                failed = false
                loading = false
                refiningMeaning = false
                return
            }
            let wanted = filter, after = requestedCursor
            var lookup = wanted
            if after != nil { lookup.similarMeaning = cursorRequestedMeaning }
            guard wanted.query.utf8.count <= 256 else { return }
            loading = true
            refiningMeaning = false
            failed = false
            do {
                if after == nil && !wanted.query.isEmpty { try await Task.sleep(for: .milliseconds(160)) }
                try Task.checkCancellation()
                let result = try await ComposerHistoryLookup.read(lookup, cursor: after, load: load) { preliminary in
                    guard filter == wanted, requestedCursor == after else { return }
                    items = preliminary.items
                    projects = preliminary.projects
                    usedVectors = false
                    cursor = nil
                    refiningMeaning = true
                    readyFor = wanted
                }
                try Task.checkCancellation()
                guard filter == wanted, requestedCursor == after else { return }
                let page = result.page
                if after == nil {
                    visited = []
                    items = page.items
                    madeProgress = !items.isEmpty
                } else if let after {
                    guard page.nextCursor.map({ !visited.contains($0) && $0 != after }) ?? true else {
                        throw VaporClientError.invalidResponse
                    }
                    visited.insert(after)
                    let existing = Set(items.map(\.id))
                    let additions = page.items.filter { !existing.contains($0.id) }
                    items += additions
                    madeProgress = !additions.isEmpty
                }
                cursorRequestedMeaning = result.requestedMeaning
                projects = page.projects
                cursor = page.nextCursor
                usedVectors = page.usedVectors
                readyFor = wanted
            } catch {
                guard !Task.isCancelled, filter == wanted, requestedCursor == after else { return }
                if after == nil || !VaporClientError.canRetryRead(error) {
                    items = []
                    projects = []
                    cursor = nil
                    readyFor = nil
                }
                failed = true
            }
            refiningMeaning = false
            loading = false
        }
    }

    #if os(iOS)
    // Keep the disclosure identifiable when the excerpt moves out of
    // its button into a selectable document.
    private func historyLabel(_ row: ComposerHistoryItem) -> Text {
        let date = Date(timeIntervalSince1970: Double(row.startedAtSecs)).formatted(.dateTime.month(.abbreviated).day().year())
        let excerpt = MarkdownReading.literalPreview(row.excerpt, limit: 512)
        return Text(verbatim: [row.project, row.kind.label, date, excerpt].compactMap { $0 }.joined(separator: ", "))
    }
    #endif

    private func filterLabel(_ text: String) -> some View {
        HStack(spacing: 5) {
            Text(text).lineLimit(1)
            VaporGlyphIcon(glyph: .chevronDown, size: controlHeight >= 44 ? 17 : 14)
        }.font(VaporFont.regular(12)).foregroundStyle(VaporTheme.ink)
         .frame(minHeight: controlHeight).contentShape(Rectangle())
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
    }

    private func updateRange() {
        let calendar = Calendar.current, today = calendar.startOfDay(for: Date())
        switch time {
        case .any: filter.after = nil; filter.before = nil
        case .custom: filter.setDays(from: firstDate, through: lastDate)
        case .today: filter.setDays(from: today, through: today)
        case .yesterday:
            if let day = calendar.date(byAdding: .day, value: -1, to: today) { filter.setDays(from: day, through: day) }
        case .week, .month:
            if let first = calendar.date(byAdding: .day, value: time == .week ? -6 : -29, to: today) {
                filter.setDays(from: first, through: today)
            }
        }
    }
}
