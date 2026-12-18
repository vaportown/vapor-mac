// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import SwiftUI
import VaporMacCore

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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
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
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
    }

    @ViewBuilder private var editor: some View {
        HStack {
            heading("Edit Mission")
            Spacer(minLength: 0)
            Button("Back to chat", action: back)
                .accessibilityIdentifier("vapor.mission.edit.chat")
        }
        if let message = model.chatEdit.message { note(message) }
        TextField("Describe a change, like “Check every two hours”", text: $model.chatDraft, axis: .vertical)
            .font(VaporFont.code(12)).lineLimit(1...3).textFieldStyle(.plain)
            .padding(8).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityIdentifier("vapor.mission.edit.prompt")
            .focused($focused)
            .onKeyPress(.escape) { focused = false; return .handled }
            .disabled(model.busy)
        if !model.chatDraft.isEmpty && !MissionEdit.validPrompt(model.chatDraft) {
            note("Use up to 4,096 bytes. Remove hidden direction marks and control characters.")
        } else if MissionEdit.Schedule(mission, now: MissionWorkspaceModel.editTime) == nil {
            note("Editing is unavailable for the current schedule or state.")
        }
        note(mission.fundingPool == nil
             ? "Opus receives your draft, title, instructions, status, schedule and daily fuel limit. Review changes before saving."
             : "Opus receives your draft, title, instructions, status and schedule. The shared fuel limit stays fixed.")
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

enum MissionEditLabels {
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
#endif
