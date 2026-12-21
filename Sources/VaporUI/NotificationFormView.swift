// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// A relative sleep can end early after a clock correction. Invalidate that
/// wakeup and compare against wall time before closing the current review.
struct NotificationFormClock {
    struct Wake: Equatable {
        let deadline: Date
        fileprivate let revision: UInt
    }
    private var revision: UInt = 0
    private(set) var elapsed: Date?

    func wake(for deadline: Date?) -> Wake? {
        guard let deadline, deadline != elapsed else { return nil }
        return Wake(deadline: deadline, revision: revision)
    }

    mutating func check(_ wake: Wake, at now: Date) {
        guard wake.revision == revision else { return }
        revision &+= 1
        if wake.deadline <= now { elapsed = wake.deadline }
    }
}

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
            .id(access.readerIdentity(for: id))
    }
}

@MainActor
private struct NotificationFormContent: View {
    let access: NotificationFormAccess
    let id: String
    @Environment(\.scenePhase) private var scene
    @State private var display = NotificationFormDisplay()
    @State private var refresh = UUID()
    @State private var clock = NotificationFormClock()
    @State private var answerTask: Task<Void, Never>?
    @State private var scroll = VaporScrollController()

    private var interrupted: Bool { display.phase == .unavailable && display.record != nil }
    private var retry: some View {
        Button("Retry") { refresh = UUID() }.accessibilityIdentifier("notification-form-refresh")
    }

    private func content(answerClosed: Bool) -> some View {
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
                        if narrative { VaporMarkdown(record.title, size: 18, isTitle: true) }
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
                        if let answer = resolution.answerLabel {
                            Text(verbatim: answer).accessibilityIdentifier("notification-form-answer")
                        }
                    } else if answerClosed {
                        Text("The time to answer has passed.").font(VaporFont.reading(13))
                            .accessibilityIdentifier("notification-form-closed")
                    } else if display.phase == .current || display.phase == .unavailable || display.phase == .reading {
                        let current = display.phase == .current && scene != .background
                        NotificationAnswerControls(subject: access.subject, record: record, current: current) { input in
                            answerTask = Task { await display.submit(input, id: id, access: access) }
                        }
                        .id(Data(record.updated.utf8))
                    }
                }
                switch display.phase {
                case .reading: Text("Checking the host…")
                case .submitting: Text("Submitting answer…")
                case .unavailable:
                    if !interrupted {
                        Text("Request unavailable.").font(VaporFont.reading(13))
                        if access.surface == "mac", access.list == nil { Text("Check Requests in the Vapor menu.").font(VaporFont.reading(13)) }
                        retry
                    }
                case .unconfirmed:
                    Text("Answer unconfirmed. Check the host for its recorded answer.").font(VaporFont.reading(13))
                    retry
                case .retryAvailable where answerClosed: EmptyView()
                case .retryAvailable:
                    Text("The host still has this question open.").font(VaporFont.reading(13))
                    Button("Retry the same answer") { answerTask = Task { await display.retry(id, access: access) } }
                        .accessibilityIdentifier("notification-form-retry")
                case .current: EmptyView()
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
    }

    var body: some View {
        let deadline = access.surface == "mac" && display.record?.resolution == nil ? display.record?.answerDeadline : nil
        let wake = scene == .background ? nil : clock.wake(for: deadline)
        let answerClosed = display.phase != .submitting && deadline.map { clock.elapsed == $0 || $0 <= .now } == true
        VStack(spacing: 0) {
            if interrupted {
                HStack {
                    Text("Couldn’t update request.").font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    retry
                }.padding(.horizontal, 12).padding(.top, 8)
            }
            content(answerClosed: answerClosed)
        }
        .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
        .font(VaporFont.regular(14))
        .buttonStyle(VaporActionButtonStyle())
        // Retire a timed choice even if the host has not yet reported its
        // result. Only a fresh authorized read can say how the request ended.
        .task(id: wake) {
            guard let wake else { return }
            let delay = wake.deadline.timeIntervalSinceNow
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(min(delay, 86_400))) } catch { return }
            }
            guard !Task.isCancelled else { return }
            clock.check(wake, at: .now)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange).receive(on: RunLoop.main)) { _ in
            if let wake { clock.check(wake, at: .now) }
        }
        .task(id: refresh) {
            guard scene != .background else { return }
            var refreshing = access.surface == "mac"
            await access.follow(id) {
                if display.phase == .submitting { await answerTask?.value }
                guard !Task.isCancelled else { return false }
                await display.read(id, access: access, refreshing: refreshing)
                refreshing = true
                return display.phase != .unavailable && display.phase != .unconfirmed
            }
        }
        .onChange(of: scene) { _, phase in
            if phase == .background { answerTask?.cancel(); display.suspend(access); refresh = UUID() }
            if phase == .active {
                if access.surface == "mac", display.phase == .current { display.suspend(access) }
                refresh = UUID()
            }
        }
        .onDisappear { answerTask?.cancel(); display.stop() }
    }
}

@MainActor
public struct NotificationAnswerControls: View {
    let access: NotificationAnswerSubject
    let record: NotificationFormRecord
    let current: Bool
    let submit: (NotificationFormSubmission) -> Void
    @State private var selected = Set<Data>()
    @State private var reply = ""
    @State private var review: NotificationFormSubmission?
    @State private var details = false

    public init(subject: NotificationAnswerSubject, record: NotificationFormRecord, current: Bool,
                submit: @escaping (NotificationFormSubmission) -> Void) {
        access = subject
        self.record = record
        self.current = current
        self.submit = submit
    }

    public var body: some View {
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
                    Button("Send answer") {
                        guard current else { return }
                        self.review = nil
                        submit(review)
                    }
                    .disabled(!current || !actions.contains { $0.id == review.action })
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                    .accessibilityIdentifier("notification-form-confirm")
                }
                VaporDisclosure("Request details", detail: access.host, role: .identifier, expanded: $details) {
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
                    TextField("Your reply", text: $reply, axis: .vertical).lineLimit(1...5).font(VaporFont.code(14))
                        .accessibilityIdentifier("notification-form-text")
                }
                VaporActionRow {
                    ForEach(actions, id: \.id) { action in
                        Button(action.label) { review = input(action.id, options: options) }
                            .disabled(!current || !canSubmit(action.id)).accessibilityIdentifier("notification-form-" + action.id)
                    }
                }
                if actions.isEmpty { Text("This request has no answer available here.").font(VaporFont.reading(13)) }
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
        return NotificationFormSubmission(record: record, subject: access, action: action, value: value, text: action == "reply" ? reply : nil)
    }
}
