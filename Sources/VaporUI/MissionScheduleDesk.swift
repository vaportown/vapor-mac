// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import SwiftUI
import VaporMacCore
import VaporTabLink

/// The helper and the original opaque handle never leave the local person
/// path. Scanning a code can only ask a person to review a single request.
// spec[impl mission.edit.chat] spec[impl mission.edit.proposal] spec[impl mission.edit.metered+2]
@MainActor @Observable final class MissionScheduleDesk {
    enum Step: Hashable {
        case starting, scan, approvePreview, preparing, reviewing, approveSave, saving, finished
    }

    let mission: VaporMission
    let source: MissionConversation
    let model: MissionWorkspaceModel
    let navigation: Int
    private(set) var step = Step.starting
    private(set) var code: CGImage?
    private(set) var match = ""
    private(set) var prompt = ""
    private(set) var offer: NearbyMissionSchedule.Offer?
    private(set) var notice: String?
    private var binding: Data?
    private var host: NearbyScheduleHost?
    private var approval: CheckedContinuation<Bool, Never>?
    var deciding: Bool { approval != nil }
    private var saving: UUID?

    init(mission: VaporMission, model: MissionWorkspaceModel, source: MissionConversation) {
        self.mission = mission
        self.model = model
        self.source = source
        navigation = model.navigationRevision
    }

    var authorized: Bool {
        !model.busy && model.holdsEdit(mission, source, navigation: navigation)
            && NearbyMissionSchedule.eligible(mission, now: MissionWorkspaceModel.editTime)
    }

    private var canContinue: Bool {
        step != .finished && authorized && host?.connected == true
    }

    typealias Host = @MainActor (Data, @escaping NearbyScheduleHost.Review) throws -> NearbyScheduleHost

    func start(using make: Host = { try NearbyScheduleHost(binding: $0, review: $1) }) async {
        guard step == .starting, host == nil else { return }
        do {
            guard authorized, case .idle = model.chatEdit.phase, let sharing = source.schedule,
                  await source.supportsEdits(), let owner = try await sharing.owner(),
                  authorized, step == .starting else { throw CancellationError() }
            let identity = try NearbyMissionSchedule.binding(mission, owner: owner, now: MissionWorkspaceModel.editTime)
            let server = try make(identity) { [weak self] step, data, label in
                guard let self else { throw CancellationError() }
                return try await self.handle(step, data: data, label: label)
            }
            guard let text = server.code, let image = sharing.code(text) else {
                server.close()
                throw CancellationError()
            }
            binding = identity
            host = server
            code = image
            step = .scan
            server.onClose = { [weak self] in self?.close() }
        } catch {
            close("Couldn’t make a code. Check your sign-in, local host, and Mission, then try again.")
        }
    }

    private func recheck() async throws {
        guard canContinue, let owner = try await source.schedule?.owner(), canContinue,
              try NearbyMissionSchedule.binding(mission, owner: owner, now: MissionWorkspaceModel.editTime) == binding
        else { throw CancellationError() }
    }

    private func ask(_ decision: Step) async throws {
        guard canContinue, approval == nil else { throw CancellationError() }
        step = decision
        let accepted = await withCheckedContinuation { approval = $0 }
        guard accepted, step == decision, !Task.isCancelled else { throw CancellationError() }
        try await recheck()
    }

    func approve(_ decision: Step) {
        guard (decision == .approvePreview || decision == .approveSave), step == decision, canContinue,
              let pending = approval else { return }
        approval = nil
        pending.resume(returning: true)
    }

    private func handle(_ action: ScheduleStep, data: Data, label: String) async throws -> Data {
        guard canContinue, case .idle = model.chatEdit.phase else { throw CancellationError() }
        switch action {
        case .preview:
            guard step == .scan else { throw CancellationError() }
            let request = try NearbyMissionSchedule.preview(data, for: mission, now: MissionWorkspaceModel.editTime)
            code = nil
            match = label
            prompt = request.prompt ?? ""
            try await ask(.approvePreview)
            guard case .idle = model.chatEdit.phase else { throw CancellationError() }
            step = .preparing
            let result = try await source.edit(request)
            try await recheck()
            switch try request.read(result, mission: mission, now: MissionWorkspaceModel.editTime) {
            case .proposal(let review):
                guard NearbyMissionSchedule.interval(review) != nil else {
                    notice = "No single interval change to review. " + MissionEditFlow.fuel(review.cost)
                    return try request.refusal(.unavailable, cost: review.cost)
                }
                let proposal = try NearbyMissionSchedule.Offer(result, request: request, mission: mission,
                                                               now: MissionWorkspaceModel.editTime)
                offer = proposal
                step = .reviewing
                return proposal.reply
            case .refused(let reason, let cost):
                notice = "The host declined the preview. Check the Mission and its fuel. " + MissionEditFlow.fuel(cost)
                return try request.refusal(reason, cost: cost)
            case .applied: throw CancellationError()
            }

        case .confirm:
            guard step == .reviewing, match == label, let offer,
                  offer.confirmation(data, mission: mission, now: MissionWorkspaceModel.editTime) != nil
            else { throw CancellationError() }
            try await ask(.approveSave)
            guard case .idle = model.chatEdit.phase,
                  let request = offer.confirmation(data, mission: mission, now: MissionWorkspaceModel.editTime)
            else { throw CancellationError() }
            guard let interval = NearbyMissionSchedule.interval(offer.review) else { throw CancellationError() }
            let expected = try MissionEditFlow.ExpectedSchedule(interval, mission: mission)
            step = .saving
            let pending = MissionEditFlow(phase: .applying, confirmedCost: offer.review.cost)
            model.chatEdit = pending
            saving = pending.id
            let result = try await source.edit(request)
            guard canContinue, model.chatEdit.id == pending.id, case .applying = model.chatEdit.phase
            else { throw CancellationError() }
            switch try request.read(result, mission: mission, now: MissionWorkspaceModel.editTime) {
            case .applied(let revision, let cost):
                model.chatEdit = MissionEditFlow(phase: .check, message: "Saved. " + MissionEditFlow.fuel(cost),
                                                 receipt: revision, confirmedCost: cost, checkedFrom: mission.revision,
                                                 expectedSchedule: expected)
                return try request.receipt(revision, cost: cost)
            case .refused(let reason, let cost):
                model.chatEdit.interrupt()
                return try request.refusal(reason, cost: cost)
            case .proposal: throw CancellationError()
            }
        }
    }

    func close(_ reason: String? = nil) {
        guard step != .finished else { return }
        if let saving, model.chatEdit.id == saving { model.chatEdit.interrupt() }
        let message = if step == .preparing {
            "Preview interrupted. The helper may have used fuel."
        } else if let cost = offer?.review.cost {
            "Review closed. " + MissionEditFlow.fuel(cost)
        } else { "The code or review closed. No changes saved." }
        notice = reason ?? notice ?? message
        step = .finished
        code = nil
        binding = nil
        match = ""
        prompt = ""
        offer = nil
        host?.onClose = nil
        host?.close()
        host = nil
        let pending = approval
        approval = nil
        pending?.resume(returning: false)
    }
}
#endif
