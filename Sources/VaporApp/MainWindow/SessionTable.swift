// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// The table follows the current grid's filter, archive, and order.
struct SessionTableRow: Equatable, Identifiable {
    struct ID: Hashable {
        let host: String?
        let session: String
    }
    let id: ID
    let name: String
    let status: String
    let project: String

    // spec[impl session.archive.list]
    @MainActor
    static func visible(in store: PoolStore, model: MainWindowModel) -> [Self]? {
        guard store.sessionsCurrent, !store.state.subscriptionRequired else { return nil }
        let relay = store.connectionMode.isCloudRelay
        let online = Set(store.state.hosts.filter(\.online).map(\.hostId))
        if relay {
            guard store.isSignedInToCloud, !online.isEmpty else { return nil }
            if let selected = store.state.selectedHostId, !online.contains(selected) { return nil }
        }
        let marks = store.marks.lookup
        let localHost = store.marks.localHostId
        return model.drawn(store).compactMap { session in
            if relay {
                guard let host = session.hostId, !host.isEmpty, online.contains(host) else { return nil }
            }
            guard !store.pendingDispatches.hides(session) else { return nil }
            let mark = marks.mark(for: session)
            let personalName: String?
            if let mark, mark.taskId == session.id, (mark.hostId ?? localHost) == (session.hostId ?? localHost) {
                personalName = mark.title?.text
            } else {
                personalName = nil
            }
            let title = (personalName ?? session.title).trimmingCharacters(in: .whitespacesAndNewlines)
            return Self(id: ID(host: session.hostId, session: session.id),
                        name: title.isEmpty ? "Untitled session" : title,
                        status: TaskPresentation.section(for: session).title,
                        project: session.project)
        }
    }
}

/// The shipped Sessions view at revision one. Only its display edits go into the batch.
struct SessionTableLayout: Equatable {
    var name = "Session"
    var status = "Status"
    var project = "Project"
    var showsProject = true

    private static let viewID = "sessions"
    private static let revision = 1

    private enum Column: String, CaseIterable {
        case name = "session-name"
        case status = "session-status"
        case project = "session-project"

        var heading: WritableKeyPath<SessionTableLayout, String> {
            switch self {
            case .name: \.name
            case .status: \.status
            case .project: \.project
            }
        }
    }

    /// The portable document counts UTF-16 units and excludes line and direction controls.
    private static func label(_ value: String) -> String? {
        guard value.utf16.count <= 96 else { return nil }
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0...31, 127...159, 0x061C, 0x200E...0x200F, 0x2028...0x202E, 0x2066...0x206F:
                return nil
            default: break
            }
        }
        let text = value.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        return text.isEmpty ? nil : text
    }

    var validated: Self? {
        var copy = self
        for column in Column.allCases {
            guard let text = Self.label(self[keyPath: column.heading]) else { return nil }
            copy[keyPath: column.heading] = text
        }
        return copy
    }

    var savedPreference: [String: Any]? {
        let base = Self()
        var edits: [[String: String]] = []
        for column in Column.allCases {
            if column == .project && !showsProject {
                edits.append(["op": "hideColumn", "id": column.rawValue])
            } else if self[keyPath: column.heading] != base[keyPath: column.heading] {
                edits.append(["op": "renameColumn", "id": column.rawValue, "label": self[keyPath: column.heading]])
            }
        }
        guard !edits.isEmpty else { return nil }
        var saved: [String: Any] = ["batch": ["viewId": Self.viewID, "baseRevision": Self.revision, "edits": edits] as [String: Any]]
        if !showsProject && project != base.project { saved["hiddenProjectHeading"] = project }
        return saved
    }

    /// Preserve edits that a newer app wrote. An unreadable preference disables this editor.
    static func load(_ object: Any?) -> Self? {
        guard let object else { return Self() }
        guard let saved = object as? [String: Any], Set(saved.keys).isSubset(of: ["batch", "hiddenProjectHeading"]),
              let batch = saved["batch"] as? [String: Any], Set(batch.keys) == ["viewId", "baseRevision", "edits"],
              batch["viewId"] as? String == viewID, let number = batch["baseRevision"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(), number == NSNumber(value: revision),
              let edits = batch["edits"] as? [[String: String]], edits.count <= Column.allCases.count else { return nil }
        var layout = Self()
        var seen = Set<Column>()
        for edit in edits {
            guard let id = edit["id"], let column = Column(rawValue: id), seen.insert(column).inserted else { return nil }
            switch edit["op"] {
            case "renameColumn":
                guard Set(edit.keys) == ["op", "id", "label"], let value = edit["label"].flatMap(label) else { return nil }
                layout[keyPath: column.heading] = value
            case "hideColumn":
                guard Set(edit.keys) == ["op", "id"], column == .project else { return nil }
                layout.showsProject = false
            default: return nil
            }
        }
        if let value = saved["hiddenProjectHeading"] {
            guard !layout.showsProject, let heading = (value as? String).flatMap(label) else { return nil }
            layout.project = heading
        }
        return layout
    }
}

struct SessionTableView: View {
    let rows: [SessionTableRow]?
    let layout: SessionTableLayout
    let canEdit: Bool
    let save: (SessionTableLayout) -> Void
    let close: () -> Void
    @State private var editing = false
    @State private var draft = SessionTableLayout()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Session table").font(VaporFont.bold(15))
                Spacer()
                Button("Columns") {
                    draft = layout
                    editing.toggle()
                }
                .disabled(!canEdit)
                .accessibilityIdentifier("vapor.sessionTable.columns")
                Button("Back", action: close)
                    .accessibilityLabel("Back to sessions")
                    .accessibilityIdentifier("vapor.sessionTable.back")
            }
            .buttonStyle(VaporActionButtonStyle(compact: true))
            .padding(12)
            if !canEdit {
                Text("This version of Vapor cannot edit your saved columns.").padding(.horizontal, 12)
            } else if editing { editor }
            VaporHairline(subtle: true)
            if let rows, !rows.isEmpty {
                cells(name: layout.name, status: layout.status, project: layout.project)
                    .font(VaporFont.bold(12))
                    .accessibilityAddTraits(.isHeader)
                VaporHairline(subtle: true)
                VaporSmoothScrollView {
                    VStack(spacing: 0) {
                        ForEach(rows) { row in
                            cells(name: row.name, status: row.status, project: row.project)
                                .accessibilityElement(children: .contain)
                            VaporHairline(subtle: true)
                        }
                    }
                }
            } else {
                Text(rows == nil ? "Session list unavailable" : "No sessions in this view")
                    .foregroundStyle(VaporTheme.inkMuted).padding(12)
            }
            Spacer(minLength: 0)
        }
        .font(VaporFont.regular(12))
        .foregroundStyle(VaporTheme.ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VaporTheme.panelBg)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.sessionTable")
    }

    private func cells(name: String, status: String, project: String) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: name).frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: status).frame(width: 84, alignment: .leading)
            if layout.showsProject {
                Text(verbatim: project).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            headingField("Session heading", text: $draft.name)
            headingField("Status heading", text: $draft.status)
            headingField("Project heading", text: $draft.project)
            Toggle("Show project", isOn: $draft.showsProject).toggleStyle(VaporToggleStyle())
            if draft.validated == nil {
                Text("Enter a short, single-line heading for each column.").foregroundStyle(VaporTheme.inkMuted)
            }
            HStack {
                Button("Restore defaults") { draft = SessionTableLayout() }
                Spacer()
                Button("Cancel") { editing = false }
                Button("Save") { save(draft); editing = false }
                    .disabled(draft.validated == nil)
            }
            .buttonStyle(VaporActionButtonStyle(compact: true))
        }
        .padding(12)
        .background(VaporTheme.fieldBg)
    }

    private func headingField(_ label: String, text: Binding<String>) -> some View {
        HStack {
            Text(label).frame(width: 96, alignment: .leading)
            TextField(label, text: text).textFieldStyle(.plain)
                .padding(4).background(VaporTheme.panelBg)
                .accessibilityLabel(label)
        }
    }
}
