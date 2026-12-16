// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

@MainActor
protocol SessionTabSource: AnyObject {
    func link(for task: TaskRecord) -> BrowserSessionLink?
    func tabs(for task: TaskRecord) -> [SessionBrowserTab]
    func open(_ link: BrowserSessionLink) async throws -> SessionBrowserTab
    func perform(_ action: String, on tab: SessionBrowserTab) async throws -> SessionBrowserResult
    func focusRequest(for task: TaskRecord) async throws
    @discardableResult func refresh() async -> Bool
}

extension BrowserPickedElement {
    var selectionKind: String { (role ?? tag).capitalized }
    var selectionTitle: String { label ?? selectionKind }
}

extension SessionBrowserTab {
    var pageLabel: String {
        if origin == "about:blank" { return "New tab" }
        for prefix in ["https://", "http://"] where origin.hasPrefix(prefix) {
            return String(origin.dropFirst(prefix.count))
        }
        return origin
    }

    var permitsAttachment: Bool {
        canPick && requestId == nil && requestKind == nil
    }
}

/// A reply names one document or selection. Never put a page title, selector,
/// URL, or label in the command an agent receives.
@MainActor
struct SessionBrowserAttachment {
    private weak var source: (any SessionTabSource)?
    private let task: TaskRecord
    private let tab: SessionBrowserTab
    let selection: SessionBrowserSelection?

    init?(source: any SessionTabSource, task: TaskRecord, tab: SessionBrowserTab, useElement: Bool) {
        guard tab.wellFormed, tab.permitsAttachment, !useElement || tab.selection != nil else { return nil }
        self.source = source
        self.task = task
        self.tab = tab
        selection = useElement ? tab.selection : nil
        guard available else { return nil }
    }

    var origin: String { tab.origin }
    var title: String { selection?.element.selectionTitle ?? tab.pageLabel }
    var reference: String { "Browser context: vapor-browser context \(selection?.id ?? tab.documentId)" }

    func belongs(to subject: SessionApprovalSubject) -> Bool {
        SessionIdentity.same(task.hostId, subject.hostID)
            && SessionIdentity.same(task.id, subject.taskID)
            && SessionIdentity.same(task.sessionId, subject.sessionID)
            && task.createdAtSecs == subject.createdAtSecs
    }

    var available: Bool {
        guard let source, let link = source.link(for: task), tab.link.belongs(to: link) else { return false }
        let matches = source.tabs(for: task).filter { SessionIdentity.same($0.tabId, tab.tabId) }
        guard matches.count == 1, let live = matches.first, live.permitsAttachment,
              live.link == tab.link, live.documentId == tab.documentId,
              live.origin == tab.origin, live.profile == tab.profile else { return false }
        return selection == nil || live.selection == selection
    }

    func check() async -> Bool {
        guard available, await source?.refresh() == true else { return false }
        return available
    }
}
