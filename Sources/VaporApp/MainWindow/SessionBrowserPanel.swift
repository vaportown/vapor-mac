// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Keep the list local to this session. An outstanding request takes priority
/// over the first tab, even if Browser reports the tabs in a different order.
struct SessionBrowserPanel: View {
    let source: any SessionTabSource
    let task: TaskRecord
    let link: BrowserSessionLink
    let editor: SessionInput?
    let current: @MainActor () -> Bool
    var pinnedTab: String?

    @Environment(VaporOverlayCoordinator.self) private var menus: VaporOverlayCoordinator?
    @Environment(\.scenePhase) private var phase
    @State private var selectedID: String?
    @State private var compactPreview = true
    @State private var expandedPreview = false
    @State private var point: Point?
    @State private var action: Action?
    @State private var notice: String?

    private struct Point: Equatable {
        let tabID: String
        let documentID: String
        let selectionID: String
        let edit: UUID
    }

    private struct Selection: Equatable {
        let point: Point?
        let tab: SessionBrowserTab?
        let edit: UUID?
    }

    private enum Action: Equatable {
        case open
        case focusRequest
        case focus(SessionBrowserTab)
        case point(SessionBrowserTab, UUID)
        case refresh
    }

    private var active: Bool {
        current() && source.link(for: task) == link
    }

    static func needsSessionSpace(task: TaskRecord, link: BrowserSessionLink, tabs: [SessionBrowserTab]) -> Bool {
        task.browserNeed != nil || tabs.contains { $0.link.belongs(to: link) }
    }

    /// An explicit pin never inherits a manual choice or an unrelated request.
    static func selection(in tabs: [SessionBrowserTab], link: BrowserSessionLink,
                          pinned: String?, selected: String?, requested: SessionBrowserTab?) -> SessionBrowserTab? {
        let local = tabs.filter { $0.link.belongs(to: link) }
        if let pinned {
            let matches = local.filter { SessionIdentity.same($0.tabId, pinned) }
            return matches.count == 1 ? matches.first : nil
        }
        return local.first { SessionIdentity.same($0.tabId, selected) }
            ?? local.first { $0 == requested } ?? local.first { $0.requestId != nil } ?? local.first
    }

    private func canUse(_ tab: SessionBrowserTab) -> Bool {
        let tabs = source.tabs(for: task)
        guard tab.link.belongs(to: link), tabs.contains(tab) else { return false }
        return pinnedTab == nil || Self.selection(in: tabs, link: link, pinned: pinnedTab, selected: nil,
                                                  requested: nil) == tab
    }

    var body: some View {
        let tabs = source.tabs(for: task).filter { $0.link.belongs(to: link) }
        let request = task.browserNeed
        let target = request.flatMap { need in tabs.first { need.matches($0) } }
        let selected = Self.selection(in: tabs, link: link, pinned: pinnedTab, selected: selectedID, requested: target)
        VStack(alignment: .leading, spacing: 8) {
            if pinnedTab != nil, selected == nil {
                Text("This pinned tab is unavailable for this session.")
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vapor.session.browser.missing")
                Button("Check again") { start(.refresh) }
                    .accessibilityIdentifier("vapor.session.browser.refresh")
            } else if pinnedTab == nil, request != nil, target == nil {
                SessionBrowserWait(task: task, focus: { start(.focusRequest) }, refresh: { start(.refresh) })
            } else if let selected {
                tabRow(selected, tabs: tabs)
                    .onChange(of: selected.documentId) { _, _ in notice = nil }
            } else {
                Button("New browser tab for this session") { start(.open) }
                    .help("Open a new tab for this session in Vapor Browser")
                    .accessibilityIdentifier("vapor.session.browser.open")
            }
            if let notice {
                Text(verbatim: notice).font(VaporFont.reading(12))
                    .foregroundStyle(VaporTheme.warn)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vapor.session.browser.error")
            }
        }
        .font(VaporFont.regular(11))
        .foregroundStyle(VaporTheme.inkMuted)
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .disabled(action != nil)
        .privacySensitive()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.session.browser")
        .task(id: action) {
            if let action { await run(action) }
        }
        .onChange(of: selected?.documentId) { _, _ in expandedPreview = false }
        .onChange(of: selected?.canPreview) { _, _ in expandedPreview = false }
        .onChange(of: pinnedTab) { _, _ in
            point = nil
            action = nil
            notice = nil
            expandedPreview = false
            if menus?.isOpen(id: menuID) == true { menus?.dismiss() }
        }
        .onChange(of: request?.requestId) { _, _ in selectedID = nil }
        .onChange(of: Selection(point: point, tab: selected, edit: editor?.browserIntent)) { _, update in
            // Browser has already asked the person to use this element. Only
            // attach it to the unchanged reply that started this request.
            guard let pending = update.point else { return }
            guard let tab = update.tab, tab.tabId == pending.tabID, tab.documentId == pending.documentID,
                  update.edit == pending.edit, tab.requestId == nil else { point = nil; return }
            guard tab.canPick else { return }
            point = nil
            if tab.selection?.id == pending.selectionID { attach(tab, element: true) }
        }
        .onDisappear {
            if menus?.isOpen(id: menuID) == true { menus?.dismiss() }
        }
    }

    // spec[impl ui.action.primary] spec[impl ui.button.effect]
    private func tabRow(_ tab: SessionBrowserTab, tabs: [SessionBrowserTab]) -> some View {
        let waiting = tab.requestId != nil
        let edit = tab.permitsAttachment ? editor?.browserIntent : nil
        let layout = expandedPreview
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: compactPreview ? .top : .center, spacing: 10))
        return VStack(alignment: .leading, spacing: 8) {
            layout {
                if tab.canPreview, !waiting, phase == .active {
                    SessionTabPreview(tab: tab, source: source, task: task, compact: compactPreview,
                                      expanded: $expandedPreview)
                        .id([tab.tabId, tab.documentId])
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        tabLabel(tab, tabs: tabs)
                        Spacer(minLength: 2)
                        let focus = waiting ? (tab.requestKind == "pick" ? "Pick element…" : "Take control") : "Open tab"
                        Button(focus) { start(.focus(tab)) }
                            .buttonStyle(VaporActionButtonStyle(variant: waiting ? .inverted : .secondary, compact: true))
                            .help("Open this tab in Vapor Browser")
                            .fixedSize()
                            .accessibilityIdentifier("vapor.session.browser.focus")
                    }
                    if waiting {
                        Text(tab.requestKind == "pick" ? "Your agent asked you to point to an element."
                             : "Your agent needs you in Vapor Browser.").font(VaporFont.reading(12))
                            .foregroundStyle(VaporTheme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let edit {
                        MainFlowLayout {
                            Button(tab.selection == nil ? "Use in prompt" : "Use tab") { attach(tab, element: false) }
                                .help("Attach this tab to your reply")
                                .accessibilityIdentifier("vapor.session.browser.attach")
                            Button(tab.selection == nil ? "Point to element…" : "Point again…") { start(.point(tab, edit)) }
                                .help("Select an element in Vapor Browser to use in your reply")
                                .accessibilityIdentifier("vapor.session.browser.point")
                        }
                    } else if point?.documentID == tab.documentId && !tab.canPick {
                        Text("Choose an element in Vapor Browser.").font(VaporFont.reading(12))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if edit != nil, let selection = tab.selection, point == nil {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: selection.element.selectionTitle)
                            .font(VaporFont.regular(12))
                            .foregroundStyle(VaporTheme.ink)
                            .lineLimit(2)
                        if let react = selection.element.react, let nearest = react.components.first {
                            Text(verbatim: "React · " + nearest)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(react.description)
                                .accessibilityLabel(react.description)
                        } else if selection.element.label != nil {
                            Text(verbatim: selection.element.selectionKind)
                        }
                    }
                    Spacer(minLength: 0)
                    Button("Use element") { attach(tab, element: true) }
                        .fixedSize()
                        .accessibilityIdentifier("vapor.session.browser.element")
                }
            }
        }
        .padding(10)
        .onGeometryChange(for: Bool.self) { $0.size.width < 328 } action: { compactPreview = $0 }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(waiting ? VaporTheme.warn.opacity(0.10) : VaporTheme.fieldBg))
    }

    private var menuID: String { "session.browser.tabs." + task.hostIdentity }

    @ViewBuilder
    private func tabLabel(_ tab: SessionBrowserTab, tabs: [SessionBrowserTab]) -> some View {
        let label = Text(verbatim: tab.pageLabel)
            .font(VaporFont.regular(12))
            .foregroundStyle(VaporTheme.ink)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(tab.origin)
        if pinnedTab == nil, tabs.count > 1, let menus {
            VaporMenuTrigger(id: menuID, coordinator: menus, minWidth: 200, maxWidth: 330,
                             accessibilityId: "vapor.session.browser.tabs", items: {
                tabs.map { item in
                    VaporMenuItem(id: item.tabId, title: item.pageLabel, subtitle: item.profile,
                                  detail: item.requestId == nil ? nil : "Needs you", isSelected: item.tabId == tab.tabId) {
                        guard active, source.tabs(for: task).contains(item) else { return }
                        selectedID = item.tabId
                    }
                }
            }) { open, hover in
                HStack(spacing: 4) {
                    label
                    VaporGlyphIcon(glyph: .chevronDown, size: 12)
                }
                .frame(minHeight: 24)
                .background(open || hover ? VaporTheme.rowHover : .clear)
                .contentShape(Rectangle())
                .help("Choose a tab for this session")
                .accessibilityLabel("Choose browser tab")
                .accessibilityValue(tab.pageLabel)
            }
        } else {
            label
        }
    }

    private func attach(_ tab: SessionBrowserTab, element: Bool) {
        guard active, action == nil, canUse(tab), let editor, editor.timing != nil,
              let context = SessionBrowserAttachment(source: source, task: task, tab: tab, useElement: element)
        else { return }
        editor.attach(context)
    }

    private func start(_ next: Action) {
        guard active, action == nil else { return }
        notice = nil
        action = next
    }

    private func run(_ request: Action) async {
        defer { if action == request { action = nil } }
        guard active, !Task.isCancelled else { return }
        do {
            switch request {
            case .refresh:
                guard await source.refresh() else { throw CancellationError() }
            case .focusRequest:
                guard pinnedTab == nil, task.browserNeed != nil else { return }
                try await source.focusRequest(for: task)
            case .open:
                guard pinnedTab == nil, !Self.needsSessionSpace(task: task, link: link, tabs: source.tabs(for: task)) else { return }
                let opened = try await source.open(link)
                guard !Task.isCancelled, active, opened.link.belongs(to: link) else { return }
                selectedID = opened.tabId
            case .focus(let tab):
                guard canUse(tab) else { return }
                _ = try await source.perform("focus", on: tab)
            case .point(let tab, let edit):
                guard canUse(tab), editor?.browserIntent == edit else { return }
                let reply = try await source.perform("point", on: tab)
                guard !Task.isCancelled, active, reply.tab.documentId == tab.documentId,
                      reply.tab.tabId == tab.tabId, let id = reply.selectionId else { return }
                point = Point(tabID: tab.tabId, documentID: tab.documentId, selectionID: id, edit: edit)
            }
        } catch {
            guard active, !Task.isCancelled else { return }
            notice = (error as? SessionBrowserStore.Failure ?? .unavailable).errorDescription
        }
    }
}

/// A device may take control while a request is visible, and a remote
/// session must never redirect to an unrelated tab on this Mac.
struct SessionBrowserWait: View {
    let task: TaskRecord
    var focus: (() -> Void)?
    var refresh: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if task.browserNeed?.primary == true, let attention = task.attention {
                Group {
                    if attention.kind == .question { VaporMarkdown(attention.message, size: 12) }
                    else { Text(verbatim: attention.message).font(VaporFont.bold(12)) }
                }
                    .foregroundStyle(VaporTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if task.browserNeed?.shared == true {
                Text("This tab is shared with your paired iPhone.").font(VaporFont.reading(12))
            } else if focus == nil || task.browserNeed?.primary != true {
                Text("Open Vapor Browser on the Mac running this session.").font(VaporFont.reading(12))
            }
            if let focus, let refresh {
                MainFlowLayout {
                    Button("Open in Browser", action: focus)
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .accessibilityIdentifier("vapor.session.browser.request")
                    Button("Check again", action: refresh)
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .accessibilityIdentifier("vapor.session.browser.refresh")
                }
            }
        }
        .font(VaporFont.regular(12))
        .foregroundStyle(VaporTheme.ink)
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaporTheme.warn.opacity(0.10)))
    }
}
