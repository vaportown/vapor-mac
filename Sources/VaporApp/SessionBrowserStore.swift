// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

import Observation
import VaporMacCore

/// Neither the session identifiers nor a local preview may follow a redirect.
final class SessionBrowserLocalRequest: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
@Observable
final class SessionBrowserStore: SessionTabSource {
    enum Failure: LocalizedError {
        case unavailable, changed, olderBrowser, missingBrowser

        var errorDescription: String? {
            switch self {
            case .olderBrowser:
                "Update Vapor Browser to 0.10 or later and reopen it to use a tab in this session."
            case .missingBrowser:
                "Install Vapor Browser in Settings under Tools, then try again."
            case .changed:
                "The tab or session changed. Choose the tab again."
            case .unavailable:
                "Couldn’t reach the tab. Check Vapor Browser in Settings under Tools, then try again."
            }
        }
    }

    @ObservationIgnored weak var pool: PoolStore?
    private(set) var tabs: [SessionBrowserTab] = []
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var read: UUID?
    @ObservationIgnored private var nextCheck: ContinuousClock.Instant?
    private let preview: Bool

    init() { preview = false }

    init(preview tabs: [SessionBrowserTab]) {
        self.tabs = tabs
        preview = true
    }

    func link(for task: TaskRecord) -> BrowserSessionLink? {
        guard task.state.isActive, task.sessionId != nil else { return nil }
        if !preview {
            guard let pool, let host = pool.sessionBrowserHost,
                  Self.local(task, on: host),
                  pool.state.tasks.contains(where: { $0.state.isActive && $0.hasSameArchiveBinding(as: task) })
            else { return nil }
        }
        let wrapper = task.sessionId
        // A terminal wrapper has no VAPOR_TASK_ID. Its displayed task ID is
        // assigned by the host after launch and is not in the agent's shell.
        let value = BrowserSessionLink(sessionId: wrapper, taskId: task.isTerminalSession && wrapper != nil ? nil : task.id)
        return value.isValid && (preview || owns(value)) ? value : nil
    }

    func tabs(for task: TaskRecord) -> [SessionBrowserTab] {
        guard let current = link(for: task) else { return [] }
        // A second row can appear before the next Browser poll.
        return tabs.filter { $0.link.belongs(to: current) && (preview || owns($0.link)) }
    }

    // Browser can be ahead of the service. A session with multiple requests
    // offers one action at a time, so leave the other tabs in the menu.
    func tabIDsWithActions(in rows: [TaskRecord], hiding: (TaskRecord) -> Bool = { _ in false }) -> Set<String> {
        Set(rows.compactMap { task in
            guard let need = task.browserNeed, !hiding(task) else { return nil }
            return tabs(for: task).first(where: need.matches)?.tabId
        })
    }

    func invalidate() {
        generation = UUID()
        read = nil
        nextCheck = nil
        if !tabs.isEmpty { tabs = [] }
    }

    func recheck(visible: Bool, now: ContinuousClock.Instant = .now) {
        guard visible, !preview, read == nil, nextCheck.map({ now >= $0 }) ?? true else { return }
        guard let pool, pool.sessionBrowserHost != nil, pool.state.tasks.contains(where: { $0.state.isActive })
        else { invalidate(); return }
        nextCheck = now + .seconds(2)
        Task { [weak self] in
            guard let self, read == nil else { return }
            if !(await refresh()), read == nil { nextCheck = now + .seconds(10) }
        }
    }

    /// The daemon also lists wrappers registered from another Mac. It
    /// watches a PID only on this host. Pause through a switch until the
    /// wrapper registers locally again, without closing the Browser tab.
    private static func local(_ task: TaskRecord, on host: String) -> Bool {
        task.state.isActive && SessionIdentity.same(task.hostId, host)
            && task.sessionId?.isEmpty == false && (task.pid ?? 0) > 0
    }

    private func owns(_ link: BrowserSessionLink) -> Bool {
        guard let pool, let host = pool.sessionBrowserHost else { return false }
        var matched = false
        for task in pool.state.tasks where Self.local(task, on: host) {
            guard link.belongs(to: BrowserSessionLink(sessionId: task.sessionId, taskId: task.id)) else { continue }
            if matched { return false }
            matched = true
        }
        return matched
    }

    private func call<T: Decodable & Sendable>(_ command: SessionBrowserCommand) async throws -> T {
        try Task.checkCancellation()
        guard let pool, let host = pool.sessionBrowserHost, !preview else { throw Failure.unavailable }
        let scope = generation
        let data = try await pool.sessionBrowserRPC(command)
        try Task.checkCancellation()
        guard generation == scope, SessionIdentity.same(host, pool.sessionBrowserHost) else { throw Failure.changed }
        let response = try JSONDecoder().decode(BrowserRPCEnvelope<T>.self, from: data)
        guard response.ok, let value = response.data else { throw Failure.unavailable }
        return value
    }

    @discardableResult
    func refresh() async -> Bool {
        if preview { return true }
        let request = UUID()
        read = request
        defer { if read == request { read = nil } }
        do {
            let current: [SessionBrowserTab] = try await call(.sessionTabs)
            guard read == request else { return false }
            guard current.count <= 1024, Set(current.map(\.tabId)).count == current.count else { throw Failure.changed }
            let live = current.filter { $0.wellFormed && owns($0.link) }
            if tabs != live { tabs = live }
            return true
        } catch {
            if read == request, !tabs.isEmpty { tabs = [] }
            return false
        }
    }

    func open(_ link: BrowserSessionLink) async throws -> SessionBrowserTab {
        guard let pool, owns(link) else { throw Failure.changed }
        let scope = generation
        try await pool.prepareSessionBrowser()
        guard scope == generation, owns(link) else { throw Failure.changed }
        let tab: SessionBrowserTab = try await call(.openSessionTab(link: link))
        guard owns(link), tab.link == link, tab.wellFormed else { throw Failure.changed }
        read = nil
        tabs.removeAll { $0.tabId == tab.tabId }
        tabs.append(tab)
        return tab
    }

    func focusRequest(for task: TaskRecord) async throws {
        guard let link = link(for: task), let need = task.browserNeed,
              let live = pool?.state.tasks.first(where: { $0.hasSameArchiveBinding(as: task) }),
              live.browserNeed?.requestId == need.requestId else { throw Failure.changed }
        let focused: Bool = try await call(.focusSessionRequest(link: link, requestId: need.requestId))
        guard focused else { throw Failure.changed }
    }

    func perform(_ action: String, on tab: SessionBrowserTab) async throws -> SessionBrowserResult {
        guard ["focus", "point", "preview"].contains(action), owns(tab.link), tabs.contains(tab),
              action != "point" || tab.canPick, action != "preview" || tab.canPreview else { throw Failure.changed }
        let result: SessionBrowserResult = try await call(.sessionTabAction(
            tabId: tab.tabId, documentId: tab.documentId, link: tab.link, action: action, requestId: tab.requestId))
        guard result.tab.wellFormed, result.tab.link == tab.link, result.tab.tabId == tab.tabId,
              result.tab.documentId == tab.documentId, owns(tab.link),
              let index = tabs.firstIndex(of: tab) else { throw Failure.changed }
        if action == "preview" {
            guard result.tab == tab, result.tab.canPreview else { throw Failure.changed }
        } else {
            read = nil
            tabs[index] = result.tab
        }
        return result
    }
}
