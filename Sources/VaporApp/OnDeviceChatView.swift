// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporAgents
import VaporMacCore
import VaporUI

/// The menu keeps its composer at the top. In the window, the same editor follows the transcript.
struct OnDeviceChatView: View {
    @Bindable var chat: OnDeviceChat
    let menus: VaporOverlayCoordinator
    var back: (() -> Void)?
    var expand: (() -> Void)?
    @State private var scroll = VaporScrollController()
    @State private var height: CGFloat = 0
    private var compact: Bool { back != nil }
    private var reviewing: Bool { chat.folder?.showsReview == true && chat.folder?.proposal != nil }
    private var choosingFile: Bool { chat.folder?.composing == true || chat.folder?.removal != nil }
    private var showsControls: Bool {
        guard !reviewing, !choosingFile else { return false }
        // Reviewing a proposal and undoing a save only need the selected folder.
        return chat.isReady || chat.folder?.proposal != nil || chat.folder?.undoEntry != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            if compact, showsControls { controls }
            header
            VaporHairline()
            if chat.confirmsClear {
                confirmation
                VaporHairline()
            }
            if let folder = chat.folder, folder.composing {
                OnDeviceFileForm(chat: chat, folder: folder, draft: folder.newFile, compact: compact)
            } else if let folder = chat.folder, let entry = folder.removal {
                OnDeviceRemoveFile(chat: chat, folder: folder, entry: entry, compact: compact)
            } else if let folder = chat.folder, folder.showsReview, let proposal = folder.proposal {
                OnDeviceReview(chat: chat, folder: folder, proposal: proposal, compact: compact, menus: menus)
                    .id(proposal.id)
            } else {
                transcript
            }
            if let feedback = chat.feedback {
                Text(feedback)
                    .font(VaporFont.reading(12))
                    .foregroundStyle(VaporTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .vaporPageMargin(compact ? .compact : .regular)
                    .padding(.vertical, 8)
                    .background(VaporTheme.fieldBg)
                    .accessibilityIdentifier("vapor.local.feedback")
            }
            if !compact, showsControls { controls }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(VaporTheme.panelBg)
        .foregroundStyle(VaporTheme.ink)
        .environment(\.markdownLinkPreviews, nil)
        .environment(\.vaporBlobSource, nil)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.local.chat")
        .onAppear {
            if chat.status == nil { chat.refresh() }
            else if chat.isReady { chat.focusEditor() }
        }
    }

    private var transcript: some View {
        VaporSmoothScrollView(controller: scroll) {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(chat.turns) { turn in
                    OnDeviceTurn(turn: turn, model: chat.status?.displayName, chat: chat)
                    VaporHairline(subtle: true)
                }
                if let question = chat.question {
                    OnDeviceAnswer(chat: chat, question: question)
                } else if chat.turns.isEmpty || !chat.isReady || chat.activity == .testing || chat.activity == .stopping {
                    // Recovery belongs next to the latest reply, even in a long chat.
                    OnDeviceSetup(chat: chat)
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
            .vaporPageMargin(compact ? .compact : .regular)
            .padding(.vertical, 14)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                let bottom = scroll.scrollView?.contentView.bounds.maxY ?? 0
                let following = height <= bottom + 28
                height = newHeight
                guard following, !chat.turns.isEmpty || chat.question != nil else { return }
                scroll.reveal(top: max(0, newHeight - 1), bottom: newHeight)
            }
        }
        .onDisappear {
            // Returning from a review creates a fresh viewport. The old height
            // must not make it look as if the reader scrolled back to the start.
            height = 0
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if choosingFile {
                Button("Back", action: chat.leaveFile)
                    .buttonStyle(VaporActionButtonStyle(compact: true))
                    .disabled(chat.activity != .idle)
                    .accessibilityLabel("Back to chat")
                    .accessibilityIdentifier("vapor.local.fileBack")
                    .vaporActionHint(VaporShortcut.escape.labelling("Back to chat"), id: "vapor.local.fileBackHint", in: menus)
            } else if reviewing {
                Button("Back") { chat.folder?.showsReview = false }
                    .buttonStyle(VaporActionButtonStyle(compact: true))
                    .disabled(chat.activity != .idle)
                    .vaporActionHint(VaporShortcut.escape.labelling("Back to chat"), id: "vapor.local.reviewBackHint", in: menus)
                    .accessibilityLabel("Back to chat")
                    .accessibilityIdentifier("vapor.local.reviewBack")
            } else if let back {
                Button(action: back) { Image(systemName: "chevron.backward") }
                    .buttonStyle(VaporToolButtonStyle())
                    .vaporActionHint(VaporShortcut.escape.labelling("Back to sessions"), id: "vapor.local.backHint", in: menus)
                    .accessibilityLabel("Back to sessions")
                    .accessibilityIdentifier("vapor.local.back")
            }
            VStack(alignment: .leading, spacing: 3) {
                if choosingFile {
                    Text(chat.folder?.composing == true ? "New file" : "Undo new file")
                        .font(VaporFont.bold(14))
                } else if reviewing {
                    Text(chat.folder?.proposal?.kind == .created ? "Review new file" : "Review edit")
                        .font(VaporFont.bold(14))
                } else if !compact, let status = chat.status, chat.isReady {
                    LocalModelLabel(modelID: status.modelID, displayName: status.displayName)
                } else {
                    Text("On this Mac").font(VaporFont.bold(14))
                }
                if reviewing {
                    Text((chat.folder?.proposals.count ?? 0) > 1 ? "\(chat.folder?.proposals.count ?? 0) unsaved files" : "Unsaved")
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                } else if choosingFile, let folder = chat.folder {
                    Text(verbatim: folder.location.lastPathComponent)
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                        .lineLimit(1).truncationMode(.middle)
                } else if chat.activity == .testing {
                    Text("Testing offline…").font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                } else if chat.isReady, chat.tested || !chat.turns.isEmpty {
                    Button(action: chat.testOffline) {
                        HStack(spacing: 4) {
                            Text(chat.tested ? "Ready offline" : "Test offline")
                            Image(systemName: "arrow.clockwise").accessibilityHidden(true)
                        }
                        .font(VaporFont.regular(11))
                        .foregroundStyle(chat.tested ? VaporTheme.ok : VaporTheme.ink)
                        .frame(minHeight: 18)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(chat.activity != .idle || chat.chooser != nil || chat.confirmsClear)
                    .accessibilityLabel(chat.tested ? "Ready offline. Test again" : "Test offline")
                    .accessibilityIdentifier(chat.tested ? "vapor.local.verified" : "vapor.local.test")
                    .vaporActionHint("Test a reply without sending this chat", id: "vapor.local.retestHint", in: menus)
                }
            }
            Spacer(minLength: 0)
            if !reviewing, !choosingFile, !chat.turns.isEmpty || !chat.draft.isEmpty || chat.folder != nil {
                Button("New chat") { chat.confirmsClear = true }
                    .buttonStyle(VaporActionButtonStyle(compact: true))
                    .disabled(chat.activity != .idle || chat.confirmsClear || chat.chooser != nil)
                    .accessibilityIdentifier("vapor.local.new")
            }
            if let expand {
                Button(action: expand) { PromptToolIcon.expand }
                    .buttonStyle(VaporToolButtonStyle())
                    .vaporActionHint("Open chat in a window", id: "vapor.local.expandHint", in: menus)
                    .accessibilityLabel("Open chat in a window")
                    .accessibilityIdentifier("vapor.local.expand")
            }
        }
        .frame(minHeight: 36)
        .vaporPageMargin(compact ? .compact : .regular)
        .padding(.vertical, 5)
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(chat.folder == nil ? "Remove this chat and draft from the menu bar and the window?"
                 : "End folder access and remove this chat and its drafts? Saved files stay on disk. This chat’s Undo goes away.")
                .font(VaporFont.reading(13)).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Keep chat") { chat.confirmsClear = false }
                    .buttonStyle(VaporActionButtonStyle(compact: true))
                Button("Remove chat") { chat.confirmsClear = false; chat.startOver() }
                    .buttonStyle(VaporActionButtonStyle(variant: .destructive, compact: true))
                    .accessibilityIdentifier("vapor.local.clear")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vaporPageMargin(compact ? .compact : .regular)
        .padding(.vertical, 10)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let folder = chat.folder {
                OnDeviceFolderTools(chat: chat, folder: folder, menus: menus)
            }
            if chat.isReady { editor }
        }
        // A multi-line notice shortens the scrollable transcript, never the buttons.
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 10)
        .vaporPageMargin(compact ? .compact : .regular)
        .background(VaporTheme.fieldBg)
    }

    private var editor: some View {
        Group {
            VaporComposerTextArea(
                text: $chat.draft, placeholder: chat.folder == nil ? "Message on this Mac" : "Ask about this folder",
                isEnabled: !chat.confirmsClear && chat.chooser == nil,
                focusRequest: chat.focus, onFocusChange: { _ in }, onSubmit: chat.send,
                onAttach: { _ in }, onNotice: { chat.feedback = $0 },
                onWidthChange: { _ in }, onDropTargetChange: { _ in }, destination: .onDevice
            )
            .id(chat.document)
            .frame(height: compact ? 48 : 76)
            HStack(spacing: 8) {
                if chat.omittedEarlierTurns {
                    Text("Using recent messages").font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                } else {
                    VaporShortcutHint(VaporShortcut.dispatch, label: "Send")
                }
                Spacer(minLength: 4)
                if chat.canStartFile {
                    Button("New file…", action: chat.startFile)
                        .buttonStyle(VaporActionButtonStyle(compact: true))
                        .accessibilityHint("Name one file and review its contents before saving.")
                        .accessibilityIdentifier("vapor.local.newFile")
                } else if chat.canChooseFolder {
                    Button("Folder…", action: chat.chooseFolder)
                        .buttonStyle(VaporActionButtonStyle(compact: true))
                        .accessibilityLabel("Choose a folder")
                        .accessibilityHint("Let this chat read source text in a folder you choose.")
                        .accessibilityIdentifier("vapor.local.folder")
                }
                if chat.activity == .answering || chat.activity == .stopping ||
                    (chat.activity == .testing && !chat.turns.isEmpty) {
                    OnDeviceStop(chat: chat)
                } else {
                    Button("Send", action: chat.send)
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                        .disabled(!chat.canSend || chat.confirmsClear)
                        .accessibilityHint(VaporShortcut.dispatch.labelling("Send to this Mac"))
                        .accessibilityIdentifier("vapor.local.send")
                }
            }
        }
    }
}

struct OnDeviceStop: View {
    let chat: OnDeviceChat

    var body: some View {
        Button(chat.activity == .stopping ? "Stopping…" : "Stop", action: chat.stop)
            .buttonStyle(VaporActionButtonStyle())
            .disabled(!chat.canStop)
            .accessibilityIdentifier("vapor.local.stop")
    }
}

private struct OnDeviceTurn: View {
    let turn: OnDeviceChat.Turn
    let model: String?
    let chat: OnDeviceChat
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("You").font(VaporFont.bold(12)).foregroundStyle(VaporTheme.inkMuted)
            Text(verbatim: turn.question).font(VaporFont.reading(14)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            OnDeviceActions(actions: turn.actions)
            if let path = turn.newFile {
                Text(verbatim: "Proposed \(path)")
                    .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                replyHeader
            }
            if !turn.answer.isEmpty { VaporMarkdown(turn.answer) }
            decisions
            if !turn.complete {
                Button("Edit question") { chat.draft = turn.question; chat.focusEditor() }
                    .buttonStyle(VaporActionButtonStyle(compact: true))
                    .disabled(!chat.draft.isEmpty || chat.activity != .idle)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var replyHeader: some View {
        HStack(spacing: 8) {
            Text(turn.complete ? (model ?? "On this Mac") : "Incomplete reply")
                .font(VaporFont.bold(12)).foregroundStyle(VaporTheme.inkMuted)
            Spacer(minLength: 4)
            if !turn.answer.isEmpty {
                Button(copied ? "Copied" : "Copy") {
                    let board = NSPasteboard.general
                    board.prepareForNewContents(with: .currentHostOnly)
                    copied = board.setString(turn.answer, forType: .string)
                }
                .buttonStyle(VaporActionButtonStyle(compact: true))
                .accessibilityLabel("Copy reply")
                .accessibilityIdentifier("vapor.local.copy")
                .task(id: copied) {
                    guard copied else { return }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    copied = false
                }
            }
        }
    }

    private var decisions: some View {
        ForEach(turn.decisions.indices, id: \.self) { index in
            let decision = turn.decisions[index]
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: decision.symbol).accessibilityHidden(true)
                Text(verbatim: decision.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .font(VaporFont.regular(11))
            .foregroundStyle(VaporTheme.inkMuted)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("vapor.local.decision")
        }
    }
}

/// Only this row redraws as tokens arrive. Parse Markdown once the reply finishes.
private struct OnDeviceAnswer: View {
    let chat: OnDeviceChat
    let question: String

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("You").font(VaporFont.bold(12)).foregroundStyle(VaporTheme.inkMuted)
            Text(verbatim: question).font(VaporFont.reading(14)).textSelection(.enabled)
            OnDeviceActions(actions: chat.actions)
            Text(chat.partial.isEmpty ? "Starting reply…" : (chat.status?.displayName ?? "On this Mac"))
                .font(VaporFont.bold(12)).foregroundStyle(VaporTheme.inkMuted)
            if !chat.partial.isEmpty {
                Text(verbatim: chat.partial).font(VaporFont.reading(14))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vapor.local.partial")
            }
        }
    }
}
