// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore
import VaporUI

extension PoolStore {
    private func noteSessions(host: String) -> [MeetingNoteSource.Destination] {
        state.filteredTasks.compactMap { task in
            let scope = FieldSubject(task, mode: connectionMode, hosts: state.hosts)
            guard SessionIdentity.same(host, scope.host), !pendingDispatches.hides(task),
                  scope.permits(connectionMode, projects: state.projects) else { return nil }
            return MeetingNoteSource.Destination(task, scope: scope)
        }
    }

    func meetingNotes(_ device: MeetingNote.Source) -> MeetingNoteSource? {
        guard let host = confirmedNotesHost else { return nil }
        let generation = connectionGeneration
        let owner = currentDraft
        let sessions: @MainActor @Sendable () -> [MeetingNoteSource.Destination] = {
            guard self.connectionGeneration == generation, SessionIdentity.same(self.confirmedNotesHost, host) else { return [] }
            return self.noteSessions(host: host)
        }
        let execute: @MainActor @Sendable (MeetingNote.Subject, String, Data) async throws -> Data = { scope, action, body in
            let targets = sessions().filter { $0.subject == scope }
            guard targets.count == 1, let selected = targets.first else { throw CancellationError() }
            let result = try await CloudHostLinker.runInstalledCLI(arguments: ["notes", action, "--json-stdin"],
                                                                    input: body, endpoint: .defaultLocal)
            guard sessions().contains(where: { $0.matches(selected) }) else { throw CancellationError() }
            return result
        }
        struct Query: Encodable { let subject: MeetingNote.Subject; var id: String?; var offset: Int? }
        struct Index: Decodable { let notes: [MeetingNote] }
        struct Removal: Decodable { let removed: Bool }

        var source = MeetingNoteSource(device: device, sessions: sessions, save: { note, selected in
            guard note.subject == selected.subject, note.source == device, self.currentDraft === owner,
                  sessions().contains(where: { $0.matches(selected) }) else { throw CancellationError() }
            let bytes = try await execute(selected.subject, "save", note.saveBody())
            let saved = try MeetingNote.receipt(bytes, for: selected.subject, id: note.id)
            guard saved.confirms(note) else { throw CocoaError(.fileReadCorruptFile) }
            do {
                let subject = FieldSubject(selected.task, mode: self.connectionMode, hosts: self.state.hosts)
                let value = try await CloudHostLinker.runInstalledCLI(arguments: ["panel", "read", "--json-stdin"],
                    input: ConversationPanel.query(subject), endpoint: .defaultLocal)
                let current = try ConversationPanel.read(value, for: subject)
                guard sessions().contains(where: { $0.matches(selected) }),
                      let next = current.pinningNote(note) else { throw CancellationError() }
                if next != current {
                    let data = try await CloudHostLinker.runInstalledCLI(arguments: ["panel", "set", "--json-stdin"],
                        input: JSONEncoder().encode(next), endpoint: .defaultLocal)
                    let receipt = try ConversationPanel.read(data, for: subject)
                    guard receipt.revision > current.revision, receipt.focus == next.focus,
                          receipt.tabs == next.tabs else { throw CancellationError() }
                }
                guard self.currentDraft === owner, sessions().contains(where: { $0.matches(selected) }) else {
                    throw CancellationError()
                }
                self.openMainWindow(selecting: selected.id)
            } catch {
                throw MeetingNoteSource.Failure.savedWithoutTab
            }
        }, list: { scope in
            var result: [MeetingNote] = []
            var seen = Set<String>()
            repeat {
                try Task.checkCancellation()
                let query = Query(subject: scope, offset: result.count)
                let data = try await execute(scope, "list", JSONEncoder().encode(query))
                let page = try JSONDecoder().decode(Index.self, from: data).notes
                guard page.count <= 100, page.allSatisfy({ $0.valid(for: scope, hasText: false) && seen.insert($0.id).inserted })
                else { throw CocoaError(.fileReadCorruptFile) }
                result += page
                if page.count < 100 { return result }
            } while result.count < 10_000
            throw CocoaError(.fileReadTooLarge)
        }, read: { scope, id in
            let data = try await execute(scope, "read", JSONEncoder().encode(Query(subject: scope, id: id)))
            return try MeetingNote.receipt(data, for: scope, id: id)
        }, forget: { scope, id in
            let data = try await execute(scope, "forget", JSONEncoder().encode(Query(subject: scope, id: id)))
            guard try JSONDecoder().decode(Removal.self, from: data).removed else { throw CocoaError(.fileWriteUnknown) }
        })
        // The host-wide index is an explicit local-person capability. Only
        // requests through All notes can outlive a session in the grid.
        if let connection = confirmedNoteLibrary, connection.generation == generation,
           SessionIdentity.same(connection.host, host) {
            source.library = MeetingNoteLibrary(connection: connection, isCurrent: { [weak self] in
                guard let self, self.connectionGeneration == generation, self.confirmedNoteLibrary == connection,
                      !self.state.subscriptionRequired, SessionIdentity.same(self.confirmedApprovalHost, host)
                else { return false }
                return true
            }, run: { action, body in
                try await CloudHostLinker.runInstalledCLI(arguments: ["notes", action.rawValue, "--json-stdin"],
                                                          input: body, endpoint: .defaultLocal)
            })
        }
        return source
    }
}
