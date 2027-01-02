// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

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

        /// A refresh can change the destination while preserving the turn.
        /// Activity, timestamps and summaries do not retarget a reply.
        public func sameDestination(as other: Self) -> Bool {
            func same(_ a: String?, _ b: String?) -> Bool {
                switch (a, b) {
                case (.none, .none): true
                case let (.some(x), .some(y)): x.utf8.elementsEqual(y.utf8)
                default: false
                }
            }
            return started == other.started && same(id, other.id)
                && same(title, other.title) && same(client, other.client)
                && same(model, other.model) && same(effort, other.effort)
                && same(branch, other.branch)
        }
    }

    // A local presentation only. The wire still carries the wrapper's offer.
    public struct ReplyTarget: Sendable {
        public let row: Row
        public let offer: Offer

        public init?(row: Row, offer: Offer?) {
            guard !row.review, let offer,
                  row.id.utf8.elementsEqual(offer.target.subject.task_id.utf8),
                  row.started == offer.target.subject.created_at_secs else { return nil }
            self.row = row
            self.offer = offer
        }

        public func matches(_ current: Self?) -> Bool {
            guard let current else { return false }
            return offer == current.offer && row.sameDestination(as: current.row)
        }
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

    // spec[impl ui.layout.built-in]
    public struct Board: Codable, Equatable, Sendable {
        public let host: String
        public let sessions: [Row]
        public let chapters: [Chapter]
        public let moments: [Moment]
        public let offer: Offer?

        public func matches(host: String?, row: Row?) -> Bool {
            guard !self.host.isEmpty, host == nil || host == self.host else { return false }
            guard let row else {
                return offer == nil && moments.isEmpty && chapters.isEmpty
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

/// A wrapper can spend 30 seconds waiting for text and 30 more waiting
/// for Enter. Read promptly at first, then give the host time to report.
/// Each check requests status for one ID. None sends text.
public enum ReplyChecks {
    public static let seconds = [1, 2, 3] + Array(repeating: 4, count: 17)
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
            public var timing: Timing?
            public init() {}
        }

        private struct Weak {
            weak var editor: Editor?
        }

        private static var active: [Data: Weak] = [:]
        public var draft = Draft() {
            didSet {
                confirmed = false
                if oldValue.key != draft.key || oldValue.phase != draft.phase || oldValue.timing != draft.timing
                    || !oldValue.text.utf8.elementsEqual(draft.text.utf8) {
                    draftRevision = UUID()
                }
            }
        }

        // One editor can have several visible readers. Bind an action to
        // the exact draft and receipt the reader showed. A repeated status
        // check for an unchanged queue must leave its review usable.
        private var draftRevision = UUID()
        public struct Presentation: Equatable {
            fileprivate let revision: UUID
            public let key: Key?
            public let text: String
            public let delivery: Delivery
        }

        public var presentation: Presentation {
            Presentation(revision: draftRevision, key: draft.key, text: draft.text, delivery: delivery)
        }

        public func accepts(_ seen: Presentation) -> Bool {
            !sending && !finishing && presentation == seen
        }

        public func pendingKey(_ seen: Presentation, cancel: Bool) -> Key? {
            guard accepts(seen), !cancel || (draft.phase == .queued && draft.timing != .steer) else { return nil }
            return seen.key
        }

        // spec[impl session.live.retry]
        @discardableResult
        public func discard(_ seen: Presentation, save: (Draft) -> Bool) -> Bool {
            guard accepts(seen), seen.delivery == .unconfirmed, seen.key != nil else { return false }
            let cleared = Draft()
            guard save(cleared) else { return false }
            draft = cleared
            notice = "Draft discarded. This does not cancel a submitted reply."
            return true
        }
        private var confirmed = false
        private var checks = 0
        public var sending = false
        public var finishing = false
        public var notice = ""
        public var storageFailed = false
        // An in-flight snapshot cannot re-enable input after a confirmed send.
        // The next read can offer even the same working turn for a correction.
        public private(set) var deliveryRevision = UUID()
        public func submitted() {
            draft = Draft()
            confirmed = true
            deliveryRevision = UUID()
        }

        public func available(_ offer: Offer?, readAt revision: UUID?) -> Offer? {
            guard revision == deliveryRevision, canEdit else { return nil }
            return offer
        }

        public var canEdit: Bool { draft.key == nil && !sending && !finishing }

        public init() {}

        public enum Delivery: Equatable {
            case idle, sending, waiting, queued, confirming, submitted, unconfirmed
        }

        public var delivery: Delivery {
            guard draft.key != nil else { return confirmed ? .submitted : .idle }
            if draft.phase == .queued { return draft.timing == .queue ? .queued : .waiting }
            if nextCheck == nil { return .unconfirmed }
            return draft.phase == nil ? .sending : .confirming
        }

        public var nextCheck: Duration? {
            guard draft.key != nil else { return nil }
            if draft.phase == .queued && checks == 0 { return .seconds(draft.timing == .queue ? 4 : 1) }
            guard checks < ReplyChecks.seconds.count else { return nil }
            return .seconds(ReplyChecks.seconds[checks])
        }

        public func begin(_ input: Input) {
            draft.key = input.key
            draft.timing = input.timing
            draft.phase = nil
            checks = 0
            notice = ""
        }

        // spec[impl session.live.outcome] spec[impl session.live.retry]
        public func receive(_ receipt: Receipt?, for key: Key) {
            guard key == draft.key else { return }
            let phase = receipt?.request_id == key.request_id ? receipt?.phase : nil
            switch phase {
            case .submitted:
                submitted()
            case .queued where draft.timing != .steer:
                draft.phase = .queued
                checks = 0
            case nil where draft.phase == .queued:
                // Keep Cancel through a lost read. Offer manual recovery if
                // the host never returns another receipt for this queue.
                checks += 1
                if checks == ReplyChecks.seconds.count { draft.phase = .outcome_unknown }
            case .refused, .cancelled, .expired:
                draft.key = nil
                draft.phase = nil
                draft.timing = nil
                notice = phase == .cancelled ? "Cancelled. Draft kept."
                    : phase == .expired ? "Expired. Draft kept." : "Not sent. Check the session."
            default:
                // A claim reads as unknown until the client confirms submission.
                // Start the wait at the claim, even after a long time in the queue.
                checks = draft.phase == .outcome_unknown ? min(checks + 1, ReplyChecks.seconds.count) : 0
                draft.phase = .outcome_unknown
            }
        }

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
