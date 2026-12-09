import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// The prompt, the project and client pickers, attach and send: where a new session starts.
/// Shared by the menu bar panel and the main window, over the one draft in the store.
struct DispatchBar: View {
    static let providers: [ProviderKind] = [.claude, .codex, .antigravity]
    @Bindable var store: PoolStore
    let overlayCoordinator: VaporOverlayCoordinator
    var placeholder: String = "Dispatch a session..."
    /// The rule under the bar that separates it from a list below.
    var showsRule = true
    @State private var isPromptFocused = false
    /// This bar's composer, so the speech control acts on the prompt beside it.
    @State private var composerID = UUID()

    var body: some View {
        topCommandArea
            // A short panel shrinks the list below, never this. Squeezed, the field's border
            // closes in on its text and the attachments draw over the pickers.
            .fixedSize(horizontal: false, vertical: true)
    }

    /// True when the draft can be sent now.
    static func canDispatch(_ store: PoolStore) -> Bool {
        store.isConnected && !store.isBusy
            && ComposerPrompt.canSubmit(text: store.dispatchPrompt, attachments: store.composerAttachments)
    }

    private var isConnected: Bool { store.isConnected }
    private var connectionSubtitle: String { store.connectionSubtitle }

    // MARK: - Top Command / Dispatch Area (Strict 14pt Horizontal Symmetry)

    private var topCommandArea: some View {
        let projectActive = store.state.filteredProjects.first(where: { $0.name == store.selectedProject })?.activeRexSession ?? false
        let providerColor = VaporTheme.providerColor(store.selectedProvider)

        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                // Compact recessed `#1c1c1c` dispatch input (`32pt`-min, `6.5pt` radius)
                HStack(alignment: .top, spacing: 7) {
                    VaporGlyphIcon(glyph: .chevronRight, size: 12)
                        .foregroundStyle(isPromptFocused || canDispatch ? VaporTheme.accent : VaporTheme.inkSubtle)
                        .padding(.top, 2)

                    // Grows with its text, takes ⌘V of files, images and long text, and
                    // accepts drops; Return makes a new line and ⌘↩ dispatches.
                    VaporComposer(
                        text: $store.dispatchPrompt,
                        attachments: composerAttachments,
                        placeholder: placeholder,
                        isEnabled: isConnected,
                        canSubmit: canDispatch,
                        focusRequest: store.promptFocusRequest,
                        onFocusChange: { isPromptFocused = $0 },
                        onSubmit: { submitDispatch() },
                        onNotice: { store.showNotice(VaporNotice(tone: .warning, message: $0)) },
                        speech: composerSpeech
                    )
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                // The whole box is the prompt: a click on its margin or its mark puts the
                // cursor in the text.
                .contentShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                .onTapGesture {
                    store.promptFocusRequest &+= 1
                }
                .background(
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .fill(VaporTheme.fieldBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .strokeBorder(
                            isPromptFocused ? VaporTheme.focusRing : VaporTheme.ruleSubtle,
                            lineWidth: isPromptFocused ? 1 : 0.5
                        )
                )

                // Compact `24pt` control row underneath — project pill capped at 140pt so right icons never shift
                HStack(spacing: 5) {
                    if isConnected {
                        CappedWidthLayout(maxWidth: 150) {
                            VaporMenuTrigger(
                                id: "dispatch.project",
                                coordinator: overlayCoordinator,
                                minWidth: ProjectPickerMenu.minWidth,
                                maxWidth: ProjectPickerMenu.maxWidth,
                                alignment: .leading,
                                accessibilityId: "vapor.dispatch.project",
                                search: ProjectPickerMenu.search(store: store),
                                items: { ProjectPickerMenu.items(store: store, query: "") }
                            ) { isOpen, isHovered in
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(store.selectedProject == nil ? VaporTheme.inkSubtle : (projectActive ? VaporTheme.ok : VaporTheme.inkMuted))
                                        .frame(width: 5.5, height: 5.5)
                                    Text(store.selectedProject ?? "Auto")
                                        .font(VaporFont.regular(11.5))
                                        .foregroundStyle(isOpen || isHovered ? VaporTheme.ink : VaporTheme.ink.opacity(0.88))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    VaporGlyphIcon(glyph: .chevronDown, size: 12)
                                        .foregroundStyle(isOpen ? VaporTheme.ink : VaporTheme.inkMuted)
                                }
                                .padding(.horizontal, 8.5)
                                .padding(.vertical, 4.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isOpen ? VaporTheme.tabActiveBg : (isHovered ? VaporTheme.rowHover : VaporTheme.fieldBg))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(
                                            isOpen ? VaporTheme.focusRing : (isHovered ? VaporTheme.rule : VaporTheme.ruleSubtle),
                                            lineWidth: 0.5
                                        )
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .help(
                                    store.selectedProject.map { "Project: \($0)" }
                                        ?? "Project: Auto — chosen from an @name in the prompt, or from what the prompt is about"
                                )
                            }
                        }

                        VaporMenuTrigger(
                            id: "dispatch.provider",
                            coordinator: overlayCoordinator,
                            minWidth: 140,
                            maxWidth: 184,
                            alignment: .leading,
                            accessibilityId: "vapor.dispatch.provider",
                            items: {
                                Self.providers.map { provider in
                                    VaporMenuItem(
                                        id: "provider.\(provider.rawValue)",
                                        title: provider.displayName,
                                        providerIcon: provider,
                                        isSelected: store.selectedProvider == provider,
                                        accessibilityId: "vapor.dispatch.provider.\(provider.rawValue)",
                                        action: { store.selectedProvider = provider }
                                    )
                                }
                            }
                        ) { isOpen, isHovered in
                            HStack(spacing: 5.5) {
                                VaporProviderIcon(
                                    provider: store.selectedProvider,
                                    size: 12,
                                    tint: providerColor
                                )
                                Text(store.selectedProvider.displayName)
                                    .font(VaporFont.regular(11.5))
                                    .foregroundStyle(isOpen || isHovered ? VaporTheme.ink : VaporTheme.ink.opacity(0.88))
                                    .lineLimit(1)
                                VaporGlyphIcon(glyph: .chevronDown, size: 12)
                                    .foregroundStyle(isOpen ? VaporTheme.ink : VaporTheme.inkMuted)
                            }
                            .padding(.horizontal, 8.5)
                            .padding(.vertical, 4.5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isOpen ? VaporTheme.tabActiveBg : (isHovered ? VaporTheme.rowHover : VaporTheme.fieldBg))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(
                                        isOpen ? VaporTheme.focusRing : (isHovered ? VaporTheme.rule : VaporTheme.ruleSubtle),
                                        lineWidth: 0.5
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .fixedSize()
                        .layoutPriority(1)
                    } else {
                        Text(connectionSubtitle)
                            .font(VaporFont.regular(11.5))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 2) {
                        Button {
                            chooseAttachments()
                        } label: {
                            VaporGlyphIcon(glyph: .paperclip, size: 14)
                        }
                        .buttonStyle(VaporToolButtonStyle())
                        .disabled(!isConnected || !attachmentsReachTheAgent || store.isChoosingFiles)
                        .help(
                            attachmentsReachTheAgent
                                ? "Attach files or images (or paste, or drop them on the prompt)"
                                : Self.remoteAttachmentNotice
                        )
                        .accessibilityLabel("Attach files")
                        .accessibilityIdentifier("vapor.dispatch.attach")

                        Button {
                            submitDispatch()
                        } label: {
                            VaporGlyphIcon(glyph: .send, size: 14)
                                .foregroundStyle(canDispatch ? VaporTheme.panelBg : VaporTheme.inkSubtle)
                                .frame(width: 24, height: 24)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(canDispatch ? VaporTheme.ink : VaporTheme.fieldBg)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(!canDispatch)
                        .help("Dispatch (⌘↩)")
                        .accessibilityLabel("Dispatch")
                        .accessibilityIdentifier("vapor.dispatch.send")
                        .padding(.leading, 4)
                    }
                    .fixedSize()
                    .layoutPriority(1)

                    // The speech control sits at the row's right end and widens leftward in place.
                    SpeechControlButton(
                        control: store.speech,
                        hint: store.speechHint,
                        levels: store.dictationLevels,
                        isEnabled: isConnected,
                        onPress: { store.toggleSpeech(from: composerID) },
                        onFinish: { store.finishSpeech() }
                    )
                    .fixedSize()
                    .layoutPriority(2)
                    .padding(.leading, 6)
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, VaporTheme.horizontalMargin)
            .padding(.top, 10)
            .padding(.bottom, 8)

            if showsRule {
                VaporHairline()
            }
        }
    }

    private var canDispatch: Bool {
        Self.canDispatch(store)
    }

    /// Attachments are sent as paths on this Mac. An agent started by a daemon on another
    /// machine cannot open them.
    private var attachmentsReachTheAgent: Bool {
        store.connectionMode.isLocalLoopback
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
            composerID: composerID,
            control: store.speech,
            insertion: store.speechInsertion,
            ownerID: store.speechComposerID,
            caption: store.dictationPreviewText,
            levels: store.dictationLevels,
            onToggle: { store.toggleSpeech(from: $0) },
            onHoldBegan: { store.speechHoldBegan(from: $0) },
            onHoldEnded: { store.speechHoldEnded(send: $0) },
            onTyped: { store.speechTyped() },
            onFocus: { store.speechComposerFocused($0) },
            onFocusLost: { store.enforceSpeechOwner() },
            onInserted: { store.speechInserted($0) },
            onApplied: { store.speechApplied($0) },
            onRegister: { store.registerSpeechComposer($0, isKeyAndVisible: $1) },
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
