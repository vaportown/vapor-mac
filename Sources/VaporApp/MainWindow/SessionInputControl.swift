// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

extension TaskRecord {
    var acceptsSessionInput: Bool { attention == nil && (state == .idle || state == .working) }
}

/// This field only continues the conversation shown above it. It never uses
/// the new-session composer, including when the host cannot confirm delivery.
struct SessionInputControl: View {
    @Bindable var editor: SessionInput
    let accepting: Bool
    let visible: Bool
    let state: TaskState
    let current: @MainActor () -> Bool
    var openInRex: (() -> Void)?
    @FocusState private var writing: Bool
    @State private var checked = false
    @State private var refresh = 0
    @State private var correction: String?

    private struct Read: Equatable {
        let state: TaskState?
        let refresh: Int
        let interruption: Int
    }

    private struct Follow: Equatable {
        let turn: SessionInput.FollowUp?
        let resume: Int
    }

    var body: some View {
        let active = visible && accepting
        let turn = visible ? editor.followUp(in: state) : nil
        VStack(alignment: .leading, spacing: 6) {
            ForEach(editor.items) { item in
                receipt(item)
            }
            if editor.needsStatusCheck {
                Text("Check status or dismiss to continue. Dismiss won’t cancel the reply.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = editor.receiptError {
                Text(error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if active {
                composer
            }
        }
        .font(VaporFont.regular(11))
        .foregroundStyle(VaporTheme.inkMuted)
        .buttonStyle(VaporActionButtonStyle(compact: true))
        .privacySensitive()
        .task(id: Read(state: active ? state : nil, refresh: refresh,
                       interruption: active ? editor.interruptedRead : 0)) {
            guard active else { return }
            await editor.read(in: state, while: current)
            if !Task.isCancelled && current() { checked = true }
        }
        .task(id: Follow(turn: turn, resume: turn == nil ? 0 : editor.resumeChecks)) {
            if let turn { await editor.follow(turn, while: current) }
        }
    }

    @ViewBuilder private var composer: some View {
        // A missing receipt already offers a delivery check. Keep the prompt
        // if the person has started another draft or the host has an offer.
        if editor.timing != nil || !editor.draft.isEmpty || !editor.items.contains(where: { $0.phase == .unknown }) {
            prompt
        }
    }

    private var prompt: some View {
        let checking = !checked || editor.loading
        let request = editor.intent
        let queue = editor.timing == .queue
        let title = queue ? "Queue" : "Reply"
        let prompt = queue ? "Queue for the next turn" : "Reply to this session"
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if editor.timing != nil || !editor.draft.isEmpty || writing {
                    TextField(prompt, text: $editor.draft)
                        .textFieldStyle(.plain)
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.ink)
                        .padding(.horizontal, 8)
                        .frame(minWidth: 68, minHeight: 28)
                        .background(RoundedRectangle(cornerRadius: 6).fill(VaporTheme.fieldBg))
                        .accessibilityIdentifier("vapor.session.input.text")
                        .accessibilityLabel(prompt)
                        .onChange(of: editor.draft) { _, _ in correction = nil }
                        .onSubmit { submit(request) }
                        .focused($writing)
                }
                if editor.timing != nil {
                    Button(title) { submit(request) }
                        .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
                        .fixedSize()
                        .disabled(!editor.canSubmit)
                        .accessibilityIdentifier("vapor.session.input.send")
                } else if checking {
                    Text("Checking session…")
                } else {
                    if editor.draft.isEmpty, !writing, editor.items.isEmpty, let openInRex {
                        Button("Open in Rex") {
                            guard current() else { return }
                            openInRex()
                        }
                        .fixedSize()
                        .accessibilityIdentifier("vapor.session.input.openRex")
                    }
                    Button("Check session") { checked = false; refresh += 1 }
                        .fixedSize()
                        .accessibilityIdentifier("vapor.session.input.retry")
                }
            }
            .frame(minHeight: 28)
            if let correction, editor.timing != nil {
                Text(correction)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vapor.session.input.correction")
            } else if editor.timing == nil && !checking && editor.items.isEmpty {
                Text("No reply prompt available. Continue in this session’s terminal.")
                    .fixedSize(horizontal: false, vertical: true)
            } else if !editor.needsStatusCheck {
                if editor.timing != nil && !editor.canSubmit && !editor.draft.isEmpty && editor.sending == nil {
                    Text("Check the pending replies before sending another.")
                } else if queue {
                    Text("Waits up to 1 hour for an empty prompt.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func submit(_ request: SessionInput.Intent?) {
        guard current(), editor.canSubmit else { return }
        guard let request else {
            correction = SessionInput.correction(for: editor.draft)
            return
        }
        Task { await editor.send(request, while: current) }
    }

    private func receipt(_ item: SessionInput.Item) -> some View {
        let sending = editor.sending == item.id
        let operation = editor.operation(item)
        let automatic = editor.checksStatus(of: item)
        let confirming = automatic && item.phase == .unknown
        let label = confirming ? "Checking delivery…" : item.phase.label
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(sending ? "Sending…" : label)
                    .foregroundStyle(VaporTheme.ink)
                    .accessibilityIdentifier("vapor.session.input.status")
                if item.unsettled {
                    if !automatic && !sending {
                        Button("Check status") { Task { await editor.check(item, while: current) } }
                            .disabled(operation != nil)
                            .accessibilityIdentifier("vapor.session.input.check")
                    }
                    if item.phase == .queued {
                        Button("Cancel") { Task { await editor.check(item, cancel: true, while: current) } }
                            .disabled(operation == .cancel)
                            .accessibilityIdentifier("vapor.session.input.cancel")
                    }
                }
                if item.phase != .queued {
                    Button("Dismiss") { editor.dismiss(item) }.disabled(operation != nil)
                }
            }
            if item.text.isEmpty && item.phase == .queued {
                Text("Reply from a previous visit.")
                    .fixedSize(horizontal: false, vertical: true)
            } else if !item.text.isEmpty && item.phase != .submitted {
                Text(verbatim: item.text).lineLimit(2).textSelection(.enabled)
            }
            if !sending && !confirming && !item.text.isEmpty && item.phase == .unknown {
                Text("Check the terminal before sending this again.")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private extension SessionInput.Phase {
    var label: String {
        switch self {
        case .queued: "Queued"
        case .unknown: "Unconfirmed"
        case .submitted: "Submitted"
        case .refused: "Refused"
        case .cancelled: "Cancelled"
        case .expired: "Expired"
        }
    }
}
