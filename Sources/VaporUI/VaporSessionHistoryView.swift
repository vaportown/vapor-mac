// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

public struct VaporSessionHistoryView: View {
    public static let hostMenuID = "history-host"
    public typealias Loader = @Sendable (String?, String, SessionHistoryCursor?) async throws -> SessionHistoryPage
    private let hosts: [HostSummary]
    private let requiresHost: Bool
    private let load: Loader
    private let close: () -> Void
    @State private var browser: SessionHistoryBrowser
    private var menu = VaporPageMenu(VaporSessionHistoryView.hostMenuID)

    public init(hosts: [HostSummary], hostID: String?, requiresHost: Bool, load: @escaping Loader, close: @escaping () -> Void) {
        self.hosts = hosts
        self.requiresHost = requiresHost
        self.load = load
        self.close = close
        _browser = State(initialValue: SessionHistoryBrowser(hostID: hostID ?? (hosts.count == 1 ? hosts.first?.hostId : nil)))
    }

    public init(client: VaporClient, hosts: [HostSummary], hostID: String?, close: @escaping () -> Void) {
        self.init(hosts: hosts, hostID: hostID, requiresHost: client.mode.isCloudRelay, load: { hostID, query, before in
            do {
                return try await client.fetchSessionHistory(hostId: hostID, query: query, before: before)
            } catch {
                #if os(iOS)
                let temporary: Bool
                switch error {
                case let failure as VaporClientError where failure.isTemporaryTransportFailure: temporary = true
                case VaporClientError.httpError(let status, _) where status == 503 || status == 504: temporary = true
                default: temporary = false
                }
                guard temporary, let hostID, hosts.contains(where: { SessionIdentity.same($0.hostId, hostID) }) else { throw error }
                let replica = try PairedOfflineWorkspace.open(for: client.mode)
                return try await replica.history(host: hostID, query: query, cursor: before, limit: 25).markedDeviceCopy()
                #else
                throw error
                #endif
            }
        }, close: close)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button(browser.displayed == nil ? "Back to sessions" : "Back to results") {
                    if browser.displayed == nil { close() } else { browser.displayed = nil }
                }.buttonStyle(VaporActionButtonStyle(variant: .secondary))
                Spacer()
                Text("Session history").font(VaporFont.bold(15))
            }.vaporPageMargin()
            ZStack(alignment: .topLeading) {
                // Keep the native clip and its first visible row when a person reads
                // a result and returns. The covered list cannot request another page.
                results
                    .opacity(browser.displayed == nil ? 1 : 0)
                    .disabled(browser.displayed != nil)
                    .allowsHitTesting(browser.displayed == nil)
                    .accessibilityHidden(browser.displayed != nil)
                if let displayed = browser.displayed {
                    VaporSmoothScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            let title = displayed.displayTitle
                            let abbreviated = browser.page?.previewIds.contains(where: { SessionIdentity.same($0, displayed.id) }) == true
                            VaporMarkdownPreview(displayed.titleSource, size: 16, role: .heading, end: abbreviated ? .truncated : .complete)
                            if let state = displayed.state { Text(state.displayLabel).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted) }
                            if abbreviated { Text("Large record · abbreviated preview").font(VaporFont.regular(11)) }
                            if !displayed.prompt.isEmpty, !displayed.prompt.utf8.elementsEqual(title.utf8) {
                                if abbreviated {
                                    VaporMarkdownPreview(displayed.prompt, size: 14, end: .truncated, selectable: true).textSelection(.enabled)
                                } else {
                                    VaporMarkdown(displayed.prompt)
                                }
                            }
                            if let headline = displayed.headline, !headline.isEmpty {
                                if abbreviated { VaporMarkdownPreview(headline, end: .truncated, selectable: true).textSelection(.enabled) }
                                else { VaporMarkdown(headline, size: 12) }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).vaporPageMargin()
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .font(VaporFont.regular(13)).foregroundStyle(VaporTheme.ink)
        .padding(.vertical, VaporPageMargin.regular.rawValue).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(VaporTheme.panelBg)
        .overlay { menu.overlay }
        .onDisappear { menu.dismiss() }
        .coordinateSpace(name: "vaporPanel")
        .task(id: browser.revision) {
            let revision = browser.revision
            guard browser.loading, !requiresHost || browser.hostID != nil else { return }
            do {
                var before = browser.cursors.last
                let hostID = browser.hostID
                let query = browser.submitted
                // Sparse searches may cross empty, bounded server scan windows. Keep one gesture bounded locally too.
                for attempt in 0..<4 {
                    let result = try await load(hostID, query, before)
                    try Task.checkCancellation()
                    guard attempt < 3, result.tasks.isEmpty, let next = result.nextCursor else { browser.complete(.success(result), revision: revision); break }
                    before = next
                }
            } catch {
                guard !Task.isCancelled else { return }
                browser.complete(.failure(error), revision: revision)
            }
        }
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 12) {
            if requiresHost && hosts.count > 1 {
                VaporMenuTrigger(id: menu.id, coordinator: menu.coordinator, accessibilityId: "vapor.history.host", items: {
                    hosts.map { host in
                        VaporMenuItem(id: host.identityKey, title: host.name, detail: host.online ? nil : "Offline",
                                      isSelected: SessionIdentity.same(host.hostId, browser.hostID)) { browser.selectHost(host.hostId) }
                    }
                }) { _, _ in
                    HStack {
                        Text(hosts.first { SessionIdentity.same($0.hostId, browser.hostID) }?.name ?? "Choose a Mac")
                            .lineLimit(1)
                        VaporGlyphIcon(glyph: .chevronDown, size: 12)
                    }
                    .padding(8).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
                }.vaporPageMargin()
            }
            HStack {
                TextField("Search session history", text: $browser.query).textFieldStyle(.plain).onSubmit { browser.search() }
                Button("Search") { browser.search() }.buttonStyle(VaporActionButtonStyle(variant: .secondary))
                    .help("Search this host. Large records match their stored excerpts.")
                    .disabled(browser.query.utf8.count > 256)
            }.padding(8).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5)).vaporPageMargin()
            if requiresHost && browser.hostID == nil {
                Text("Choose a Mac to browse its session history.").font(VaporFont.reading(13)).vaporPageMargin()
            } else if let page = browser.page {
                let excerpts = Set(page.previewIds.map(SessionIdentity.component))
                if page.fromDevice {
                    Text("Showing history saved on this iPhone.").font(VaporFont.reading(11)).foregroundStyle(VaporTheme.inkMuted).vaporPageMargin()
                }
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if page.tasks.isEmpty {
                            Text(page.nextCursor == nil ? "No sessions matched." : "No matches yet. Continue searching older sessions.").font(VaporFont.reading(13))
                        }
                        ForEach(page.tasks, id: \.identityKey) { row in
                            let detail = [row.project, row.state?.displayLabel].compactMap { $0 }
                                .filter { !$0.isEmpty }.joined(separator: " · ")
                            Button { browser.displayed = row } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    VaporMarkdownPreview(row.titleSource, size: 13, role: .heading, end: excerpts.contains(row.identityKey) ? .truncated : .complete)
                                        .lineLimit(2)
                                    Text(verbatim: detail)
                                        .lineLimit(1).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .markdownRowActions()
                            .accessibilityLabel(Text(verbatim: row.displayTitle))
                            .accessibilityValue(Text(verbatim: detail))
                            VaporHairline(subtle: true)
                        }
                        if page.nextCursor != nil {
                            VaporPageFooter("Older sessions", id: browser.madeProgress ? browser.revision : nil,
                                            loading: browser.loading, error: browser.error) { browser.requestOlder() }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).vaporPageMargin()
                }
            } else if let error = browser.error {
                Text(error).font(VaporFont.reading(13)).foregroundStyle(VaporTheme.warn).vaporPageMargin()
                Button("Retry") { browser.reload() }.buttonStyle(VaporActionButtonStyle(variant: .secondary)).vaporPageMargin()
            } else { ProgressView("Loading sessions…").vaporPageMargin() }
        }
    }
}
