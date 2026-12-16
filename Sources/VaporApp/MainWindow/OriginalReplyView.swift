// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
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
                            if !SessionChapters.isExcerpt(summary) {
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
    @State private var image: CGImage?
    @State private var showing = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: attachment.label.isEmpty ? attachment.kind : attachment.label)
                .fixedSize(horizontal: false, vertical: true)
            if ["image", "diagram"].contains(attachment.kind) {
                Button(showing ? "Hide image" : "Show image") {
                    showing.toggle()
                    image = nil
                    failed = false
                }
                if showing {
                    Group {
                        if let image {
                            Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxHeight: 480)
                        } else if failed {
                            Text("Image preview unavailable.")
                        } else {
                            Text("Loading image…")
                        }
                    }
                    .task {
                        do {
                            let value = try await Self.fetch(request, reply: reply, attachment: attachment)
                            try Task.checkCancellation()
                            image = value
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
                                          attachment: OriginalTurnRequest.Attachment) async throws -> CGImage {
        let bytes = try await CloudHostLinker.runInstalledCLI(arguments: ["history", "attachment", "--query-stdin"],
            input: try request.input(for: attachment, in: reply), endpoint: .defaultLocal)
        try Task.checkCancellation()
        let data = try request.image(bytes, for: attachment, in: reply)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              [UTType.png, .jpeg, .webP, .gif, .heic].contains(where: { $0.identifier == type }),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1600
              ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
        return thumbnail
    }
}
