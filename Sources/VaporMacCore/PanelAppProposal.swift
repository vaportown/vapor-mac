// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A tab may describe the shape of an app, never its code, path, items or
/// installation ID. Keep the original bytes for the private library receipt.
// spec[impl app.panel.custom]
public struct PanelAppProposal: Equatable, Sendable {
    package let subject: FieldSubject
    package let title: String
    package let layout: NativeAppDesign.Layout
    package let fields: [NativeAppDesign.Field]
    package let tabID: String
    package let target: String

    package init?(subject: FieldSubject, tab: ConversationPanel.Tab) {
        guard let host = subject.forumHost, ConversationPanel.validID(host, target: true),
              ConversationPanel.validID(subject.id, target: true), ConversationPanel.validID(tab.id),
              tab.app == .custom, let target = tab.target, target.utf8.count <= 256,
              !tab.title.isEmpty, tab.title.utf8.count <= 256, tab.title.unicodeScalars.count <= 64,
              tab.title.unicodeScalars.first?.properties.isWhitespace == false,
              tab.title.unicodeScalars.last?.properties.isWhitespace == false,
              !tab.title.unicodeScalars.contains(where: { scalar in
                  switch scalar.value {
                  case 0...31, 127...159, 0x061C, 0x200B, 0x200E, 0x200F, 0x2028...0x202E, 0x2066...0x2069, 0xFEFF: true
                  default: false
                  }
              }) else { return nil }

        let parts = target.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "draft-v1", Self.localID(parts[1]),
              let layout = NativeAppDesign.Layout(rawValue: String(parts[2])) else { return nil }
        let names = parts[3].split(separator: "-", omittingEmptySubsequences: false)
        let fields = NativeAppDesign.Field.allCases.filter { names.contains(Substring($0.rawValue)) }
        // Re-encoding rejects empty, repeated, unknown and reordered fields.
        guard !fields.isEmpty, parts[3] == fields.map(\.rawValue).joined(separator: "-"),
              layout.group.map(fields.contains) ?? true else { return nil }
        self.subject = subject
        self.title = tab.title
        self.layout = layout
        self.fields = fields
        self.tabID = tab.id
        self.target = target
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.subject == rhs.subject && lhs.tabID == rhs.tabID && lhs.target == rhs.target
            && lhs.title.utf8.elementsEqual(rhs.title.utf8)
    }

    private static func localID(_ id: some StringProtocol) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// A retry can return the same installation with items already in it.
    /// Check the actual design and selected installation, never a name match.
    package func installation(in reply: NativeAppsSnapshot) -> String? {
        guard let id = reply.focus, Self.localID(id),
              reply.apps.lazy.filter({ SessionIdentity.same($0.id, id) }).count == 1,
              let app = reply.app(id), app.mine, app.base == nil,
              app.view.format == "vapor-app-v1", app.view.version == 1,
              app.view.id.hasPrefix("app-"), Self.localID(app.view.id.dropFirst(4)),
              app.view.name.utf8.elementsEqual(title.utf8),
              app.view.query == "items.list", app.view.itemLabel == "Item",
              app.view.layout == layout, app.view.fields == fields else { return nil }
        return id
    }

    /// A second client may delete or edit the app while the first reply is
    /// in flight. A fresh List does not carry the earlier command's focus.
    package func stillInstalled(_ reply: NativeAppsSnapshot, in latest: NativeAppsSnapshot) -> Bool {
        guard reply.revision == latest.revision, let id = installation(in: reply),
              let pinned = latest.pinned(id), installation(in: pinned) == id else { return false }
        return reply.app(id)?.view.id == pinned.app(id)?.view.id
    }
}
