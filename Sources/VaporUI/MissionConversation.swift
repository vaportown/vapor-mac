// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import SwiftUI
import VaporMacCore

package struct MissionConversation: Sendable {
    package struct Receipt: Decodable, Sendable {
        package let host: String
        let id: String
        let revision: UInt64
        package let task_id: String
        package let session_id: String?
    }

    package struct ScheduleShare: Sendable {
        let owner: @MainActor @Sendable () async throws -> String?
        let code: @MainActor @Sendable (String) -> CGImage?
        package init(owner: @escaping @MainActor @Sendable () async throws -> String?,
                     code: @escaping @MainActor @Sendable (String) -> CGImage?) {
            self.owner = owner
            self.code = code
        }
    }

    let schedule: ScheduleShare?
    let host: String
    let generation: UInt64
    let available: @MainActor @Sendable () -> Bool
    let run: @MainActor @Sendable ([String], Data) async throws -> Data
    let open: @MainActor @Sendable (Receipt) -> Bool

    package init(host: String, generation: UInt64 = 0, schedule: ScheduleShare? = nil,
                 available: @escaping @MainActor @Sendable () -> Bool = { true },
                 run: @escaping @MainActor @Sendable ([String], Data) async throws -> Data,
                 open: @escaping @MainActor @Sendable (Receipt) -> Bool) {
        self.schedule = schedule
        self.host = host
        self.generation = generation
        self.available = available
        self.run = run
        self.open = open
    }

    static func valid(_ prompt: String) -> Bool {
        MissionQuestion.valid(prompt)
    }

    @MainActor func supported() async -> Bool {
        struct Features: Decodable { let feature: String; let max_prompt_bytes: Int }
        guard let data = try? await run(["mission", "chat", "--capabilities"], Data()),
              let result = try? JSONDecoder().decode(Features.self, from: data) else { return false }
        return result.feature == "mission-chat-v1" && result.max_prompt_bytes == 4096
    }

    @MainActor func supportsEdits() async -> Bool {
        guard available(), let data = try? await run(["mission", "edit", "--capabilities"], Data()),
              available(), !Task.isCancelled else { return false }
        return MissionEdit.supports(data)
    }

    @MainActor func edit(_ request: MissionEdit.Request) async throws -> Data {
        guard available(), SessionIdentity.same(host, request.host) else { throw CancellationError() }
        try Task.checkCancellation()
        let result = try await run(["mission", "edit", "--json-stdin"], request.data)
        try Task.checkCancellation()
        guard available() else { throw CancellationError() }
        // The CLI prints one LF after the bounded JSON reply. Preserve all
        // other bytes for the same size and syntax checks as the host.
        return result.last == 10 ? result.dropLast() : result
    }

    @MainActor func start(_ mission: VaporMission, prompt: String) async throws -> Receipt {
        struct Request: Encodable { let host: String; let id: String; let revision: UInt64; let prompt: String }
        guard SessionIdentity.same(host, mission.host), Self.valid(prompt) else { throw CocoaError(.coderInvalidValue) }
        let query = Request(host: host, id: mission.id, revision: mission.revision, prompt: prompt)
        let data = try await run(["mission", "chat", "--json-stdin"], JSONEncoder().encode(query))
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard SessionIdentity.same(host, receipt.host), SessionIdentity.same(mission.id, receipt.id),
              mission.revision == receipt.revision, !receipt.task_id.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return receipt
    }
}

package extension EnvironmentValues {
    @Entry var missionConversation: MissionConversation?
}

// spec[impl mission.reader.target]
struct MissionChatFooter: View {
    let mission: VaporMission
    let source: MissionConversation
    @Bindable var model: MissionWorkspaceModel
    @FocusState private var editing: Bool
    @State private var supported = false
    @State private var supportsEdits = false
    @State private var proposing = false
    @State private var sending = false
    @State private var waiting = false
    @State private var receipt: MissionConversation.Receipt?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if supported || supportsEdits || model.chatEdit.needsCheck {
                VaporHairline(subtle: true)
                if proposing || model.chatEdit.needsCheck {
                    MissionEditPanel(mission: mission, source: source, model: model) {
                        proposing = false
                    }
                } else {
                    chat
                }
            }
        }
        .font(VaporFont.regular(12))
        .foregroundStyle(VaporTheme.ink)
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .privacySensitive()
        .padding(.horizontal, 12)
        .padding(.bottom, supported || supportsEdits || model.chatEdit.needsCheck ? 10 : 0)
        .task(id: source.generation) {
            supported = false
            supportsEdits = false
            proposing = false
            receipt = nil
            waiting = false
            model.chatEdit.interrupt()
            let ready = await source.supported()
            guard !Task.isCancelled, source.available() else { return }
            supported = ready
            let editor = await source.supportsEdits()
            if !Task.isCancelled && source.available() { supportsEdits = editor }
        }
        .onDisappear { model.chatEdit.interrupt() }
    }

    private var editable: Bool {
        supportsEdits && MissionEdit.Schedule(mission, now: MissionWorkspaceModel.editTime) != nil
    }

    @ViewBuilder private var chat: some View {
        HStack(spacing: 6) {
            Text(mission.status == .ended ? "Ask about this ended Mission" : "Mission chat")
                .font(VaporFont.bold(12))
            Spacer(minLength: 0)
            if let receipt {
                Button("Open last chat") { waiting = !source.open(receipt) }
                    .disabled(sending)
                    .accessibilityIdentifier("vapor.mission.chat.previous")
            }
            if editable {
                Button("Edit Mission…") { editing = false; proposing = true }
                    .disabled(model.chatUnconfirmed || sending || model.busy || model.pending != nil)
                    .accessibilityIdentifier("vapor.mission.edit.start")
            }
        }
        if waiting {
            Text("Waiting for the new session to appear. Try again after the list updates.").font(VaporFont.reading(12))
        }
        HStack(spacing: 6) {
            TextField(editable ? "Ask a question or describe a change" : "Ask the agent about this Mission",
                      text: $model.chatDraft, axis: .vertical)
                .font(VaporFont.code(12))
                .lineLimit(1...3).textFieldStyle(.plain)
                .padding(8).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityIdentifier("vapor.mission.chat")
                .focused($editing)
                .onKeyPress(.escape) { editing = false; return .handled }
                .disabled(sending)
            Button(sending ? "Starting…" : (receipt == nil ? "Chat" : "New chat")) { submit() }
                .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
                .disabled(!canSend)
                .accessibilityIdentifier("vapor.mission.chat.send")
        }
        if model.chatUnconfirmed && !sending {
            Text("Couldn’t confirm delivery. Check Sessions before sending again.").font(VaporFont.reading(12))
            Button("I checked Sessions") { model.chatUnconfirmed = false }
        } else if !model.chatDraft.isEmpty && !MissionConversation.valid(model.chatDraft) {
            Text("Enter a message of up to 4,096 bytes without control characters.").font(VaporFont.reading(12))
        } else if !supported {
            Text("Chat is unavailable on this host.").font(VaporFont.reading(12))
        } else {
            Text(editable ? "Chat starts a separate session. Choose Edit Mission to preview changes."
                          : "Starts a separate chat without waking the Mission.").font(VaporFont.reading(12))
        }
    }

    private var canSend: Bool {
        !sending && supported && source.available() && !model.busy && model.pending == nil && !model.chatUnconfirmed &&
            MissionConversation.valid(model.chatDraft)
    }

    private func submit() {
        guard canSend else { return }
        let text = model.chatDraft
        waiting = false
        model.chatUnconfirmed = true
        sending = true
        Task {
            defer { sending = false }
            guard let result = try? await source.start(mission, prompt: text),
                  model.screen == .detail, let current = model.current,
                  SessionIdentity.same(current.host, mission.host), SessionIdentity.same(current.id, mission.id),
                  current.revision == mission.revision, SessionIdentity.same(model.chatDraft, text) else { return }
            model.chatUnconfirmed = false
            model.chatDraft = ""
            editing = false
            receipt = result
        }
    }
}
#endif
