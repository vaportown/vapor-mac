// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

/// The local person can recover a saved transcript after its session leaves the
/// grid. This reader cannot save a note, create a tab, or issue a session prompt.
// spec[impl writing.meeting.recovery]
package struct MeetingNoteLibrary: Sendable {
    package struct Connection: Sendable, Hashable {
        package let host: String
        package let generation: UInt64

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.generation == rhs.generation && lhs.host.utf8.elementsEqual(rhs.host.utf8)
        }

        package init(host: String, generation: UInt64) {
            self.host = host
            self.generation = generation
        }
    }

    struct Key: Hashable {
        let subject: MeetingNote.Subject
        let id: String
    }

    package enum Action: String, Sendable { case library, read, forget }
    package let connection: Connection
    private let isCurrent: @MainActor @Sendable () -> Bool
    private let run: @MainActor @Sendable (Action, Data) async throws -> Data
    static let pageSize = 100

    package init(connection: Connection, isCurrent: @escaping @MainActor @Sendable () -> Bool,
                 run: @escaping @MainActor @Sendable (Action, Data) async throws -> Data) {
        self.connection = connection
        self.isCurrent = isCurrent
        self.run = run
    }

    @MainActor private func request(_ action: Action, _ body: some Encodable) async throws -> Data {
        guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
        let bytes = try await run(action, JSONEncoder().encode(body))
        guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
        return bytes
    }

    private func accepts(_ entry: MeetingNote) -> Bool {
        let scope = FieldSubject(kind: .session, id: entry.subject.id, host: connection.host, project: "")
        guard let expected = try? MeetingNote.Subject(scope) else { return false }
        return entry.created_at != nil && entry.valid(for: expected, hasText: false)
    }

    @MainActor func page(offset: Int) async throws -> [MeetingNote] {
        struct Query: Encodable { let host_id: String; let offset: Int }
        struct Page: Decodable { let notes: [MeetingNote] }
        guard offset >= 0, offset <= Int.max - Self.pageSize else { throw CocoaError(.coderInvalidValue) }
        let bytes = try await request(.library, Query(host_id: connection.host, offset: offset))
        let rows = try JSONDecoder().decode(Page.self, from: bytes).notes
        guard rows.count <= Self.pageSize, rows.allSatisfy(accepts),
              Set(rows.map(\.libraryKey)).count == rows.count else { throw CocoaError(.fileReadCorruptFile) }
        return rows
    }

    private struct Query: Encodable { let subject: MeetingNote.Subject; let id: String }

    @MainActor func read(_ row: MeetingNote) async throws -> MeetingNote {
        guard accepts(row) else { throw CocoaError(.coderInvalidValue) }
        let bytes = try await request(.read, Query(subject: row.subject, id: row.id))
        let value = try MeetingNote.receipt(bytes, for: row.subject, id: row.id)
        guard value.indexEntry == row, value.title.utf8.elementsEqual(row.title.utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }

    @MainActor func forget(_ opened: MeetingNote) async throws {
        struct Removal: Decodable { let removed: Bool }
        let latest = try await read(opened.indexEntry)
        guard latest.confirms(opened) else { throw CocoaError(.fileReadCorruptFile) }
        let bytes = try await request(.forget, Query(subject: opened.subject, id: opened.id))
        guard try JSONDecoder().decode(Removal.self, from: bytes).removed else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

extension MeetingNote {
    var libraryKey: MeetingNoteLibrary.Key { .init(subject: subject, id: id) }
}

/// A recording can be saved in more than one session. Keep the whole
/// identity and stop if a changing index repeats a previously loaded row.
struct MeetingNoteIndex {
    private(set) var rows: [MeetingNote] = []
    private(set) var nextOffset: Int? = 0
    private var seen = Set<MeetingNoteLibrary.Key>()

    mutating func append(_ entries: [MeetingNote], at offset: Int, paged: Bool) throws {
        let keys = Set(entries.map(\.libraryKey))
        guard offset == nextOffset, offset == rows.count, !paged || entries.count <= MeetingNoteLibrary.pageSize,
              keys.count == entries.count, seen.isDisjoint(with: keys) else { throw CocoaError(.fileReadCorruptFile) }
        rows += entries
        seen.formUnion(keys)
        nextOffset = paged && entries.count == MeetingNoteLibrary.pageSize ? rows.count : nil
    }

    func matches(_ query: String) -> [MeetingNote] {
        query.isEmpty ? rows : rows.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    /// A filter can leave the footer visible even after a full page arrives.
    /// Require another press if that page had no matches.
    func canAdvance(_ query: String) -> Bool {
        query.isEmpty || rows.suffix(MeetingNoteLibrary.pageSize).contains { $0.title.localizedCaseInsensitiveContains(query) }
    }
}
