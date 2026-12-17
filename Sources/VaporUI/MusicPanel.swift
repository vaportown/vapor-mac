// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore

private struct ProjectExport: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let data: Data

    init(_ project: MusicTake) { data = project.project }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

package struct MusicPanel: View {
    let source: PanelLibrary
    let subject: FieldSubject
    let tab: ConversationPanel.Tab
    private let copyLink: @MainActor (String) -> Bool
    @State private var copied: Bool?
    @State private var project: MusicTake?
    @State private var player: SelectedMediaSource?
    @State private var export = false
    @State private var message: String?
    @State private var preview = false
    @State private var attempt = 0

    package init(source: PanelLibrary, subject: FieldSubject, tab: ConversationPanel.Tab,
                 copyLink: @escaping @MainActor (String) -> Bool = { link in
                     let clipboard = NSPasteboard.general
                     clipboard.clearContents()
                     return clipboard.setString(link, forType: .string)
                 }) {
        self.source = source
        self.subject = subject
        self.tab = tab
        self.copyLink = copyLink
    }

    package var body: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 9) {
                if let project {
                    VaporMarkdownPreview(project.title, size: 15, role: .heading).lineLimit(2)
                    VaporMarkdownPreview(project.credits, role: .title, ink: VaporTheme.inkMuted)
                        .foregroundStyle(VaporTheme.inkMuted).lineLimit(3)
                    VaporActionRow {
                        Button(preview ? "Close preview" : "Load audio") {
                            player = nil
                            message = nil
                            preview.toggle()
                        }
                        .accessibilityIdentifier("vapor.take.load")
                        Button("Save project…") { export = true }
                            .help("Save a copy for Vapor Music")
                            .accessibilityIdentifier("vapor.take.save")
                        if let link = project.playerLink {
                            Button("Copy player link") { copied = copyLink(link) }
                                .help("Anyone with the link can read the score.")
                                .accessibilityIdentifier("vapor.take.copy")
                        }
                    }
                    if project.playerLink != nil {
                        let result = copied.map { $0 ? "Link copied. " : "Couldn’t copy the link. " } ?? ""
                        Text(verbatim: result + "Anyone with the link can read the score.")
                            .font(VaporFont.reading(12))
                            .foregroundStyle(copied == false ? VaporTheme.warn : VaporTheme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let player {
                        SelectedMediaPlayer(source: player).frame(height: 64)
                    } else if preview {
                        Text("Verifying audio…")
                    }
                } else if tab.target == nil {
                    Text("Ask your agent to pin a take from Vapor Music.").font(VaporFont.reading(12))
                } else if message == nil {
                    Text("Opening project…")
                }
                if let message {
                    Text(verbatim: message).font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn)
                    if project == nil { Button("Try again") { attempt += 1 } }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }
        .font(VaporFont.regular(12))
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .privacySensitive()
        .fileExporter(isPresented: $export, document: project.map(ProjectExport.init), contentType: .data,
                      defaultFilename: "Take-\(tab.id.dropFirst(5).prefix(12)).vmusic") { result in
            if case .failure = result { message = "Couldn’t save a copy of this project." }
        }
        .task(id: attempt) {
            guard tab.target != nil else { return }
            message = nil
            do {
                let current = try await MusicTake.load(source, subject, tab: tab)
                if !Task.isCancelled { project = current }
            } catch {
                if !Task.isCancelled { message = "Couldn’t verify this take. Check the project and its pinned tab." }
            }
        }
        .task(id: preview) {
            guard preview, let project else { return }
            do {
                let current = try await project.preview(source, subject)
                if !Task.isCancelled { player = current }
            } catch {
                guard !Task.isCancelled else { return }
                preview = false
                message = "Couldn’t verify the WAV. You can save the project or try loading the audio again."
            }
        }
    }
}
#endif
