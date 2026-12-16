// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
import VaporPDFWire
import VaporUI

extension EnvironmentValues {
    @Entry var originalReadRevision: UInt64?
}

// spec[impl summary.reader.disclosure]
struct OriginalReplyView: View {
    let request: OriginalTurnRequest
    let label: String
    let summary: String
    var read: (OriginalTurnRequest) async throws -> OriginalTurnRequest.Reply = Self.fetch
    @Environment(\.originalReadRevision) private var revision
    @State private var expanded = false
    @State private var media = false
    @State private var reply: OriginalTurnRequest.Reply?
    @State private var failed = false
    @State private var retry = 0

    @concurrent private static func fetch(_ request: OriginalTurnRequest) async throws -> OriginalTurnRequest.Reply {
        let data = try await CloudHostLinker.runInstalledCLI(arguments: ["history", "turn", "--query-stdin"],
            input: try JSONEncoder().encode(request), endpoint: .defaultLocal)
        try Task.checkCancellation()
        return try request.read(data)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Button {
                    expanded.toggle()
                    if !expanded && !media { reply = nil; failed = false }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            if SessionChapters.isGenerated(summary) {
                                Text("✦").foregroundStyle(VaporTheme.accent).accessibilityHidden(true)
                            }
                            Text(verbatim: label)
                            Spacer(minLength: 4)
                            Text(expanded ? "Hide original" : "Original")
                            VaporGlyphIcon(glyph: expanded ? .chevronDown : .chevronRight, size: 12)
                        }
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                        Text(verbatim: summary).font(VaporFont.reading(13)).foregroundStyle(VaporTheme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("vapor.session.original")
                Button(media ? "Hide media" : "Media") {
                    media.toggle()
                    if !media && !expanded { reply = nil; failed = false }
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .accessibilityIdentifier("vapor.session.media")
            }
            PanelFileChips(expanded ? reply?.response ?? summary : summary)
            if expanded || media {
                VStack(alignment: .leading, spacing: 8) {
                    if let reply {
                        // Treat the reply as untrusted text. Opening it must not
                        // activate links or load local or remote resources.
                        if expanded {
                            Text("Original reply").font(VaporFont.bold(12))
                            Text(verbatim: reply.response).font(VaporFont.reading(13))
                                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }
                        if media {
                            if reply.attachments.isEmpty { Text("No media on this turn.") }
                            ForEach(reply.attachments) { attachment in
                                ReplyAttachment(request: request, reply: reply, attachment: attachment)
                            }
                            .id(Data(reply.source_revision.utf8))
                        }
                        if expanded {
                            Button("Collapse reply") { expanded = false; if !media { self.reply = nil } }
                        }
                    } else if failed {
                        Text("This reply is unavailable. Check the session or try again.")
                        Button("Try again") { failed = false; retry += 1 }
                    } else {
                        Text("Loading reply…")
                    }
                }
                .font(VaporFont.regular(12))
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .padding(.leading, 12)
                .overlay(alignment: .leading) { Rectangle().fill(VaporTheme.rule).frame(width: 2) }
                .task(id: [revision, UInt64(retry)]) {
                    do {
                        let value = try await read(request)
                        try Task.checkCancellation()
                        reply = value
                        failed = false
                    } catch {
                        if !Task.isCancelled { failed = true; reply = nil }
                    }
                }
            }
        }
        .privacySensitive()
    }
}

// spec[impl summary.media.context] spec[impl session.timeline.not-stored]
private struct ReplyAttachment: View {
    let request: OriginalTurnRequest
    let reply: OriginalTurnRequest.Reply
    let attachment: OriginalTurnRequest.Attachment
    private enum Preview: Sendable { case raster(CGImage), source(String), media(SelectedMediaSource) }
    @State private var preview: Preview?
    private var kind: String? {
        switch attachment.kind {
        case "image": "image"
        case "video": "video"
        case "audio": "audio"
        case "diagram": "diagram source"
        case "document": "first page"
        default: nil
        }
    }
    @State private var showing = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: attachment.label.isEmpty ? attachment.kind : attachment.label)
                .fixedSize(horizontal: false, vertical: true)
            if let kind {
                Button((showing ? "Hide " : "Show ") + kind) {
                    showing.toggle()
                    preview = nil
                    failed = false
                }
                if showing {
                    Group {
                        switch preview {
                        case .raster(let image):
                            Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxHeight: 480)
                        case .media(let stream):
                            SelectedMediaPlayer(source: stream).frame(height: attachment.kind == "audio" ? 64 : 240)
                        case .source(let text):
                            // Preserve source without treating SVG, Mermaid,
                            // or diagram JSON as executable markup.
                            Text(verbatim: text).font(VaporFont.regular(12)).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        case nil:
                            Text(failed ? "Preview unavailable. Open the session in Rex to check this attachment." : "Loading preview…")
                        }
                    }
                    .task {
                        do {
                            let value = try await Self.fetch(request, reply: reply, attachment: attachment)
                            try Task.checkCancellation()
                            preview = value
                        } catch {
                            if !Task.isCancelled { failed = true }
                        }
                    }
                }
            } else {
                Text("Open the session in Rex for this attachment.").foregroundStyle(VaporTheme.inkMuted)
            }
        }
    }

    @concurrent private static func fetch(_ request: OriginalTurnRequest, reply: OriginalTurnRequest.Reply,
                                          attachment: OriginalTurnRequest.Attachment) async throws -> Preview {
        let bytes = try await CloudHostLinker.runInstalledCLI(arguments: ["history", "attachment", "--query-stdin"],
            input: try request.input(for: attachment, in: reply), endpoint: .defaultLocal)
        try Task.checkCancellation()
        let data: Data
        switch try request.content(bytes, for: attachment, in: reply) {
        case .diagramSource(let text): return .source(text)
        case .pdf(let bytes):
            guard let first = SelectedPDFPreview.read(data: bytes, size: .regular, executable: nil) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return .raster(first)
        case .media(let bytes, let mime):
            guard let ext = PanelFile.mediaExtension(for: mime),
                  let stream = SelectedMediaSource.openVerifiedMedia(bytes, ext: ext) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return .media(stream)
        case .image(let bytes): data = bytes
        }
        guard let thumbnail = PanelFile.thumbnail(data, types: [
            UTType.png.identifier, UTType.jpeg.identifier, UTType.webP.identifier,
            UTType.gif.identifier, "public.avif", "public.avif-sequence"
        ]) else { throw CocoaError(.fileReadCorruptFile) }
        return .raster(thumbnail)
    }
}
