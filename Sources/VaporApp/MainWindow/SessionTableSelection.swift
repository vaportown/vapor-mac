// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT
import AppKit
import CryptoKit
import SwiftUI
import VaporMacCore
import VaporUI
import VaporUISelections

struct SessionTableInspectorPresentation: Identifiable {
    let id = UUID()
    let request: SessionTableInspection
    let captured: SessionTableSelectionInput?
}

enum SessionTableInspection: Hashable {
    case saved(Data)
    case cell(SessionTableRow.ID, SessionTableRow.SelectionIdentity, String, String)
}

/// Only the named, online host on the default local connection can vouch for these visible rows.
struct SessionTableSelectionInput: Equatable, Sendable {
    let instance: UUID
    let host: String
    let observation: UUID
    let layout: SessionTableLayout
    let rows: [SessionTableRow]

    @MainActor
    static func host(_ store: PoolStore) -> String? {
        guard store.allowConnections, store.sessionsCurrent, !store.selectionNeedsSessionList, case .connected(hasInitialSnapshot: true) = store.state.connection,
              !store.state.subscriptionRequired,
              store.connectionMode == .local(.defaultLocal), let host = store.daemonFeatures?.host,
              !host.isEmpty, host.utf8.prefix(257).count <= 256, store.state.hosts.count == 1,
              store.state.hosts[0].online, store.state.hosts[0].hostId.utf8.elementsEqual(host.utf8),
              store.state.selectedHostId.map({ $0.utf8.elementsEqual(host.utf8) }) ?? true else { return nil }
        return host
    }

    @MainActor
    init?(store: PoolStore, model: MainWindowModel) {
        guard let host = Self.host(store), let layout = model.currentTableLayout,
              Self.sameLayout(layout, model.sessionTableLayout),
              let rows = SessionTableRow.visible(in: store, model: model), rows.count <= 256 else { return nil }
        let listed = Set(rows.map { $0.id.session })
        guard listed.count == rows.count else { return nil }
        var confirmed = Set<String>()
        for task in store.state.tasks where listed.contains(task.id) && (task.hostId == nil || task.hostId?.utf8.elementsEqual(host.utf8) == true) {
            guard confirmed.insert(task.id).inserted else { return nil }
        }
        guard confirmed == listed else { return nil }
        self.instance = model.sessionTableInstance
        self.observation = store.sessionListObservation
        self.host = host
        self.layout = layout
        guard rows.allSatisfy({ row in
            row.name.utf16.prefix(513).count <= 512 && row.status.utf16.prefix(513).count <= 512 &&
            (!layout.showsProject || row.project.utf16.prefix(513).count <= 512) &&
            row.id.session.utf8.prefix(513).count <= 512 && (row.selectionIdentity?.wrapper ?? "").utf8.prefix(513).count <= 512
        }) else { return nil }
        self.rows = layout.showsProject ? rows : rows.map {
            SessionTableRow(id: $0.id, name: $0.name, status: $0.status, project: "", selectionIdentity: $0.selectionIdentity)
        }
    }

    static func sameLayout(_ lhs: SessionTableLayout, _ rhs: SessionTableLayout) -> Bool {
        lhs.showsProject == rhs.showsProject && lhs.name.utf8.elementsEqual(rhs.name.utf8) &&
        lhs.status.utf8.elementsEqual(rhs.status.utf8) && (!lhs.showsProject || lhs.project.utf8.elementsEqual(rhs.project.utf8))
    }

    static func sameWitness(_ lhs: SessionTableRow.SelectionIdentity?, _ rhs: SessionTableRow.SelectionIdentity?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.observation == rhs.observation && lhs.created == rhs.created && lhs.updated == rhs.updated &&
               lhs.host.utf8.elementsEqual(rhs.host.utf8) &&
               (lhs.wrapper == nil) == (rhs.wrapper == nil) && (lhs.wrapper ?? "").utf8.elementsEqual((rhs.wrapper ?? "").utf8)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.instance == rhs.instance, lhs.observation == rhs.observation, lhs.host.utf8.elementsEqual(rhs.host.utf8),
              sameLayout(lhs.layout, rhs.layout), lhs.rows.count == rhs.rows.count else { return false }
        return zip(lhs.rows, rhs.rows).allSatisfy { a, b in
            a.id == b.id && a.id.session.utf8.elementsEqual(b.id.session.utf8) && sameWitness(a.selectionIdentity, b.selectionIdentity) &&
            a.name.utf8.elementsEqual(b.name.utf8) && a.status.utf8.elementsEqual(b.status.utf8) &&
            (!lhs.layout.showsProject || a.project.utf8.elementsEqual(b.project.utf8))
        }
    }
}

/// This reference belongs to the current window's table, independently of Field's source format.
struct SessionTableSelectionSource: Sendable {
    let projection: VaporSessionProjection
    private let references: [SessionTableRow.ID: String]

    init?(_ captured: SessionTableSelectionInput) {
        let layout = captured.layout
        var refs: [SessionTableRow.ID: String] = [:]
        var input: [VaporSessionProjection.Row] = []
        var versions: [[String]] = []
        for row in captured.rows {
            guard !Task.isCancelled else { return nil }
            let id = row.id.session
            guard let witness = row.selectionIdentity, witness.host.utf8.elementsEqual(captured.host.utf8),
                  witness.observation == captured.observation,
                  !id.isEmpty, id.utf8.prefix(513).count <= 512, (witness.wrapper ?? "").utf8.prefix(513).count <= 512,
                  let key = Self.digest(["vapor.native-session.v1", captured.host, id, witness.wrapper ?? "", String(witness.created)])
            else { return nil }
            // Native task IDs can contain private paths or punctuation. Bind their exact bytes
            // and wrapper identity to an opaque ID admitted by the portable table grammar.
            let portable = "s" + key.prefix(63)
            if let wrapper = witness.wrapper, !wrapper.isEmpty { refs[row.id] = "session/" + portable }
            input.append(.init(id: portable, cells: layout.showsProject ? [row.name, row.status, row.project] : [row.name, row.status]))
            versions.append([portable, String(witness.updated)])
        }
        var columns: [VaporSessionProjection.Column] = [.init(id: "session-name", field: .name, label: layout.name),
                                                         .init(id: "session-status", field: .status, label: layout.status)]
        if layout.showsProject { columns.append(.init(id: "session-project", field: .project, label: layout.project)) }
        guard let source = Self.digest(["vapor.native-local-host.v1", captured.host]),
              let snapshot = Self.digest(["vapor.native-session-snapshot.v1", captured.observation.uuidString, versions]) else { return nil }
        let scope = VaporSessionProjection.Scope(instanceID: captured.instance.uuidString, sourceID: source, snapshotID: snapshot, frame: 0)
        guard !Task.isCancelled, let prepared = try? VaporSessionProjection(viewID: "sessions", revision: 1, title: "Sessions",
                                                          columns: columns, rows: input, scope: scope) else { return nil }
        references = refs
        projection = prepared
    }

    func resolve(_ request: SessionTableInspection, in input: SessionTableSelectionInput) -> VaporSessionProjection.Selection? {
        switch request {
        case let .saved(wire):
            guard let fresh = projection.resolve(wire), references.values.contains(fresh.ref) else { return nil }
            return fresh
        case let .cell(id, witness, column, displayed):
            guard let row = input.rows.first(where: { $0.id == id && $0.id.session.utf8.elementsEqual(id.session.utf8) }),
                  SessionTableSelectionInput.sameWitness(row.selectionIdentity, witness),
                  let ref = references[id], let fresh = projection.capture(ref: ref, columnID: column),
                  fresh.text.utf8.elementsEqual(displayed.utf8) else { return nil }
            return fresh
        }
    }

    func highlight(_ selection: VaporSessionProjection.Selection, input: SessionTableSelectionInput) -> SessionTableHighlight? {
        guard let id = references.first(where: { $0.value == selection.ref })?.key,
              let row = input.rows.first(where: { $0.id == id }), let witness = row.selectionIdentity else { return nil }
        return .init(row: id, witness: witness, column: selection.columnID)
    }

    private static func digest(_ tuple: [Any]) -> String? {
        guard let bytes = try? JSONSerialization.data(withJSONObject: tuple, options: [.withoutEscapingSlashes]) else { return nil }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

/// SwiftUI cancels the previous inspection on a new selection. The actor also
/// serializes the synchronous digest work across replacements of that view.
actor SessionTableSelectionPreparer {
    private let build: @Sendable (SessionTableSelectionInput) -> SessionTableSelectionSource?

    init(build: @escaping @Sendable (SessionTableSelectionInput) -> SessionTableSelectionSource? = { SessionTableSelectionSource($0) }) {
        self.build = build
    }

    func prepare(_ input: SessionTableSelectionInput) -> SessionTableSelectionSource? {
        guard !Task.isCancelled else { return nil }
        return build(input)
    }
}

struct SessionTableHighlight: Equatable {
    let row: SessionTableRow.ID
    let witness: SessionTableRow.SelectionIdentity
    let column: String
}

struct SessionTableInspector: View {
    let store: PoolStore
    let model: MainWindowModel
    let presentation: SessionTableInspectorPresentation
    private var request: SessionTableInspection { presentation.request }
    @Binding var highlighted: SessionTableHighlight?
    let close: () -> Void
    @State private var prepared: (SessionTableSelectionInput, SessionTableSelectionSource?)?
    @State private var selected = NSRange(location: 0, length: 0)
    @State private var withdrawn = false

    var body: some View {
        let input: SessionTableSelectionInput? = {
            guard !withdrawn, let captured = presentation.captured,
                  model.sessionTableInstance == captured.instance, store.sessionListObservation == captured.observation,
                  SessionTableSelectionInput(store: store, model: model) == captured else { return nil }
            return captured
        }()
        let ready = prepared.map { input == $0.0 } ?? false
        let current = ready ? prepared.flatMap { $0.1?.resolve(request, in: $0.0) } : nil
        let savedRequest = model.savedTableSelection.map(SessionTableInspection.saved)
        VStack(alignment: .leading, spacing: 6) {
            if let current {
                Text(current.scalarRange == nil ? "Selected cell" : "Selected passage").font(VaporFont.bold(12))
                VaporSelectablePassage(bodyText: current.text, label: "Selected session text", selected: $selected)
                    .frame(height: 58)
                    .id(current.receipt)
            } else if input != nil && !ready {
                Text("Checking selection…").foregroundStyle(VaporTheme.inkMuted)
            } else {
                Text("This selection is unavailable in the current table.").foregroundStyle(VaporTheme.inkMuted)
            }
            HStack {
                if let current {
                    let range = Self.scalars(selected, in: current.text)
                    let saved = model.savedTableSelection == current.receipt && range == nil
                    if saved {
                        Text("Saved in this window").foregroundStyle(VaporTheme.inkMuted)
                    } else {
                        Button(range == nil && current.scalarRange == nil ? "Save cell" : "Save passage") {
                            save(displayed: current.receipt)
                        }.disabled(selected.length > 0 && range == nil)
                            .accessibilityIdentifier("vapor.sessionTable.saveSelection")
                    }
                }
                if savedRequest == request || (current != nil && model.savedTableSelection == current?.receipt) {
                    Button("Forget selection") { model.savedTableSelection = nil; close() }
                        .accessibilityIdentifier("vapor.sessionTable.forgetSelection")
                }
                Spacer()
                Button("Close", action: close).accessibilityIdentifier("vapor.sessionTable.closeSelection")
            }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(VaporTheme.fieldBg)
        .task(id: input) {
            highlighted = nil
            guard let input else {
                prepared = nil
                withdrawn = true
                return
            }
            let next = await model.tableSelectionPreparer.prepare(input)
            guard !Task.isCancelled else { return }
            prepared = (input, next)
            if let next, let selection = next.resolve(request, in: input) {
                highlighted = next.highlight(selection, input: input)
            }
        }
    }

    private func save(displayed: Data) {
        guard let (input, prepared) = prepared, let source = prepared,
              SessionTableSelectionInput(store: store, model: model) == input,
              let fresh = source.resolve(request, in: input), fresh.receipt == displayed else { return }
        let range = Self.scalars(selected, in: fresh.text)
        guard selected.length == 0 || range != nil else { return }
        let base = fresh.scalarRange?.lowerBound ?? 0
        let target = range.map { (base + $0.lowerBound)..<(base + $0.upperBound) } ?? fresh.scalarRange
        guard let selected = source.projection.capture(ref: fresh.ref, columnID: fresh.columnID, scalarRange: target) else { return }
        model.savedTableSelection = selected.receipt
        close()
    }

    static func scalars(_ range: NSRange, in text: String) -> Range<Int>? {
        let units = text.utf16
        guard range.location >= 0, range.length > 0, range.location <= units.count,
              range.length <= units.count - range.location else { return nil }
        let start = units.index(units.startIndex, offsetBy: range.location)
        let end = units.index(start, offsetBy: range.length)
        let points = text.unicodeScalars
        guard let left = start.samePosition(in: points), let right = end.samePosition(in: points) else { return nil }
        return points.distance(from: points.startIndex, to: left)..<points.distance(from: points.startIndex, to: right)
    }
}
