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

    private func notes(_ subject: MeetingNote.Subject, mode: RelayConnectionMode) throws -> [MeetingNote] {
        let cache = try store(mode)
        guard let data = try cache.readDraft(name: key(subject)) else { return [] }
        let values = try JSONDecoder().decode([MeetingNote].self, from: data)
        guard Set(values.map(\.id)).count == values.count, values.allSatisfy({
            $0.valid(for: subject, hasText: true) && $0.created_at != nil && $0.source == .ios
        }) else { throw CocoaError(.fileReadCorruptFile) }
        return values
    }

    public func list(_ subject: MeetingNote.Subject, mode: RelayConnectionMode) throws -> [MeetingNote] {
        try notes(subject, mode: mode).map(\.indexEntry)
    }

    public func read(_ subject: MeetingNote.Subject, id: String, mode: RelayConnectionMode) throws -> MeetingNote {
        guard let row = try notes(subject, mode: mode).first(where: { $0.id == id }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return row
    }

    public func save(_ note: MeetingNote, mode: RelayConnectionMode) throws {
        guard note.source == .ios else { throw CocoaError(.coderInvalidValue) }
        _ = try note.saveBody()
        var values = try notes(note.subject, mode: mode)
        if let existing = values.first(where: { $0.id == note.id }) {
            guard existing.confirms(note) else { throw CocoaError(.fileWriteFileExists) }
            return
        }
        var saved = note
        saved.created_at = UInt64(Date().timeIntervalSince1970)
        values.insert(saved, at: 0)
        let data = try JSONEncoder().encode(values)
        guard data.count <= 16 * 1024 * 1024, values.count <= 256 else { throw CocoaError(.fileWriteOutOfSpace) }
        try Task.checkCancellation()
        try store(mode).writeDraft(data, name: key(note.subject))
    }

    public func forget(_ subject: MeetingNote.Subject, id: String, mode: RelayConnectionMode) throws {
        var values = try notes(subject, mode: mode)
        values.removeAll { $0.id == id }
        let cache = try store(mode)
        try Task.checkCancellation()
        if values.isEmpty { try cache.remove(key(subject)) }
        else { try cache.writeDraft(JSONEncoder().encode(values), name: key(subject)) }
    }

    public func clear(_ mode: RelayConnectionMode) throws {
        let cache = try store(mode)
        cache.clear()
    }
}
#endif
