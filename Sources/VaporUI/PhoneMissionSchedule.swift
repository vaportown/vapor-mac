// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporTabLink

@MainActor protocol PhoneScheduleChannel: AnyObject {
    var current: Bool { get }
    var onClose: (() -> Void)? { get set }
    func preview(_ data: Data, matching: @MainActor (String) -> Void) async throws -> Data
    func confirm(_ data: Data) async throws -> Data
    func close()
}

extension NearbyScheduleViewer: PhoneScheduleChannel {}

/// A fresh scan, matching signed-in account and one exact Mission visit are
/// required for each request. The signed-in read check survives losing Wi-Fi.
// spec[impl mission.edit.chat] spec[impl mission.edit.proposal]
@MainActor @Observable final class PhoneScheduleLink: MissionEditTransport {
    let host: String
    let available: @MainActor @Sendable () -> Bool
    let intervalOnly = true
    private(set) var generation: UInt64 = 0
    private(set) var match = ""
    private let access: PhoneMissionAccess.Schedule
    private var channel: (any PhoneScheduleChannel)?
    private var scope: Data?
    private var record: VaporMission?
    private var stillSelected: () -> Bool = { false }

    init(host: String, access: PhoneMissionAccess.Schedule, check: @escaping @MainActor @Sendable (String) -> Bool) {
        self.host = host
        self.access = access
        available = { check(host) && access.current() }
    }

    var connected: Bool { available() && channel?.current == true }

    private func binding(_ mission: VaporMission) async throws -> Data {
        guard available(), SessionIdentity.same(host, mission.host), !Task.isCancelled,
              let owner = try await access.owner(), available(), !Task.isCancelled else { throw CancellationError() }
        return try NearbyMissionSchedule.binding(mission, owner: owner, now: MissionWorkspaceModel.editTime)
    }

    func open(_ code: String, mission: VaporMission, model: MissionWorkspaceModel) async throws {
        close()
        let attempt = generation, navigation = model.navigationRevision, draft = model.chatDraft
        let key = try await binding(mission)
        guard attempt == generation, !model.busy, case .idle = model.chatEdit.phase,
              SessionIdentity.same(model.chatDraft, draft), MissionEdit.validPrompt(draft),
              model.holdsEdit(mission, self, navigation: navigation) else { throw CancellationError() }
        let reader = try access.connect(key, code)
        channel = reader
        scope = key
        record = mission
        stillSelected = { [weak self, weak model] in
            guard let self, let model else { return false }
            return model.holdsEdit(mission, self, navigation: navigation) && SessionIdentity.same(model.chatDraft, draft)
        }
        reader.onClose = { [weak self, weak model] in
            guard let self, self.generation == attempt else { return }
            self.close()
            if let model, model.navigationRevision == navigation {
                model.chatEdit.interrupt()
            }
        }
        guard model.canPreviewEdit(mission, source: self) else { close(); throw CancellationError() }
        model.previewEdit(mission, source: self)
    }

    func edit(_ request: MissionEdit.Request) async throws -> Data {
        let attempt = generation
        guard connected, let reader = channel, let record, request.matches(record), let scope,
              try await binding(record) == scope, connected, stillSelected(), attempt == generation else { throw CancellationError() }
        let data = try request.data
        let result: Data
        if request.prompt != nil {
            result = try await reader.preview(data) { [weak self] code in
                guard let self, attempt == self.generation else { return }
                self.match = code
            }
        } else {
            result = try await reader.confirm(data)
        }
        guard attempt == generation, available(), !Task.isCancelled else { throw CancellationError() }
        return result
    }

    func close() {
        generation &+= 1
        channel?.onClose = nil
        channel?.close()
        channel = nil
        scope = nil
        record = nil
        stillSelected = { false }
        match = ""
    }
}

#if os(iOS)
/// The phone can propose only an interval. A nearby Mac must separately
/// approve the helper's cost and the exact interval the phone sends back.
// spec[impl mission.edit.chat] spec[impl mission.edit.metered+2]
struct PhoneMissionSchedule: View {
    let original: VaporMission
    @Bindable var model: MissionWorkspaceModel
    let access: PhoneMissionAccess.Schedule
    @State private var link: PhoneScheduleLink
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @FocusState private var editing: Bool
    @State private var scan: UUID?
    @State private var attempt: UUID?
    @State private var issue: String?

    init(mission: VaporMission, model: MissionWorkspaceModel, access: PhoneMissionAccess.Schedule,
         check: @escaping @MainActor @Sendable (String) -> Bool) {
        original = mission
        self.model = model
        self.access = access
        _link = State(initialValue: PhoneScheduleLink(host: mission.host, access: access, check: check))
    }

    private var target: VaporMission? {
        guard let current = model.current, link.available(),
              SessionIdentity.same(current.id, original.id), SessionIdentity.same(current.host, original.host),
              SessionIdentity.same(current.brief.project, original.brief.project),
              SessionIdentity.same(current.brief.cwd, original.brief.cwd) else { return nil }
        return current
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Edit schedule").font(VaporFont.bold(18))
                Spacer()
                if editing {
                    Button("Done") { editing = false }.frame(minHeight: 44)
                } else {
                    Button("Close") { stop(); dismiss() }.frame(minHeight: 44)
                        .accessibilityIdentifier("vapor.schedule.close")
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let mission = target {
                        Text(verbatim: mission.brief.title).font(VaporFont.bold(15)).lineLimit(3)
                        Text(verbatim: mission.host + " · " + mission.id).font(VaporFont.code(12))
                        if let issue { Text(verbatim: issue).foregroundStyle(VaporTheme.warn) }
                        if let message = model.chatEdit.message {
                            Text(verbatim: message).accessibilityIdentifier("vapor.schedule.result")
                        }
                        switch model.chatEdit.phase {
                        case .idle: draft(mission)
                        case .previewing:
                            if link.match.isEmpty {
                                Text("Connecting to the nearby Mac…")
                            } else {
                                comparison
                                Text("Approve Preview changes on your Mac only if the codes match. No changes have been saved.")
                            }
                        case .review(let offer): review(offer, mission: mission)
                        case .applying:
                            comparison
                            Text("Choose Save schedule on the Mac to confirm this interval. If the reply is lost, check the Mission before trying again.")
                        case .check:
                            Text("Read the latest settings without repeating the request.")
                            Button(model.busy ? "Checking…" : "Check Mission") { model.checkEdit(mission, source: link) }
                                .disabled(model.busy)
                                .frame(minHeight: 44)
                                .accessibilityIdentifier("vapor.schedule.check")
                        }
                    } else {
                        Text("This Mission is no longer available. Close and choose it again.")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .background(VaporTheme.panelBg)
        .foregroundStyle(VaporTheme.ink)
        .font(VaporFont.reading(15))
        .buttonStyle(VaporActionButtonStyle(variant: .secondary))
        .privacySensitive()
        .onChange(of: scene) { _, phase in
            // The first camera permission prompt can temporarily cover the scanner.
            if phase == .background || (phase != .active && scan == nil) { stop() }
        }
        .onChange(of: target == nil) { _, missing in if missing { stop() } }
        .onChange(of: model.busy) { _, busy in
            if !busy, case .idle = model.chatEdit.phase { link.close() }
        }
        .onDisappear { stop() }
    }

    @ViewBuilder private var comparison: some View {
        Text("Match \(link.match)").font(VaporFont.code(19)).accessibilityIdentifier("vapor.schedule.match")
    }

    @ViewBuilder private func draft(_ mission: VaporMission) -> some View {
        if let every = mission.brief.wake.everySecs {
            Text("Current interval · \(MissionEditLabels.value(.interval, String(every)))")
                .accessibilityIdentifier("vapor.schedule.current")
        }
        if !NearbyMissionSchedule.eligible(mission, now: MissionWorkspaceModel.editTime) {
            if mission.status == .ended {
                Text("This Mission ended. Its schedule can’t change.")
            } else if mission.status == .paused {
                Text("This Mission stays paused. Check the wake time on the Mac before editing.")
            } else {
                Text("Editing is unavailable for this wake or run. Check the Mission again later.")
            }
        } else if let scan {
            Text("On your Mac, open this Mission and choose Edit Mission, then Review iPhone schedule. Tap the code to send this draft. Use the same Vapor login and Wi-Fi on both devices.")
            access.scan({ value in scanned(value, at: scan, mission: mission) }, {
                guard self.scan == scan else { return }
                self.scan = nil
                issue = "Scanning requires a supported camera. Check camera access in Settings."
            })
            .frame(height: 236)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            Button("Cancel scan") { self.scan = nil }.frame(minHeight: 44)
        } else if attempt != nil {
            Text("Checking your sign-in and Mission…")
        } else {
            if mission.status == .paused {
                Text("This Mission will stay paused.")
            }
            if mission.balanceMicrofuel < mission.brief.estimateMicrofuel {
                Text("Not enough fuel for the next run. Changing the interval won’t add fuel.")
                    .foregroundStyle(VaporTheme.warn)
            }
            TextField("Check every two hours", text: $model.chatDraft, axis: .vertical)
                .font(VaporFont.reading(16)).lineLimit(2...5).textFieldStyle(.plain)
                .padding(10).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 8))
                .focused($editing).disabled(model.busy)
                .accessibilityLabel("Schedule request").accessibilityIdentifier("vapor.schedule.draft")
            if !model.chatDraft.isEmpty && !MissionEdit.validPrompt(model.chatDraft) {
                Text("Use up to 4,096 bytes without hidden direction marks or control characters.")
            }
            Text("Only the interval can change. The Mac must approve the preview and the save.")
            Text(MissionEditLabels.disclosure(mission))
            Text("Up to 3 fuel · 60 sec").font(VaporFont.bold(15))
            Button("Scan Mac code") {
                guard !model.busy, scene == .active else { return }
                editing = false
                issue = nil
                scan = UUID()
            }
            .buttonStyle(VaporActionButtonStyle(variant: .accent))
            .disabled(model.busy || !MissionEdit.validPrompt(model.chatDraft))
            .frame(minHeight: 44).accessibilityIdentifier("vapor.schedule.scan")
        }
    }

    @ViewBuilder private func review(_ offer: MissionEditFlow.Offer, mission: VaporMission) -> some View {
        if let change = NearbyMissionSchedule.interval(offer.review) {
            comparison
            Text("Run interval").font(VaporFont.bold(16))
            Text("Before · \(MissionEditLabels.value(.interval, change.before))")
                .accessibilityIdentifier("vapor.schedule.before")
            Text("After · \(MissionEditLabels.value(.interval, change.after))").font(VaporFont.bold(17))
                .accessibilityIdentifier("vapor.schedule.after")
            Text(MissionEditLabels.timing(offer.review)).accessibilityIdentifier("vapor.schedule.wake")
            Text(MissionEditFlow.fuel(offer.review.cost)).accessibilityIdentifier("vapor.schedule.usage")
            Button("Ask Mac to save") { model.saveEdit(offer, record: mission, source: link) }
                .buttonStyle(VaporActionButtonStyle(variant: .accent))
                .disabled(scene != .active || !model.canSaveEdit(offer, record: mission, source: link))
                .frame(minHeight: 44).accessibilityIdentifier("vapor.schedule.confirm")
                .task(id: offer.review.request.requestId) {
                    let until = offer.deadline(now: MissionWorkspaceModel.editTime)
                    do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
                    model.expireEdit(offer)
                    link.close()
                }
            Button("Discard preview") { model.discardEdit(offer); link.close() }
                .disabled(model.busy).frame(minHeight: 44).accessibilityIdentifier("vapor.schedule.discard")
        }
    }

    private func scanned(_ code: String, at id: UUID, mission: VaporMission) {
        guard scan == id, scene == .active, !model.busy else { return }
        scan = nil
        attempt = id
        Task { @MainActor in
            guard attempt == id else { return }
            defer { if attempt == id { attempt = nil } }
            do {
                try await link.open(code, mission: mission, model: model)
            } catch {
                guard attempt == id else { return }
                issue = "Couldn’t pair with this Mission. Check your sign-in, Wi-Fi and the latest settings, then scan a fresh schedule code."
            }
        }
    }

    private func stop() {
        scan = nil
        attempt = nil
        link.close()
        switch model.chatEdit.phase {
        case .previewing, .applying, .review: model.stop()
        case .idle, .check: break
        }
    }
}
#endif
