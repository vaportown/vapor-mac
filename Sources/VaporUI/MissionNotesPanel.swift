// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// A Mission pin carries no permission to read a meeting. The local person
/// chooses a session each time. Its Notes reader keeps the original subject.
// spec[impl app.panel.built-ins+2] spec[impl app.notes.open]
struct MissionNotesPanel: View {
    struct Visit: Hashable {
        let page: ObjectIdentifier
        let subject: FieldSubject
        let tab: String
        let target: Data?
        let revision: UInt64?
        let connection: MeetingNoteLibrary.Connection?
        let account: UUID?

        @MainActor init(reading: FieldForumReading, tab: ConversationPanel.Tab, source: MeetingNoteSource) {
            page = ObjectIdentifier(reading)
            subject = reading.subject
            self.tab = tab.id
            target = tab.target.map { Data($0.utf8) }
            revision = reading.tabs?.revision
            connection = source.connection
            account = source.visit
        }
    }

    typealias Destination = MeetingNoteSource.Destination
    let mission: FieldSubject
    let source: MeetingNoteSource
    @Environment(\.scenePhase) private var scene
    @State private var selected: Destination?
    @State private var withdrawn = false
    @State private var search = ""
    @State private var limit = 32
    @FocusState private var focused: String?
    @State private var scroll = VaporScrollController()
    @State private var space = UUID()

    static func choices(for mission: FieldSubject, in sessions: [Destination]) -> [Destination] {
        guard mission.kind == .mission, let host = mission.host, !host.isEmpty, !mission.id.isEmpty,
              mission.project != "*", !mission.project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let counts = Dictionary(grouping: sessions, by: \.subject)
        return sessions.filter {
            SessionIdentity.same($0.subject.host_id, host)
                && ($0.task.hostId == nil || SessionIdentity.same($0.task.hostId, host))
                && SessionIdentity.same($0.task.project, mission.project)
                && counts[$0.subject]?.count == 1
        }
    }

    static func resolve(_ chosen: Destination, in choices: [Destination]) -> Destination? {
        choices.first { $0.matches(chosen) && $0.task.provider == chosen.task.provider
            && SessionIdentity.same($0.task.accountId, chosen.task.accountId)
            && SessionIdentity.same($0.task.cwd, chosen.task.cwd) }
    }

    private var current: [Destination] {
        guard scene != .background else { return [] }
        return Self.choices(for: mission, in: source.sessions())
    }

    var body: some View {
        let choices = current
        let match = selected.flatMap { Self.resolve($0, in: choices) }
        VStack(alignment: .leading, spacing: 6) {
            if let match {
                HStack(spacing: 8) {
                    Button("Sessions") { selected = nil }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: source.device != .ios))
                        .accessibilityIdentifier("vapor.mission.notes.back")
                    Text(verbatim: SessionDisplay(match.task).title).lineLimit(1)
                }
                MeetingNotesPanel(source: source, subject: match.subject, target: nil)
            } else {
                if withdrawn || selected != nil {
                    Text("That session is unavailable. Choose a session to read its notes.")
                        .foregroundStyle(VaporTheme.warn)
                } else if choices.isEmpty {
                    Text("Open a session in this project to read its notes.")
                } else {
                    Text("Choose a session in this project. Notes stay private.")
                        .foregroundStyle(VaporTheme.inkMuted)
                }
                if !choices.isEmpty { picker(choices) }
            }
        }
        .font(VaporFont.reading(13))
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .privacySensitive()
        .onChange(of: match == nil) { _, lost in
            if lost, selected != nil { selected = nil; withdrawn = true }
        }
        .onDisappear { selected = nil }
    }

    private func picker(_ choices: [Destination]) -> some View {
        let matches = choices.filter { search.isEmpty || SessionDisplay($0.task).title.localizedCaseInsensitiveContains(search) }
        let rows = matches.prefix(limit)
        let ids = rows.map(\.subject.id)
        let space = self.space
        let focus = focused
        return VStack(alignment: .leading, spacing: 4) {
            TextField("Find a session", text: $search)
                .textFieldStyle(.plain).padding(6).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
                .accessibilityIdentifier("vapor.mission.notes.search")
                .onChange(of: search) { _, _ in limit = 32 }
            VaporSmoothScrollView(controller: scroll) {
                VStack(alignment: .leading, spacing: 4) {
                    if matches.isEmpty { Text("No matching sessions.") }
                    ForEach(rows, id: \.subject) { row in
                        let id = row.subject.id
                        let choice = PanelChoice(id: id, enabledIDs: ids, axis: .vertical, focus: $focused)
                        FieldPageButton(panelChoice: choice) {
                            selected = Self.resolve(row, in: current)
                            withdrawn = selected == nil
                        } label: {
                            HStack(spacing: 8) {
                                VaporGlyphIcon(glyph: .terminal, size: 13).accessibilityHidden(true)
                                Text(verbatim: SessionDisplay(row.task).title).lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, minHeight: PanelChoice.rowHeight(32), alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("vapor.mission.notes.session." + id)
                        .onGeometryChange(for: CGRect.self) { proxy in
                            focus == id ? proxy.frame(in: .named(space)) : .zero
                        } action: { frame in
                            if !frame.isEmpty { scroll.reveal(top: frame.minY, bottom: frame.maxY) }
                        }
                    }
                    if matches.count > limit { VaporPageFooter("More sessions", limit: $limit, step: 32) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .coordinateSpace(name: space)
            }
            .id(search)
        }
    }
}
