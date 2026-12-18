// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

/// A session's ordinary reply editor remains separate from the new-session prompt.
@MainActor @Observable
final class SessionMissionModel {
    struct Receipt {
        let id: String
        let progress: SessionMission.Progress
    }

    enum Problem { case read, changed, keep, send, check }
    let source: SessionMission
    private(set) var mission: String?
    private(set) var keepID: String?
    private(set) var offer: SessionMission.Row?
    private(set) var canKeep = false
    private(set) var problem: Problem?
    private(set) var receipt: Receipt?
    private(set) var pending: SessionMission.Request?
    private(set) var busy = false
    private var visit = UUID()
    @ObservationIgnored private weak var phoneReview: SessionMissionPhone?
    private(set) var draft = ""
    private(set) var edit = UUID()

    init(target: SessionMissionTarget, run: @escaping SessionMission.Run = CloudHostLinker.runSessionMission) {
        source = SessionMission(target: target, run: run)
    }

    func change(_ text: String) {
        guard !busy, pending == nil, !SessionIdentity.same(draft, text) else { return }
        draft = text
        edit = UUID()
    }

    var acceptsPrompt: Bool {
        guard let offer else { return false }
        return offer.canPrompt && offer.status == "active" && offer.subject == source.target.subject
    }

    var unconfirmed: Bool { pending != nil && pending?.id != receipt?.id }

    func attach(_ phone: SessionMissionPhone) {
        phoneReview?.stop()
        phoneReview = phone
    }

    func leave() {
        phoneReview?.stop()
        phoneReview = nil
        visit = UUID()
        offer = nil
        problem = nil
        edit = UUID()
        canKeep = false
        busy = false
    }

    typealias Current = @MainActor () -> Bool

    private func perform(while visible: @escaping Current, _ body: (_ current: Current) async -> Void) async {
        guard visible(), !busy, !Task.isCancelled else { return }
        let epoch = visit
        busy = true
        problem = nil
        await body { self.visit == epoch && visible() && !Task.isCancelled }
        if visit == epoch {
            busy = false
            if !visible() || Task.isCancelled { leave() }
        }
    }

    private func refresh(while current: Current) async {
        offer = nil
        canKeep = false
        do {
            let row = try await source.read(mission, while: current)
            guard current() else { return }
            if let row {
                mission = row.id
                offer = row
            } else {
                canKeep = true
            }
        } catch {
            if current() { problem = error is SessionMission.Failure ? .changed : .read }
        }
    }

    func read(while visible: @escaping Current) async {
        await perform(while: visible) { current in await refresh(while: current) }
    }

    // spec[impl mission.keep.no-copy]
    func keep(while visible: @escaping Current) async {
        await perform(while: visible) { current in
            guard canKeep, mission == nil else { return }
            let id = keepID ?? UUID().uuidString.lowercased()
            keepID = id
            canKeep = false
            do {
                let actor = try await source.keep(id)
                guard current() else { return }
                mission = actor
                await refresh(while: current)
            } catch {
                if current() { problem = .keep }
            }
        }
    }

    // A tap authorizes only the displayed version and the unchanged text.
    // After a lost reply the host can reconcile that same ID before admitting work.
    // spec[impl mission.domain.prompt-into]
    func submit(_ displayed: SessionMission.Row, edit: UUID, while visible: @escaping Current) async {
        guard pending == nil || (unconfirmed && problem == .check) else { return }
        await perform(while: visible) { current in
            guard offer == displayed, acceptsPrompt, self.edit == edit, SessionMission.valid(draft) else { return }
            await refresh(while: current)
            guard current(), problem == nil else { return }
            guard acceptsPrompt, offer == displayed, self.edit == edit else { problem = .changed; return }
            let request = SessionMission.Request(id: pending?.id ?? UUID().uuidString.lowercased(),
                                                 row: displayed, text: draft)
            self.edit = UUID()
            pending = request
            do {
                try await source.submit(request)
                guard current() else { return }
                receipt = Receipt(id: request.id, progress: .queued)
            } catch {
                if current() { problem = .send }
            }
        }
    }

    func check(while visible: @escaping Current) async {
        await perform(while: visible) { current in
            guard let request = pending, mission == request.row.id else { return }
            do {
                let result = try await source.check(request.row.id, id: request.id)
                guard current() else { return }
                receipt = Receipt(id: request.id, progress: result)
                if result == .started || result == .stopped {
                    pending = nil
                    if result == .started { changeAfterLaunch() }
                }
            } catch {
                if current() { problem = .check }
            }
        }
    }

    private func changeAfterLaunch() {
        draft = ""
        edit = UUID()
    }
}

@MainActor @Observable
final class SessionMissions {
    struct Mount: Hashable {
        let target: SessionMissionTarget
        let window: UInt64
        let support: UInt64
    }

    struct Panel: Identifiable {
        let id = UUID()
        let mount: Mount
        let editor: SessionMissionModel
    }

    private(set) var panel: Panel?
    @ObservationIgnored private var saved: [SessionMissionTarget: SessionMissionModel] = [:]
    private let run: SessionMission.Run

    init(run: @escaping SessionMission.Run = CloudHostLinker.runSessionMission) { self.run = run }

    func hasMission(_ target: SessionMissionTarget) -> Bool { saved[target]?.mission != nil }

    func open(_ mount: Mount) {
        close()
        let editor = saved.removeValue(forKey: mount.target) ?? SessionMissionModel(target: mount.target, run: run)
        panel = Panel(mount: mount, editor: editor)
    }

    func close() {
        guard let panel else { return }
        let editor = panel.editor
        editor.leave()
        if editor.mission != nil || editor.keepID != nil || !editor.draft.isEmpty {
            saved[panel.mount.target] = editor
        }
        self.panel = nil
    }
}
