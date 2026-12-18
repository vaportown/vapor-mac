// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A reviewed arrangement contains no tab IDs, session references, app
/// installations, file handles or content. Focus is a position, so two tabs
/// of the same kind and name still have independent selection and pin state.
// spec[impl field.agent.tabs+2] spec[impl field.agent.visibility+2]
public struct NearbyPanelLayout: Sendable {
    public struct Item: Codable, Sendable {
        public let title: String
        public let pinned: Bool
        package let app: ConversationPanel.App

        public var name: String { app.rawValue.capitalized }

        /// Use a built-in label when a name contains an address, identifier,
        /// control, or text that can reorder what appears in the review.
        private static func safe(_ title: String) -> Bool {
            guard MissionEdit.text(title, limit: 256), title.unicodeScalars.count <= 64,
                  !title.hasPrefix(" "), !title.hasSuffix(" ") else { return false }
            return title.unicodeScalars.allSatisfy {
                $0.properties.isAlphabetic || $0.properties.generalCategory == .decimalNumber ||
                    $0.properties.generalCategory == .nonspacingMark || " '-,()&’".unicodeScalars.contains($0)
            }
        }

        fileprivate init(_ tab: ConversationPanel.Tab, subject: FieldSubject) {
            app = tab.app
            pinned = tab.isPinned
            let reserved = [tab.id, tab.target, subject.host, subject.id, subject.project].compactMap { $0 }
            title = Self.safe(tab.title) && !reserved.contains(tab.title) ? tab.title : tab.app.rawValue.capitalized
        }

        fileprivate var valid: Bool { app != .custom && Self.safe(title) }
    }

    private struct Wire: Codable {
        let version: Int
        let tabs: [Item]
        let focus: Int?
    }

    public let tabs: [Item]
    public let focus: Int?

    package init(_ panel: ConversationPanel, for subject: FieldSubject) throws {
        guard subject.kind == .session, panel.matchesSession(subject) else { throw VaporClientError.invalidResponse }
        let items = panel.tabs.filter { $0.app != .custom }
        tabs = items.map { Item($0, subject: subject) }
        focus = items.firstIndex { $0.id == panel.focus }
    }

    package func encoded() throws -> Data {
        try MissionWire.encode(Wire(version: 1, tabs: tabs, focus: focus))
    }

    public init(data: Data) throws {
        guard data.count <= 16_384 else { throw VaporClientError.invalidResponse }
        let layout = try MissionWire.decode(Wire.self, from: data)
        guard layout.version == 1, layout.tabs.count <= 32, layout.tabs.allSatisfy(\.valid),
              layout.focus.map(layout.tabs.indices.contains) ?? true, try MissionWire.encode(layout) == data else {
            throw VaporClientError.invalidResponse
        }
        tabs = layout.tabs
        focus = layout.focus
    }
}
