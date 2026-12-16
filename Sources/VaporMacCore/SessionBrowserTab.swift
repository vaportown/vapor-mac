// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Vapor keeps the wrapper ID through an in-place switch. A tab's history ID
/// has a different lifetime and must never be used as a wrapper ID.
public struct BrowserSessionLink: Codable, Equatable, Sendable, Hashable {
    public let sessionId: String?
    public let taskId: String?

    public init(
        sessionId: String? = nil,
        taskId: String? = nil
    ) {
        self.sessionId = sessionId
        self.taskId = taskId
    }

    public var isValid: Bool {
        guard sessionId != nil || taskId != nil else { return false }
        return [sessionId, taskId].compactMap { $0 }.allSatisfy { id in
            (1...256).contains(id.utf8.count) && id.utf8.allSatisfy { (33...126).contains($0) }
        }
    }

    /// The receiver can omit a task for a wrapper launched from a terminal.
    /// Every identifier supplied by the tab must match the current session.
    public func belongs(to current: Self) -> Bool {
        isValid && current.isValid &&
            (sessionId == nil || sessionId == current.sessionId) &&
            (taskId == nil || taskId == current.taskId)
    }
}

public struct BrowserPickedElement: Codable, Equatable, Sendable {
    public let tag: String
    public let role: String?
    public let selector: String
    public let label: String?
    public let react: BrowserReactContext?

    public init(
        tag: String,
        role: String? = nil,
        selector: String,
        label: String? = nil,
        react: BrowserReactContext? = nil
    ) {
        self.tag = tag
        self.role = role
        self.selector = selector
        self.label = label
        self.react = react
    }
}

public struct SessionBrowserSelection: Codable, Equatable, Sendable {
    public let id: String
    public let element: BrowserPickedElement

    public init(
        id: String,
        element: BrowserPickedElement
    ) {
        self.id = id
        self.element = element
    }
}

public struct SessionBrowserTab: Codable, Equatable, Sendable, Identifiable {
    public let tabId: String
    public let link: BrowserSessionLink
    public let documentId: String
    public let origin: String
    public let profile: String
    public let requestId: String?
    public let requestKind: String?
    public let canPick: Bool
    public let canPreview: Bool
    public let selection: SessionBrowserSelection?

    public init(
        tabId: String,
        link: BrowserSessionLink,
        documentId: String,
        origin: String,
        profile: String,
        requestId: String? = nil,
        requestKind: String? = nil,
        canPick: Bool,
        canPreview: Bool,
        selection: SessionBrowserSelection? = nil
    ) {
        self.tabId = tabId
        self.link = link
        self.documentId = documentId
        self.origin = origin
        self.profile = profile
        self.requestId = requestId
        self.requestKind = requestKind
        self.canPick = canPick
        self.canPreview = canPreview
        self.selection = selection
    }

    public var id: String { tabId }
}

public struct SessionBrowserResult: Codable, Equatable, Sendable {
    public let tab: SessionBrowserTab
    public let preview: String?
    public let selectionId: String?

    public init(
        tab: SessionBrowserTab,
        preview: String? = nil,
        selectionId: String? = nil
    ) {
        self.tab = tab
        self.preview = preview
        self.selectionId = selectionId
    }
}

/// These case names and labels define the local Browser /rpc wire format.
public enum SessionBrowserCommand: Encodable, Sendable {
    case sessionTabs
    case openSessionTab(link: BrowserSessionLink)
    case focusSessionRequest(link: BrowserSessionLink, requestId: String)
    case sessionTabAction(tabId: String, documentId: String, link: BrowserSessionLink, action: String, requestId: String? = nil)
}

extension String {
    var isBrowserRequestID: Bool {
        utf8.count == 64 && utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public extension SessionBrowserTab {
    /// The companion sends a web origin or a placeholder. Keep addresses
    /// with a path, entry fields, or instructions out of the session list.
    var wellFormed: Bool {
        func printable(_ value: String, _ limit: Int) -> Bool {
            (1...limit).contains(value.utf8.count) && value.utf8.allSatisfy { (32...126).contains($0) }
        }
        guard link.isValid, printable(tabId, 128), printable(profile, 128),
              documentId.utf8.count == 36, UUID(uuidString: documentId) != nil,
              (requestId == nil) == (requestKind == nil),
              requestKind.map({ $0 == "pick" || $0 == "handoff" }) ?? true,
              requestId.map({ $0.isBrowserRequestID && !canPick && !canPreview }) ?? true
        else { return false }
        if origin == "about:blank" || origin == "Private tab" {
            guard !canPick, !canPreview else { return false }
        } else {
            guard printable(origin, 320), !origin.contains("%"), !origin.contains(" "),
                  let url = URLComponents(string: origin), url.scheme == "https" || url.scheme == "http",
                  let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
                  url.path.isEmpty, url.query == nil, url.fragment == nil,
                  url.port.map({ (1...65535).contains($0) }) ?? true else { return false }
        }
        if let selection {
            guard canPick, selection.id.utf8.count == 36,
                  let id = UUID(uuidString: selection.id), id != UUID(uuidString: documentId),
                  printable(selection.element.selector, 192), printable(selection.element.tag, 20),
                  selection.element.role.map({ printable($0, 32) }) ?? true,
                  selection.element.label.map({ printable($0, 64) }) ?? true else { return false }
        }
        return true
    }
}
