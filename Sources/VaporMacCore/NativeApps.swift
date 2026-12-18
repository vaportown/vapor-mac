// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The native clients only draw data returned by the app library. The signed file
/// is a separate, opaque string. A decoded screen is never a file to export.
public struct NativeAppDesign: Codable, Equatable, Sendable {
    public enum Field: String, Codable, CaseIterable, Sendable {
        case note, url, date, tag, author

        public var label: String { self == .url ? "Link" : rawValue.capitalized }
    }

    public enum Layout: String, Codable, CaseIterable, Sendable {
        case list, cards, date, tag, author

        public var label: String {
            switch self {
            case .list, .cards: rawValue.capitalized
            case .date, .tag, .author: "By \(rawValue)"
            }
        }

        public var group: Field? { Field(rawValue: rawValue) }
    }

    public enum Change: String, Codable, CaseIterable, Sendable {
        case name, itemLabel, layout, fields
        public var label: String { self == .itemLabel ? "Item name" : rawValue.capitalized }
    }

    public let format: String
    public let id: String
    public let version: Int
    public var name: String
    public var itemLabel: String
    public let query: String
    public var layout: Layout
    public var fields: [Field]

    public var source: String {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return String(decoding: try encoder.encode(self), as: UTF8.self)
        }
    }

    public func value(_ key: Change) -> String {
        switch key {
        case .name: name
        case .itemLabel: itemLabel
        case .layout: layout.label
        case .fields: fields.isEmpty ? "Title only" : fields.map(\.label).joined(separator: ", ")
        }
    }

    public var inputs: [Field] {
        var shown = fields.filter { $0 != .author }
        if let field = layout.group, field != .author, !shown.contains(field) { shown.append(field) }
        return shown
    }
}

public struct NativeAppValues: Codable, Equatable, Sendable {
    public var title = ""
    public var note = ""
    public var url = ""
    public var date = ""
    public var tag = ""

    public init() {}

    public subscript(_ field: NativeAppDesign.Field) -> String {
        get {
            switch field {
            case .note: note
            case .url: url
            case .date: date
            case .tag: tag
            case .author: "You"
            }
        }
        set {
            switch field {
            case .note: note = newValue
            case .url: url = newValue
            case .date: date = newValue
            case .tag: tag = newValue
            case .author: break
            }
        }
    }

    public var trimmed: Self {
        var result = self
        result.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        for field in NativeAppDesign.Field.allCases where field != .author {
            result[field] = self[field].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }
}

public struct NativeAppItem: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let values: NativeAppValues
    public let favorite: Bool
}

public struct NativeApp: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let view: NativeAppDesign
    public let base: NativeAppDesign?
    public let mine: Bool
    public let items: [NativeAppItem]
    public let history: [NativeAppDesign]

    public var edits: [NativeAppDesign.Change] {
        guard let base, !mine else { return [] }
        return NativeAppDesign.Change.allCases.filter {
            switch $0 {
            case .name: view.name != base.name
            case .itemLabel: view.itemLabel != base.itemLabel
            case .layout: view.layout != base.layout
            case .fields: view.fields != base.fields
            }
        }
    }

    public struct Group: Identifiable, Sendable {
        public let id: String
        public let title: String
        public let items: [NativeAppItem]
    }

    public func groups(matching search: String) -> [Group] {
        let text = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = items.filter { item in
            text.isEmpty || item.values.title.localizedCaseInsensitiveContains(text)
                || view.fields.contains { item.values[$0].localizedCaseInsensitiveContains(text) }
                || (view.layout.group.map { item.values[$0].localizedCaseInsensitiveContains(text) } ?? false)
        }
        let sorted = shown.filter(\.favorite) + shown.filter { !$0.favorite }
        guard let field = view.layout.group else { return [Group(id: "", title: "", items: sorted)] }
        let groups = Dictionary(grouping: sorted) { $0.values[field] }
        return groups.keys.sorted().map { key in
            Group(id: key, title: key.isEmpty ? "No \(field.rawValue)" : key, items: groups[key] ?? [])
        }
    }
}

public struct NativeAppReview: Decodable, Equatable, Sendable {
    public enum Kind: String, Decodable, Sendable { case share, suggest, add, update, proposal }

    public let kind: Kind
    public let app: String?
    public let publisher: String
    public let digest: String
    public let definition: NativeAppDesign
    public let changes: [NativeAppDesign.Change]
    public let conflicts: [NativeAppDesign.Change]

    public var suggested: [NativeAppDesign.Change] { changes.filter { !conflicts.contains($0) } }
}

public struct NativeAppsSnapshot: Decodable, Equatable, Sendable {
    public let revision: UInt64
    public let apps: [NativeApp]
    public let focus: String?
    public let review: NativeAppReview?
    public let file: String?

    public func app(_ id: String?) -> NativeApp? { apps.first { $0.id == id } }

    /// A panel needs the write revision and one installation, never the
    /// contents or review state of the other apps in the library.
    package func pinned(_ id: String) -> Self? {
        let selected = apps.filter { SessionIdentity.same(id, $0.id) }
        guard selected.count == 1 else { return nil }
        return Self(revision: revision, apps: selected, focus: id, review: nil, file: nil)
    }
}

// spec[impl app.native.local+3]
public enum NativeAppsCommand: Encodable, Equatable, Sendable {
    public typealias Change = NativeAppDesign.Change
    case list
    case create(name: String)
    case createFromTab(PanelAppProposal)
    case edit(app: String, source: String)
    case save(app: String, id: String?, values: NativeAppValues)
    case favorite(app: String, id: String, favorite: Bool)
    case deleteItem(app: String, id: String)
    case deleteApp(app: String)
    case restore(app: String, index: Int)
    case previewShare(app: String, selection: [Change]?)
    case share(app: String, selection: [Change]?)
    case previewOpen(file: String)
    case open(file: String, selection: [Change]?)

    enum Key: String, CodingKey {
        case action, name, app, source, id, values, favorite, index, file, selection
        case subject, tab_id, title, target
    }

    public func encode(to encoder: Encoder) throws {
        var body = encoder.container(keyedBy: Key.self)
        func action(_ name: String, _ app: String? = nil) throws {
            try body.encode(name, forKey: .action)
            try body.encodeIfPresent(app, forKey: .app)
        }
        switch self {
        case .list:
            try action("list")
        case .create(let name):
            try action("create")
            try body.encode(name, forKey: .name)
        case .createFromTab(let proposal):
            guard let host = proposal.subject.host else { throw CocoaError(.coderInvalidValue) }
            try action("create_from_tab")
            try body.encode(["host_id": host, "id": proposal.subject.id,
                             "kind": proposal.subject.kind == .session ? "session" : "mission"], forKey: .subject)
            try body.encode(proposal.tabID, forKey: .tab_id)
            try body.encode(proposal.title, forKey: .title)
            try body.encode(proposal.target, forKey: .target)
        case .edit(let app, let source):
            try action("edit", app)
            try body.encode(source, forKey: .source)
        case .save(let app, let id, let values):
            try action("save_item", app)
            try body.encodeIfPresent(id, forKey: .id)
            try body.encode(values, forKey: .values)
        case .favorite(let app, let id, let favorite):
            try action("favorite", app)
            try body.encode(id, forKey: .id)
            try body.encode(favorite, forKey: .favorite)
        case .deleteItem(let app, let id):
            try action("delete_item", app)
            try body.encode(id, forKey: .id)
        case .deleteApp(let app):
            try action("delete_app", app)
        case .restore(let app, let index):
            try action("restore", app)
            try body.encode(index, forKey: .index)
        case .previewShare(let app, let selection):
            try action("preview_share", app)
            try body.encodeIfPresent(selection, forKey: .selection)
        case .share(let app, let selection):
            try action("share", app)
            try body.encodeIfPresent(selection, forKey: .selection)
        case .previewOpen(let file):
            try action("preview_open")
            try body.encode(file, forKey: .file)
        case .open(let file, let selection):
            try action("open")
            try body.encode(file, forKey: .file)
            try body.encodeIfPresent(selection, forKey: .selection)
        }
    }
}
