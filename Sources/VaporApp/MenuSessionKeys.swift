// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// The row being inspected is independent of the animation key. A queued
/// prompt can turn into a session in place while the person is reading.
enum MenuSessionTarget: Equatable {
    case task(GridMenu.Target)
    case pending(String)

    init(_ item: SessionListItem) {
        switch item {
        case .task(let task, _): self = .task(GridMenu.Target(task: task))
        case .queued(let prompt): self = .pending(prompt.id)
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.task(let left), .task(let right)): left.sameSession(as: right)
        case (.pending(let left), .pending(let right)): SessionIdentity.same(left, right)
        default: false
        }
    }

    static func shown(_ row: SessionListSection, recentLimit: Int) -> [SessionListItem] {
        row.section == .done ? Array(row.items.prefix(recentLimit)) : row.items
    }

    static func visible(_ rows: [SessionListSection], recentLimit: Int) -> [Self] {
        rows.flatMap { shown($0, recentLimit: recentLimit).map(Self.init) }
    }

    static func move(_ key: KeyEquivalent, from selection: Self?, in items: [Self]) -> Self? {
        guard !items.isEmpty else { return nil }
        switch key {
        case .home: return items.first
        case .end: return items.last
        case .upArrow, .downArrow:
            let forward = key == .downArrow
            guard let selection, let index = items.firstIndex(of: selection) else {
                return forward ? items.first : items.last
            }
            return items[min(items.count - 1, max(0, index + (forward ? 1 : -1)))]
        default: return selection
        }
    }

    static let pageSize = 12

    /// Only grow the closed section when the next selection needs it.
    static func advance(_ key: KeyEquivalent, from selection: Self?, in rows: [SessionListSection],
                        recentLimit: inout Int) -> Self? {
        let shown = visible(rows, recentLimit: recentLimit)
        if let count = rows.first(where: { $0.section == .done })?.items.count, count > recentLimit {
            if key == .end || (key == .upArrow && selection == nil) {
                recentLimit = count
            } else if key == .downArrow, selection == shown.last {
                recentLimit += pageSize
            } else {
                return move(key, from: selection, in: shown)
            }
            return move(key, from: selection, in: visible(rows, recentLimit: recentLimit))
        }
        return move(key, from: selection, in: shown)
    }

    @MainActor func open(in store: PoolStore, closed: Bool, recentLimit: Int) {
        guard store.isConnected, !store.browsingPromptHistory else { return }
        let rows = MenuSessionsView.sections(in: store)
        let current = Self.visible(closed ? rows.closed : rows.active, recentLimit: recentLimit)
        guard let selected = current.first(where: { $0 == self }) else { return }
        switch selected {
        case .task(let target):
            // Selection follows the conversation through activity changes.
            // Return requires the same unambiguous, live row as a click.
            guard let task = MenuSessionOffer(target.task, in: store).current(in: store) else { return }
            store.openMainWindow(pane: .sessions, selecting: task.hostIdentity)
        case .pending(let id): store.openMainWindow(selecting: id)
        }
    }
}

/// Only the menu bar window receives the handoff from its own prompt.
@MainActor @Observable
final class MenuSessionFocus {
    struct Request: Equatable {
        let closed: Bool
        let token = UUID()
    }

    private(set) var request: Request?

    func leavePrompt(_ store: PoolStore, window: NSWindow) -> Bool {
        guard store.isConnected, !store.browsingPromptHistory,
              let editor = window.firstResponder as? VaporComposerTextView,
              !editor.isSessionReply, !editor.hasMarkedText() else { return false }
        let sections = MenuSessionsView.sections(in: store)
        guard !sections.active.isEmpty || !sections.closed.isEmpty,
              window.makeFirstResponder(nil) else { return false }
        store.cancelPromptFocus()
        request = Request(closed: sections.active.isEmpty)
        return true
    }
}

/// A focused list gets a single stop in the Tab order. Arrow keys never
/// change selection while the person edits a reply inside the list.
struct MenuSessionKeys: ViewModifier {
    let store: PoolStore
    let menus: VaporOverlayCoordinator
    let rows: [SessionListSection]
    @Binding var recentLimit: Int
    @Binding var foldedRecent: Bool
    @Binding var selection: MenuSessionTarget?
    @Environment(MenuSessionFocus.self) private var focus: MenuSessionFocus?
    @FocusState private var focused: Bool

    private var targets: [MenuSessionTarget] { MenuSessionTarget.visible(rows, recentLimit: recentLimit) }

    func body(content: Content) -> some View {
        let visit = store.menuToolVisit
        let access = store.sessionApprovalRevision
        return content
            .focusable(!rows.isEmpty)
            .focused($focused)
            .focusEffectDisabled()
            .onChange(of: focus?.request) { _, next in
                guard let next, next.closed == (rows.first?.section == .done), !rows.isEmpty else { return }
                selection = targets.first
                focused = true
            }
            .onChange(of: focused) { _, gained in
                if gained { selection = selection ?? targets.first }
                else { selection = nil }
            }
            // AppKit can close and reopen this panel in one SwiftUI update.
            .onChange(of: visit) { _, _ in selection = nil; focused = false }
            .onChange(of: access) { _, _ in selection = nil; focused = false }
            .onKeyPress { press in
                guard focused, !menus.isMenuOpen,
                      store.menuToolVisit == visit, store.sessionApprovalRevision == access,
                      press.modifiers.intersection([.command, .shift, .option, .control]).isEmpty,
                      (NSApp.keyWindow?.firstResponder as? NSTextView)?.isEditable != true else { return .ignored }
                switch press.key {
                case .upArrow, .downArrow, .home, .end:
                    var limit = recentLimit
                    let next = MenuSessionTarget.advance(press.key, from: selection, in: rows, recentLimit: &limit)
                    if limit != recentLimit {
                        foldedRecent = false
                        recentLimit = limit
                    }
                    selection = next
                case .return, .space:
                    if press.phase == .down {
                        selection?.open(in: store, closed: rows.first?.section == .done, recentLimit: recentLimit)
                    }
                default: return .ignored
                }
                return .handled
            }
    }
}

struct MenuSessionOutline: View {
    @Environment(\.sessionScroll) private var sessionScroll

    var body: some View {
        RoundedRectangle(cornerRadius: 6).strokeBorder(VaporTheme.accent, lineWidth: 1.5)
            .allowsHitTesting(false)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("menuDocument")) } action: { rect in
                sessionScroll?.controller.reveal(top: rect.minY - 4, bottom: rect.maxY + 4)
            }
    }
}
