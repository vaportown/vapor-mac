// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// One reader per eligible Mac. A new connection to the same Mac starts a new visit.
struct OlderSessionSource: Identifiable {
    struct ID: Hashable, Sendable {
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
        return try await SessionHistoryPage.scan(before: before, fromDevice: false, skips: PoolState.maxTrackedTasks / 25) { cursor in
            guard current() else { throw CancellationError() }
            let page = try await read(host, query, cursor)
            guard current() else { throw CancellationError() }
            return page
        } shouldSkip: { page in
            visible(page, excluding: excluding()).isEmpty
        }
    }
}

extension OlderSessionSource {
    @MainActor func excluded(_ store: PoolStore, model: MainWindowModel) -> Set<String> {
        let grid = model.missionGrid
        return excluded(tasks: store.gridPresentation.tasks,
                        missions: grid.scope == MissionGridScope(store) ? grid.rows : [])
    }

    @MainActor static func targets(_ store: PoolStore, model: MainWindowModel) -> [Self] {
        guard model.showsArchive, store.allowConnections, !store.selectionNeedsSessionList,
              model.canPageSessionGrid(store) else { return [] }
        return targets(client: store.client, state: store.accountPresentation, generation: store.connectionGeneration,
                       archived: model.showsArchive, current: store.sessionsCurrent, filter: model.filter)
    }
}

/// Read older sessions only while the matching archive is visible.
struct OlderSessionSection: View {
    let source: OlderSessionSource
    let store: PoolStore
    let model: MainWindowModel
    let columns: Int
    let size: CGSize
    let renderWindow: SessionRenderWindow

    @State private var browser = SessionHistoryBrowser(hostID: nil, autoStart: false)
    @Namespace private var visit

    private var current: Bool {
        OlderSessionSource.targets(store, model: model).contains { $0.id == source.id }
    }

    private var excluded: Set<String> {
        source.excluded(store, model: model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VaporSectionHeader(source.name.map { "Older sessions · " + $0 } ?? "Older sessions")
                .lineLimit(2)
                .font(VaporFont.regular(11))
                .foregroundStyle(VaporTheme.inkMuted)
            if source.query.utf8.count > 256 {
                note("Shorten the filter to search older sessions.")
            } else {
                if let page = browser.page {
                    let hidden = excluded
                    let rows = source.visible(page, excluding: hidden)
                    if rows.isEmpty {
                        note(page.nextCursor == nil ? "No older sessions match." : "No matches yet. Continue searching older sessions.")
                    } else {
                        cards(rows, page: page, hidden: hidden)
                    }
                }
                if browser.page == nil || browser.page?.nextCursor != nil {
                    VaporPageFooter("Show older", id: store.isMainWindowOpen && browser.madeProgress ? browser.revision : nil,
                                    loading: browser.loading, error: browser.error.map { _ in "Could not read older sessions from this Mac." }) {
                        guard current else { return }
                        browser.requestOlder()
                    }
                    .accessibilityIdentifier("vapor.grid.archive.older")
                }
            }
        }
        .task(id: browser.revision) {
            guard browser.loading, current else { return }
            let revision = browser.revision
            let client = store.client
            do {
                if browser.page == nil, !source.query.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
                let page = try await source.page(before: browser.cursors.last, current: { current }, excluding: { excluded }) {
                    try await client.fetchSessionHistory(hostId: $0, query: $1, before: $2)
                }
                let visible = SessionHistoryPage(tasks: source.visible(page, excluding: excluded),
                                                 nextCursor: page.nextCursor, previewIds: page.previewIds)
                browser.complete(.success(visible), revision: revision)
            } catch {
                guard !Task.isCancelled, current else { return }
                browser.complete(.failure(error), revision: revision)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            .fixedSize(horizontal: false, vertical: true)
    }

    // spec[impl session.grid.layout]
    private func cards(_ rows: [SessionHistoryRow], page: SessionHistoryPage, hidden: Set<String>) -> some View {
        let marked = source.archivedIDs(store.marks.marks)
        let excerpts = Set(page.previewIds.map(SessionIdentity.component))
        let per = max(1, columns)
        let count = (rows.count + per - 1) / per
        // Pages only append. A resize or a newly tracked session can move
        // a different record under the pointer before mouse-up.
        let layout = OlderSessionBand.Layout(columns: per, hidden: rows.count == page.tasks.count ? [] : hidden)
        let selected = browser.displayed?.identityKey
        let action = OlderSessionAction(visit: visit, source: source.id, store: store, model: model, browser: $browser)
        let expanded = selected.flatMap { id in rows.firstIndex { $0.identityKey == id }.map { $0 / per } }
        return OlderSessionLines(window: renderWindow, count: count, height: size.height, detail: expanded,
                                 layout: layout) { line, reuse in
            let group = rows[(line * per)..<min((line + 1) * per, rows.count)]
            return OlderSessionButtons(columns: per, size: size, cards: group.indices.map { index in
                let row = rows[index]
                let key = row.identityKey
                return OlderSessionButton(id: reuse ? .column(index % per) : .record(key),
                                          row: row, size: size, selected: selected == key,
                                          abbreviated: excerpts.contains(key), marked: marked.contains(key),
                                          action: action)
            })
        } preview: { detail in
            preview(detail.row, abbreviated: detail.abbreviated)
        }
    }

    private func preview(_ row: SessionHistoryRow, abbreviated: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VaporMarkdownPreview(row.titleSource, size: 13, role: .heading, end: abbreviated ? .truncated : .complete)
                Spacer()
                Button("Close preview") {
                    guard current, browser.displayed?.identityKey == row.identityKey else { return }
                    browser.displayed = nil
                }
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

// Compare actions by the lifetime of their section. Read the binding only
// on a tap, including when a retained card spans two pages.
private struct OlderSessionAction: Equatable, Sendable {
    let visit: Namespace.ID
    let source: OlderSessionSource.ID
    let store: PoolStore
    let model: MainWindowModel
    let browser: Binding<SessionHistoryBrowser>

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.visit == rhs.visit && lhs.source == rhs.source && lhs.store === rhs.store && lhs.model === rhs.model
    }

    @MainActor func toggle(_ key: String) {
        guard let current = OlderSessionSource.targets(store, model: model).first(where: { $0.id == source }),
              !current.excluded(store, model: model).contains(key) else { return }
        browser.wrappedValue.togglePreview(key)
    }
}

extension SessionHistoryBrowser {
    mutating func togglePreview(_ key: String) {
        if displayed?.identityKey == key {
            displayed = nil
        } else if let row = page?.tasks.first(where: { $0.identityKey == key }) {
            displayed = row
        }
    }
}

// Compare a line's buttons before building their grid. The preview and
// spacing depend on whether this line is selected or ends the document.
private struct OlderSessionButtons: View, Equatable {
    let columns: Int
    let size: CGSize
    let cards: [OlderSessionButton]

    func line<Preview: View>(last: Bool, preview: (OlderSessionButton) -> Preview) -> some View {
        let detail = cards.first { $0.selected }
        return VStack(alignment: .leading, spacing: 6) {
            self.equatable()
            if let detail { preview(detail) }
        }
        .padding(.bottom, last ? 0 : (detail == nil ? CGFloat(GridDensity.gap) : 6))
    }

    var body: some View {
        FixedCellGrid(columns: columns, cell: size, gap: CGFloat(GridDensity.gap)) {
            ForEach(cards, id: \.id) { card in card }
        }
    }
}

private struct OlderSessionButton: View, Equatable {
    enum ID: Hashable {
        case record(String)
        case column(Int)
    }

    let id: ID
    let row: SessionHistoryRow
    let size: CGSize
    let selected: Bool
    let abbreviated: Bool
    let marked: Bool
    let action: OlderSessionAction

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.action == rhs.action && lhs.size == rhs.size && lhs.selected == rhs.selected
            && lhs.marked == rhs.marked && lhs.abbreviated == rhs.abbreviated
            && lhs.row == rhs.row && SessionIdentity.same(lhs.row.id, rhs.row.id)
            && SessionIdentity.same(lhs.row.title, rhs.row.title)
            && SessionIdentity.same(lhs.row.project, rhs.row.project)
            && SessionIdentity.same(lhs.row.prompt, rhs.row.prompt)
            && SessionIdentity.same(lhs.row.headline, rhs.row.headline)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button {
            action.toggle(row.identityKey)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                VaporMarkdownPreview(row.titleSource, size: 12, role: .title, end: abbreviated ? .truncated : .complete)
                    .lineLimit(size.height < 80 ? 1 : 2)
                HStack(spacing: 6) {
                    if marked { Text("Archived").foregroundStyle(VaporTheme.accent) }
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
        .accessibilityIdentifier("vapor.grid.older.\(action.source.target ?? ""):\(row.identityKey)")
        .accessibilityValue(selected ? "Expanded" : "Collapsed")
        .accessibilityHint(selected ? "Hide saved details." : "Read saved details.")
    }
}

/// Reserved rows and an inline detail share one scroll document. History
/// positions never enter SessionFrames or trigger a live summary request.
@MainActor @Observable
final class OlderSessionBand {
    struct Section: Equatable {
        let frame: CGRect
        let count: Int
        let step: CGFloat
        let detail: Int?

        func range(for clip: CGRect) -> Range<Int> {
            // Include a partial line and a spare line on either side. Keep
            // a short list intact when the two end buffers nearly meet.
            let length = Int(ceil(clip.height / step)) + 3
            if count <= 2 * length + 1 { return 0..<count }
            let top = clip.minY - frame.minY
            var y = top
            if let detail {
                // Discount only the part of the preview above the clip.
                let edge = CGFloat(detail + 1) * step
                let extra = max(0, frame.height - CGFloat(count) * step + CGFloat(GridDensity.gap))
                y -= min(extra, max(0, top - edge))
            }
            let start = min(count - length, max(0, Int(floor(y / step)) - 1))
            return start..<(start + length)
        }
    }

    @ObservationIgnored var section: Section?
    // A resize during a press can change the positions without changing
    // the visible lines on release. Observe both sets.
    private var held: IndexSet?
    // Seed the first screen before the layout reports its clip.
    private static let firstScreen = 12
    private var visible = IndexSet(integersIn: 0..<OlderSessionBand.firstScreen)
    private var keyboard: Bool?

    // Keyboard and assistive navigation need every button from the first
    // layout. Keep stable groups so a preview or another page only changes
    // the affected lines. A partial group keeps its start when it grows.
    func documentGroups(count: Int, accessible: Bool, initialKeyboard: @autoclosure () -> Bool = false) -> [Range<Int>]? {
        guard accessible || (keyboard ?? initialKeyboard()) else { return nil }
        let length = 16
        return stride(from: 0, to: count, by: length).map { $0..<min(count, $0 + length) }
    }

    func lines(count: Int, detail: Int?) -> [Int] {
        var result = visible.intersection(IndexSet(integersIn: 0..<count))
        if result.isEmpty { result = IndexSet(integersIn: 0..<min(count, Self.firstScreen)) }
        if let detail { result.insert(detail) }
        return Array(result)
    }

    struct Layout: Hashable {
        let columns: Int
        let hidden: Set<String>
    }

    struct Line: Identifiable {
        enum ID: Hashable {
            case position(Int, Layout)
            case row(Int)
        }

        let id: ID
        let index: Int
        var reuse: Bool {
            if case .position = id { return true }
            return false
        }
    }

    func positions(count: Int, detail: Int?, layout: Layout) -> [Line] {
        let shown = lines(count: count, detail: detail)
        // A moving window of consecutive lines visits each position once.
        // Keep pressed rows in place until mouse-up and let an open preview
        // keep its position even when the preview scrolls offscreen.
        let pinned = held ?? visible
        let length = max(1, (pinned.last ?? 0) - (pinned.first ?? 0) + 1)
        let reserved = detail.map { $0 % length }
        return shown.map { index in
            let position = index % length
            let reuse = index == detail || (pinned.contains(index) && position != reserved)
            return Line(id: reuse ? .position(position, layout) : .row(index), index: index)
        }
    }

    func update(clip: CGRect, keyboard: Bool, pressed: Bool) {
        if self.keyboard != keyboard { self.keyboard = keyboard }
        if !pressed, held != nil { held = nil }
        guard let section, !clip.isEmpty else { return }
        // Preserve the mouse-down target through a scroll until mouse-up.
        if pressed && held == nil { held = visible }
        var rows = IndexSet(integersIn: section.range(for: clip))
        if let held { rows.formUnion(held) }
        if visible != rows { visible = rows }
    }
}

// Lay out a whole group at once. Only the preview needs measurement.
// It follows its line in the subview order so keyboard focus stays local.
private struct OlderSessionGroupLayout: Layout {
    let columns: Int
    let cell: CGSize
    let count: Int
    let preview: Int?
    private var gap: CGFloat { CGFloat(GridDensity.gap) }
    private var lines: Int { (count + columns - 1) / columns }
    private var advance: CGFloat { cell.height + gap }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let used = CGFloat(min(columns, count))
        var size = CGSize(width: max(0, used * (cell.width + gap) - gap),
                          height: max(0, CGFloat(lines) * advance - gap))
        if let preview, subviews.indices.contains(preview) {
            let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? size.width
            let detail = subviews[preview].sizeThatFits(ProposedViewSize(width: width, height: nil))
            size.width = max(size.width, detail.width)
            size.height += detail.height + (preview == count ? 6 : 12 - gap)
        }
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var index = 0
        var top = bounds.minY
        for (slot, view) in subviews.enumerated() {
            if slot == preview {
                let point = CGPoint(x: bounds.minX, y: top + CGFloat((index - 1) / columns) * advance + cell.height + 6)
                let fit = ProposedViewSize(width: bounds.width, height: nil)
                view.place(at: point, anchor: .topLeading, proposal: fit)
                top += view.sizeThatFits(fit).height + 12 - gap
            } else {
                let point = CGPoint(x: bounds.minX + CGFloat(index % columns) * (cell.width + gap),
                                    y: top + CGFloat(index / columns) * advance)
                view.place(at: point, anchor: .topLeading, proposal: ProposedViewSize(cell))
                index += 1
            }
        }
    }
}

private struct OlderSessionGroup<Preview: View>: View, Equatable {
    let rows: [OlderSessionButtons]
    let last: Bool
    let preview: (OlderSessionButton) -> Preview

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        // Each button compares its section, action, exact text and preview state.
        lhs.last == rhs.last && lhs.rows == rhs.rows
    }

    var body: some View {
        if let first = rows.first {
            let detail = rows.firstIndex { row in row.cards.contains { $0.selected } }
            let count = (rows.count - 1) * first.columns + (rows.last?.cards.count ?? 0)
            let slot = detail.map { min(count, ($0 + 1) * first.columns) }
            OlderSessionGroupLayout(columns: first.columns, cell: first.size, count: count, preview: slot) {
                ForEach(rows.indices, id: \.self) { index in
                    let buttons = rows[index]
                    ForEach(buttons.cards, id: \.id) { card in card }
                    if index == detail, let selected = buttons.cards.first(where: { $0.selected }) {
                        preview(selected)
                    }
                }
            }
            .padding(.bottom, last ? 0 : (detail == rows.count - 1 ? 6 : CGFloat(GridDensity.gap)))
        }
    }
}

private struct OlderSessionLines<Preview: View>: View {
    let window: SessionRenderWindow
    let count: Int
    let height: CGFloat
    let detail: Int?
    let layout: OlderSessionBand.Layout
    let buttons: (Int, Bool) -> OlderSessionButtons
    let preview: (OlderSessionButton) -> Preview
    @State private var band = OlderSessionBand()
    @Environment(\.accessibilityEnabled) private var accessibility
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl

    var body: some View {
        let gap = CGFloat(GridDensity.gap)
        let step = height + gap
        let groups = band.documentGroups(count: count, accessible: accessibility || voiceOver || switchControl,
                                         initialKeyboard: window.fullKeyboardAccess)
        let shown = groups == nil ? band.positions(count: count, detail: detail, layout: layout) : []
        // A preview or a pressed line can sit outside the visible range.
        // Reserve every intervening gap without creating those buttons.
        let tail = groups == nil ? count - (shown.last?.index ?? -1) - 1 : 0
        VStack(alignment: .leading, spacing: 0) {
            if let groups {
                ForEach(groups, id: \.lowerBound) { range in
                    OlderSessionGroup(rows: range.map { buttons($0, false) }, last: range.upperBound == count,
                                      preview: preview)
                        .equatable()
                        // Move each group together when a preview shifts the rows below it.
                        // A flat list makes SwiftUI reposition thousands of individual layers.
                        .geometryGroup()
                }
            } else {
                ForEach(Array(shown.enumerated()), id: \.element.id) { offset, position in
                    let index = position.index
                    let previous = offset == 0 ? -1 : shown[offset - 1].index
                    buttons(index, position.reuse)
                        .line(last: index == count - 1, preview: preview)
                        .padding(.top, CGFloat(index - previous - 1) * step)
                }
            }
        }
        .padding(.bottom, tail == 0 ? 0 : CGFloat(tail) * step - gap)
        .onGeometryChange(for: OlderSessionBand.Section.self) { [count, detail] geo in
            .init(frame: geo.frame(in: .named("summaryDocument")), count: count, step: step, detail: detail)
        } action: { section in
            window.attach(band, section: section)
        }
        .onAppear {
            if let section = band.section { window.attach(band, section: section) }
        }
        .onDisappear { window.detach(band) }
    }
}
