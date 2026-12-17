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

    let host: String
    let run: @MainActor @Sendable ([String], Data) async throws -> Data
    let open: @MainActor @Sendable (Receipt) -> Bool

    package init(host: String, run: @escaping @MainActor @Sendable ([String], Data) async throws -> Data,
                 open: @escaping @MainActor @Sendable (Receipt) -> Bool) {
        self.host = host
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
    @State private var sending = false
    @State private var waiting = false
    @State private var receipt: MissionConversation.Receipt?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if supported {
                VaporHairline(subtle: true)
                HStack(spacing: 6) {
                    Text(mission.status == .ended ? "Ask about this ended Mission" : "Ask about or edit this Mission")
                        .font(VaporFont.bold(12))
                    if let receipt {
                        Spacer(minLength: 0)
                        Button("Open last chat") { waiting = !source.open(receipt) }
                            .disabled(sending)
                            .accessibilityIdentifier("vapor.mission.chat.previous")
                    }
                }
                if waiting {
                    Text("Waiting for the new session to appear. Try again after the list updates.").font(VaporFont.reading(12))
                }
                HStack(spacing: 6) {
                    TextField("Ask the agent about this Mission", text: $model.chatDraft, axis: .vertical)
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
                } else {
                    Text("Starts a separate chat without waking the Mission.").font(VaporFont.reading(12))
                }
            }
        }
        .font(VaporFont.regular(12))
        .foregroundStyle(VaporTheme.ink)
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .privacySensitive()
        .padding(.horizontal, 12)
        .padding(.bottom, supported ? 10 : 0)
        .task {
            let ready = await source.supported()
            if !Task.isCancelled { supported = ready }
        }
    }

    private var canSend: Bool {
        !sending && supported && !model.busy && model.pending == nil && !model.chatUnconfirmed &&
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
