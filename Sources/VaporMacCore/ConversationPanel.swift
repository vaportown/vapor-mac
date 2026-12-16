// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Treat each target as a reference within its app. It is never a location
/// to visit or a command to run.
package struct ConversationPanel: Codable, Equatable, Sendable {
    package enum App: String, Codable, Sendable {
        case forum, browser, music, links, files, custom
    }

    package struct Tab: Codable, Equatable, Sendable, Identifiable {
        package let id: String
        package let title: String
        package let app: App
        package let target: String?
        fileprivate let pinned: Bool?
        package var isPinned: Bool { pinned ?? true }
    }

    private let host_id: String
    private let kind: String
    private let id: String
    package let revision: UInt64
    package private(set) var tabs: [Tab]
    package private(set) var focus: String?

    package func adding(_ app: App) -> Self? {
        guard tabs.count < 32, app == .forum || app == .browser else { return nil }
        var result = self
        let id = UUID().uuidString.lowercased()
        result.tabs.append(Tab(id: id, title: app == .forum ? "Forum" : "Browser", app: app, target: nil, pinned: true))
        result.focus = id
        return result
    }

    package func removing(_ tab: Tab) -> Self {
        var result = self
        result.tabs.removeAll { $0.id == tab.id }
        if focus == tab.id { result.focus = nil }
        return result
    }

    private static func validID(_ id: String, target: Bool = false) -> Bool {
        !id.isEmpty && id != "." && id != ".." && id.utf8.count <= (target ? 256 : 128) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 95 || $0 == 46 || (target && $0 == 58)
        }
    }

    package static func query(_ subject: FieldSubject) throws -> Data {
        guard let host = subject.host, validID(host, target: true), validID(subject.id, target: true) else {
            throw CocoaError(.coderInvalidValue)
        }
        return try JSONEncoder().encode(["host_id": host, "kind": subject.kind == .session ? "session" : "mission",
                                         "id": subject.id])
    }

    package static func read(_ data: Data, for subject: FieldSubject) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard SessionIdentity.same(value.host_id, subject.host), SessionIdentity.same(value.id, subject.id),
              validID(value.host_id, target: true), validID(value.id, target: true), value.revision < UInt64(Int64.max),
              value.kind == (subject.kind == .session ? "session" : "mission"), value.tabs.count <= 32,
              Set(value.tabs.map(\.id)).count == value.tabs.count,
              value.tabs.allSatisfy({ tab in
                  let title = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
                  return !title.isEmpty && title == tab.title && title.unicodeScalars.count <= 64 &&
                      !title.unicodeScalars.contains(where: {
                          $0.properties.generalCategory == .control || (0x2028...0x202e).contains($0.value) ||
                              (0x2066...0x2069).contains($0.value)
                      }) &&
                      validID(tab.id) && (tab.target.map { validID($0, target: true) } ?? true)
              }),
              value.focus.map({ id in value.tabs.contains { $0.id == id } }) ?? true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }
}
