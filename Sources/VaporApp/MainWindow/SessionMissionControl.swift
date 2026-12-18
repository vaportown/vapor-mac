// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporUI

/// Replaces the ordinary reply footer only while the person works on the Mission.
struct SessionMissionControl: View {
    let editor: SessionMissionModel
    let current: @MainActor () -> Bool
    let close: @MainActor () -> Void
    var phoneAccess: SessionMissionPhone.Access? = nil
    @State private var phone: SessionMissionPhone?
    @Environment(\.scenePhase) private var phase
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Mission").font(VaporFont.bold(12))
                Spacer(minLength: 0)
                Button("Back to session", action: close)
                    .accessibilityIdentifier("vapor.session.mission.back")
            }
            if let row = editor.offer {
                Text(verbatim: row.title.isEmpty ? "Kept session" : row.title)
                    .font(VaporFont.bold(13)).lineLimit(2)
                if let project = row.project {
                    Text(verbatim: project).lineLimit(1).truncationMode(.middle)
                } else {
                    Text("Vapor chooses a project from your prompt.")
                }
            }
            if let receipt = editor.receipt {
                Text(progress(receipt.progress)).font(VaporFont.reading(12))
                    .accessibilityIdentifier("vapor.session.mission.receipt")
            }
            if let phone {
                SessionMissionPhoneReview(link: phone, close: stopPhone)
            } else {
                actions.disabled(editor.busy || phase != .active)
                if let phoneAccess, editor.phoneChoice != nil {
                    Button("Review with iPhone…") {
                        guard active(), phone == nil else { return }
                        phone = SessionMissionPhone(editor: editor, access: phoneAccess)
                    }
                    .disabled(phase != .active)
                    .accessibilityIdentifier("vapor.session.mission.phone")
                }
            }
            if let problem = editor.problem {
                Text(message(problem)).font(VaporFont.reading(12))
                    .accessibilityIdentifier("vapor.session.mission.problem")
            }
        }
        .font(VaporFont.regular(12))
        .foregroundStyle(VaporTheme.ink)
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .fixedSize(horizontal: false, vertical: true)
        .privacySensitive()
        .task(id: phase) {
            guard phase == .active else { stopPhone(); editor.leave(); return }
            await editor.read(while: active)
        }
        .onDisappear(perform: stopPhone)
    }

    private func stopPhone() {
        phone?.stop()
        phone = nil
    }

    @ViewBuilder private var actions: some View {
        if editor.canKeep {
            Text("Keep this session’s history in a Mission. The session continues without starting new work.")
                .font(VaporFont.reading(12))
            Button(editor.keepID == nil ? "Keep as Mission" : "Retry keeping session") {
                Task { await editor.keep(while: active) }
            }
            .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
            .accessibilityIdentifier("vapor.session.mission.keep")
        } else if editor.mission != nil {
            if editor.acceptsPrompt || !editor.draft.isEmpty {
                TextField("New work in this Mission", text: Binding(
                    get: { editor.draft }, set: { editor.change($0) }), axis: .vertical)
                    .font(VaporFont.code(12))
                    .lineLimit(1...3).textFieldStyle(.plain)
                    .padding(8).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityIdentifier("vapor.session.mission.prompt")
                    .focused($editing)
                    .onKeyPress(.escape) { editing = false; return .handled }
                    .disabled(editor.pending != nil)
            }
            if editor.pending != nil {
                if editor.unconfirmed, editor.problem == nil {
                    Text("Delivery is unconfirmed. Check the request before retrying.")
                        .font(VaporFont.reading(12))
                }
                HStack {
                    Button("Check request") { Task { await editor.check(while: active) } }
                        .accessibilityIdentifier("vapor.session.mission.check")
                    if editor.unconfirmed, editor.acceptsPrompt, editor.problem == .check, let row = editor.offer {
                        start(row, retry: true)
                    }
                }
            } else if editor.acceptsPrompt, let row = editor.offer {
                if !editor.draft.isEmpty && !SessionMission.valid(editor.draft) {
                    Text("Enter up to 8,192 bytes. Shorten text with repeated quotes or control characters.")
                        .font(VaporFont.reading(12))
                } else {
                    Text("Starts a separate session in this Mission.").font(VaporFont.reading(12))
                }
                start(row)
            } else if editor.offer != nil {
                Text("This Mission can’t start work from this session. Refresh after its status changes.")
                    .font(VaporFont.reading(12))
            }
        }
        if !editor.canKeep && !editor.acceptsPrompt {
            Button(editor.busy ? "Checking Mission" : "Refresh Mission") { Task { await editor.read(while: active) } }
                .accessibilityIdentifier("vapor.session.mission.refresh")
        }
    }

    private func start(_ row: SessionMission.Row, retry: Bool = false) -> some View {
        let edit = editor.edit
        return Button(retry ? "Retry request" : "Start session") {
            Task { await editor.submit(row, edit: edit, while: active) }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
        .disabled(!SessionMission.valid(editor.draft))
        .accessibilityIdentifier("vapor.session.mission.start")
    }

    private func active() -> Bool { phase == .active && current() }

    private func progress(_ state: SessionMission.Progress) -> String {
        switch state {
        case .queued: "The Mac queued your request. Check whether the session started."
        case .waiting: "Waiting for a free session slot."
        case .started: "The new session started."
        case .stopped: "The session didn’t start. Review your prompt before trying again."
        }
    }

    private func message(_ issue: SessionMissionModel.Problem) -> String {
        switch issue {
        case .read: "Couldn’t read Missions. Check the local Vapor CLI and refresh."
        case .changed: "The Mission changed. Review the latest details before starting work."
        case .keep: "Couldn’t confirm the change. Refresh to check this session."
        case .send: "The Mac didn’t confirm this start. Check the request before retrying."
        case .check: editor.unconfirmed
            ? "Couldn’t read the receipt. Retrying uses the same request ID."
            : "Couldn’t read the latest status. Check the request again."
        }
    }
}
