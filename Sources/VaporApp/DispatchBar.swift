// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// One type size and weight for all the tools, independent of the larger click target.
enum PromptToolIcon: String, View {
    case expand = "arrow.up.left.and.arrow.down.right"
    case collapse = "arrow.down.right.and.arrow.up.left"
    case history = "clock.arrow.circlepath"
    case attach = "plus"
    case microphone = "mic"
    case warning = "exclamationmark.triangle"

    var body: some View {
        Image(systemName: rawValue)
            .font(.system(size: VaporComposerMetrics.fontSize, weight: .regular))
            .accessibilityHidden(true)
    }
}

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
    static let controlHeight: CGFloat = 28
    private static let promptMarkWidth: CGFloat = 12
    private static let promptGap: CGFloat = 7
    /// Match the first glyph, including TextKit's padding inside the text container.
    static let promptTextLeading = promptMarkWidth + promptGap + VaporComposerMetrics.lineFragmentPadding

    @Bindable var store: PoolStore
    let overlayCoordinator: VaporOverlayCoordinator
    var placeholder: String = "What should the agent do?"
    var style: Style = .flush
    var shortcutController: PanelShortcutController = .shared
    var expanded = false
    var showingHistory = false
    var toggleHistory: (() -> Void)?
    var toggleExpansion: (() -> Void)?
    var onCompose: (() -> Void)?
    var browseSessions: (() -> Void)?
    @State private var isPromptFocused = false
    /// This bar's composer, so the speech control acts on the prompt beside it.
    @State var composerID = UUID()
    var displayedRoute: PoolStore.PromptRoute?
    private var route: PoolStore.PromptRoute { displayedRoute ?? store.promptRoute }

    var body: some View {
#if DEBUG
        let _ = SessionGridMeasurement.active?.recordComposer()
#endif
        VStack(alignment: .leading, spacing: 4) {
            surface
            if store.currentDraft.storageUnavailable {
                Text("Draft recovery is unavailable. Copy your prompt before leaving.").font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
            }
        }
            // A short panel shrinks the list below, never this. Squeezed, the attachments
            // draw over the controls.
            .fixedSize(horizontal: false, vertical: !expanded)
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

    static func sendDisabledReason(_ store: PoolStore, route: PoolStore.PromptRoute? = nil) -> String? {
        let route = route ?? store.promptRoute
        guard route.connected else { return "Connect to a Mac to send this prompt." }
        if store.isBusy { return "Wait for the current request to finish." }
        if store.finishingMeeting { return "Wait for the meeting transcript to finish." }
        if store.meetingCapture != nil { return "Stop the meeting before sending a prompt." }
        if store.speechInsertion != nil || store.currentDraft.hasUnfinishedSpeech { return "Finish dictation to send this prompt." }
        if store.currentDraft.hasMarkedText { return "Finish editing the current word." }
        if let problem = store.destinationProblem(for: route) { return problem }
        guard ComposerPrompt.canSubmit(text: store.dispatchPrompt, attachments: store.composerAttachments) else {
            return "Write a prompt or attach a file."
        }
        return nil
    }

    private var isConnected: Bool { route.connected }

    // MARK: - The box

    @ViewBuilder
    private var surface: some View {
        let box = VStack(alignment: .leading, spacing: 8) {
            promptRow
                .simultaneousGesture(TapGesture().onEnded { onCompose?() })
            // spec[impl app.notes.transcribe]
            if store.speech.phase == .listening, !store.speech.isHold, store.meetingCapture == nil,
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
            let notes = store.meetingNotes(style == .flush ? .menu : .mac)
            if notes != nil || store.currentDraft.meeting.hasWords || store.meetingCapture != nil {
                MeetingControls(meeting: store.currentDraft.meeting, busy: store.speech.isRecordingOpen,
                                recording: store.meetingCapture != nil && !store.finishingMeeting,
                                finishing: store.finishingMeeting,
                                start: { store.recordMeeting(from: composerID) },
                                stop: { store.finishSpeech() })
                    .environment(\.meetingNotes, notes)
            }
            if !store.currentDraft.meeting.hasWords && store.meetingCapture == nil {
                TranscriptActions(draft: store.currentDraft, recording: store.activeTranscript)
                    .environment(\.meetingNotes, store.speech.isMicrophoneOpen ? nil : notes)
            }
            controlRow(speech: store.speech)
            if route.connected, let issue = store.relayDestinationProblem(for: route) {
                Text(verbatim: issue)
                    .font(VaporFont.reading(11.5))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, VaporTheme.horizontalMargin)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Let the editor and tools handle their own clicks. Only bare margins request focus.
        .background {
            Color.clear.contentShape(Rectangle()).onTapGesture { store.promptFocusRequest &+= 1 }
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
                takeFocus: { store.takePromptFocus($0, menu: style == .flush) },
                onFocusChange: { isPromptFocused = $0 },
                onSubmit: submitDispatch,
                onNotice: { store.showNotice(VaporNotice(tone: .warning, message: $0)) },
                expanded: expanded,
                minimumHeight: style == .flush ? 2 * VaporComposerMetrics.lineHeight : 54,
                trailingInset: VaporTheme.horizontalMargin,
                beforeReplacingDraft: store.currentDraft.checkpointBeforeReplacement,
                speech: composerSpeech
            )
            .id(ObjectIdentifier(store.currentDraft))
            .overlay(alignment: .topTrailing) {
                if style == .flush, store.dispatchPrompt.isEmpty, store.composerAttachments.isEmpty,
                   !store.currentDraft.hasMarkedText, store.speech.phase == .idle {
                    // TextKit draws the placeholder. Reserve its full width so the hint
                    // disappears first when a long shortcut would cover the question.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            Text(verbatim: placeholder).font(Font(VaporComposerMetrics.font)).hidden()
                                .allowsHitTesting(false)
                            if let chord = shortcutController.state.openingChord {
                                VaporKeycapGroup(chord)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel("Open Vapor from any app with \(chord.spoken)")
                                    .accessibilityIdentifier("vapor.dispatch.shortcut")
                                    .allowsHitTesting(false)
                            } else if !shortcutController.hasSavedChoice || shortcutController.state.failure != nil {
                                Button("Set shortcut") { store.onNavigate?(.settings(.general)) }
                                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                                    .accessibilityIdentifier("vapor.dispatch.setShortcut")
                            }
                        }
                        .fixedSize()
                        Color.clear.frame(width: 0, height: 0).allowsHitTesting(false)
                    }
                    .frame(height: VaporComposerMetrics.lineHeight)
                    .padding(.horizontal, VaporComposerMetrics.lineFragmentPadding)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
    }

    // spec[impl ui.button.effect] spec[impl ui.action.primary]
    /// Idle tools stay beside the microphone. A recording needs room for the clock.
    func controlRow(speech: SpeechControl) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 1) {
                destination
                Spacer(minLength: 4)
                if let browseSessions, isPromptFocused, !expanded, !speech.isRecordingOpen {
                    ViewThatFits(in: .horizontal) {
                        Button(action: browseSessions) {
                            VaporShortcutHint(VaporShortcut.escape, label: "Browse sessions")
                                .fixedSize().frame(height: Self.controlHeight).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Browse sessions")
                        .accessibilityHint("Leave the prompt and keep the draft.")
                        .accessibilityIdentifier("vapor.prompt.browse")
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
                promptTools
                speechControl(speech)
                sendButton
            }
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
                VStack(alignment: .leading, spacing: 6) {
                    destination
                    HStack(spacing: 1) {
                        promptTools
                        speechControl(speech).fixedSize()
                        Spacer(minLength: 4)
                        sendButton
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var destination: some View {
        if isConnected {
            providerPicker
        } else {
            Button("Open offline chat") { store.openLocalChat(inMenu: style == .flush) }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                .accessibilityIdentifier("vapor.dispatch.offline")
                .accessibilityHint("Open a separate chat on this Mac. This prompt stays here.")
                .vaporActionHint("Keep this draft and chat on this Mac", id: "vapor.prompt.hint.offline", in: overlayCoordinator)
        }
    }

    private var promptTools: some View {
        let title = expanded ? "Collapse prompt" : "Expand prompt"
        let history = style == .flush ? store.browsingPromptHistory : showingHistory
        let attachment = VaporActionLabel(.attach, at: .compactToolbar,
                                          hint: "Choose files, images, or folders.", disabledReason: attachmentDisabledReason,
                                          glyphAvailable: true)
        return HStack(spacing: 1) {
            Button {
                if let toggleExpansion { toggleExpansion() }
                else {
                    store.onNavigate?(.write(.expanded))
                }
            } label: {
                expanded ? PromptToolIcon.collapse : PromptToolIcon.expand
            }
            .buttonStyle(VaporToolButtonStyle(side: Self.controlHeight))
            .accessibilityLabel(title)
            .accessibilityIdentifier("vapor.prompt.expand")
            .vaporActionHint(title, id: "vapor.prompt.hint.expand", in: overlayCoordinator)

            Button {
                if let toggleHistory { toggleHistory() }
                else if history { store.browsingPromptHistory = false }
                else { store.browsePromptHistory() }
            } label: {
                PromptToolIcon.history
                    .foregroundStyle(history ? VaporTheme.accent : VaporTheme.inkMuted)
            }
            .buttonStyle(VaporToolButtonStyle(side: Self.controlHeight))
            .accessibilityLabel("Recent prompts")
            .accessibilityAddTraits(history ? .isSelected : [])
            .accessibilityIdentifier("vapor.prompt.history")
            .vaporActionHint(history ? "Hide recent prompts" : "Recent prompts", id: "vapor.prompt.hint.history", in: overlayCoordinator)

            Button(action: chooseAttachments) {
                PromptToolIcon.attach
            }
            .buttonStyle(VaporToolButtonStyle(side: Self.controlHeight))
            .disabled(!attachment.isEnabled)
            .accessibilityLabel(attachment.name)
            .accessibilityHint(attachment.hint)
            .accessibilityIdentifier("vapor.dispatch.attach")
            .vaporActionHint(attachmentDisabledReason ?? "Attach files or folders", id: "vapor.prompt.hint.attach", in: overlayCoordinator)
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
        .vaporActionHint(speech.phase == .idle ? SpeechControlWords.idleTooltip + "\n" + TranscriptActions.recordingHint
                         : SpeechControlWords.label(speech),
                         id: "vapor.prompt.hint.speech", in: overlayCoordinator)
        .layoutPriority(2)
    }

    private var sendButton: some View {
        let send = VaporActionLabel.sendPrompt(disabledReason: Self.sendDisabledReason(store, route: route))
        let primary = VaporAction.primary([(.send, send.isEnabled)])
        return Button(action: submitDispatch) { send.content() }
            .disabled(!send.isEnabled)
            .accessibilityLabel(send.name)
            .accessibilityHint(send.hint)
            .vaporActionHint(send.tooltip, id: "vapor.prompt.hint.send", in: overlayCoordinator)
            .buttonStyle(VaporActionButtonStyle(variant: send.variant(primary: primary)))
            .fixedSize()
            .accessibilityIdentifier("vapor.dispatch.send")
            .padding(.leading, 6)
    }

    private var providerPicker: some View {
        let provider = store.selectedProvider ?? store.modelPreference.choice.provider
        let label = store.selectedProvider?.displayName ?? store.modelPreference.label
        return Button { store.openModelPicker(in: overlayCoordinator, inMenu: style == .flush) } label: {
            HStack(spacing: 5) {
                if let provider { VaporProviderIcon(provider: provider, size: 12, tint: VaporTheme.providerColor(provider)) }
                Text(label).font(VaporFont.regular(12.5)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(VaporTheme.inkMuted)
            }
            .padding(.horizontal, 8).frame(height: Self.controlHeight)
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .vaporMenuKeys(overlayCoordinator) { store.openModelPicker(in: overlayCoordinator, inMenu: style == .flush) }
        .accessibilityLabel("Model, " + label)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("vaporPanel")) } action: { overlayCoordinator.modelPickerAnchor = $0 }
        .accessibilityIdentifier("vapor.dispatch.model")
        .vaporActionHint(VaporShortcut.modelPicker.labelling("Choose a model"), id: "vapor.prompt.hint.model", in: overlayCoordinator)
        .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
    }

    private var canDispatch: Bool {
        Self.sendDisabledReason(store, route: route) == nil
    }

    /// Attachments are sent as paths on this Mac. An agent started by a daemon on another
    /// machine cannot open them.
    private var attachmentsReachTheAgent: Bool {
        store.connectionMode.isLocalLoopback
    }

    private var attachmentDisabledReason: String? {
        guard attachmentsReachTheAgent else { return PoolStore.remoteAttachmentNotice }
        guard isConnected else { return "Reconnect to attach files." }
        return store.isChoosingFiles ? "Finish choosing files." : nil
    }

    /// The prompt's attachments. Files pasted or dropped while the daemon is on another
    /// machine are refused with the reason instead of being sent as paths that lead nowhere.
    var composerAttachments: Binding<[ComposerAttachment]> {
        let target = store.attachmentTarget(for: route)
        return Binding(
            get: { store.composerAttachments },
            set: { updated in
                guard store.attachmentTarget == target else { return }
                if updated.count > store.composerAttachments.count, !attachmentsReachTheAgent {
                    store.showNotice(VaporNotice(tone: .warning, message: PoolStore.remoteAttachmentNotice))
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
        let target = store.attachmentTarget
        let host = NSApp.keyWindow
        NSApp.activate(ignoringOtherApps: true)
        chooser.begin { response in
            Task { @MainActor in
                guard store.attachmentChooser === chooser else { return }
                store.attachmentChooser = nil
                guard store.attachmentTarget == target, attachmentsReachTheAgent else { return }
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
                if store.isConnected {
                    store.promptFocusRequest &+= 1
                }
            }
        }
    }

    /// Command-Return or the send button. While listening, the spoken text goes in first.
    private var submitDispatch: () -> Void {
        let displayed = route
        let document = store.currentDraft.editorState.documentID
        return { [weak store] in store?.sendPrompt(showing: displayed, document: document) }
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
    func openLocalChat(inMenu: Bool) {
        guard inMenu else { onOpenLocalWindow?(); return }
        guard DispatchBar.canRecoverDraft(self) else {
            showNotice(VaporNotice(tone: .warning, message: "Finish editing or recording before opening offline chat."))
            return
        }
        browsingPromptHistory = false
        localChat.showsPanel = true
    }

    func leaveLocalChat() {
        localChat.confirmsClear = false
        localChat.showsPanel = false
        promptFocusRequest &+= 1
    }

    func openModelPicker(in coordinator: VaporOverlayCoordinator, inMenu: Bool = false, settingsFrame: CGRect? = nil) {
        if coordinator.modelPicker != nil { coordinator.dismiss(); return }
        let destination = client
        let host = state.selectedHostId ?? (state.hosts.count == 1 ? state.hosts[0].hostId : nil)
        let preference = Binding(get: { self.modelPreference }, set: { self.modelPreference = $0 })
        let local: (@MainActor () -> Void)? = if settingsFrame == nil {
            { self.openLocalChat(inMenu: inMenu) }
        } else { nil }
        coordinator.showModelPicker(preference: preference, sourceFrame: settingsFrame, openLocal: local) {
            guard self.isConnected, self.allowConnections, !destination.mode.isCloudRelay || host != nil else { return nil }
            do {
                let meta = try await destination.fetchFeatures(hostId: host)
                return meta?.features.contains("dispatch-model-selection") == true
            } catch { return nil }
        }
    }
}

/// The key window can be behind the menu bar panel. Draw hints in the panel
/// which owns the button, even when AppKit suppresses background tooltips.
private struct VaporActionHint: ViewModifier {
    let title: String
    let id: String
    let coordinator: VaporOverlayCoordinator
    @State private var hovering = false
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering = $0 }
            .task(id: hovering) {
                visible = false
                guard hovering else { return }
                do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
                visible = hovering
            }
            .vaporHoverCard(id: id, coordinator: coordinator, isPresented: hovering && visible) {
                Text(verbatim: title)
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 230, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 6).fill(VaporTheme.fieldBg))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(VaporTheme.rule, lineWidth: 0.5))
                    .accessibilityIdentifier(id)
            }
    }
}

extension View {
    func vaporActionHint(_ title: String, id: String, in coordinator: VaporOverlayCoordinator) -> some View {
        modifier(VaporActionHint(title: title, id: id, coordinator: coordinator))
    }
}
