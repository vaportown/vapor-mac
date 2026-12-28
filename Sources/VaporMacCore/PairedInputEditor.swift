// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import Observation

/// spec[impl session.live.reply] spec[impl session.live.retry]
/// A reply targets the next idle prompt. A steering message addresses only
/// the offered turn. A missing response never turns into a second send.
@MainActor @Observable
public final class PairedInputEditor {
    public enum Timing: String, Codable, Sendable { case reply, queue, steer }
    public enum Phase: String, Decodable, Sendable {
        case queued, submitted, refused, cancelled, expired
        case unknown = "outcome_unknown"
    }
    public struct Item: Identifiable, Equatable {
        public let id: String
        public let timing: Timing
        public fileprivate(set) var phase: Phase
        var unsettled: Bool { phase == .queued || phase == .unknown }

        /// A next-turn message and a correction can both have pending receipts.
        /// Keep each tied to its original action even when the turn has changed.
        public var receiptAction: String {
            switch timing {
            case .queue: "Check queue receipt"
            case .steer: "Check steering receipt"
            case .reply: "Check reply receipt"
            }
        }

        public var status: String {
            switch phase {
            case .queued: "Queued for the next turn."
            case .cancelled: "Queued message cancelled."
            case .submitted:
                switch timing {
                case .steer: "Steering submitted to the turn you chose."
                case .queue: "Queued message submitted to this session."
                case .reply: "Reply submitted to this session."
                }
            case .unknown:
                switch timing {
                case .steer: "Steering unconfirmed. Check the receipt without resending."
                case .queue: "Queue request unconfirmed. Check the receipt without resending."
                case .reply: "Reply unconfirmed. Check the receipt without resending."
                }
            case .refused:
                switch timing {
                case .steer: "Your Mac declined the steering message."
                case .queue: "Your Mac declined the queued message."
                case .reply: "Your Mac declined the reply."
                }
            case .expired:
                switch timing {
                case .steer: "Steering expired before delivery."
                case .queue: "The queued message expired before delivery."
                case .reply: "The reply expired before delivery."
                }
            }
        }
    }
    struct Key: Codable, Equatable { let id: String; let timing: Timing }
    struct Channel {
        let current: @MainActor () -> Bool
        let read: @MainActor () async throws -> Data
        let send: @MainActor (Data, @MainActor () throws -> Void) async throws -> Data
        let check: @MainActor (String, Bool) async throws -> Data
        let load: @MainActor () throws -> [Key]
        let save: @MainActor ([Key]) throws -> Void
        var now: @MainActor () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970)) }
        var nextID: @MainActor () -> String = { UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "") }
    }

    private struct Offer: Decodable, Equatable {
        let actions: [Timing]
        let expires_at: UInt64
        let prompt_revision: UInt64
        let idle: Bool
        let steer_turn: String?

        func available(_ timing: Timing) -> Bool {
            guard actions.contains(timing) else { return false }
            switch timing {
            case .reply: return idle
            case .queue: return !idle
            case .steer: return !idle && steer_turn != nil
            }
        }
    }
    private struct Submission: Encodable {
        let request_id: String
        let timing: Timing
        let prompt_revision: UInt64
        let text: String
        let steer_turn: String?
    }
    private struct Receipt: Decodable {
        let request_id: String
        let phase: Phase
    }
    public struct Intent {
        fileprivate let review: UUID
        fileprivate let edit: UUID
        fileprivate let timing: Timing
    }
    private let locator: PairedInputLocator
    private let channel: Channel
    private var offer: Offer?
    private var reading: UUID?
    private var needsReview = false
    private var review = UUID()
    private var edit = UUID()
    private var draftCurrent: (@MainActor () -> Bool)?
    // Only a receipt ID and timing may leave this visit. A fresh edit
    // discards the prior submission even if the person clears the field.
    private var lastSubmission: (id: String, text: String, current: (@MainActor () -> Bool)?)?
    // spec[impl session.live.outcome] spec[impl session.live.revocation]
    // A lost offer and a disconnected reader both hide this visit's text.
    // Only the reader can establish that its selected row has returned.
    private enum Pause { case offer, row }
    private var pause: Pause?
    public var paused: Bool { pause != nil }
    var waitingForRow: Bool { pause == .row }
    private var restoreKeys = false
    public private(set) var saveFailed = false
    public private(set) var unavailable = false
    public private(set) var busy = false
    public private(set) var sending: String?
    public private(set) var changed = false
    public private(set) var items: [Item] = []
    // spec[impl session.live.outcome] spec[impl session.live.retry]
    // Rechecking a saved receipt can update the text. Only a submission
    // started here can tint the latest message in this open editor.
    private var latestSendID: String?
    public var submittedReplyID: String? {
        guard sending == nil, let latestSendID, let last = items.last,
              last.id == latestSendID, last.phase == .submitted else { return nil }
        return latestSendID
    }

    public var draft: String {
        get { paused ? "" : text }
        set {
            guard !paused, !unavailable else { return }
            text = newValue
        }
    }
    private var text = "" {
        didSet {
            if !text.utf8.elementsEqual(oldValue.utf8) {
                edit = UUID()
                saveFailed = false
                lastSubmission = nil
                // Keep the original grant through edits, including undo. Only
                // clearing the field starts an independent message.
                if text.isEmpty { draftCurrent = nil }
            }
        }
    }
    public var expiresAt: UInt64? { offer?.expires_at }
    public var idle: Bool { offer?.idle == true }
    public var timings: [Timing] {
        guard let offer, !unavailable, !paused, !needsReview else { return [] }
        return offer.actions.filter { timing in
            offer.available(timing) && !items.contains { $0.unsettled && ($0.timing == .steer) == (timing == .steer) }
        }
    }

    init(locator: PairedInputLocator, channel: Channel) {
        self.locator = locator
        self.channel = channel
    }

    public func stop() {
        unavailable = true
        pause = nil
        restoreKeys = false
        saveFailed = false
        latestSendID = nil
        sending = nil
        reading = nil
        offer = nil
        text = ""
        lastSubmission = nil
        items = []
        review = UUID()
    }

    @discardableResult
    public func revalidate() -> Bool {
        guard !unavailable, !Task.isCancelled, channel.current(),
              offer.map({ channel.now() < $0.expires_at }) ?? true else { stop(); return false }
        if draftCurrent?() == false { text = "" }
        if lastSubmission?.current?() == false { lastSubmission = nil }
        return true
    }

    /// A code for another session cannot receive a request, even if it points
    /// to the same Mac. An inserted draft still needs the ordinary send gesture.
    func insert(_ text: String, matching match: SharedChapterInput, current: @escaping @MainActor () -> Bool) -> Bool {
        guard (try? SharedChapterInput(locator)) == match, revalidate(), current(),
              !busy, !timings.isEmpty, draft.isEmpty, SessionInputText.valid(text) else { return false }
        draft = text
        draftCurrent = current
        return true
    }

    // No answer can be temporary. A malformed or mismatched answer ends access.
    private func read() async throws -> Offer? {
        guard let raw = try? await channel.read() else { return nil }
        let required: Set<String> = ["locator", "idle", "actions", "expires_at", "prompt_revision"]
        guard revalidate(), raw.count <= 4096, PortableViewJSON.accepts(raw, unsignedIntegersOnly: true),
              let fields = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              Set(fields.keys) == required || Set(fields.keys) == required.union(["steer_turn"]),
              let target = fields["locator"] as? [String: Any],
              try PairedInputLocator(JSONSerialization.data(withJSONObject: target)) == locator
        else { throw PairedInputError.unavailable }
        let result = try JSONDecoder().decode(Offer.self, from: raw)
        let now = channel.now()
        guard result.expires_at > now, result.expires_at - now <= 300,
              offer.map({ $0.expires_at == result.expires_at }) ?? true,
              result.prompt_revision < 1 << 53, !result.actions.isEmpty,
              Set(result.actions).count == result.actions.count,
              fields["steer_turn"] == nil || (!result.idle && result.actions.contains(.steer)
                && result.steer_turn.map { PairedInputLocator.valid($0) } == true)
        else { throw PairedInputError.unavailable }
        return result
    }

    private func replace(_ fresh: Offer) {
        if let offer, fresh != offer { changed = true; review = UUID() }
        offer = fresh
        pause = nil
    }

    func disconnect() {
        guard !waitingForRow else { return }
        pause = .row
        review = UUID()
        needsReview = false
    }

    private func missingOffer() {
        guard revalidate(), !waitingForRow else { return }
        // Without an initial offer we have no expiry to enforce.
        guard offer != nil else { stop(); return }
        pause = .offer
        review = UUID()
        needsReview = false
    }

    // A new view revision invalidates even an identical offer. Keep the draft
    // and receipt IDs, but only a fresh grant read can restore the controls.
    func requireReview(turnChanged: Bool) {
        if waitingForRow { pause = .offer }
        review = UUID()
        if turnChanged { changed = true }
        needsReview = true
        refreshIfNeeded()
    }

    private func refreshIfNeeded() {
        guard needsReview, !unavailable, !busy, reading == nil else { return }
        Task { [weak self] in
            guard let self, self.needsReview else { return }
            await self.refresh()
        }
    }

    public func refresh() async {
        // A passive refresh never disables the person's controls. An explicit
        // action supersedes it and checks its own prompt or receipt.
        guard !busy, reading == nil, revalidate(), !waitingForRow else { return }
        let token = UUID()
        let version = review
        reading = token
        defer {
            if reading == token { reading = nil }
            refreshIfNeeded()
        }
        do {
            let fresh = try await read()
            guard reading == token, version == review else { return }
            guard let fresh else { missingOffer(); return }
            needsReview = false
            if offer == nil {
                let keys = try channel.load()
                guard keys.count <= 2, Set(keys.map(\.id)).count == keys.count,
                      keys.allSatisfy({ PairedInputLocator.valid($0.id) }) else { stop(); return }
                items = keys.map { Item(id: $0.id, timing: $0.timing, phase: .unknown) }
            }
            replace(fresh)
            if restoreKeys { try? remember() }
            for item in items where item.unsettled {
                guard reading == token, revalidate(), !paused else { return }
                await receive(item, refresh: token) { try await channel.check(item.id, false) }
            }
        } catch { if reading == token { stop() } }
    }

    // spec[impl session.live.outcome] spec[impl session.live.steer]
    public func canEdit(_ item: Item) -> Bool {
        !unavailable && !paused && !needsReview && !busy && draft.isEmpty
            && lastSubmission?.id == item.id && lastSubmission?.current?() != false && items.contains(item)
            && (item.phase == .refused || (item.phase == .expired && item.timing != .steer))
    }

    public func editMessage(_ item: Item) -> Bool {
        guard revalidate(), canEdit(item), let lastSubmission else { return false }
        draft = lastSubmission.text
        draftCurrent = lastSubmission.current
        return true
    }

    public func intent(for timing: Timing) -> Intent? {
        guard !busy, draftCurrent?() != false, timings.contains(timing), SessionInputText.valid(draft) else { return nil }
        return Intent(review: review, edit: edit, timing: timing)
    }

    public func submit(_ intent: Intent, onReply: (Phase) -> Void = { _ in }) async {
        guard !busy, revalidate(), let offered = offer, intent.review == review, intent.edit == edit,
              timings.contains(intent.timing), SessionInputText.valid(draft) else { return }
        reading = nil
        busy = true
        defer { busy = false; refreshIfNeeded() }
        do {
            let fresh = try await read()
            guard intent.review == review else { return }
            guard let fresh else { missingOffer(); return }
            replace(fresh)
            guard fresh == offered, intent.edit == edit, revalidate(), intent.review == review else { return }
            let id = channel.nextID()
            guard PairedInputLocator.valid(id), !items.contains(where: { $0.id == id }) else { stop(); return }
            let data = try JSONEncoder().encode(Submission(request_id: id, timing: intent.timing,
                prompt_revision: offered.prompt_revision, text: draft,
                steer_turn: intent.timing == .steer ? offered.steer_turn : nil))
            let item = Item(id: id, timing: intent.timing, phase: .unknown)
            let previous = items
            latestSendID = nil
            sending = id
            defer { sending = nil }
            items = items.filter(\.unsettled) + [item]
            do { try remember() }
            catch {
                guard revalidate() else { return }
                items = previous
                review = UUID()
                saveFailed = true
                return
            }
            saveFailed = false
            // Both the receipt write and the device credential read can
            // outlast a turn. Commit only at the transport boundary.
            var started = false
            await receive(item) {
                try await channel.send(data) {
                    guard !started, revalidate(), intent.review == review, intent.edit == edit else {
                        throw PairedInputError.unavailable
                    }
                    started = true
                    latestSendID = id
                    let submission = (id, draft, draftCurrent)
                    draft = ""
                    lastSubmission = submission
                    changed = false
                }
            }
            // Only a committed direct send has an initial outcome. Rechecking
            // a receipt or trying an obsolete button never counts another reply.
            if started, intent.timing == .reply {
                onReply(items.first { $0.id == id }?.phase ?? .unknown)
            }
            if !started, revalidate() {
                items = previous
                review = UUID()
                // A disconnect can interrupt both the send and the rollback.
                // Retry only the previous IDs after access returns.
                do { try remember() }
                catch {
                    guard revalidate() else { return }
                    restoreKeys = true
                    saveFailed = true
                }
            }
        } catch { stop() }
    }

    public func check(_ item: Item, cancel: Bool = false) async {
        guard !busy, revalidate(), !paused, items.contains(item), item.unsettled,
              !cancel || item.phase == .queued else { return }
        reading = nil
        busy = true
        defer { busy = false; refreshIfNeeded() }
        await receive(item) { try await channel.check(item.id, cancel) }
    }

    private func remember() throws {
        try channel.save(items.filter(\.unsettled).map { Key(id: $0.id, timing: $0.timing) })
        restoreKeys = false
    }

    private func receive(_ item: Item, refresh: UUID? = nil, operation: () async throws -> Data) async {
        let raw = try? await operation()
        guard reading == refresh, revalidate(), !paused, let index = items.firstIndex(of: item) else { return }
        guard let raw, raw.count <= 512, PortableViewJSON.accepts(raw),
              let fields = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              Set(fields.keys) == ["request_id", "phase"],
              let receipt = try? JSONDecoder().decode(Receipt.self, from: raw), receipt.request_id == item.id,
              !(item.timing == .steer && receipt.phase == .queued) else {
            // An unverified response cannot change the last receipt. A new
            // send starts unknown and a known queue keeps its Cancel action.
            return
        }
        items[index].phase = receipt.phase
        if !items[index].unsettled {
            if lastSubmission?.id == item.id, receipt.phase == .submitted || receipt.phase == .cancelled {
                lastSubmission = nil
            }
            try? remember()
        }
    }
}
