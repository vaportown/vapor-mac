// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation

/// One approved question, scoped to the currently inspected live session.
/// The SDK returns a bounded typed projection. Neither the QR nor a session's
/// "needs you" status is a form. Always ask the host again before submitting.
/// spec[impl notification.needs-you.declared] spec[impl notification.answer.seen-version]
@MainActor @Observable
public final class PairedSessionQuestion {
    public enum Phase: Equatable {
        case checking, ready, sending, applied, elsewhere, unconfirmed, notApplied, unavailable
    }

    struct Channel {
        let subject: NotificationAnswerSubject
        let show: @MainActor () async throws -> Data
        let answer: @MainActor (Data) async throws -> Data
        let receipt: @MainActor (String) async throws -> Data
        let remembered: @MainActor () throws -> String?
        let remember: @MainActor (String) throws -> Void
        var pending: PairedReceipt.Index?
    }

    struct Receipt: Decodable {
        let request_id: String
        let disposition: PairedReceipt.Outcome

        init(_ data: Data, for id: String) throws {
            guard data.count <= 512, PortableViewJSON.accepts(data),
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(object.keys) == ["request_id", "disposition"] else { throw PairedQuestionError.unavailable }
            self = try JSONDecoder().decode(Self.self, from: data)
            guard request_id == id else { throw PairedQuestionError.unavailable }
        }
    }

    public private(set) var phase: Phase = .checking
    public private(set) var form: NotificationFormRecord?
    public private(set) var sameAnswerRequired = false
    public var subject: NotificationAnswerSubject { channel.subject }
    private let locator: PairedQuestionLocator
    private let session: String
    private let channel: Channel
    private let current: @MainActor () -> Bool
    private var review: String?
    private var generation = UUID()
    private var stopped = false

    init(locator: PairedQuestionLocator, session: String, channel: Channel,
         current: @escaping @MainActor () -> Bool) {
        self.locator = locator
        self.session = session
        self.channel = channel
        self.current = current
    }

    public func stop() {
        generation = UUID()
        stopped = true
        finish(.unavailable)
    }

    private func finish(_ result: Phase) {
        review = nil
        form = nil
        sameAnswerRequired = false
        phase = result
    }

    private func live(_ attempt: UUID) -> Bool {
        guard !stopped, attempt == generation else { return false }
        guard !Task.isCancelled, current() else { stop(); return false }
        return true
    }

    private func read() async throws -> (NotificationFormRecord, String) {
        let bytes = try await channel.show()
        guard bytes.count <= 96 * 1024 else { throw PairedQuestionError.unavailable }
        let record = try JSONDecoder().decode(NotificationFormRecord.self, from: bytes)
        let actions = record.actions(for: "ios")
        guard !session.isEmpty, record.session_id?.utf8.elementsEqual(session.utf8) == true,
              record.id == locator.notification_id, record.updated == locator.seen_updated,
              record.resolution == nil, !record.title.isEmpty,
              let request = record.request, request.actions.count == actions.count,
              !actions.isEmpty, Set(actions.map(\.id)).count == actions.count,
              actions.allSatisfy({ $0.surfaces == ["ios"] && !$0.label.isEmpty }),
              let answer = request.answer else { throw PairedQuestionError.unavailable }
        let options = answer.options ?? []
        switch answer.kind {
        case "approval" where record.isPairedDecision: break
        case "text" where options.isEmpty && actions.allSatisfy({ $0.id == "reply" }): break
        case "choice", "multi":
            let choice = answer.kind == "choice" ? "choose" : "choose_many"
            guard (2...8).contains(options.count), !options.contains(""),
                  Set(options.map { Data($0.utf8) }).count == options.count,
                  actions.allSatisfy({ $0.id == choice || $0.id == "reply" }) else { throw PairedQuestionError.unavailable }
        default: throw PairedQuestionError.unavailable
        }
        // The SDK re-encodes a typed Rust PhoneForm in a stable order. A changed
        // label, option or detail under the same version invalidates the review.
        return (record, subject.receiptKey(bytes))
    }

    /// Start with a status lookup after any uncertain send, even after relaunch.
    /// A refresh never submits, retries or replaces the question under review.
    public func check() async {
        // An observer cancelled before it started never owned this check.
        // Cancellation during a read still revokes that attempt in live(_:).
        guard !Task.isCancelled, !stopped,
              [.checking, .ready, .unconfirmed, .notApplied].contains(phase) else { return }
        let previous = phase
        generation = UUID()
        let attempt = generation
        guard live(attempt) else { return }
        if previous != .ready { phase = .checking }
        do {
            if previous != .ready, let id = try channel.remembered() {
                guard PairedQuestionLocator.receiptID(id) else { throw PairedQuestionError.unavailable }
                let receipt = try Receipt(await channel.receipt(id), for: id)
                guard live(attempt) else { return }
                guard receipt.disposition == .notApplied else { resolve(receipt); return }
                try channel.pending?.consume(locator, request: id)
                if previous != .notApplied { finish(.notApplied); return }
                sameAnswerRequired = true
            }
            let (record, fingerprint) = try await read()
            guard live(attempt) else { return }
            if let review {
                guard fingerprint == review else { stop(); return }
            } else {
                form = record
                review = fingerprint
            }
            phase = .ready
        } catch {
            guard live(attempt) else { return }
            if previous == .unconfirmed { finish(.unconfirmed) }
            else { stop() }
        }
    }

    public func submit(_ submission: NotificationFormSubmission) async {
        guard phase == .ready, let review, let form, live(generation),
              submission.matches(form.id, subject: subject), submission.seen_updated == locator.seen_updated,
              submission.host_id == locator.host_id else { return }
        generation = UUID()
        let attempt = generation
        phase = .sending
        var sent = false
        do {
            let (fresh, fingerprint) = try await read()
            guard live(attempt) else { return }
            guard fingerprint == review,
                  let rebuilt = NotificationFormSubmission(record: fresh, subject: subject,
                      action: submission.action, value: submission.value, text: submission.text),
                  rebuilt.request_id == submission.request_id else { stop(); return }
            let data = try JSONEncoder().encode(rebuilt)
            guard data.count <= 24 * 1024 else { stop(); return }
            if let previous = try channel.remembered(), previous != rebuilt.request_id {
                finish(.notApplied)
                return
            }
            try channel.remember(rebuilt.request_id)
            guard live(attempt) else { return }
            try channel.pending?.remember(locator, request: rebuilt.request_id)
            finish(.sending)
            sent = true
            let receipt = try Receipt(await channel.answer(data), for: rebuilt.request_id)
            guard live(attempt) else { return }
            resolve(receipt)
        } catch {
            if live(attempt) { finish(sent ? .unconfirmed : .unavailable) }
        }
    }

    private func resolve(_ receipt: Receipt) {
        if receipt.disposition != .unknown {
            try? channel.pending?.consume(locator, request: receipt.request_id)
        }
        switch receipt.disposition {
        case .applied: finish(.applied)
        case .elsewhere: finish(.elsewhere)
        case .notApplied: finish(.notApplied)
        case .unknown: finish(.unconfirmed)
        case .unavailable: stop()
        }
    }
}
