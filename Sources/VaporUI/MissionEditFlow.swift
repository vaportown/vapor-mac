// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import Foundation
import VaporMacCore

/// A draft belongs to the Mission. A proposal belongs to a particular visit
/// to that Mission on one connection. Never persist the authorization to save.
struct MissionEditFlow {
    struct Offer {
        let review: MissionEdit.Review
        let generation: UInt64
        let navigation: Int
        let expires: ContinuousClock.Instant

        func deadline(now: UInt64) -> ContinuousClock.Instant {
            guard let due = review.schedule.next else { return expires }
            let remaining = due > now ? min(due - now, 600) : 0
            return min(expires, ContinuousClock.now + .seconds(Int64(remaining)))
        }
    }

    enum Phase {
        case idle, previewing, review(Offer), applying, check
    }

    let id = UUID()
    var phase: Phase = .idle
    var message: String?
    var receipt: UInt64?
    var confirmedCost: Int64?
    var checkedFrom: UInt64?

    /// Reconnect may restore a read and its usage notice. It must never
    /// restore the proposal, confirmation, signing capability or request.
    struct PendingRead {
        let project, directory: Data
        let original: UInt64
        let receipt: UInt64?
        let cost: Int64?
        let message: String?

        init?(_ flow: MissionEditFlow, mission: VaporMission?) {
            guard flow.needsCheck, let mission else { return nil }
            project = Data(mission.brief.project.utf8)
            directory = Data(mission.brief.cwd.utf8)
            original = flow.checkedFrom ?? mission.revision
            receipt = flow.receipt
            cost = flow.confirmedCost
            message = flow.message
        }

        func matches(_ mission: VaporMission) -> Bool {
            project.elementsEqual(mission.brief.project.utf8) && directory.elementsEqual(mission.brief.cwd.utf8)
        }

        var restored: MissionEditFlow {
            MissionEditFlow(phase: .check, message: message, receipt: receipt, confirmedCost: cost, checkedFrom: original)
        }
    }

    var needsCheck: Bool {
        if case .check = phase { return true }
        return false
    }

    mutating func interrupt() {
        switch phase {
        case .previewing:
            phase = .idle
            message = "The preview was interrupted. The helper may still use fuel."
        case .applying:
            phase = .check
            message = "Couldn’t confirm the save. Check the Mission before editing again."
            if let confirmedCost { message = (message ?? "") + " " + Self.fuel(confirmedCost) }
        case .review(let offer):
            phase = .idle
            message = "The preview closed. Your draft is still here. " + Self.fuel(offer.review.cost)
        case .idle, .check:
            break
        }
    }

    static func fuel(_ amount: Int64) -> String {
        "Helper used \(MissionFuel.format(amount)) fuel."
    }
}

// spec[impl mission.edit.chat] spec[impl mission.edit.proposal]
@MainActor
extension MissionWorkspaceModel {
    static var editTime: UInt64 { UInt64(max(0, Date().timeIntervalSince1970)) }

    private func holds(_ record: VaporMission, _ source: MissionConversation, navigation: Int) -> Bool {
        guard !Task.isCancelled, navigationRevision == navigation, screen == .detail, answerReview == nil,
              pending == nil, !chatUnconfirmed, !confirmingEnd, !showingGrant, !showingSignal,
              source.available(), SessionIdentity.same(source.host, host),
              let current, SessionIdentity.same(current.host, host), SessionIdentity.same(current.host, record.host),
              SessionIdentity.same(current.id, record.id), current.revision == record.revision,
              current.status == record.status, SessionIdentity.same(current.fundingPool, record.fundingPool),
              let old = try? MissionWire.encode(record.brief), let live = try? MissionWire.encode(current.brief)
        else { return false }
        return old == live
    }

    func canPreviewEdit(_ record: VaporMission, source: MissionConversation) -> Bool {
        guard case .idle = chatEdit.phase, !busy, MissionEdit.validPrompt(chatDraft),
              holds(record, source, navigation: navigationRevision), let current else { return false }
        return MissionEdit.Schedule(current, now: Self.editTime) != nil
    }

    func previewEdit(_ record: VaporMission, source: MissionConversation) {
        guard canPreviewEdit(record, source: source),
              let request = MissionEdit.Request(mission: record, prompt: chatDraft, now: Self.editTime) else { return }
        let position = navigationRevision, draft = chatDraft, expires = ContinuousClock.now + .seconds(600)
        chatEdit = MissionEditFlow(phase: .previewing)
        let attempt = chatEdit.id
        work {
            defer { if self.chatEdit.id == attempt, case .previewing = self.chatEdit.phase { self.chatEdit.interrupt() } }
            guard self.chatEdit.id == attempt, self.holds(record, source, navigation: position), SessionIdentity.same(self.chatDraft, draft),
                  case .previewing = self.chatEdit.phase else { return }
            let data = try? await source.edit(request)
            guard !Task.isCancelled, self.chatEdit.id == attempt, case .previewing = self.chatEdit.phase else { return }
            guard self.holds(record, source, navigation: position), SessionIdentity.same(self.chatDraft, draft),
                  let data, let current = self.current,
                  let result = try? request.read(data, mission: current, now: Self.editTime)
            else {
                self.chatEdit = MissionEditFlow(message: "No verified preview. The helper may have used fuel. Your draft is unchanged.")
                return
            }
            switch result {
            case .proposal(let review):
                let offer = MissionEditFlow.Offer(review: review, generation: source.generation, navigation: position,
                                                  expires: expires)
                self.chatEdit = MissionEditFlow(phase: .review(offer))
            case .refused(let reason, let cost):
                self.refusedEdit(reason, cost: cost, saving: false)
            case .applied:
                self.chatEdit.interrupt()
            }
        }
    }

    private func acceptedEdit(_ offer: MissionEditFlow.Offer, record: VaporMission,
                              source: MissionConversation) -> MissionEdit.Request? {
        guard case .review(let active) = chatEdit.phase, active.review.request.requestId == offer.review.request.requestId,
              active.generation == source.generation, ContinuousClock.now < active.expires,
              holds(record, source, navigation: active.navigation), let current else { return nil }
        return active.review.acceptance(current, draft: chatDraft, now: Self.editTime)
    }

    func canSaveEdit(_ offer: MissionEditFlow.Offer, record: VaporMission, source: MissionConversation) -> Bool {
        !busy && acceptedEdit(offer, record: record, source: source) != nil
    }

    func discardEdit(_ offer: MissionEditFlow.Offer) {
        guard !busy, case .review(let active) = chatEdit.phase,
              active.review.request.requestId == offer.review.request.requestId else { return }
        chatEdit = MissionEditFlow(message: "Preview discarded. " + MissionEditFlow.fuel(active.review.cost))
    }

    func expireEdit(_ offer: MissionEditFlow.Offer) {
        guard case .review(let active) = chatEdit.phase,
              active.review.request.requestId == offer.review.request.requestId else { return }
        refusedEdit(.stale, cost: active.review.cost, saving: false)
    }

    func saveEdit(_ offer: MissionEditFlow.Offer, record: VaporMission, source: MissionConversation) {
        guard canSaveEdit(offer, record: record, source: source) else { return }
        let original = chatEdit.id, draft = chatDraft
        work {
            guard self.chatEdit.id == original else { return }
            guard let request = self.acceptedEdit(offer, record: record, source: source) else {
                self.chatEdit.interrupt()
                return
            }
            self.chatEdit = MissionEditFlow(phase: .applying, confirmedCost: offer.review.cost)
            let attempt = self.chatEdit.id
            let data = try? await source.edit(request)
            guard !Task.isCancelled, self.chatEdit.id == attempt, case .applying = self.chatEdit.phase else { return }
            guard self.holds(record, source, navigation: offer.navigation),
                  SessionIdentity.same(self.chatDraft, draft), let data,
                  let result = try? request.read(data, mission: record, now: Self.editTime)
            else { self.chatEdit.interrupt(); return }
            switch result {
            case let .applied(revision, cost):
                self.chatDraft = ""
                self.chatEdit = MissionEditFlow(phase: .check,
                    message: "Saved. \(MissionEditFlow.fuel(cost)) Check the Mission for its latest settings.",
                    receipt: revision, confirmedCost: cost)
                await self.readEditResult(record, source: source, confirmed: true)
            case .refused(let reason, let cost):
                self.refusedEdit(reason, cost: cost == 0 ? offer.review.cost : cost, saving: true)
            case .proposal:
                self.chatEdit.interrupt()
            }
        }
    }

    private func refusedEdit(_ reason: MissionEdit.Failure, cost: Int64, saving: Bool) {
        let usage = cost > 0 ? " " + MissionEditFlow.fuel(cost) : ""
        switch reason {
        case .stale:
            chatEdit = MissionEditFlow(phase: .check, message: "This preview expired or the Mission changed. Check the Mission." + usage,
                                       confirmedCost: cost > 0 ? cost : nil)
        case .unavailable:
            chatEdit = MissionEditFlow(message: "Editing is unavailable. Check the host, project and fuel." + usage)
        case .unsure where saving:
            chatEdit.interrupt()
        case .unsure:
            chatEdit = MissionEditFlow(message: "No verified changes." + (usage.isEmpty ? " Helper usage is unknown." : usage))
        }
    }

    func checkEdit(_ record: VaporMission, source: MissionConversation) {
        guard !busy, chatEdit.needsCheck, holds(record, source, navigation: navigationRevision) else { return }
        work { await self.readEditResult(record, source: source, confirmed: false) }
    }

    private func readEditResult(_ record: VaporMission, source: MissionConversation, confirmed: Bool) async {
        let expected = chatEdit.receipt, attempt = chatEdit.id, position = navigationRevision
        let fresh = try? await loadEditedMission(record, confirmed: confirmed, source: source)
        guard !Task.isCancelled, navigationRevision == position, screen == .detail, chatEdit.id == attempt,
              chatEdit.needsCheck, SessionIdentity.same(current?.host, record.host),
              SessionIdentity.same(current?.id, record.id) else { return }
        let usage = chatEdit.confirmedCost.map { " " + MissionEditFlow.fuel($0) } ?? ""
        guard let fresh else {
            chatEdit.message = "Couldn’t read the latest settings. Reconnect and check again." + usage
            return
        }
        let message: String
        if let expected, expected == fresh.revision, let cost = chatEdit.confirmedCost {
            message = "Saved. " + MissionEditFlow.fuel(cost)
        } else if fresh.revision > (chatEdit.checkedFrom ?? record.revision) {
            message = "The Mission changed. Review its latest settings." + usage
        } else {
            message = "The current settings are unchanged. Review your draft before requesting another preview." + usage
        }
        chatEdit = MissionEditFlow(message: message)
    }
}
#endif
