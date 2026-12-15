// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// One stable request, from an already authorized person client or paired reader.
@MainActor
public struct NotificationFormView: View {
    private let access: NotificationFormAccess
    private let id: String
    public init(access: NotificationFormAccess, notificationID: String) {
        self.access = access
        self.id = notificationID
    }
    public var body: some View {
        NotificationFormContent(access: access, id: id)
            .id(access.identity(for: id))
    }
}

@MainActor
private struct NotificationFormContent: View {
    let access: NotificationFormAccess
    let id: String
    @Environment(\.scenePhase) private var scene
    @State private var display = NotificationFormDisplay()
    @State private var refresh = UUID()
    @State private var answerTask: Task<Void, Never>?
    @State private var scroll = VaporScrollController()

    var body: some View {
        VaporSmoothScrollView(controller: scroll) {
            VStack(alignment: .leading, spacing: 10) {
                if let record = display.record {
                    // spec[impl markdown.rich.shared]
                    // `vapor ask` sends the question as its title. Keep approvals and submitted values exact.
                    let narrative = record.request.map { request in
                        request.answer_path == "mailbox" && ["text", "choice", "multi"].contains(request.answer?.kind ?? "")
                            && request.actions.allSatisfy { ["reply", "choose", "choose_many", "dismiss", "open", "view"].contains($0.id) }
                    } ?? false
                    Group {
                        if narrative { VaporMarkdown(record.title, size: 18).bold() }
                        else { Text(verbatim: record.title).font(VaporFont.bold(18)) }
                    }.accessibilityAddTraits(.isHeader)
                    if let body = record.body, !body.isEmpty {
                        if narrative { VaporMarkdown(body) } else { Text(verbatim: body) }
                    }
                    if let detail = record.detail, !detail.isEmpty {
                        if narrative { VaporMarkdown(detail) } else { Text(verbatim: detail).foregroundStyle(VaporTheme.secondaryInk) }
                    }
                    if let resolution = record.resolution {
                        Text(resolution.reason == "answered" ? "Answered" : resolution.reason.capitalized)
                            .font(VaporFont.bold(14)).accessibilityIdentifier("notification-form-disposition")
                        if let answer = resolution.text ?? resolution.value?.display ?? resolution.action { Text(answer) }
                    } else if display.phase == .current {
                        NotificationAnswerControls(access: access, record: record) { input in
                            answerTask = Task { await display.submit(input, id: id, access: access) }
                        }.id(record.updated)
                    }
                }
                switch display.phase {
                case .reading: Text("Checking the host…")
                case .submitting: Text("Submitting answer…")
                case .unavailable:
                    Text("Request unavailable.")
                    // The Mac session reader can open questions only. The menu has the full list.
                    if access.surface == "mac", access.list == nil {
                        Text("Check Requests in the Vapor menu.")
                    }
                case .unconfirmed: Text("Answer unconfirmed. Check the host for its recorded answer.")
                case .retryAvailable:
                    Text("The host still has this question open.")
                    Button("Retry the same answer") { answerTask = Task { await display.retry(id, access: access) } }
                        .accessibilityIdentifier("notification-form-retry")
                case .current: EmptyView()
                }
                if display.phase == .unconfirmed || display.phase == .unavailable || display.phase == .retryAvailable {
                    Button("Check current request") { refresh = UUID() }.accessibilityIdentifier("notification-form-refresh")
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
        .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
        .font(VaporFont.regular(14))
        .buttonStyle(VaporActionButtonStyle())
        .task(id: refresh) {
            guard scene != .background else { return }
            await display.read(id, access: access)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await display.read(id, access: access, refreshing: true)
            }
        }
        .onChange(of: scene) { _, phase in
            if phase == .background { answerTask?.cancel(); display.stop(); refresh = UUID() }
            if phase == .active { refresh = UUID() }
        }
        .onDisappear { answerTask?.cancel(); display.stop() }
    }
}

@MainActor
private struct NotificationAnswerControls: View {
    let access: NotificationFormAccess
    let record: NotificationFormRecord
    let submit: (NotificationFormSubmission) -> Void
    @State private var selected = Set<Data>()
    @State private var reply = ""
    @State private var review: NotificationFormSubmission?
    @State private var details = false

    var body: some View {
        let actions = record.actions(for: access.surface)
        let options = record.request?.answer?.options ?? []
        VStack(alignment: .leading, spacing: 8) {
            if let review {
                VaporHairline(subtle: true)
                Text("Review answer").font(VaporFont.bold(14)).accessibilityAddTraits(.isHeader)
                if let mission = record.mission_id {
                    Text("Answer to Mission " + mission).accessibilityIdentifier("notification-form-recipient")
                } else if let session = record.session_id {
                    Text("Answer to session " + session).accessibilityIdentifier("notification-form-recipient")
                }
                Text(verbatim: actions.first(where: { $0.id == review.action })?.label ?? review.action)
                    .font(VaporFont.bold(16))
                if let text = review.text ?? review.value?.display { Text(verbatim: text) }
                VaporActionRow {
                    Button("Cancel") { self.review = nil }
                        .accessibilityIdentifier("notification-form-cancel")
                    Button("Send answer") { self.review = nil; submit(review) }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                        .accessibilityIdentifier("notification-form-confirm")
                }
                VaporDisclosure("Request details", detail: access.host, expanded: $details) {
                    Text(verbatim: record.id + "\n" + record.updated)
                        .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.secondaryInk)
                }
            } else {
                if actions.contains(where: { $0.id == "choose" || $0.id == "choose_many" }) {
                    ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                        let key = Data(option.utf8)
                        Button {
                            if record.request?.answer?.kind == "choice" { selected = [key] }
                            else if !selected.insert(key).inserted { selected.remove(key) }
                        } label: { Label(option, systemImage: selected.contains(key) ? "checkmark.circle.fill" : "circle") }
                        .accessibilityAddTraits(selected.contains(key) ? .isSelected : [])
                        .accessibilityIdentifier("notification-form-option-" + String(index))
                    }
                }
                if actions.contains(where: { $0.id == "reply" }) {
                    TextField("Your reply", text: $reply, axis: .vertical).lineLimit(1...5)
                        .accessibilityIdentifier("notification-form-text")
                }
                VaporActionRow {
                    ForEach(actions, id: \.id) { action in
                        Button(action.label) { review = input(action.id, options: options) }
                            .disabled(!canSubmit(action.id)).accessibilityIdentifier("notification-form-" + action.id)
                    }
                }
                if actions.isEmpty { Text("This request has no answer available here.") }
            }
        }
    }

    private func canSubmit(_ action: String) -> Bool {
        switch action {
        case "reply": !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && reply.unicodeScalars.count <= 4000
        case "choose": selected.count == 1
        case "choose_many": !selected.isEmpty
        default: true
        }
    }
    private func input(_ action: String, options: [String]) -> NotificationFormSubmission? {
        let chosen = options.filter { selected.contains(Data($0.utf8)) }
        let value: NotificationChoiceValue? = switch action {
        case "choose": chosen.first.map(NotificationChoiceValue.single)
        case "choose_many": .multiple(chosen)
        default: nil
        }
        return NotificationFormSubmission(record: record, access: access, action: action, value: value, text: action == "reply" ? reply : nil)
    }
}
