// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Where a new session starts: one box that holds the prompt and, under it, the client
/// picker, attach, dictate and send. Shared by the menu bar panel and the main window, over
/// the one draft in the store. The session's project is never picked here: the daemon
/// chooses it from an `@name` at the start of the prompt, or from the prompt's words.
struct DispatchBar: View {
    /// How the box sits in its surroundings.
    enum Style {
        /// Edge to edge at the top of the menu bar panel, with a rule under it.
        case flush
        /// A rounded field on a page of the main window, inset by the page's margin.
        case field
    }

    static let providers: [ProviderKind] = [.claude, .codex, .antigravity]
    /// The height of every control in the row under the prompt.
    static let controlHeight: CGFloat = 26
    private static let promptMarkWidth: CGFloat = 12
    private static let promptGap: CGFloat = 7
    /// Match the first glyph, including TextKit's padding inside the text container.
    static let promptTextLeading = promptMarkWidth + promptGap + VaporComposerMetrics.lineFragmentPadding

    @Bindable var store: PoolStore
    let overlayCoordinator: VaporOverlayCoordinator
    var placeholder: String = "What should the agent do?"
    var style: Style = .flush
    var expandedHeight: CGFloat?
    var onCompose: (() -> Void)?
    @State private var isPromptFocused = false
    /// This bar's composer, so the speech control acts on the prompt beside it.
    @State var composerID = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            surface
            if Self.canRecoverDraft(store), store.currentDraft.canRestoreSubmitted && store.currentDraft.body.isEmpty {
                Button("Restore submitted prompt") { store.currentDraft.restoreSubmittedDraft() }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                    .help("Put the last submitted prompt back in the editor.")
            }
            if Self.canRecoverDraft(store), store.currentDraft.hasClearedDraft {
                VaporActionLabel(.restoreDraft).button { store.currentDraft.recoverClearedDraft() }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary))
            }
            if store.currentDraft.storageUnavailable {
                Text("Draft recovery is unavailable. Copy your prompt before leaving.").foregroundStyle(VaporTheme.inkMuted)
            }
        }
            // A short panel shrinks the list below, never this. Squeezed, the attachments
            // draw over the controls.
            .fixedSize(horizontal: false, vertical: true)
    }

    static func canRecoverDraft(_ store: PoolStore) -> Bool {
        // A recording must finish writing into the prompt where it started.
        !store.dictationHoldsRelaunch && !store.currentDraft.hasUnfinishedSpeech
            && !store.currentDraft.hasMarkedText && !store.isChoosingFiles
    }

    /// True when the draft can be sent now.
    static func canDispatch(_ store: PoolStore) -> Bool {
        sendDisabledReason(store) == nil
    }

    static func sendDisabledReason(_ store: PoolStore) -> String? {
        guard store.isConnected else { return "Connect to a Mac to send this prompt." }
        if store.isBusy { return "Wait for the current request to finish." }
        if store.speechInsertion != nil || store.currentDraft.hasUnfinishedSpeech { return "Finish dictation to send this prompt." }
        if store.currentDraft.hasMarkedText { return "Finish editing the current word." }
        guard ComposerPrompt.canSubmit(text: store.dispatchPrompt, attachments: store.composerAttachments) else {
            return "Write a prompt or attach a file."
        }
        return nil
    }

    private var isConnected: Bool { store.isConnected }
    private var connectionSubtitle: String { store.connectionSubtitle }

    // MARK: - The box

    @ViewBuilder
    private var surface: some View {
        let box = VStack(alignment: .leading, spacing: 8) {
            promptRow
                .simultaneousGesture(TapGesture().onEnded { onCompose?() })
            if store.dispatchPrompt.isEmpty && !store.speech.isRecordingOpen {
                Text(TranscriptActions.recordingHint)
                    .font(VaporFont.regular(11.5))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, Self.promptTextLeading)
            }
            if store.speech.phase == .listening, !store.speech.isHold,
               store.speechComposerID == composerID || store.speech.continuesInBackground {
                let keepsRecording = store.speech.continuesInBackground
                HStack(spacing: 6) {
                    Button(keepsRecording ? "Pause on app switch" : "Keep recording in other apps") {
                        store.setBackgroundRecording(!keepsRecording)
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .accessibilityValue(keepsRecording ? "Background recording on" : "Background recording off")
                    if keepsRecording {
                        Text("Background recording on")
                            .font(VaporFont.regular(11))
                            .foregroundStyle(VaporTheme.inkMuted)
                    }
                }
            }
            TranscriptActions(draft: store.currentDraft, recording: store.activeTranscript)
            controlRow(speech: store.speech)
        }
        .padding(.horizontal, VaporTheme.horizontalMargin)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        // The whole box is the prompt: a click on its margin or its mark puts the cursor
        // in the text.
        .contentShape(Rectangle())
        .onTapGesture {
            store.promptFocusRequest &+= 1
        }

        switch style {
        case .flush:
            VStack(spacing: 0) {
                box.background(VaporTheme.fieldBg)
                VaporHairline()
            }
        case .field:
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            box
                .background(shape.fill(VaporTheme.fieldBg))
                .overlay(
                    shape.strokeBorder(
                        isPromptFocused ? VaporTheme.focusRing : VaporTheme.ruleSubtle,
                        lineWidth: isPromptFocused ? 1 : 0.5
                    )
                )
                .padding(.horizontal, VaporTheme.horizontalMargin)
        }
    }

    private var promptRow: some View {
        HStack(alignment: .top, spacing: Self.promptGap) {
            VaporGlyphIcon(glyph: .chevronRight, size: Self.promptMarkWidth)
                .fixedSize()
                .frame(width: Self.promptMarkWidth)
                .foregroundStyle(isPromptFocused || canDispatch ? VaporTheme.accent : VaporTheme.inkSubtle)
                .padding(.top, 2)

            // Grows with its text, takes pasted files, images and long text, and accepts
            // drops. Return makes a new line; the send shortcut dispatches.
            VaporComposer(
                text: $store.dispatchPrompt,
                attachments: composerAttachments,
                placeholder: placeholder,
                isEnabled: true,
                focusRequest: store.promptFocusRequest,
                onFocusChange: { isPromptFocused = $0 },
                onSubmit: { submitDispatch() },
                onNotice: { store.showNotice(VaporNotice(tone: .warning, message: $0)) },
                expandedHeight: expandedHeight,
                trailingInset: VaporTheme.horizontalMargin,
                beforeReplacingDraft: store.currentDraft.checkpointBeforeReplacement,
                speech: composerSpeech
            )
            .id(ObjectIdentifier(store.currentDraft))
        }
        .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
    }

    // spec[impl ui.button.effect] spec[impl ui.action.primary]
    /// Hide the shortcut before wrapping. Keep idle tools beside the microphone.
    /// A recording or access hint needs that space for the clock and controls.
    func controlRow(speech: SpeechControl) -> some View {
        ViewThatFits(in: .horizontal) {
            if isConnected { controlLine(shortcut: true, speech: speech) }
            controlLine(shortcut: false, speech: speech)
            if speech.isRecordingOpen || store.speechHint != nil {
                VStack(spacing: 6) {
                    HStack(spacing: 4) {
                        destination
                        Spacer(minLength: 4)
                        promptTools
                    }
                    HStack(spacing: 4) {
                        speechControl(speech)
                        Spacer(minLength: 0)
                        sendButton
                    }
                }
            } else {
                wrappedTools(sendBesideModel: false, speech: speech)
                // Text labels can take the full row when the icon font is unavailable.
                wrappedTools(sendBesideModel: true, speech: speech)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func wrappedTools(sendBesideModel: Bool, speech: SpeechControl) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                destination
                Spacer(minLength: 4)
                if sendBesideModel { sendButton }
            }
            HStack(spacing: 4) {
                promptTools
                speechControl(speech).fixedSize()
                Spacer(minLength: 4)
                if !sendBesideModel { sendButton }
            }
        }
    }

    private func controlLine(shortcut: Bool, speech: SpeechControl) -> some View {
        HStack(spacing: 4) {
            destination
            Spacer(minLength: 4)
            promptTools
            speechControl(speech)
            if shortcut {
                VaporKeycapGroup(VaporShortcut.dispatch)
                    .fixedSize()
                    .opacity(canDispatch ? 1 : 0.45)
                    .padding(.leading, 6)
                    .accessibilityHidden(true)
            }
            sendButton
        }
    }

    @ViewBuilder
    private var destination: some View {
        if isConnected {
            providerPicker
        } else {
            Text(connectionSubtitle)
                .font(VaporFont.regular(11.5))
                .foregroundStyle(VaporTheme.inkMuted)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private var promptTools: some View {
        HStack(spacing: 4) {
            Button {
                if style == .flush {
                    store.expandedPrompt = true
                    store.openMainWindow(pane: .newSession)
                } else {
                    store.expandedPrompt.toggle()
                }
                store.promptFocusRequest &+= 1
            } label: {
                VaporGlyphIcon(glyph: expandedHeight == nil ? .window : .chevronDown, size: 14)
            }
            .buttonStyle(VaporToolButtonStyle(side: Self.controlHeight))
            .accessibilityLabel(expandedHeight == nil ? "Expand prompt" : "Collapse prompt")
            .help(expandedHeight == nil ? "Expand prompt" : "Collapse prompt")
            .accessibilityIdentifier("vapor.prompt.expand")

            VaporActionLabel(.attach, at: .compactToolbar, hint: "Choose files, paste, or drop them on the prompt.",
                             disabledReason: attachmentDisabledReason)
                .toolButton(side: Self.controlHeight, iconSize: 14, perform: chooseAttachments)
                .accessibilityIdentifier("vapor.dispatch.attach")
        }
        .fixedSize()
    }

    private func speechControl(_ speech: SpeechControl) -> some View {
        SpeechControlButton(
            control: speech,
            hint: store.speechHint,
            levels: store.dictationLevels,
            isEnabled: true,
            onPress: { store.toggleSpeech(from: composerID) },
            onFinish: { store.finishSpeech() }
        )
        .layoutPriority(2)
    }

    private var sendButton: some View {
        let send = VaporActionLabel.sendPrompt(disabledReason: Self.sendDisabledReason(store))
        let primary = VaporAction.primary([(.send, send.isEnabled)])
        return send.button(perform: submitDispatch)
            .buttonStyle(VaporActionButtonStyle(variant: send.variant(primary: primary)))
            .fixedSize()
            .accessibilityIdentifier("vapor.dispatch.send")
            .padding(.leading, 2)
    }

    private var providerPicker: some View {
        let provider = store.selectedProvider ?? store.modelPreference.choice.provider
        let label = store.selectedProvider?.displayName ?? store.modelPreference.label
        return Button { store.openModelPicker(in: overlayCoordinator) } label: {
            HStack(spacing: 5) {
                if let provider { VaporProviderIcon(provider: provider, size: 12, tint: VaporTheme.providerColor(provider)) }
                Text(label).font(VaporFont.regular(11.5)).lineLimit(1)
                VaporGlyphIcon(glyph: .chevronDown, size: 12).foregroundStyle(VaporTheme.inkMuted)
            }
            .padding(.horizontal, 8).frame(height: Self.controlHeight)
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Model, " + label)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("vaporPanel")) } action: { overlayCoordinator.modelPickerAnchor = $0 }
        .accessibilityIdentifier("vapor.dispatch.model")
        .help(VaporShortcut.modelPicker.labelling("Choose a model"))
        .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
    }

    private var canDispatch: Bool {
        Self.canDispatch(store)
    }

    /// Attachments are sent as paths on this Mac. An agent started by a daemon on another
    /// machine cannot open them.
    private var attachmentsReachTheAgent: Bool {
        store.connectionMode.isLocalLoopback
    }

    private var attachmentDisabledReason: String? {
        guard attachmentsReachTheAgent else { return Self.remoteAttachmentNotice }
        guard isConnected else { return "Reconnect to attach files." }
        return store.isChoosingFiles ? "Finish choosing files." : nil
    }

    private static let remoteAttachmentNotice =
        "Attachments need a daemon on this Mac: an agent on another machine cannot open these files"

    /// The prompt's attachments. Files pasted or dropped while the daemon is on another
    /// machine are refused with the reason instead of being sent as paths that lead nowhere.
    private var composerAttachments: Binding<[ComposerAttachment]> {
        Binding(
            get: { store.composerAttachments },
            set: { updated in
                if updated.count > store.composerAttachments.count, !attachmentsReachTheAgent {
                    store.showNotice(VaporNotice(tone: .warning, message: Self.remoteAttachmentNotice))
                    return
                }
                store.composerAttachments = updated
            }
        )
    }

    /// Opens the system file chooser and attaches what was picked. The panel is kept open
    /// while the chooser is up, and the prompt takes focus again afterwards.
    private func chooseAttachments() {
        guard !store.isChoosingFiles, attachmentsReachTheAgent else { return }
        let chooser = NSOpenPanel()
        // Above the floating panel, which would otherwise cover part of the file list.
        chooser.level = .modalPanel
        chooser.canChooseFiles = true
        chooser.canChooseDirectories = true
        chooser.allowsMultipleSelection = true
        chooser.prompt = "Attach"
        chooser.message = "Attach files, images or folders to the prompt"
        store.attachmentChooser = chooser
        let host = NSApp.keyWindow
        NSApp.activate(ignoringOtherApps: true)
        chooser.begin { response in
            Task { @MainActor in
                store.attachmentChooser = nil
                if response == .OK {
                    let picked = ComposerAttachmentStore.importFileURLs(chooser.urls)
                    for attachment in picked
                    where !store.composerAttachments.contains(where: { $0.path == attachment.path }) {
                        store.composerAttachments.append(attachment)
                    }
                }
                // The chooser held the keyboard. Give it back to the window it was opened
                // from, then to the prompt, if that window is still up.
                if let host, host.isVisible {
                    host.makeKey()
                }
                if isConnected {
                    store.promptFocusRequest &+= 1
                }
            }
        }
    }

    /// Command-Return or the send button. While listening, the spoken text goes in first.
    private func submitDispatch() {
        store.sendPrompt()
    }

    private var composerSpeech: ComposerSpeech {
        ComposerSpeech(
            draft: store.currentDraft,
            composerID: composerID,
            control: store.speech,
            insertion: store.speechInsertion,
            ownerID: store.speechComposerID,
            caption: store.dictationLevelLow ? TranscriptActions.lowInputHint : store.dictationPreviewText,
            levels: store.dictationLevels,
            onToggle: { store.toggleSpeech(from: $0) },
            onHoldBegan: { store.speechHoldBegan(from: $0) },
            onHoldEnded: { store.speechHoldEnded(send: $0) },
            onTyped: { store.speechTyped() },
            onFocus: { store.speechComposerFocused($0) },
            onFocusLost: { store.enforceSpeechOwner() },
            onInserted: { store.speechInserted($0) },
            onApplied: { store.speechApplied($0) },
            onRegister: { store.registerSpeechComposer($0, window: $1) },
            onUnregister: { store.unregisterSpeechComposer($0, token: $1) }
        )
    }
}

struct CappedWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let cappedWidth = min(proposal.width ?? maxWidth, maxWidth)
        let ideal = subview.sizeThatFits(ProposedViewSize(width: cappedWidth, height: proposal.height))
        return CGSize(width: min(ideal.width, cappedWidth), height: ideal.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

extension PoolStore {
    func openModelPicker(in coordinator: VaporOverlayCoordinator) {
        if coordinator.modelPicker != nil { coordinator.dismiss(); return }
        let destination = client
        let host = state.selectedHostId ?? (state.hosts.count == 1 ? state.hosts[0].hostId : nil)
        coordinator.showModelPicker(preference: Binding(get: { self.modelPreference }, set: { self.modelPreference = $0 })) {
            guard self.allowConnections, !destination.mode.isCloudRelay || host != nil else { return nil }
            do {
                let meta = try await destination.fetchFeatures(hostId: host)
                return meta?.features.contains("dispatch-model-selection") == true
            } catch { return nil }
        }
    }
}
