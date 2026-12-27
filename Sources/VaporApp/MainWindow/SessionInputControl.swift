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
    var boundedFeedback = false
    let accepting: Bool
    let visible: Bool
    let state: TaskState
    let current: @MainActor () -> Bool
    var openInRex: (() -> Void)?
    var phoneAccess: SessionPhoneAccess?
    @State private var writing = false
    @State private var textWidth: CGFloat = 0
    @State private var focusRequest = 0
    @State private var checked = false
    @State private var refresh = 0
    @State private var correction: String?
    @State private var visit: (reader: ObjectIdentifier, previousID: String?)?

    private struct Read: Equatable {
        let state: TaskState?
        let refresh: Int
        let request: Int
    }

    private struct Follow: Equatable {
        let turn: SessionInput.FollowUp?
        let resume: Int
    }

    var body: some View {
        let active = visible && accepting
        let turn = visible ? editor.followUp(in: state) : nil
        let reader = visible && boundedFeedback ? ObjectIdentifier(editor) : nil
        let latest = reader != nil && reader == visit?.reader ? editor.submittedReplyID : nil
        let outgoingID = latest != visit?.previousID ? latest : nil
        VStack(alignment: .leading, spacing: 6) {
            if boundedFeedback && (!editor.items.isEmpty || editor.receiptError != nil || editor.browserAttachment != nil || editor.needsStatusCheck) {
                // Keep a pile of receipts or a large attachment review from
                // displacing the editor or the entire conversation.
                ViewThatFits(in: .vertical) {
                    feedback(outgoingID).fixedSize(horizontal: false, vertical: true)
                    VaporSmoothScrollView { feedback(outgoingID) }
                }
                .frame(maxHeight: 126)
            } else {
                feedback(nil)
            }
            if visible, let phoneAccess {
                SessionPhonePanel(service: phoneAccess)
            }
            if active {
                composer
            }
        }
        .font(VaporFont.regular(11))
        .foregroundStyle(VaporTheme.inkMuted)
        .buttonStyle(VaporActionButtonStyle(compact: true))
        .privacySensitive()
        .onChange(of: editor.browserAttachment?.reference) { _, _ in correction = nil }
        // Read a new message and its receipt from the same render pass.
        // A confirmation already present when opening belongs to history.
        .onChange(of: reader, initial: true) { _, activeReader in
            visit = activeReader.map { ($0, editor.submittedReplyID) }
        }
        .onChange(of: state) { old, next in
            if old == .working && next != .working { visit?.previousID = editor.submittedReplyID }
        }
        .onDisappear { visit = nil }
        .task(id: Read(state: active ? state : nil, refresh: refresh,
                       request: active ? editor.readRequest : 0)) {
            guard active else { return }
            await editor.read(in: state, while: current)
            if !Task.isCancelled && current() { checked = true }
        }
        .task(id: Follow(turn: turn, resume: turn == nil ? 0 : editor.resumeChecks)) {
            if let turn { await editor.follow(turn, while: current) }
        }
    }

    private func feedback(_ outgoingID: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(editor.items) { item in
                receipt(item, outgoing: item.id == outgoingID)
            }
            if editor.needsStatusCheck {
                Text("Check status or dismiss to continue. Dismiss won’t cancel the reply.").font(VaporFont.reading(11.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = editor.receiptError {
                Text(error).font(VaporFont.reading(11.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let attachment = editor.browserAttachment {
                SessionAttachmentReview(attachment: attachment, editor: editor)
                    .id(attachment.reference)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
        let keyboard = SessionInput.Keyboard(editor)
        let request = editor.intent
        let showSteer = state == .working && editor.offersSteering
        let steer = showSteer ? editor.steerIntent : nil
        let queue = editor.timing == .queue
        let title = queue ? "Queue" : "Reply"
        let prompt = queue ? "Queue for the next turn" : "Reply to this session"
        let editable = editor.timing != nil || !editor.draft.isEmpty || writing
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let hint = showSteer ? "Return queues the next turn. Steer now updates this one."
            : "Waits up to 1 hour for an empty prompt."
        return VStack(alignment: .leading, spacing: 5) {
            VStack(alignment: .leading, spacing: 6) {
                if editable {
                    HStack(alignment: .top, spacing: 7) {
                        VaporGlyphIcon(glyph: .chevronRight, size: 12)
                            .fixedSize()
                            .foregroundStyle(writing || editor.canSubmit ? VaporTheme.accent : VaporTheme.inkSubtle)
                            .padding(.top, 2)
                        VaporComposerTextArea(
                            text: Binding(get: { editor.draft }, set: { keyboard.type($0) }),
                            placeholder: prompt, isEnabled: true, focusRequest: focusRequest,
                            onFocusChange: { writing = $0 }, onSubmit: { submit(keyboard.intent) },
                            onAttach: { _ in }, onNotice: { correction = $0 },
                            onWidthChange: { if textWidth != $0 { textWidth = $0 } },
                            onDropTargetChange: { _ in }, destination: .sessionReply
                        )
                        .frame(height: replyHeight)
                        .onChange(of: editor.draft) { _, _ in correction = nil }
                    }
                }
                HStack(spacing: 6) {
                    if editable {
                        let count = editor.draft.utf8.count
                        let limit = editor.remainingDraftBytes
                        if limit - count < 80 {
                            Text("\(count)/\(limit)")
                                .font(VaporFont.regular(10)).monospacedDigit()
                                .foregroundStyle(count > limit ? VaporTheme.ink : VaporTheme.inkMuted)
                                .accessibilityLabel("\(count) of \(limit) bytes")
                        }
                    }
                    Spacer(minLength: 0)
                    if editor.timing != nil {
                        if showSteer {
                            Button("Steer now") { submit(steer) }
                                .fixedSize()
                                .disabled(!editor.canSubmit)
                                .help("Send this instruction to the running turn.")
                                .accessibilityHint("Send this instruction to the running turn.")
                                .accessibilityIdentifier("vapor.session.input.steer")
                        }
                        Button(title) { submit(request) }
                            .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
                            .fixedSize()
                            .disabled(!editor.canSubmit)
                            .help(queue ? hint : "Return sends your reply.")
                            .accessibilityHint(queue ? hint : "Return sends your reply.")
                            .accessibilityIdentifier("vapor.session.input.send")
                    } else if checking {
                        Text("Checking session…")
                    } else {
                        if !editable, editor.items.isEmpty, let openInRex {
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
                .frame(minHeight: 24)
            }
            .padding(.horizontal, editable ? 10 : 0)
            .padding(.vertical, editable ? 8 : 0)
            .background {
                if editable {
                    shape.fill(VaporTheme.fieldBg).contentShape(Rectangle())
                        .onTapGesture { focusRequest &+= 1 }
                }
            }
            .overlay {
                if editable {
                    shape.strokeBorder(writing ? VaporTheme.focusRing : VaporTheme.ruleSubtle,
                                       lineWidth: writing ? 1 : 0.5)
                        .allowsHitTesting(false)
                }
            }
            if let correction, editor.timing != nil {
                Text(correction).font(VaporFont.reading(11.5))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vapor.session.input.correction")
            } else if editor.timing == nil && !checking && editor.items.isEmpty {
                Text("No reply prompt available. Continue in this session’s terminal.").font(VaporFont.reading(11.5))
                    .fixedSize(horizontal: false, vertical: true)
            } else if !editor.needsStatusCheck {
                if editor.timing != nil && !editor.canSubmit && !editor.draft.isEmpty && editor.sending == nil
                    && !editor.checkingBrowser && editor.browserAttachment?.available != false {
                    Text("Check the pending replies before sending another.").font(VaporFont.reading(11.5))
                }
            }
        }
    }

    private var replyHeight: CGFloat {
        let minimum = 2 * VaporComposerMetrics.lineHeight
        // The host accepts one logical instruction. It can wrap visually
        // and scroll here without displacing the conversation.
        return max(minimum, min(90, VaporComposerMetrics.height(for: editor.draft, width: textWidth)))
    }

    private func submit(_ request: SessionInput.Intent?) {
        guard current(), editor.canSubmit else { return }
        guard let request else {
            correction = editor.draftCorrection
            return
        }
        Task { await editor.send(request, while: current) }
    }

    private func receipt(_ item: SessionInput.Item, outgoing: Bool) -> some View {
        let sending = editor.sending == item.id
        let operation = editor.operation(item)
        let automatic = editor.checksStatus(of: item)
        let confirming = automatic && item.phase == .unknown
        let label = confirming ? "Confirming submission" : item.steering && item.phase == .refused
            ? "Steer refused. Nothing queued." : item.phase.label
        return VStack(alignment: .leading, spacing: 4) {
            if outgoing {
                VaporConversationRequest {
                    Text(verbatim: item.text)
                        .font(VaporFont.reading(13)).foregroundStyle(VaporTheme.ink)
                        .lineLimit(2).textSelection(.enabled)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: item.text))
                .accessibilityIdentifier("vapor.session.input.submitted")
            }
            HStack(spacing: 6) {
                if outgoing { Spacer(minLength: 0) }
                if sending || confirming || operation == .cancel {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                } else if item.phase == .submitted {
                    VaporGlyphIcon(glyph: .check, size: 13).accessibilityHidden(true)
                } else if item.phase == .queued {
                    Image(systemName: "clock").accessibilityHidden(true)
                }
                Text(sending ? "Sending" : operation == .cancel ? "Cancelling" : label)
                    .foregroundStyle(VaporTheme.ink)
                    .modifier(SubmissionTint(receipt: editor.submittedReplyID == item.id ? item.id : nil,
                                             active: visible && accepting))
                    .accessibilityIdentifier("vapor.session.input.status")
                if item.hasBrowserContext && (outgoing || item.phase != .submitted) {
                    VaporGlyphIcon(glyph: .paperclip, size: 12)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Browser context")
                        .accessibilityIdentifier("vapor.session.input.attached")
                        .help("Browser context")
                }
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
                        .accessibilityIdentifier("vapor.session.input.dismiss")
                }
            }
            if item.text.isEmpty && item.phase == .queued {
                Text("Reply from a previous visit.").font(VaporFont.reading(11.5))
                    .fixedSize(horizontal: false, vertical: true)
            } else if !item.text.isEmpty && item.phase != .submitted
                        && !(item.steering && accepting && item.text.utf8.elementsEqual(editor.draft.utf8)) {
                VaporMarkdownPreview(item.text, size: 12).lineLimit(2).textSelection(.enabled)
            }
            if !sending && !confirming && !item.text.isEmpty && item.phase == .unknown {
                Text("Check the terminal before sending this again.").font(VaporFont.reading(11.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Both reply editors share this review. Removing a reference leaves the typed
/// text and any queued replies alone.
// spec[impl ui.action.primary] spec[impl ui.motion.reduced]
private struct SessionAttachmentReview: View {
    let attachment: SessionBrowserAttachment
    let editor: SessionInput
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                VaporGlyphIcon(glyph: .paperclip, size: 13).accessibilityHidden(true)
                Text(verbatim: attachment.title)
                    .help(attachment.origin)
                    .accessibilityLabel(attachment.title)
                    .accessibilityValue(attachment.origin)
                    .foregroundStyle(VaporTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Button(expanded ? "Hide" : "Review") { expanded.toggle() }
                    .fixedSize()
                    .accessibilityLabel(expanded ? "Hide browser context" : "Review browser context")
                    .accessibilityIdentifier("vapor.session.context.review")
                Button("Remove") { editor.removeBrowserAttachment() }
                    .fixedSize()
                    .accessibilityLabel("Remove browser context")
                    .accessibilityIdentifier("vapor.session.context.remove")
            }
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: attachment.origin)
                        .textSelection(.enabled)
                    if let element = attachment.selection?.element {
                        Text(verbatim: "\(element.selectionKind) · \(element.selector)")
                            .textSelection(.enabled)
                        if let react = element.react {
                            Text(verbatim: react.description)
                                .textSelection(.enabled)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(react.description)
                                .accessibilityIdentifier("vapor.session.context.react")
                        }
                    }
                    Text(verbatim: attachment.reference)
                        .textSelection(.enabled)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(attachment.reference)
                        .accessibilityIdentifier("vapor.session.context.reference")
                }
                .fixedSize(horizontal: false, vertical: true)
                .transition(VaporMotion.inlineReveal(reduceMotion: reduceMotion))
            }
            if !attachment.available {
                Text("This browser context is unavailable. Remove it and choose a tab again.").font(VaporFont.reading(11.5))
                    .foregroundStyle(VaporTheme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            } else if editor.browserCheckFailed {
                Text("Couldn’t check the tab. Try sending again or remove the attachment.").font(VaporFont.reading(11.5))
                    .foregroundStyle(VaporTheme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            } else if editor.checkingBrowser {
                Text("Checking tab…")
            }
        }
        .animation(VaporMotion.animation(VaporMotion.reveal, reduceMotion: reduceMotion), value: expanded)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(VaporTheme.fieldBg))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.session.context")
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
