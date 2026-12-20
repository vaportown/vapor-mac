// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import SwiftUI
import VaporMacCore
import VaporUI

extension EnvironmentValues {
    // Standalone readers can open a reply on demand. A managed, hidden
    // reader passes nil to suspend reads until it is visible again.
    @Entry var originalReadRevision: UInt64? = 0
}

// spec[impl summary.reader.disclosure]
struct OriginalReplyView: View {
    let request: OriginalTurnRequest
    let label: String
    let summary: String
    var isExcerpt = false
    var read: (OriginalTurnRequest, Duration) async throws -> OriginalTurnRequest.Reply = Self.fetch
    @Environment(\.originalReadRevision) private var revision
    @Environment(\.nearbyChapterSelection) private var nearby
    @Environment(\.latestSharedTurn) private var latest
    @State private var expanded = false
    @State private var media = false
    @State private var reply: OriginalTurnRequest.Reply?
    @State private var failed = false
    @State private var retry = 0

    @concurrent static func fetch(_ request: OriginalTurnRequest, timeout: Duration = .seconds(20)) async throws -> OriginalTurnRequest.Reply {
        let data = try await CloudHostLinker.runInstalledCLI(arguments: ["history", "turn", "--query-stdin"],
            input: try JSONEncoder().encode(request), endpoint: .defaultLocal, timeout: timeout)
        try Task.checkCancellation()
        return try request.read(data)
    }

    @concurrent static func fetchAttachment(_ request: OriginalTurnRequest, reply: OriginalTurnRequest.Reply,
                                            attachment: OriginalTurnRequest.Attachment) async throws -> OriginalTurnRequest.Content {
        guard reply.contains(attachment, for: request) else { throw CocoaError(.fileReadNoPermission) }
        let bytes = try await CloudHostLinker.runInstalledCLI(arguments: ["history", "attachment", "--query-stdin"],
            input: try request.input(for: attachment, in: reply), endpoint: .defaultLocal)
        try Task.checkCancellation()
        return try request.content(bytes, for: attachment, in: reply)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Button {
                    expanded.toggle()
                    if !expanded && !media { reply = nil; failed = false }
                } label: {
                    HStack(spacing: 5) {
                        if !isExcerpt && SessionChapters.isGenerated(summary) {
                            Text("✦").foregroundStyle(VaporTheme.accent).accessibilityLabel("Summary")
                        }
                        Text(verbatim: label)
                        Spacer(minLength: 4)
                        Text(expanded ? "Hide original" : "Original")
                        VaporGlyphIcon(glyph: expanded ? .chevronDown : .chevronRight, size: 12)
                    }
                    .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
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
            if isExcerpt {
                if !expanded || reply == nil {
                    VaporMarkdown(summary, size: 13).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                SessionSummaryBody(text: summary).fixedSize(horizontal: false, vertical: true)
            }
            PanelFileChips(expanded ? reply?.response ?? summary : summary)
            if expanded || media {
                VStack(alignment: .leading, spacing: 8) {
                    if let reply {
                        // Opening a reply must not fetch its links or load media.
                        // spec[ref session.turn.fold+4] spec[impl markdown.remote.no-fetch]
                        if expanded {
                            Text("Original reply").font(VaporFont.bold(12))
                            VaporMarkdown(reply.response, size: 13)
                                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            if let nearby, let latest,
                               let offer = TurnOffer(history: latest, original: request, reply: reply, content: .reply) {
                                ShareTurn(selection: nearby, offer: offer)
                                    .id(request.identity + [Data(reply.source_revision.utf8),
                                                            Data(SHA256.hash(data: Data(reply.response.utf8)))])
                            }
                        }
                        if media {
                            if reply.attachments.isEmpty { Text("No media on this turn.").font(VaporFont.reading(12)) }
                            ForEach(reply.attachments) { attachment in
                                ReplyAttachment(request: request, reply: reply, attachment: attachment)
                            }
                            .id(Data(reply.source_revision.utf8))
                        }
                        if expanded {
                            Button("Collapse reply") { expanded = false; if !media { self.reply = nil } }
                        }
                    } else if failed {
                        Text("This reply is unavailable. Check the session or try again.").font(VaporFont.reading(12))
                        Button("Try again") { failed = false; retry += 1 }
                            .accessibilityIdentifier("vapor.session.original.retry")
                    } else {
                        Text("Loading reply…")
                    }
                }
                .font(VaporFont.regular(12))
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .padding(.leading, 12)
                .overlay(alignment: .leading) { Rectangle().fill(VaporTheme.rule).frame(width: 2) }
                .task(id: [revision, UInt64(retry)]) {
                    guard revision != nil, !failed else { return }
                    do {
                        let value = try await read(request, reply == nil ? .seconds(20) : .seconds(4))
                        try Task.checkCancellation()
                        if let reply {
                            // A different original needs a fresh disclosure.
                            // Removing this subtree also ends attachment previews.
                            guard value.confirms(reply) else { throw CocoaError(.fileReadNoPermission) }
                        } else {
                            reply = value
                        }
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
    @Environment(\.originalReadRevision) private var revision
    private enum Preview: Sendable { case raster(CGImage), png(TurnImage), source(String), media(SelectedMediaSource) }
    @Environment(\.nearbyChapterSelection) private var nearby
    @Environment(\.latestSharedTurn) private var latest
    @State private var preview: Preview?
    private var kind: String? {
        switch attachment.kind {
        case "image": "image"
        case "video": "video"
        case "audio": "audio"
        case "diagram": "diagram"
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
                        case .png(let preview):
                            VStack(alignment: .leading, spacing: 6) {
                                Image(decorative: preview.image, scale: 1).resizable().scaledToFit().frame(maxHeight: 480)
                                if let nearby, let latest,
                                   let offer = TurnOffer(history: latest, original: request, reply: reply,
                                                         content: .png(attachment, preview)) {
                                    ShareTurn(selection: nearby, offer: offer)
                                }
                            }
                        case .raster(let image):
                            Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxHeight: 480)
                        case .media(let stream):
                            SelectedMediaPlayer(source: stream).frame(height: attachment.kind == "audio" ? 64 : 240)
                        case .source(let text):
                            AttachmentDiagram(source: text)
                        case nil:
                            Text(failed ? "Preview unavailable. Open the session in Rex to check this attachment." : "Loading preview…")
                        }
                    }
                    .task(id: revision != nil) {
                        // Leaving the managed session cancels the read. A
                        // successful parent refresh never downloads it again.
                        guard revision != nil, !failed, preview == nil else { return }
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
                Text("Open the session in Rex for this attachment.").font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
            }
        }
    }

    @concurrent private static func fetch(_ request: OriginalTurnRequest, reply: OriginalTurnRequest.Reply,
                                          attachment: OriginalTurnRequest.Attachment) async throws -> Preview {
        let content = try await OriginalReplyView.fetchAttachment(request, reply: reply, attachment: attachment)
        switch content {
        case .diagramSource(let text): return .source(text)
        case .media(let bytes, let mime):
            guard let ext = PanelFile.mediaExtension(for: mime),
                  let stream = SelectedMediaSource.openVerifiedMedia(bytes, ext: ext) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return .media(stream)
        case .image, .pdf:
            if let preview = TurnImage(content) { return .png(preview) }
            // Preserve Mac-only viewing for images outside the sharing budget.
            if case .image(let bytes) = content, let thumbnail = PanelFile.thumbnail(bytes, types: TurnImage.types) {
                return .raster(thumbnail)
            }
            throw CocoaError(.fileReadCorruptFile)
        }
    }
}
