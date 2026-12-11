// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// The table follows the current grid's filter, archive, and order.
struct SessionTableRow: Equatable, Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let host: String?
        let session: String
    }
    let id: ID
    let name: String
    let status: String
    let project: String
    var selectionIdentity: SelectionIdentity?

    struct SelectionIdentity: Hashable, Sendable {
        let host: String
        let observation: UUID
        let wrapper: String?
        let created, updated: UInt64
    }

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
        let selectionHost = SessionTableSelectionInput.host(store)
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
                        project: session.project,
                        selectionIdentity: selectionHost.flatMap { host in
                            guard session.hostId == nil || session.hostId?.utf8.elementsEqual(host.utf8) == true else { return nil }
                            return SelectionIdentity(host: host, observation: store.sessionListObservation, wrapper: session.sessionId,
                                                     created: session.createdAtSecs, updated: session.updatedAtSecs)
                        })
        }
    }
}

/// The shipped Sessions view at revision one. Only its display edits go into the batch.
struct SessionTableLayout: Equatable, Sendable {
    var name = "Session"
    var status = "Status"
    var project = "Project"
    var showsProject = true

    static func scopedPresentation(_ preference: Any?) -> ScopedSessionsLayoutSource {
        guard let preference else { return .shipped }
        guard let personal = load(preference) else { return .unavailable }
        let labels = Dictionary(uniqueKeysWithValues: Column.allCases.map { ($0.rawValue, personal[keyPath: $0.heading]) })
        let hidden: Set<String> = personal.showsProject ? [] : [Column.project.rawValue]
        guard let document = try? ScopedSessionsLayout.personalHeadings(labels, hidden: hidden) else { return .unavailable }
        return .document(document)
    }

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

    static func admitsLiteral(_ value: String) -> Bool {
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0...31, 127...159, 0x061C, 0x200E...0x200F, 0x2028...0x202E, 0x2066...0x206F:
                return false
            default: break
            }
        }
        return true
    }

    /// The portable document counts UTF-16 units and excludes line and direction controls.
    private static func label(_ value: String) -> String? {
        guard value.utf16.count <= 96 else { return nil }
        guard admitsLiteral(value) else { return nil }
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

    struct Proposal: Equatable {
        private enum Edit: Equatable {
            case rename(Column, String)
            case hideProject
        }
        private let edits: [Edit]

        fileprivate init?(batch: Any?) {
            guard let batch = batch as? [String: Any], Set(batch.keys) == ["viewId", "baseRevision", "edits"],
                  batch["viewId"] as? String == viewID, let number = batch["baseRevision"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(), number == NSNumber(value: revision),
                  let entries = batch["edits"] as? [[String: String]], entries.count <= Column.allCases.count else { return nil }
            var parsed: [Edit] = []
            var seen = Set<Column>()
            for entry in entries {
                guard let id = entry["id"], let column = Column(rawValue: id), seen.insert(column).inserted else { return nil }
                switch entry["op"] {
                case "renameColumn":
                    guard Set(entry.keys) == ["op", "id", "label"], let text = entry["label"].flatMap(label) else { return nil }
                    parsed.append(.rename(column, text))
                case "hideColumn":
                    guard Set(entry.keys) == ["op", "id"], column == .project else { return nil }
                    parsed.append(.hideProject)
                default: return nil
                }
            }
            edits = parsed
        }

        init?(json: String) {
            guard json.utf8.prefix(4097).count <= 4096 else { return nil }
            let bytes = Data(json.utf8)
            guard PortableViewJSON.accepts(bytes), let batch = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
                  let entries = batch["edits"] as? [[String: String]],
                  entries.allSatisfy({ entry in
                      guard let original = entry["label"] else { return true }
                      return label(original)?.utf8.elementsEqual(original.utf8) == true
                  }) else { return nil }
            self.init(batch: batch)
            guard !edits.isEmpty else { return nil }
        }

        /// Recognize one explicit top-level code block. Quoted examples and nested fences stay prose.
        static func inPost(_ body: String) -> Self? {
            guard body.utf8.prefix(16385).count <= 16384, body.contains("```vapor-view-edit") else { return nil }
            let lines = body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            var state = MarkdownLineState.start
            var start: Int?
            var found: Self?
            for (index, line) in lines.enumerated() {
                let (style, next) = MarkdownLineStyler.style(line, state: state)
                state = next
                if style.block == .fenceOpen, style.quoteDepth == 0, line == "```vapor-view-edit" {
                    guard found == nil else { return nil }
                    start = index + 1
                } else if style.block == .fenceClose, let first = start {
                    guard let proposal = Self(json: lines[first..<index].joined(separator: "\n")) else { return nil }
                    found = proposal
                    start = nil
                }
            }
            return start == nil ? found : nil
        }

        func applying(to current: SessionTableLayout) -> SessionTableLayout {
            var copy = current
            for edit in edits {
                switch edit {
                case .rename(let column, let text): copy[keyPath: column.heading] = text
                case .hideProject: copy.showsProject = false
                }
            }
            return copy
        }
    }

    /// Preserve edits that a newer app wrote. An unreadable preference disables this editor.
    static func load(_ object: Any?) -> Self? {
        guard let object else { return Self() }
        guard let saved = object as? [String: Any], Set(saved.keys).isSubset(of: ["batch", "hiddenProjectHeading"]),
              let proposal = Proposal(batch: saved["batch"]) else { return nil }
        var layout = proposal.applying(to: Self())
        if let value = saved["hiddenProjectHeading"] {
            guard !layout.showsProject, let heading = (value as? String).flatMap(label) else { return nil }
            layout.project = heading
        }
        return layout
    }
}

struct SessionTableView: View {
    let store: PoolStore
    let model: MainWindowModel
    private var rows: [SessionTableRow]? { SessionTableRow.visible(in: store, model: model) }
    @State private var inspecting: SessionTableInspectorPresentation?
    @State private var highlighted: SessionTableHighlight?
    private var layout: SessionTableLayout { model.sessionTableLayout }
    private var canEdit: Bool { model.canEditSessionTable }
    let close: () -> Void
    @State private var importing = false
    @State private var editing = false
    @State private var draft = SessionTableLayout()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Session table").font(VaporFont.bold(15))
                Spacer()
                if model.savedTableSelection != nil {
                    Button {
                        inspecting = model.savedTableSelection.map {
                            .init(request: .saved($0), captured: SessionTableSelectionInput(store: store, model: model))
                        }
                    } label: { Image(systemName: "bookmark").accessibilityLabel("Saved selection") }
                    .help("Reopen saved selection")
                    .accessibilityIdentifier("vapor.sessionTable.reopen")
                }
                Button("Review edit…") { editing = false; importing.toggle() }
                    .disabled(!canEdit)
                    .accessibilityIdentifier("vapor.sessionTable.import")
                Button("Columns") {
                    importing = false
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
            } else if importing {
                SessionTableProposalReview(model: model, proposal: nil, close: { importing = false })
            } else if editing { editor }
            if let inspecting {
                SessionTableInspector(store: store, model: model, presentation: inspecting, highlighted: $highlighted) {
                    self.inspecting = nil
                    highlighted = nil
                }
                    .id(inspecting.id)
            }
            VaporHairline(subtle: true)
            if let rows, !rows.isEmpty {
                cells(name: layout.name, status: layout.status, project: layout.project)
                    .font(VaporFont.bold(12))
                    .accessibilityAddTraits(.isHeader)
                VaporHairline(subtle: true)
                VaporSmoothScrollView {
                    VStack(spacing: 0) {
                        ForEach(rows) { row in
                            cells(name: row.name, status: row.status, project: row.project, row: canEdit && rows.count <= 256 ? row : nil)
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

    private func cells(name: String, status: String, project: String, row: SessionTableRow? = nil) -> some View {
        HStack(spacing: 8) {
            cell(name, "session-name", row).frame(maxWidth: .infinity, alignment: .leading)
            cell(status, "session-status", row).frame(width: 84, alignment: .leading)
            if layout.showsProject {
                cell(project, "session-project", row).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func cell(_ text: String, _ column: String, _ row: SessionTableRow?) -> some View {
        if let row, let witness = row.selectionIdentity, witness.wrapper?.isEmpty == false,
           text.utf16.prefix(513).count <= 512, SessionTableLayout.admitsLiteral(text) {
            let selected = highlighted?.row == row.id && highlighted?.column == column &&
                SessionTableSelectionInput.sameWitness(highlighted?.witness, witness)
            Button {
                inspecting = .init(request: .cell(row.id, witness, column, text),
                                   captured: SessionTableSelectionInput(store: store, model: model))
            } label: {
                Text(verbatim: text)
                    .padding(.horizontal, 2)
                    .background(selected ? VaporTheme.tabActiveBg : .clear)
                    .overlay { if selected { Rectangle().strokeBorder(VaporTheme.focusRing) } }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help("Inspect this table cell")
            .accessibilityIdentifier("vapor.sessionTable.cell." + column)
        } else { Text(verbatim: text) }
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
                Button("Save") { model.saveSessionTableLayout(draft); editing = false }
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
