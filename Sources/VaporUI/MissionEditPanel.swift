// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

#if os(macOS)

/// The same prompt can start a conversation or request a reviewed edit.
/// No keyboard default should turn a request for help into a save.
struct MissionEditPanel: View {
    let mission: VaporMission
    let source: MissionConversation
    @Bindable var model: MissionWorkspaceModel
    let back: () -> Void
    @FocusState private var focused: Bool
    @FocusState private var reading: Bool
    @State private var sideBySide = false
    @State private(set) var desk: MissionScheduleDesk? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let desk {
                nearby(desk)
            } else {
                local
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
        .onDisappear { desk?.close() }
    }

    @ViewBuilder private var local: some View {
        switch model.chatEdit.phase {
        case .idle:
            editor
        case .previewing:
            heading("Preparing preview…")
            note("Waiting up to 60 seconds for Opus. Your Mission hasn’t changed.")
        case .review(let offer):
            review(offer).id(offer.review.request.requestId)
        case .applying:
            heading("Saving changes…")
            note("Waiting for the host to confirm the new settings.")
        case .check:
            HStack {
                heading(model.chatEdit.receipt == nil ? "Review needed" : "Changes saved")
                Spacer(minLength: 0)
                Button(model.busy ? "Checking…" : "Check Mission") {
                    model.checkEdit(mission, source: source)
                }
                .disabled(model.busy || !source.available())
                .accessibilityIdentifier("vapor.mission.edit.check")
            }
            if let message = model.chatEdit.message { note(message) }
        }
    }

    @ViewBuilder private var editor: some View {
        HStack {
            heading("Edit Mission")
            Spacer(minLength: 0)
            Button("Back to chat", action: back)
                .accessibilityIdentifier("vapor.mission.edit.chat")
        }
        if let message = model.chatEdit.message { note(message) }
        if source.schedule != nil, NearbyMissionSchedule.eligible(mission, now: MissionWorkspaceModel.editTime) {
            Button("Review iPhone schedule…") {
                focused = false
                desk = MissionScheduleDesk(mission: mission, model: model, source: source)
            }
            .disabled(model.busy || !source.available())
            .accessibilityIdentifier("vapor.mission.schedule.show")
        }
        TextField("Try “Check every two hours”", text: $model.chatDraft, axis: .vertical)
            .font(VaporFont.code(12)).lineLimit(1...3).textFieldStyle(.plain)
            .padding(8).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel("Describe a change")
            .accessibilityIdentifier("vapor.mission.edit.prompt")
            .focused($focused)
            .onKeyPress(.escape) { focused = false; return .handled }
            .disabled(model.busy)
        if !model.chatDraft.isEmpty && !MissionEdit.validPrompt(model.chatDraft) {
            note("Use up to 4,096 bytes. Remove hidden direction marks and control characters.")
        } else if MissionEdit.Schedule(mission, now: MissionWorkspaceModel.editTime) == nil {
            note("Editing is unavailable for the current schedule or state.")
        }
        note(MissionEditLabels.disclosure(mission) + (mission.fundingPool == nil ? " Review changes before saving." : ""))
        HStack {
            Text("Up to 3 fuel · 60 sec").font(VaporFont.regular(12))
            Spacer(minLength: 0)
            Button("Preview changes") {
                focused = false
                model.previewEdit(mission, source: source)
            }
            .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
            .disabled(!model.canPreviewEdit(mission, source: source))
            .accessibilityIdentifier("vapor.mission.edit.preview")
        }
    }

    private func nearby(_ desk: MissionScheduleDesk) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                heading(desk.match.isEmpty ? "iPhone schedule" : "Match \(desk.match)")
                Spacer(minLength: 0)
                Button(desk.step == .finished ? "Done" : "Stop review") {
                    desk.close()
                    self.desk = nil
                }
                .accessibilityIdentifier("vapor.mission.schedule.stop")
            }
            VaporSmoothScrollView(controller: model.editScroll, wheelTargetsViewport: true) {
                VStack(alignment: .leading, spacing: 6) {
                    switch desk.step {
                    case .starting:
                        note("Checking this Mission and your sign-in…")
                    case .scan:
                        if let image = desk.code {
                            HStack(alignment: .top, spacing: 10) {
                                Image(decorative: image, scale: 1)
                                    .interpolation(.none).resizable().frame(width: 122, height: 122)
                                    .padding(8).background(.white).accessibilityHidden(true)
                                note("On iPhone, open this Mission and choose Edit schedule. Scan within two minutes on the same Wi-Fi. You’ll approve each step here.")
                            }
                        }
                    case .approvePreview:
                        note("Check that your iPhone shows this code. Stop if it differs.")
                        heading("Request from iPhone")
                        Text(verbatim: desk.prompt).font(VaporFont.reading(13)).fixedSize(horizontal: false, vertical: true)
                        note(MissionEditLabels.disclosure(desk.mission))
                        note("Up to 3 fuel · 60 sec. Only a single interval change can be shared.")
                        Button("Preview changes") { desk.approve(.approvePreview) }
                            .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
                            .disabled(!desk.deciding)
                            .accessibilityIdentifier("vapor.mission.schedule.preview")
                    case .preparing:
                        note(desk.notice ?? "Waiting for Opus. No changes saved.")
                    case .reviewing, .approveSave:
                        if let review = desk.offer?.review, let change = NearbyMissionSchedule.interval(review) {
                            heading("Run interval")
                            value("Before", change.before, for: .interval)
                            value("After", change.after, for: .interval, proposed: true)
                            note(MissionEditFlow.fuel(review.cost) + " " + MissionEditLabels.timing(review))
                            if desk.step == .approveSave {
                                Button("Save schedule") { desk.approve(.approveSave) }
                                    .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
                                    .disabled(!desk.deciding)
                                    .accessibilityIdentifier("vapor.mission.schedule.save")
                            } else {
                                note("Waiting for iPhone to request this change.")
                            }
                        }
                    case .saving:
                        note("Saving this interval. If interrupted, check the Mission before trying again.")
                    case .finished:
                        if let message = model.chatEdit.message, model.chatEdit.needsCheck {
                            note(message + " Choose Done to check the Mission.")
                        } else if let notice = desk.notice { note(notice) }
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(desk.step)
            .frame(minHeight: 105, idealHeight: 202, maxHeight: 228)
            .focusable()
            .focusEffectDisabled()
            .focused($reading)
            .onAppear { reading = true }
            .onKeyPress(.downArrow) { move(1) }
            .onKeyPress(.upArrow) { move(-1) }
            .onKeyPress(.pageDown) { move(1, page: true) }
            .onKeyPress(.pageUp) { move(-1, page: true) }
            .onKeyPress(.escape) { desk.close(); self.desk = nil; return .handled }
        }
        .task { await desk.start() }
        .onChange(of: desk.authorized) { _, valid in if !valid { desk.close() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in desk.close() }
    }

    private func review(_ offer: MissionEditFlow.Offer) -> some View {
        let review = offer.review
        let valid = model.canSaveEdit(offer, record: mission, source: source)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                heading(review.changes.count == 1 ? "Review 1 change" : "Review \(review.changes.count) changes")
                Spacer(minLength: 0)
                Button("Edit draft") { model.discardEdit(offer) }
                    .disabled(model.busy)
                    .accessibilityIdentifier("vapor.mission.edit.revise")
            }
            if !valid && !model.busy {
                note("This preview is out of date. Review the Mission and edit your draft.")
            }
            VaporSmoothScrollView(controller: model.editScroll, wheelTargetsViewport: true) {
                VStack(alignment: .leading, spacing: 8) {
                    note(MissionEditFlow.fuel(review.cost) + " " + MissionEditLabels.timing(review))
                    ForEach(review.changes, id: \.field) { change in
                        VStack(alignment: .leading, spacing: 4) {
                            heading(MissionEditLabels.name(change.field))
                            let layout = sideBySide
                                ? AnyLayout(HStackLayout(alignment: .top, spacing: 6))
                                : AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                            layout {
                                value("Before", change.before, for: change.field)
                                value("After", change.after, for: change.field, proposed: true)
                            }
                        }
                    }
                    Button("Save changes") { model.saveEdit(offer, record: mission, source: source) }
                        .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
                        .disabled(!valid)
                        .accessibilityIdentifier("vapor.mission.edit.save")
                }
                .padding(8).padding(.trailing, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 100, idealHeight: 210, maxHeight: 234)
            .onGeometryChange(for: Bool.self) { $0.size.width >= 540 } action: { sideBySide = $0 }
            .focusable()
            .focusEffectDisabled()
            .focused($reading)
            .overlay {
                if reading {
                    RoundedRectangle(cornerRadius: 4).strokeBorder(VaporTheme.accent, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .onAppear { reading = true }
            .onKeyPress(.downArrow) { move(1) }
            .onKeyPress(.upArrow) { move(-1) }
            .onKeyPress(.pageDown) { move(1, page: true) }
            .onKeyPress(.pageUp) { move(-1, page: true) }
            .onKeyPress(.escape) { model.discardEdit(offer); return .handled }
            .task(id: review.request.requestId) {
                let until = offer.deadline(now: MissionWorkspaceModel.editTime)
                do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
                model.expireEdit(offer)
            }
        }
    }

    private func move(_ direction: CGFloat, page: Bool = false) -> KeyPress.Result {
        guard let visible = model.editScroll.visibleBounds else { return .ignored }
        let distance = page ? max(30, visible.height - 22) : 30
        model.editScroll.scrollTo(y: visible.minY + direction * distance, animated: false)
        return .handled
    }

    private func value(_ label: String, _ text: String, for field: MissionEdit.Field, proposed: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: label).font(VaporFont.bold(11)).foregroundStyle(proposed ? VaporTheme.accent : VaporTheme.inkMuted)
                .frame(width: 48, alignment: .leading)
            Text(verbatim: MissionEditLabels.value(field, text))
                .font(VaporFont.code(12)).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(6).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
        .accessibilityElement(children: .combine)
    }

    private func heading(_ text: String) -> some View {
        Text(verbatim: text).font(VaporFont.bold(12)).fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

#endif

enum MissionEditLabels {
    static func disclosure(_ mission: VaporMission) -> String {
        mission.fundingPool == nil
            ? "Opus receives your draft, title, instructions, status, schedule and daily fuel limit."
            : "Opus receives your draft, title, instructions, status and schedule. The shared fuel limit stays fixed."
    }

    static func name(_ field: MissionEdit.Field) -> String {
        switch field {
        case .title: "Title"
        case .instructions: "Instructions"
        case .daily: "Daily limit"
        case .interval: "Interval after the first run"
        }
    }

    static func value(_ field: MissionEdit.Field, _ raw: String) -> String {
        switch field {
        case .title, .instructions: return raw
        case .daily: return Int64(raw).map { MissionFuel.format($0) + " fuel" } ?? raw
        case .interval:
            guard let n = UInt64(raw), n > 0 else { return raw }
            if n % 3600 == 0 { return n == 3600 ? "1 hour" : "\(n / 3600) hours" }
            if n % 60 == 0 { return n == 60 ? "1 minute" : "\(n / 60) minutes" }
            return n == 1 ? "1 second" : "\(n) seconds"
        }
    }

    static func timing(_ review: MissionEdit.Review) -> String {
        let paused = review.status == .paused
        let state = paused ? "Stays paused." : "Saving won’t start a run."
        guard let seconds = review.schedule.next else {
            return state + (review.schedule.kind == .manual ? " Runs manually." : " Waits for an event.")
        }
        let time = seconds <= 253_402_300_799
            ? Date(timeIntervalSince1970: Double(seconds)).ISO8601Format()
                .replacingOccurrences(of: "T", with: " ").replacingOccurrences(of: "Z", with: " UTC")
            : "\(seconds) seconds since 1970 UTC"
        return state + (paused ? " Scheduled time stays " : " Next run stays ") + time + "."
    }
}
