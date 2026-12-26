// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation

/// A local session reader gets only the projection returned by the person CLI.
/// Keep the exact prompt and wrapper identity with every reply, even across a reconnect.
public enum PhoneSessions {
    public struct Row: Codable, Hashable, Identifiable, Sendable {
        public let id, title, client, status, summary: String
        public let model, effort, branch: String?
        public let updated, started: UInt64
        public let review: Bool
    }

    public struct Chapter: Codable, Equatable, Sendable {
        public let number: Int
        public let title, summary: String
        public let at: UInt64
    }

    public struct Moment: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case asked, said, update }
        public let kind: Kind
        public let text: String
        public let at: UInt64
    }

    public struct Board: Codable, Equatable, Sendable {
        public let host: String
        public let sessions: [Row]
        public let chapters: [Chapter]
        public let moments: [Moment]
        public let offer: Offer?
        private let views: Views?
        public var panels: [Panel] { views?.panels ?? [] }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            host = try fields.decode(String.self, forKey: .host)
            sessions = try fields.decode([Row].self, forKey: .sessions)
            chapters = try fields.decode([Chapter].self, forKey: .chapters)
            moments = try fields.decode([Moment].self, forKey: .moments)
            offer = try fields.decodeIfPresent(Offer.self, forKey: .offer)
            // A newer or malformed view must leave the conversation usable.
            let attachment = try? fields.decode(Views.self, forKey: .views)
            views = attachment?.matches(sessions) == true ? attachment : nil
        }

        public func matches(host: String?, row: Row?) -> Bool {
            guard !self.host.isEmpty, host == nil || host == self.host else { return false }
            guard let row else {
                return views == nil && offer == nil && moments.isEmpty && chapters.isEmpty
                    && Set(sessions.map(\.id)).count == sessions.count
            }
            guard sessions.count == 1, sessions[0].id == row.id, sessions[0].started == row.started else { return false }
            guard let subject = offer?.target.subject else { return true }
            return subject.host_id == self.host && subject.task_id == row.id && subject.created_at_secs == row.started
        }
    }

    public struct Subject: Codable, Equatable, Sendable {
        public let host_id, task_id, session_id: String
        public let created_at_secs: UInt64
    }

    public struct Target: Codable, Equatable, Sendable {
        public let subject: Subject
        public let instance, generation: String
    }

    public struct Offer: Codable, Equatable, Sendable {
        public let prompt_revision: UInt64
        public let target: Target
        public let idle: Bool
        public let steer_turn: String?
        public var timings: [Timing] {
            if idle { return [.reply] }
            return steer_turn == nil ? [.queue] : [.queue, .steer]
        }
    }

    public enum Timing: String, Codable, Sendable { case reply, queue, steer }

    public struct Input: Codable, Equatable, Sendable {
        public let prompt_revision: UInt64
        public let target: Target
        public let request_id: String
        public let timing: Timing
        public let text: String
        public let steer_turn: String?

        public init?(offer: Offer, timing: Timing, text: String) {
            guard offer.timings.contains(timing), PhoneSessions.canSend(text) else { return nil }
            self.timing = timing
            self.text = text
            prompt_revision = offer.prompt_revision
            target = offer.target
            request_id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            steer_turn = timing == .steer ? offer.steer_turn : nil
        }

        public var key: Key { Key(subject: target.subject, request_id: request_id) }
    }

    public static func canSend(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed == text && !text.contains("@") && text.utf8.count <= 500
            && !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && !text.unicodeScalars.contains(where: CharacterSet.newlines.contains)
            && !["/", "!", "#", "Vapor:"].contains(where: text.hasPrefix)
    }

    public struct Key: Codable, Equatable, Sendable {
        public let subject: Subject
        public let request_id: String
    }

    public struct Receipt: Codable, Sendable {
        public enum Phase: String, Codable, Sendable {
            case queued, outcome_unknown, submitted, refused, cancelled, expired
        }
        public let request_id: String
        public let phase: Phase
    }

    public enum Request: Codable, Sendable {
        case snapshot(session: String?)
        case send(Input)
        case status(Key)
        case cancel(Key)

        /// No command, arbitrary argument, or endpoint is accepted from the phone.
        public func command(host: String) throws -> (arguments: [String], input: Data) {
            let op: String
            let data: Data
            let encoder = JSONEncoder()
            switch self {
            case let .snapshot(session):
                if let session {
                    guard (1...256).contains(session.utf8.count) else { throw Failure.invalid }
                    data = try encoder.encode(["session": session])
                } else {
                    data = Data("{}".utf8)
                }
                op = "snapshot"
            case let .send(input):
                guard input.target.subject.host_id == host, PhoneSessions.canSend(input.text),
                      (input.timing == .steer) == (input.steer_turn != nil) else { throw Failure.invalid }
                op = "send"
                data = try encoder.encode(input)
            case let .status(key), let .cancel(key):
                guard key.subject.host_id == host else { throw Failure.invalid }
                if case .cancel = self { op = "cancel" } else { op = "status" }
                data = try encoder.encode(key)
            }
            guard data.count <= 4096 else { throw Failure.invalid }
            return (["sessions", "input", op, "--stdin"], data)
        }

        public func response(_ data: Data, host: String) throws -> Response {
            let key: Key
            switch self {
            case let .snapshot(session):
                let board = try JSONDecoder().decode(Board.self, from: data)
                guard board.host == host else { throw Failure.invalid }
                if let session {
                    guard let row = board.sessions.first, row.id == session,
                          board.matches(host: host, row: row) else { throw Failure.invalid }
                } else if !board.matches(host: host, row: nil) { throw Failure.invalid }
                return .board(board)
            case let .send(input): key = input.key
            case let .status(value), let .cancel(value): key = value
            }
            let receipt = try JSONDecoder().decode(Receipt.self, from: data)
            guard receipt.request_id == key.request_id else { throw Failure.invalid }
            return .receipt(receipt)
        }
    }

    public enum Response: Codable, Sendable {
        case board(Board)
        case receipt(Receipt)
        case unavailable
    }

    public enum Failure: Error, Sendable { case invalid, offline }
}

extension PhoneSessions {
    /// The screen, a receipt check, and speech finalization can outlive one
    /// another. Keep one editor per conversation until its last owner leaves.
    /// The registry retains neither drafts nor phone credentials.
    @MainActor @Observable public final class Editor {
        public struct Draft: Codable {
            public var text = ""
            public var key: Key?
            public var phase: Receipt.Phase?
            public init() {}
        }

        private struct Weak {
            weak var editor: Editor?
        }

        private static var active: [Data: Weak] = [:]
        public var draft = Draft()
        public var sending = false
        public var finishing = false
        public var notice = ""
        public var storageFailed = false
        // An in-flight snapshot cannot re-enable input after a confirmed send.
        // The next read can offer even the same working turn for a correction.
        public private(set) var deliveryRevision = UUID()
        public func submitted() {
            draft = Draft()
            deliveryRevision = UUID()
        }

        public func available(_ offer: Offer?, readAt revision: UUID?) -> Offer? {
            guard revision == deliveryRevision, canEdit else { return nil }
            return offer
        }

        public var canEdit: Bool { draft.key == nil && !sending && !finishing }

        public init() {}

        public static func open(owner: Data, load: () throws -> Draft) throws -> Editor {
            if let editor = active[owner]?.editor { return editor }
            let editor = Editor()
            editor.draft = try load()
            active = active.filter { $0.value.editor != nil }
            active[owner] = Weak(editor: editor)
            return editor
        }
    }
}
