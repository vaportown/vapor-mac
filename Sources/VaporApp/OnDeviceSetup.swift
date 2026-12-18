// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporAgents
import VaporUI

struct OnDeviceSetup: View {
    let chat: OnDeviceChat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch chat.activity {
            case .checking:
                title("Checking this Mac…")
            case .downloading:
                download
            case .testing:
                title("Testing an offline reply…")
                description("Vapor loads the model and asks it for one word. The first reply takes longer.")
                if chat.turns.isEmpty || !chat.isReady { OnDeviceStop(chat: chat) }
            case .stopping:
                title("Stopping…")
            case .opening:
                title("Opening the folder…")
            case .editing:
                title("Checking the file…")
            case .idle, .answering:
                if let model = chat.status {
                    setup(model)
                } else {
                    title("Check the local model")
                    retry
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.local.setup")
    }

    @ViewBuilder
    private func setup(_ model: LocalAgentStatus) -> some View {
        let size = ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file)
        switch model.state {
        case .available, .damaged:
            let repair = model.state == .damaged
            title(repair ? "Repair the local model" : "Set up offline chat")
            if repair {
                description("Vapor couldn’t verify the model files. Download a replacement to keep the damaged copy separate.")
            } else {
                description("Download the model once while online. Vapor runs a test reply before you disconnect.")
            }
            HStack {
                LocalModelLabel(modelID: model.modelID, displayName: model.displayName)
                Spacer(minLength: 4)
                Text(size).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
            }
            VaporHairline(subtle: true)
            description("The files come from Hugging Face. Your chat runs on this Mac without a sign-in.")
            Button(repair ? "Download replacement" : "Download model", action: chat.prepare)
                .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                .accessibilityHint("Download \(size) and test a reply on this Mac.")
                .accessibilityIdentifier("vapor.local.download")
        case .ready:
            if model.modelID != "gemma-4-e2b" {
                LocalModelLabel(modelID: model.modelID, displayName: model.displayName)
                description("Vapor found this larger model on your Mac. Replies can take longer. Check suggested edits carefully.")
            }
            if let folder = chat.folder {
                title(folder.suggestEdits ? "Review edits before saving" : "Read this folder offline")
                if folder.suggestEdits {
                    description("Name up to four source files. Review each change, then apply or discard it. Vapor can’t run commands.")
                } else {
                    description("Vapor can list files and search or read source text here. Turn on Suggest edits to review a proposed change.")
                }
            } else {
                title(chat.tested ? "Ask a question offline" : "The model is installed")
                description("Paste text or type a question. Vapor keeps this chat in memory until you quit or start a new chat.")
            }
            if !chat.tested {
                Button("Test offline", action: chat.testOffline)
                    .buttonStyle(VaporActionButtonStyle())
                    .accessibilityHint("Ask the model for one word before you disconnect.")
                    .accessibilityIdentifier("vapor.local.test")
            }
            if chat.draft.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if let folder = chat.folder {
                        starter("Explain this project", prompt: "List the top-level files and explain where to start reading this project.", id: "project")
                        if folder.suggestEdits {
                            starter("Suggest a change", prompt: "Read this file and propose one edit.", id: "edit")
                        } else {
                            starter("Find a definition", prompt: "Where is this function defined?", id: "search")
                        }
                    } else {
                        starter("Summarize notes", prompt: "Summarize these notes and list open questions.", id: "notes")
                        starter("Explain code", prompt: "Explain this code and point out possible bugs.", id: "code")
                        starter("Make a checklist", prompt: "Turn these plans into a checklist in priority order.", id: "checklist")
                    }
                }
            }
        case .unsupported:
            title("This Mac can’t run the model")
            description("Offline chat needs a Mac with Apple silicon and at least 8 GB of memory.")
        case .insufficientSpace:
            title("Free disk space")
            description("The model needs \(size) on this Mac. Free some space, then check again.")
            retry
        case .insufficientMemory:
            title("The model needs more memory")
            description("Close other apps that use a lot of memory, then check again.")
            retry
        case .busy, .installing:
            title(model.state == .installing ? "Another download is running" : "The model is in use")
            description("Check again when the other request finishes.")
            retry
        }
    }

    private var download: some View {
        let fraction = chat.progress
        let percent = Int((fraction * 100).rounded(.down))
        return VStack(alignment: .leading, spacing: 12) {
            title(percent < 100 ? "Downloading the model" : "Checking model files…")
            if let model = chat.status {
                let received = ByteCountFormatter.string(fromByteCount: Int64(Double(model.bytes) * fraction), countStyle: .file)
                let total = ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file)
                HStack {
                    Text(verbatim: "\(received) of \(total)")
                    Spacer()
                    Text(verbatim: "\(percent)%")
                }
                .font(VaporFont.regular(12))
            }
            GeometryReader { space in
                ZStack(alignment: .leading) {
                    Capsule().fill(VaporTheme.ruleSubtle)
                    Capsule().fill(VaporTheme.accent).frame(width: space.size.width * fraction)
                        .animation(VaporMotion.animation(VaporMotion.micro, reduceMotion: reduceMotion), value: fraction)
                }
            }
            .frame(height: 5)
            .accessibilityHidden(true)
            description("You can close this view. Keep Vapor open until the offline test finishes.")
            OnDeviceStop(chat: chat)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.local.downloadProgress")
    }

    private var retry: some View {
        Button("Check again", action: chat.refresh)
            .buttonStyle(VaporActionButtonStyle())
            .accessibilityIdentifier("vapor.local.check")
    }

    private func starter(_ label: String, prompt: String, id: String) -> some View {
        Button {
            guard chat.draft.isEmpty else { return }
            chat.draft = prompt + "\n\n"
            chat.focusEditor()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.left").accessibilityHidden(true)
                Text(label)
            }
        }
        .buttonStyle(VaporActionButtonStyle(compact: true))
        .accessibilityHint("Fill the message without sending it.")
        .accessibilityIdentifier("vapor.local.example.\(id)")
    }

    private func title(_ text: String) -> some View {
        Text(text).font(VaporFont.bold(16)).fixedSize(horizontal: false, vertical: true)
    }

    private func description(_ text: String) -> some View {
        Text(text).font(VaporFont.reading(13)).foregroundStyle(VaporTheme.inkMuted)
            .fixedSize(horizontal: false, vertical: true)
    }
}
