// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A reviewed transcript only. Never encode the draft, audio, recovery path, or model prompt.
public struct MeetingNote: Codable, Sendable, Equatable, Identifiable {
    public enum Source: String, Codable, Sendable { case menu, mac, ios, terminal }

    public struct Subject: Codable, Sendable, Equatable, Hashable {
        public let host_id: String
        public let kind: String
        public let id: String

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.kind.utf8.elementsEqual(rhs.kind.utf8) && lhs.host_id.utf8.elementsEqual(rhs.host_id.utf8)
                && lhs.id.utf8.elementsEqual(rhs.id.utf8)
        }

        public init(_ subject: FieldSubject) throws {
            guard subject.kind == .session, let host = subject.host else { throw CocoaError(.coderInvalidValue) }
            _ = try ConversationPanel.query(subject)
            host_id = host
            kind = "session"
            id = subject.id
        }
    }

    /// The phone can open the precise save, including an idempotent retry,
    /// without retaining transcript text or a title in the navigation state.
    public struct Opening: Hashable, Sendable {
        public let subject: Subject
        public let id: String

        fileprivate init(_ saved: MeetingNote) {
            subject = saved.subject
            id = saved.id
        }

        public func target(for key: Subject) -> String? {
            key == subject && MeetingNote.validID(id) ? id : nil
        }
    }

    public let subject: Subject
    public let id: String
    public let title: String
    public var transcript: String?
    public let source: Source
    public let started_at: UInt64?
    public let duration_secs: UInt64?
    public var created_at: UInt64?

    public struct Timing: Equatable, Codable, Sendable {
        public let started: UInt64
        public let seconds: UInt64

        func adding(_ next: Self) -> Self {
            Self(started: started, seconds: min(seconds, 604800) + next.seconds)
        }

        private init(started: UInt64, seconds: UInt64) {
            self.started = started
            self.seconds = seconds
        }

        public init?(start: Date, end: Date) {
            guard (0..<253402300800).contains(start.timeIntervalSince1970),
                  (0...604800).contains(end.timeIntervalSince(start)) else { return nil }
            started = UInt64(start.timeIntervalSince1970)
            seconds = UInt64(end.timeIntervalSince(start))
        }
    }

    public init(subject: Subject, id: UUID, title: String, transcript: String, source: Source, timing: Timing?) {
        self.subject = subject
        self.id = id.uuidString.lowercased()
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.transcript = transcript
        self.source = source
        started_at = timing?.started
        duration_secs = timing?.seconds
    }

    public static func validID(_ id: String) -> Bool {
        UUID(uuidString: id)?.uuidString.lowercased() == id
    }

    public func valid(for scope: Subject, hasText: Bool) -> Bool {
        guard subject == scope, Self.validID(id), !title.isEmpty, title.unicodeScalars.count <= 128,
              title.trimmingCharacters(in: .whitespacesAndNewlines) == title,
              !title.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .control || (0x2028...0x202e).contains($0.value) ||
                      (0x2066...0x2069).contains($0.value)
              }), (duration_secs ?? 0) <= 604800,
              (started_at ?? 0) < 253402300800, (created_at ?? 0) < 253402300800 else { return false }
        guard let transcript else { return !hasText }
        return hasText && transcript.utf8.count <= 1_048_576 && transcript.contains { !$0.isWhitespace } &&
            !transcript.unicodeScalars.contains { $0.properties.generalCategory == .control &&
                $0 != "\n" && $0 != "\t" && $0 != "\r" }
    }

    /// JSON can double each quote, backslash or line break. Keep a fixed
    /// allowance for the subject, title and receipt metadata.
    package static let envelopeLimit = 2 * 1_048_576 + 4_096

    public func saveBody() throws -> Data {
        guard valid(for: subject, hasText: true), created_at == nil else { throw CocoaError(.coderInvalidValue) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let bytes = try encoder.encode(self)
        guard bytes.count <= Self.envelopeLimit else { throw CocoaError(.fileReadTooLarge) }
        return bytes
    }

    package static func receipt(_ data: Data, for scope: Subject, id: String) throws -> Self {
        guard data.count <= Self.envelopeLimit else { throw CocoaError(.fileReadTooLarge) }
        let note = try JSONDecoder().decode(Self.self, from: data)
        guard note.id == id, note.created_at != nil, note.valid(for: scope, hasText: true) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return note
    }

    public func confirms(_ original: Self) -> Bool {
        guard let created_at, created_at < 253402300800 else { return false }
        var expected = original
        expected.created_at = created_at
        return self == expected &&
            title.utf8.elementsEqual(original.title.utf8) &&
            (transcript ?? "").utf8.elementsEqual((original.transcript ?? "").utf8)
    }

    public var indexEntry: Self {
        var entry = self
        entry.transcript = nil
        return entry
    }
}

#if canImport(CryptoKit)
/// Local to this pairing. Use Application Support and the draft encryption and backup rules.
/// Serialize the complete read-modify-write cycle across windows.
public actor DeviceMeetingNotes {
    public static let shared = DeviceMeetingNotes()
    private let root: URL?

    public init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    private func store(_ mode: RelayConnectionMode) throws -> PairedDeviceCache {
        guard let root, let cache = PairedDeviceCache(mode: mode,
            directory: root.appendingPathComponent("Vapor/MeetingNotes", isDirectory: true),
            domain: "town.vapor.device-notes.v1") else { throw CocoaError(.fileReadNoPermission) }
        return cache
    }

    private func key(_ subject: MeetingNote.Subject) -> String { subject.host_id + "/" + subject.id }

    // The per-session file names are opaque. Remember only which sessions have
    // notes, sealed for this pairing and host. An interrupted save can leave an
    // empty slot, never an unlisted transcript or a second copy of its text.
    private func indexKey(_ host: String) -> String { "library:" + host }

    private func sessions(on host: String, in cache: PairedDeviceCache) throws -> [MeetingNote.Subject] {
        guard let data = try cache.readDraft(name: indexKey(host)) else { return [] }
        let ids = try JSONDecoder().decode([String].self, from: data)
        guard Set(ids).count == ids.count else { throw CocoaError(.fileReadCorruptFile) }
        return try ids.map {
            try MeetingNote.Subject(FieldSubject(kind: .session, id: $0, host: host, project: ""))
        }
    }

    private func register(_ subject: MeetingNote.Subject, mode: RelayConnectionMode, recent: Bool) throws {
        let cache = try store(mode)
        let host = subject.host_id
        var rows = try sessions(on: host, in: cache)
        if let index = rows.firstIndex(of: subject) {
            guard recent && index != 0 else { return }
            rows.remove(at: index)
        }
        rows.insert(subject, at: recent ? 0 : rows.count)
        try cache.writeDraft(JSONEncoder().encode(rows.map(\.id)), name: indexKey(host))
    }

    // spec[impl writing.meeting.recovery]
    package func library(host: String, offset: Int, limit: Int, mode: RelayConnectionMode) throws -> [MeetingNote] {
        guard offset >= 0, (1...100).contains(limit) else { throw CocoaError(.coderInvalidValue) }
        var entries: [MeetingNote] = []
        var skip = offset
        for subject in try sessions(on: host, in: store(mode)) {
            try Task.checkCancellation()
            let values = try notes(subject, mode: mode)
            if skip >= values.count { skip -= values.count; continue }
            entries += values.dropFirst(skip).prefix(limit - entries.count).map(\.indexEntry)
            if entries.count == limit { break }
            skip = 0
        }
        return entries
    }

    private func notes(_ subject: MeetingNote.Subject, mode: RelayConnectionMode) throws -> [MeetingNote] {
        let scope = FieldSubject(kind: .session, id: subject.id, host: subject.host_id, project: "")
        guard try MeetingNote.Subject(scope) == subject else { throw CocoaError(.coderInvalidValue) }
        let cache = try store(mode)
        guard let data = try cache.readDraft(name: key(subject)) else { return [] }
        let values = try JSONDecoder().decode([MeetingNote].self, from: data)
        guard Set(values.map(\.id)).count == values.count, values.allSatisfy({
            $0.valid(for: subject, hasText: true) && $0.created_at != nil && $0.source == .ios
        }) else { throw CocoaError(.fileReadCorruptFile) }
        return values
    }

    public func list(_ subject: MeetingNote.Subject, mode: RelayConnectionMode) throws -> [MeetingNote] {
        let rows = try notes(subject, mode: mode).map(\.indexEntry)
        // Include older saves the first time the person revisits their session.
        if !rows.isEmpty { try register(subject, mode: mode, recent: false) }
        return rows
    }

    public func read(_ subject: MeetingNote.Subject, id: String, mode: RelayConnectionMode) throws -> MeetingNote {
        guard let row = try notes(subject, mode: mode).first(where: { $0.id == id }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return row
    }

    @discardableResult
    public func save(_ note: MeetingNote, mode: RelayConnectionMode) throws -> MeetingNote.Opening {
        guard note.source == .ios else { throw CocoaError(.coderInvalidValue) }
        _ = try note.saveBody()
        var values = try notes(note.subject, mode: mode)
        if let existing = values.first(where: { $0.id == note.id }) {
            guard existing.confirms(note) else { throw CocoaError(.fileWriteFileExists) }
            try register(note.subject, mode: mode, recent: false)
            return .init(existing)
        }
        var saved = note
        saved.created_at = UInt64(Date().timeIntervalSince1970)
        values.insert(saved, at: 0)
        let data = try JSONEncoder().encode(values)
        guard data.count <= 16 * 1024 * 1024, values.count <= 256 else { throw CocoaError(.fileWriteOutOfSpace) }
        try Task.checkCancellation()
        try register(note.subject, mode: mode, recent: true)
        try store(mode).writeDraft(data, name: key(note.subject))
        return .init(saved)
    }

    package func forget(_ displayed: MeetingNote, mode: RelayConnectionMode) throws {
        let current = try read(displayed.subject, id: displayed.id, mode: mode)
        guard current.confirms(displayed), current.created_at == displayed.created_at else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try forget(displayed.subject, id: displayed.id, mode: mode)
    }

    public func forget(_ subject: MeetingNote.Subject, id: String, mode: RelayConnectionMode) throws {
        var values = try notes(subject, mode: mode)
        values.removeAll { $0.id == id }
        let cache = try store(mode)
        try Task.checkCancellation()
        if values.isEmpty {
            try cache.remove(key(subject))
            let host = subject.host_id
            let remaining = try sessions(on: host, in: cache).filter { $0 != subject }
            if remaining.isEmpty { try cache.remove(indexKey(host)) }
            else { try cache.writeDraft(JSONEncoder().encode(remaining.map(\.id)), name: indexKey(host)) }
        }
        else { try cache.writeDraft(JSONEncoder().encode(values), name: key(subject)) }
    }

    public func clear(_ mode: RelayConnectionMode) throws {
        let cache = try store(mode)
        cache.clear()
    }
}
#endif
