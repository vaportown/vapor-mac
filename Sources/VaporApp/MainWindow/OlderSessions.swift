// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// One reader per eligible Mac. A new connection to the same Mac starts a new visit.
struct OlderSessionSource: Identifiable {
    struct ID: Hashable {
        let scope: SessionHistoryScope
        let generation: UInt64
        let target: String?
        let query: Data
    }

    let id: ID
    let host: String?
    let name: String?
    let query: String
    let local: Bool

    static func targets(client: VaporClient, state: PoolState, generation: UInt64,
                        archived: Bool, current: Bool, filter: String) -> [Self] {
        guard archived, current, state.hasCurrentHosts else { return [] }
        let local = !client.mode.isCloudRelay
        let selected = state.selectedHostId
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = SessionHistoryScope(client: client, hostID: selected, hosts: state.hosts)
        func source(_ host: String?, name: String?) -> Self {
            let id = ID(scope: scope, generation: generation, target: host.map(SessionIdentity.component),
                        query: Data(query.utf8))
            return Self(id: id, host: host, name: name, query: query, local: local)
        }
        if local {
            if state.hosts.isEmpty, selected == nil { return [source(nil, name: nil)] }
            guard state.hosts.count == 1 else { return [] }
        }
        return state.hosts.compactMap { row in
            guard state.uniqueHost(row.hostId)?.online == true,
                  selected == nil || SessionIdentity.same(selected, row.hostId) else { return nil }
            return source(row.hostId, name: local ? nil : row.name)
        }
    }

    func excluded(tasks: [TaskRecord], missions: [VaporMission]) -> Set<String> {
        var ids = Set(tasks.lazy.filter {
            SessionIdentity.same($0.hostId, host) || (local && $0.hostId == nil)
        }.map { SessionIdentity.component($0.id) })
        for mission in missions where SessionIdentity.same(mission.host, host) || (local && host == nil) {
            if let run = mission.activeRunId { ids.insert(SessionIdentity.component(run)) }
        }
        return ids
    }

    /// A history projection lacks the complete record required by session actions.
    /// Show the local archive mark only when both identifiers agree.
    func archivedIDs(_ marks: SessionMarks) -> Set<String> {
        let owner = host ?? marks.localHostId
        return Set(marks.sessions.values.lazy.filter {
            $0.archivedAtMs != nil && SessionIdentity.same($0.hostId ?? marks.localHostId, owner)
        }.map { SessionIdentity.component($0.taskId) })
    }

    func visible(_ page: SessionHistoryPage, excluding ids: Set<String>) -> [SessionHistoryRow] {
        page.tasks.filter { !ids.contains($0.identityKey) }
    }

    /// Skip up to one full tracked set plus a page of earlier rows per gesture.
    /// Sparse searches can also advance through empty host scan windows.
    @MainActor func page(before: SessionHistoryCursor?, current: () -> Bool,
                         excluding: () -> Set<String>,
                         read: (String?, String, SessionHistoryCursor?) async throws -> SessionHistoryPage) async throws -> SessionHistoryPage {
        guard query.utf8.count <= 256 else { throw VaporClientError.invalidURL }
        var cursor = before
        var skips = PoolState.maxTrackedTasks / 25
        while true {
            try Task.checkCancellation()
            guard current() else { throw CancellationError() }
            let page = try await read(host, query, cursor)
            try Task.checkCancellation()
            guard current() else { throw CancellationError() }
            if let next = page.nextCursor, skips > 0, visible(page, excluding: excluding()).isEmpty {
                skips -= 1
                cursor = next
                continue
            }
            return page
        }
    }
}

extension OlderSessionSource {
    @MainActor static func targets(_ store: PoolStore, model: MainWindowModel) -> [Self] {
        guard model.showsArchive, store.allowConnections, !store.selectionNeedsSessionList, model.pane == .sessions,
              !model.sessionsCovered else { return [] }
        return targets(client: store.client, state: store.state, generation: store.connectionGeneration,
                       archived: model.showsArchive, current: store.sessionsCurrent, filter: model.filter)
    }
}

/// A bounded, read-only section inside the Archived scroll document.
struct OlderSessionSection: View {
    let source: OlderSessionSource
    let store: PoolStore
    let model: MainWindowModel
    let columns: Int
    let size: CGSize

    @State private var browser = SessionHistoryBrowser(hostID: nil)
    @State private var loading = false

    private var current: Bool {
        OlderSessionSource.targets(store, model: model).contains { $0.id == source.id }
    }

    private var excluded: Set<String> {
        let grid = model.missionGrid
        return source.excluded(tasks: store.state.tasks,
                               missions: grid.scope == MissionGridScope(store) ? grid.rows : [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VaporSectionHeader(source.name.map { "Older sessions · " + $0 } ?? "Older sessions") {
                if !browser.cursors.isEmpty {
                    Button("Previous") {
                        browser.cursors.removeLast()
                        request()
                    }
                    .disabled(loading)
                }
                if browser.page == nil || browser.page?.nextCursor != nil {
                    Button(browser.error == nil ? "Show older" : "Retry") {
                        if let cursor = browser.page?.nextCursor { browser.cursors.append(cursor) }
                        request()
                    }
                    .disabled(loading || source.query.utf8.count > 256)
                    .accessibilityIdentifier("vapor.grid.archive.older")
                    .accessibilityHint("Read older sessions from this Mac using the current filter.")
                }
            }
            .buttonStyle(.plain)
            .lineLimit(2)
            .font(VaporFont.regular(11))
            .foregroundStyle(VaporTheme.inkMuted)
            if source.query.utf8.count > 256 {
                note("Shorten the filter to search older sessions.")
            } else if loading {
                note("Reading older sessions…")
            } else if browser.error != nil {
                note("Could not read older sessions from this Mac.")
            } else if let page = browser.page {
                let rows = source.visible(page, excluding: excluded)
                if rows.isEmpty {
                    note(page.nextCursor == nil ? "No older sessions match." : "Choose Show older to keep searching.")
                } else {
                    cards(rows, page: page)
                }
            }
        }
        .task(id: browser.revision) {
            guard loading else { return }
            let revision = browser.revision
            let client = store.client
            do {
                let page = try await source.page(before: browser.cursors.last, current: { current }, excluding: { excluded }) {
                    try await client.fetchSessionHistory(hostId: $0, query: $1, before: $2)
                }
                browser.complete(.success(page), revision: revision)
            } catch {
                guard !Task.isCancelled, current else { return }
                browser.complete(.failure(error), revision: revision)
            }
            if revision == browser.revision { loading = false }
        }
    }

    private func request() {
        guard current, !loading else { return }
        loading = true
        browser.reload()
    }

    private func note(_ text: String) -> some View {
        Text(text).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            .fixedSize(horizontal: false, vertical: true)
    }

    // spec[impl session.grid.layout]
    @ViewBuilder private func cards(_ rows: [SessionHistoryRow], page: SessionHistoryPage) -> some View {
        let marked = source.archivedIDs(store.marks.marks)
        let excerpts = Set(page.previewIds.map(SessionIdentity.component))
        if let index = rows.firstIndex(where: { $0.identityKey == browser.displayed?.identityKey }) {
            let end = min(rows.count, (index / max(1, columns) + 1) * max(1, columns))
            grid(rows.prefix(end), marked: marked, excerpts: excerpts)
            preview(rows[index], abbreviated: excerpts.contains(rows[index].identityKey))
            if end < rows.count { grid(rows.dropFirst(end), marked: marked, excerpts: excerpts) }
        } else {
            grid(rows[...], marked: marked, excerpts: excerpts)
        }
    }

    private func grid(_ rows: ArraySlice<SessionHistoryRow>, marked: Set<String>, excerpts: Set<String>) -> some View {
        FixedCellGrid(columns: columns, cell: size, gap: CGFloat(GridDensity.gap)) {
            ForEach(rows, id: \.identityKey) { row in
                let abbreviated = excerpts.contains(row.identityKey)
                let selected = row.identityKey == browser.displayed?.identityKey
                let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                Button {
                    guard current else { return }
                    browser.displayed = selected ? nil : row
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        VaporMarkdownPreview(row.titleSource, size: 12, role: .title, end: abbreviated ? .truncated : .complete)
                            .lineLimit(size.height < 80 ? 1 : 2)
                        HStack(spacing: 6) {
                            if marked.contains(row.identityKey) { Text("Archived").foregroundStyle(VaporTheme.accent) }
                            Text(verbatim: row.project)
                        }
                        .font(VaporFont.regular(10.5)).foregroundStyle(VaporTheme.inkMuted).lineLimit(1)
                        if size.height >= 90, let headline = row.headline, !headline.isEmpty {
                            VaporMarkdownPreview(headline, size: 11, ink: VaporTheme.inkMuted, end: abbreviated ? .truncated : .complete)
                                .foregroundStyle(VaporTheme.inkMuted).lineLimit(2)
                        }
                    }
                    .privacySensitive()
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(shape.fill(selected ? VaporTheme.tabActiveBg : VaporTheme.calloutBg))
                    .overlay(shape.strokeBorder(selected ? VaporTheme.focusRing : VaporTheme.ruleSubtle, lineWidth: selected ? 1 : 0.5))
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .markdownRowActions()
                .accessibilityValue(selected ? "Expanded" : "Collapsed")
                .accessibilityHint(selected ? "Hide saved details." : "Read saved details.")
            }
        }
    }

    private func preview(_ row: SessionHistoryRow, abbreviated: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VaporMarkdownPreview(row.titleSource, size: 13, role: .heading, end: abbreviated ? .truncated : .complete)
                Spacer()
                Button("Close preview") { browser.displayed = nil }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            }
            if let state = row.state { note("Saved state · " + state.displayLabel) }
            if abbreviated { note("Large record · abbreviated preview") }
            if !row.prompt.isEmpty, !SessionIdentity.same(row.prompt, row.displayTitle) {
                if abbreviated { VaporMarkdownPreview(row.prompt, size: 13, end: .truncated, selectable: true).textSelection(.enabled) }
                else { VaporMarkdown(row.prompt) }
            }
            if let headline = row.headline, !headline.isEmpty {
                if abbreviated { VaporMarkdownPreview(headline, end: .truncated, selectable: true).textSelection(.enabled) }
                else { VaporMarkdown(headline, size: 12) }
            }
        }
        .font(VaporFont.reading(13)).privacySensitive()
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
