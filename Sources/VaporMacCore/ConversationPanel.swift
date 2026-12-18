// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Treat each target as a reference within its app. It is never a location
/// to visit or a command to run.
package struct ConversationPanel: Codable, Equatable, Sendable {
    package enum App: String, Codable, Sendable {
        case forum, browser, music, links, files, notes, custom

        // spec[impl app.panel.built-ins+2]
        package static let builtIns: [App] = [.forum, .browser, .music, .links, .notes, .files]
    }

    package struct Tab: Codable, Equatable, Sendable, Identifiable {
        package let id: String
        package let title: String
        package let app: App
        package let target: String?
        fileprivate let pinned: Bool?
        package var isPinned: Bool { pinned ?? true }

        // A slash is invalid in host tab IDs. These references stay on the
        // phone, and editing one gives it a place in the personal layout.
        fileprivate var replaceable: Bool { id.hasPrefix("layout/") }
        package var layoutOnly: Bool { replaceable || id.hasPrefix("saved-layout/") }
        package var localApp: App? { layoutOnly ? nil : app }

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.app == rhs.app && lhs.pinned == rhs.pinned
                && lhs.title.utf8.elementsEqual(rhs.title.utf8) && SessionIdentity.same(lhs.target, rhs.target)
        }
    }

    private let host_id: String
    private let kind: String
    private let id: String
    package let revision: UInt64
    package private(set) var tabs: [Tab]
    package private(set) var focus: String?

    package func contains(_ proposal: PanelAppProposal) -> Bool {
        guard SessionIdentity.same(host_id, proposal.subject.host), SessionIdentity.same(id, proposal.subject.id),
              kind == (proposal.subject.kind == .session ? "session" : "mission"),
              let tab = tabs.first(where: { $0.id == proposal.tabID }) else { return false }
        return PanelAppProposal(subject: proposal.subject, tab: tab) == proposal
    }

    /// Use the panel's existing compare-and-set revision. No item, design
    /// name, local revision or receipt is sent back with the opaque handle.
    package func installing(_ proposal: PanelAppProposal, from reply: NativeAppsSnapshot) -> Self? {
        guard contains(proposal), let index = tabs.firstIndex(where: { $0.id == proposal.tabID }),
              let installation = proposal.installation(in: reply) else { return nil }
        var result = self
        result.tabs[index] = Tab(id: proposal.tabID, title: "Custom app", app: .custom,
                                 target: installation, pinned: tabs[index].pinned)
        return result
    }

    package func confirms(_ edit: Self) -> Bool {
        host_id == edit.host_id && kind == edit.kind && id == edit.id && revision > edit.revision
            && revision - edit.revision == 1 && tabs == edit.tabs && focus == edit.focus
    }

    package func adding(_ app: App) -> Self? {
        guard tabs.count < 32, App.builtIns.contains(app) else { return nil }
        var result = self
        let id = UUID().uuidString.lowercased()
        result.tabs.append(Tab(id: id, title: app.rawValue.capitalized, app: app, target: nil, pinned: true))
        result.focus = id
        return result
    }

    package func pinningLink(_ target: String) -> Self? {
        guard Self.validLinkID(target) else { return nil }
        return pinning(.links, target: target)
    }

    package static let fileIDByteCount = 28

    package static func validFileID(_ value: String) -> Bool {
        value.utf8.count == fileIDByteCount && value.hasPrefix("f_")
            && value.utf8.dropFirst(2).allSatisfy { "0123456789abcdefghjkmnpqrstvwxyz".utf8.contains($0) }
    }

    package func pinningFile(_ target: String) -> Self? {
        guard Self.validFileID(target) else { return nil }
        return pinning(.files, target: target)
    }

    private func pinning(_ app: App, target: String) -> Self? {
        var result = self
        if let tab = tabs.first(where: { $0.app == app && $0.target == target }) {
            result.focus = tab.id
        } else {
            guard tabs.count < 32 else { return nil }
            let key = UUID().uuidString.lowercased()
            result.tabs.append(Tab(id: key, title: app.rawValue.capitalized, app: app, target: target, pinned: true))
            result.focus = key
        }
        return result
    }

    package static func validLinkID(_ target: String) -> Bool {
        target.utf8.count == 32 && target.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    package func pinningNote(_ note: MeetingNote) -> Self? {
        guard kind == "session", id == note.subject.id, host_id == note.subject.host_id,
              MeetingNote.validID(note.id) else { return nil }
        var result = self
        if let index = tabs.firstIndex(where: { $0.app == .notes && $0.target == note.id }) {
            let tab = tabs[index]
            result.tabs[index] = Tab(id: tab.id, title: tab.title, app: .notes, target: note.id, pinned: true)
            result.focus = tab.id
        } else {
            guard tabs.count < 32 else { return nil }
            let key = UUID().uuidString.lowercased()
            // The shared tab may be visible to agents. Keep the private title and text local.
            result.tabs.append(Tab(id: key, title: "Notes", app: .notes, target: note.id, pinned: true))
            result.focus = key
        }
        return result
    }

    /// A phone visit has its own tab order. These tabs must never be sent
    /// as a host mutation or grant access to the app they describe.
    package static func phone(_ subject: FieldSubject) -> Self {
        Self(host_id: subject.host ?? "", kind: subject.kind == .session ? "session" : "mission",
             id: subject.id, revision: 1, tabs: [
                 Tab(id: "forum", title: "Forum", app: .forum, target: nil, pinned: true)
             ], focus: "forum")
    }

    package func matchesSession(_ subject: FieldSubject) -> Bool {
        subject.kind == .session && kind == "session" && SessionIdentity.same(host_id, subject.host)
            && SessionIdentity.same(id, subject.id)
    }

    // spec[impl field.agent.tabs+2] spec[impl field.agent.visibility+2]
    package var phoneLayoutCount: Int { tabs.filter(\.replaceable).count }

    /// Apply only the reviewed names and positions. A new review can
    /// replace earlier shared tabs, never personal pins or local edits.
    package func acceptingOnPhone(_ layout: NearbyPanelLayout, for subject: FieldSubject) -> Self? {
        guard matchesSession(subject), tabs.count - phoneLayoutCount + layout.tabs.count <= 32 else { return nil }
        var result = self
        result.tabs.removeAll(where: \.replaceable)
        let personal = result.tabs.count
        for item in layout.tabs {
            let key = "layout/" + UUID().uuidString.lowercased()
            result.tabs.append(Tab(id: key, title: item.title, app: item.app, target: nil, pinned: item.pinned))
        }
        result.focus = layout.focus.map { result.tabs[personal + $0].id }
            ?? result.tabs.first(where: { $0.id == focus })?.id ?? result.tabs.first?.id
        return result
    }

    package func selectingOnPhone(_ app: App, installed: NativeApp? = nil) -> Self? {
        guard (app == .custom) == (installed != nil) else { return nil }
        if let installed {
            guard Self.validID(installed.id, target: true),
                  !installed.view.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !installed.view.name.unicodeScalars.contains(where: {
                      $0.properties.generalCategory == .control || (0x2028...0x202e).contains($0.value)
                          || (0x2066...0x2069).contains($0.value)
                  }) else { return nil }
        }
        var result = self
        if let existing = tabs.first(where: {
            $0.localApp == app && (app != .custom || SessionIdentity.same($0.target, installed?.id))
        }) {
            result.focus = existing.id
        } else {
            guard tabs.count < 32 else { return nil }
            let key = installed == nil ? app.rawValue : UUID().uuidString.lowercased()
            let title = installed.map { String($0.view.name.prefix(48)) } ?? app.rawValue.capitalized
            result.tabs.append(Tab(id: key, title: title, app: app, target: installed?.id, pinned: true))
            result.focus = key
        }
        return result
    }

    /// An edit belongs to the exact local tab that opened the editor. The
    /// automatic Browser handoff stays under the active session's control.
    package func editingOnPhone(_ tab: Tab, title: String, pinned: Bool, position: Int) -> Self? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let old = tabs.firstIndex(of: tab), tab.id != Self.sharedBrowser.id,
              tabs.indices.contains(position), Self.validTitle(title) else { return nil }
        var result = self
        result.tabs.remove(at: old)
        let id = tab.replaceable ? "saved-" + tab.id : tab.id
        result.tabs.insert(Tab(id: id, title: title, app: tab.app, target: tab.target, pinned: pinned), at: position)
        result.focus = id
        return result
    }

    /// Keep the local arrangement, never a remote handoff or a document.
    /// A custom app uses only the phone's installation ID and must still
    /// reopen through the private library's ordinary access check.
    package func phonePins(for subject: FieldSubject, selected: Tab?) -> Self? {
        guard kind == (subject.kind == .session ? "session" : "mission"),
              SessionIdentity.same(host_id, subject.host), SessionIdentity.same(id, subject.id),
              selected.map(tabs.contains) ?? true else { return nil }
        var result = self
        result.tabs = tabs.compactMap { tab in
            guard tab.id != Self.sharedBrowser.id, tab.isPinned else { return nil }
            return Tab(id: tab.id, title: tab.title, app: tab.app, target: tab.app == .custom ? tab.target : nil, pinned: true)
        }
        result.focus = result.tabs.first { $0.id == selected?.id }?.id ?? result.tabs.first?.id
        return result
    }

    package func closingOnPhone(_ tab: Tab) -> Self? {
        guard let index = tabs.firstIndex(of: tab) else { return nil }
        var result = removing(tab)
        result.focus = result.tabs.isEmpty ? nil : result.tabs[min(index, result.tabs.count - 1)].id
        return result
    }

    // A handoff contributes just a local tab. Keep the request digest out
    // of the tab and preserve any Browser tab the person added themselves.
    package static let sharedBrowser = Tab(id: "shared-browser", title: "Browser", app: .browser, target: nil, pinned: true)

    package func sharingOnPhone(_ pin: PhoneBrowserPin?, for subject: FieldSubject) -> Self {
        guard let pin, pin.subject == subject, kind == "session",
              SessionIdentity.same(host_id, subject.host), SessionIdentity.same(id, subject.id)
        else { return removing(Self.sharedBrowser) }
        guard tabs.count < 32, !tabs.contains(where: { $0.localApp == .browser }) else { return self }
        var next = self
        next.tabs.append(Self.sharedBrowser)
        return next
    }

    package static func phoneNotes(for subject: MeetingNote.Subject, latest: String) -> Self {
        Self(host_id: subject.host_id, kind: subject.kind, id: subject.id, revision: 1, tabs: [
            Tab(id: "forum", title: "Forum", app: .forum, target: nil, pinned: true),
            Tab(id: "notes", title: "Notes", app: .notes, target: latest, pinned: true)
        ], focus: "notes")
    }

    /// A save can arrive while another app is open. Keep this visit's other
    /// tabs, including the person's choice to close Forum.
    package func openingOnPhone(_ subject: MeetingNote.Subject, latest: String) -> Self? {
        guard kind == subject.kind, SessionIdentity.same(host_id, subject.host_id),
              SessionIdentity.same(id, subject.id), MeetingNote.validID(latest),
              var next = selectingOnPhone(.notes),
              let index = next.tabs.firstIndex(where: { $0.localApp == .notes }) else { return nil }
        let note = next.tabs[index]
        next.tabs[index] = Tab(id: note.id, title: note.title, app: .notes, target: latest, pinned: note.isPinned)
        return next
    }

    package func removing(_ tab: Tab) -> Self {
        var result = self
        result.tabs.removeAll { $0.id == tab.id }
        if focus == tab.id { result.focus = nil }
        return result
    }

    private static func validTitle(_ title: String) -> Bool {
        !title.isEmpty && title.unicodeScalars.count <= 64 &&
            !title.unicodeScalars.contains(where: {
                $0.properties.generalCategory == .control || (0x2028...0x202e).contains($0.value) ||
                    (0x2066...0x2069).contains($0.value)
            })
    }

    static func validID(_ id: String, target: Bool = false) -> Bool {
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
                  return title == tab.title && validTitle(title) &&
                      validID(tab.id) && (tab.target.map { validID($0, target: true) } ?? true)
              }),
              value.focus.map({ id in value.tabs.contains { $0.id == id } }) ?? true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }
}
