// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore
import VaporTabLink

extension SessionMissionModel {
    /// The local editor owns every command, including uncertain receipts.
    /// An invitation never takes over an existing draft or an unresolved send.
    struct Choice: Equatable {
        let edit: UUID
        let row: SessionMission.Row?
        var action: NearbySessionMission.Action { row == nil ? .keep : .prompt }
    }

    var phoneChoice: Choice? {
        guard !busy, draft.isEmpty, pending == nil, problem == nil else { return nil }
        if canKeep, mission == nil, keepID == nil { return Choice(edit: edit, row: nil) }
        guard acceptsPrompt, let offer, mission == offer.id else { return nil }
        return Choice(edit: edit, row: offer)
    }

    /// A dropped host acknowledgement permits one read. Never repeat a write.
    // spec[impl mission.keep.no-copy] spec[impl mission.domain.prompt-into]
    func accept(_ proposal: NearbySessionMission.Proposal, for choice: Choice,
                while current: @escaping Current) async -> NearbySessionMission.State {
        guard current(), !Task.isCancelled, phoneChoice == choice, proposal.offer.action == choice.action
        else { return .changed }
        if let row = choice.row {
            guard let text = proposal.text, SessionMission.valid(text) else { return .changed }
            change(text)
            // submit reads the entire kept list and checks this row's revision,
            // subject and readiness before invoking the local person command.
            await submit(row, edit: edit, while: current)
            guard let pending, pending.row == row, SessionIdentity.same(pending.text, text) else {
                if SessionIdentity.same(draft, text) { change("") }
                return .changed
            }
            guard current(), !Task.isCancelled else { return .unconfirmed }
            if receipt?.id != pending.id { await check(while: current) }
            guard current(), let receipt, receipt.id == pending.id else { return .unconfirmed }
            switch receipt.progress {
            case .queued: return .queued
            case .waiting: return .waiting
            case .started: return .started
            case .stopped: return .stopped
            }
        }
        await read(while: current)
        guard current(), phoneChoice == choice else { return .changed }
        await keep(while: current)
        guard current(), !Task.isCancelled else { return .unconfirmed }
        if mission == nil { await read(while: current) }
        guard current(), let mission, let offer, offer.id == mission,
              offer.subject == source.target.subject else { return .unconfirmed }
        return .kept
    }
}

@MainActor protocol SessionMissionConnection: AnyObject {
    var code: String? { get }
    var connected: Bool { get }
    var onClose: (() -> Void)? { get set }
    func close()
}

extension NearbyScheduleHost: SessionMissionConnection {}

/// A connection may request one proposal. Only the person at this Mac can
/// allow it. Leaving the session cancels any unanswered approval.
@MainActor @Observable final class SessionMissionPhone {
    struct Access {
        let task: TaskRecord
        let current: @MainActor () -> Bool
        let owner: @MainActor () async throws -> String?
    }

    typealias Open = @MainActor (Data, @escaping NearbyScheduleHost.Review) throws -> any SessionMissionConnection
    typealias Proposal = NearbySessionMission.Proposal

    private let access: Access
    private let editor: SessionMissionModel
    private let choice: SessionMissionModel.Choice
    private var peer: (any SessionMissionConnection)?
    private var offered: NearbySessionMission.Offer?
    private var approval: CheckedContinuation<Bool, Never>?
    private var closed = false
    private var started = false
    private(set) var code: String?
    private(set) var match = ""
    private(set) var request: Proposal?
    private(set) var saving = false
    private(set) var outcome: NearbySessionMission.State?
    var ended: Bool { closed || outcome != nil }

    init?(editor: SessionMissionModel, access: Access) {
        guard let choice = editor.phoneChoice, access.current(),
              SessionMissionTarget.selected(access.task, host: editor.source.target.subject.hostID,
                                            current: [access.task]) == editor.source.target else { return nil }
        self.access = access
        self.editor = editor
        self.choice = choice
    }

    var sameVisit: Bool { access.current() }
    private var current: Bool { !closed && !Task.isCancelled && sameVisit }

    private func binding() async throws -> Data {
        guard current, let owner = try await access.owner(), current else { throw CancellationError() }
        return try NearbySessionMission.binding(access.task, owner: owner)
    }

    func start(open: Open = { try NearbyScheduleHost(binding: $0, purpose: .sessionMission, review: $1) }) async {
        guard !started else { return }
        started = true
        guard current, editor.phoneChoice == choice else { stop(); return }
        editor.attach(self)
        do {
            let identity = try await binding()
            guard editor.phoneChoice == choice else { throw CancellationError() }
            let peer = try open(identity) { [weak self] step, data, match in
                guard let self else { throw CancellationError() }
                return try await self.receive(step, data, match, identity)
            }
            self.peer = peer
            peer.onClose = { [weak self] in self?.stop() }
            code = peer.code
        } catch { stop() }
    }

    private func receive(_ step: ScheduleStep, _ input: Data, _ match: String, _ identity: Data) async throws -> Data {
        guard current, !ended, peer?.connected == true, !saving, request == nil else { throw CancellationError() }
        switch step {
        case .preview:
            guard offered == nil, !match.isEmpty, editor.phoneChoice == choice else { throw CancellationError() }
            let offer = try NearbySessionMission.Offer(first: input, action: choice.action)
            offered = offer
            self.match = match
            code = nil
            return try MissionWire.encode(offer)
        case .confirm:
            guard let offered, self.match == match else { throw CancellationError() }
            self.offered = nil
            let proposed = try offered.proposal(input)
            guard editor.phoneChoice == choice else {
                outcome = .changed
                return try proposed.reply(.changed)
            }
            let allow = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    approval = continuation
                    request = proposed
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.stop() }
            }
            guard current, peer?.connected == true else { throw CancellationError() }
            var result = NearbySessionMission.State.declined
            if allow {
                saving = true
                defer { saving = false }
                guard try await binding() == identity, current, peer?.connected == true else { throw CancellationError() }
                result = await editor.accept(proposed, for: choice) { [weak self] in
                    self?.current == true && self?.peer?.connected == true
                }
            }
            outcome = result
            guard current, peer?.connected == true else { throw CancellationError() }
            return try proposed.reply(result)
        }
    }

    func answer(_ allow: Bool, for request: Proposal) {
        guard self.request?.offer == request.offer,
              SessionIdentity.same(self.request?.text, request.text), let approval else { return }
        self.request = nil
        self.approval = nil
        approval.resume(returning: allow && current && peer?.connected == true)
    }

    func stop() {
        closed = true
        code = nil
        match = ""
        request = nil
        approval?.resume(returning: false)
        approval = nil
        peer?.onClose = nil
        peer?.close()
        peer = nil
    }
}
