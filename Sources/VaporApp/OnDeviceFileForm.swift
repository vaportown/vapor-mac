// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporAgents
import VaporMacCore
import VaporUI

struct OnDeviceFileForm: View {
    let chat: OnDeviceChat
    let folder: OnDeviceFolder
    @Bindable var draft: OnDeviceFileDraft
    let compact: Bool
    @FocusState private var typingPath: Bool
    @State private var focus = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VaporSmoothScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("File path").font(VaporFont.bold(12))
                    TextField("Sources/Settings.swift", text: $draft.path)
                        .textFieldStyle(.plain)
                        .font(VaporFont.code(13))
                        .foregroundStyle(VaporTheme.ink)
                        .focused($typingPath)
                        .padding(9)
                        .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(typingPath ? VaporTheme.inkMuted : .clear))
                        .accessibilityLabel("File path in \(folder.location.lastPathComponent)")
                        .accessibilityIdentifier("vapor.local.filePath")
                        .disabled(chat.activity != .idle)
                        .onSubmit { if !draft.path.isEmpty { focus &+= 1 } }
                    Text("Choose a new name in an existing folder inside \(folder.location.lastPathComponent).")
                        .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Instructions").font(VaporFont.bold(12)).padding(.top, 4)
                    VaporComposerTextArea(
                        text: $draft.instruction, placeholder: "Describe what this file should do",
                        isEnabled: chat.activity == .idle, focusRequest: focus, takeFocus: { $0 > 0 },
                        onFocusChange: { _ in }, onSubmit: chat.proposeFile,
                        onAttach: { _ in }, onNotice: { chat.feedback = $0 },
                        onWidthChange: { _ in }, onDropTargetChange: { _ in }, destination: .onDevice,
                        localInputLabel: "Instructions for the new file"
                    )
                    .frame(height: compact ? 68 : 88)
                    .padding(8)
                    .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                    Text("The local model gets the file type and these instructions. You review the result before saving.")
                        .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity)
                .vaporPageMargin(compact ? .compact : .regular)
                .padding(.vertical, 14)
            }
            VaporHairline()
            HStack {
                if chat.activity == .answering || chat.activity == .stopping {
                    Text("Preparing the file…").font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                    Spacer(minLength: 4)
                    OnDeviceStop(chat: chat)
                } else {
                    VaporShortcutHint(VaporShortcut.dispatch, label: "Suggest")
                    Spacer(minLength: 4)
                    Button("Suggest file", action: chat.proposeFile)
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .disabled(!draft.ready || chat.activity != .idle || !chat.isReady)
                        .accessibilityIdentifier("vapor.local.suggestFile")
                }
            }
            .vaporPageMargin(compact ? .compact : .regular)
            .padding(.vertical, 10)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.local.fileForm")
        .onAppear { typingPath = true }
    }
}

struct OnDeviceRemoveFile: View {
    let chat: OnDeviceChat
    let folder: OnDeviceFolder
    let entry: LocalCodingAction
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VaporSmoothScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Remove this file?").font(VaporFont.bold(14))
                    Text(verbatim: entry.path).font(VaporFont.code(13))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: folder.location.path).font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    VaporHairline(subtle: true)
                    Text("Undo permanently removes the file you created. Vapor will leave it alone if it changed.")
                        .font(VaporFont.reading(13)).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity)
                .vaporPageMargin(compact ? .compact : .regular)
                .padding(.vertical, 16)
            }
            VaporHairline()
            HStack(spacing: 8) {
                Button("Keep file", action: chat.leaveFile)
                    .buttonStyle(VaporActionButtonStyle(compact: true))
                    .accessibilityIdentifier("vapor.local.keepFile")
                Spacer(minLength: 0)
                Button("Remove file") { chat.removeCreatedFile(entry.id) }
                    .buttonStyle(VaporActionButtonStyle(variant: .destructive, compact: true))
                    .accessibilityIdentifier("vapor.local.removeFile")
            }
            .disabled(chat.activity != .idle)
            .vaporPageMargin(compact ? .compact : .regular)
            .padding(.vertical, 10)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.local.confirmRemoval")
    }
}
