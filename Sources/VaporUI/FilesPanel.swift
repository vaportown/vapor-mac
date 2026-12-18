// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore

/// A pin selects a File, never a path. The list always belongs to the
/// authenticated local host, even when a tab came from another agent.
package struct FilesPanel: View {
    let source: PanelLibrary
    let subject: FieldSubject
    let target: String?

    package init(source: PanelLibrary, subject: FieldSubject, target: String?) {
        self.source = source
        self.subject = subject
        self.target = target
    }

    package var body: some View {
        FileReader(source: source, subject: subject, target: target)
            .id(source.scope(subject, target: target))
    }
}

private struct FileReader: View {
    let source: PanelLibrary
    let subject: FieldSubject
    @State private var current: String?
    @State private var selected: PanelFile?
    @State private var file: PanelFile?
    @State private var preview: PanelFile.Preview?
    @State private var page: PanelFile.Page?
    @State private var attempt = 0
    @State private var listing = 0
    @State private var length = 8_192
    @State private var media = false
    @State private var failed = false

    init(source: PanelLibrary, subject: FieldSubject, target: String?) {
        self.source = source
        self.subject = subject
        _current = State(initialValue: target)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VaporActionRow {
                if current != nil {
                    Button("All files") { choose(nil) }.accessibilityIdentifier("vapor.files.back")
                } else {
                    Text("Files on this Mac").font(VaporFont.bold(13))
                }
                Button("Refresh") { reload(refresh: true) }.accessibilityIdentifier("vapor.files.refresh")
            }
            .padding(.horizontal, 10).padding(.top, 8)
            LibraryViewport(reading: current != nil, hasRows: page != nil) {
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if current == nil, let publisher = source.preview, let visit = publisher.canShareFolder(for: subject) {
                            ShareFolder(source: source, subject: subject, publisher: publisher, visit: visit)
                                .id(visit)
                        }
                        if let page {
                            rows(page)
                        } else if failed {
                            failure
                        } else {
                            Text("Listing files…").foregroundStyle(VaporTheme.inkMuted)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .id(listing)
            } detail: {
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if failed {
                            failure
                        } else if let file, let preview {
                            heading(file)
                            if let publisher = source.preview, let visit = publisher.connection(for: subject),
                               let selection = file.shareable(preview) {
                                ShareFilePreview(source: source, subject: subject, file: file, selection: selection,
                                                 publisher: publisher, visit: visit)
                                    .id([visit.uuidString, file.id, file.sha256, file.mime,
                                         String(file.bytes), Data(file.name.utf8).base64EncodedString()])
                            }
                            if file.playable {
                                Button(media ? "Close media" : "Load media") { reload(play: !media) }
                                    .accessibilityIdentifier("vapor.files.media")
                            }
                            display(preview, file: file)
                        } else {
                            Text("Checking file…").foregroundStyle(VaporTheme.inkMuted)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .id(attempt)
            }
        }
        .font(VaporFont.regular(12))
        .foregroundStyle(VaporTheme.ink)
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .privacySensitive()
        .task(id: attempt) {
            guard !failed, !Task.isCancelled else { return }
            let request = attempt
            do {
                if let current {
                    let item = try await PanelFile.read(source, subject, id: current)
                    guard !Task.isCancelled, request == attempt else { return }
                    guard selected == nil || item == selected else { throw CocoaError(.fileReadCorruptFile) }
                    let result = try await item.preview(source, subject, includeMedia: media)
                    guard !Task.isCancelled, request == attempt else { return }
                    selected = item
                    file = item
                    preview = result
                } else if page == nil {
                    let result = try await PanelFile.list(source, subject, after: nil)
                    guard !Task.isCancelled, request == attempt else { return }
                    page = result
                }
            } catch {
                guard !Task.isCancelled, request == attempt else { return }
                if !VaporClientError.canRetryRead(error) { page = nil }
                failed = true
            }
        }
    }

    private var failure: some View {
        Text("Couldn’t verify this file or listing. Refresh or choose another file.")
            .font(VaporFont.reading(12))
            .foregroundStyle(VaporTheme.warn)
            .accessibilityIdentifier("vapor.files.failed")
    }

    @ViewBuilder private func rows(_ page: PanelFile.Page) -> some View {
        if page.files.isEmpty { Text("No files available on this Mac.") }
        ForEach(page.files) { item in
            Button { choose(item) } label: {
                heading(item).padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(VaporTheme.fieldBg))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("vapor.files.item." + item.id)
        }
        if let cursor = page.next_cursor {
            let revision = listing
            VaporNextPage("More files", id: cursor, failure: "Couldn’t load more files.") {
                do {
                    let result = try await PanelFile.list(source, subject, after: cursor)
                    guard !Task.isCancelled, revision == listing, self.page?.next_cursor == cursor else { return }
                    self.page = .init(files: page.files + result.files, next_cursor: result.next_cursor)
                } catch {
                    guard !Task.isCancelled, revision == listing, self.page?.next_cursor == cursor else { return }
                    if VaporClientError.canRetryRead(error) { throw error }
                    // A page can finish behind the preview. Withdraw both and
                    // invalidate any metadata or media read before it publishes.
                    choose(nil)
                    self.page = nil
                    failed = true
                }
            }
        }
    }

    private func choose(_ value: PanelFile?) {
        current = value?.id
        selected = value
        reload()
    }

    private func reload(play: Bool = false, refresh: Bool = false) {
        attempt += 1
        media = play
        length = 8_192
        file = nil
        preview = nil
        if refresh {
            page = nil
            listing += 1
        }
        failed = false
    }

    private func heading(_ file: PanelFile) -> some View {
        HStack(alignment: .top, spacing: 7) {
            VaporGlyphIcon(glyph: .file, size: 14)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: file.name).font(VaporFont.bold(13)).lineLimit(2).truncationMode(.middle)
                Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file)
                    + " · " + file.typeLabel).foregroundStyle(VaporTheme.inkMuted).lineLimit(1)
                    .help(file.mime)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func display(_ preview: PanelFile.Preview, file: PanelFile) -> some View {
        switch preview {
        case .text(let text):
            Text(verbatim: String(text.prefix(length))).font(VaporFont.code(12)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Text preview")
            if text.count > length {
                VaporPageFooter("More text", limit: $length, step: 8_192)
            }
        case .image(let image):
            if file.mime == "application/pdf" { Text("First page").foregroundStyle(VaporTheme.inkMuted) }
            Image(decorative: image, scale: 1).resizable().scaledToFit()
                .accessibilityLabel(Text(verbatim: file.name))
        case .media(let source):
            SelectedMediaPlayer(source: source).frame(height: file.mime.hasPrefix("audio/") ? 64 : 246)
        case .details(let message):
            Text(verbatim: message).font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
        }
    }
}

private extension PanelFile {
    func shareable(_ shown: Preview) -> NearbyFilePreview.Selection? {
        switch (mime, shown) {
        case ("image/png", .image), ("text/plain", .text), ("text/markdown", .text), ("application/json", .text):
            NearbyFilePreview.Selection(file: id, mime: mime, bytes: bytes, sha256: sha256)
        default: nil
        }
    }
}

private struct ShareFolder: View {
    let source: PanelLibrary
    let subject: FieldSubject
    let publisher: NearbyFilePreview.Publisher
    let visit: UUID
    @State private var picking = false
    @State private var picked: URL?
    @State private var review: NearbyFolder.Root?
    @State private var sending = false
    @State private var sent: NearbyFolder.Offer?
    @State private var message: String?

    // Resolve the security scope and directory identity away from the main actor.
    @concurrent private static func inspect(_ url: URL) async throws -> NearbyFolder.Root {
        try Task.checkCancellation()
        return try NearbyFolder.Root.selected(url)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let sent, publisher.folder == sent {
                Text("The iPhone reading this session can browse the shared folder.")
                Button("Stop sharing folder") { stop() }
                    .accessibilityIdentifier("vapor.files.folder.stop")
            } else if let review {
                Text(verbatim: review.url.lastPathComponent).font(VaporFont.bold(13)).lineLimit(2)
                Text("Share names and previews in this folder and its subfolders with the iPhone reading this session?")
                Text("Includes readable text, Markdown, JSON, and PNG files up to 4 MiB. Leaving this list ends sharing.")
                    .foregroundStyle(VaporTheme.inkMuted)
                VaporActionRow {
                    Button("Cancel") { stop() }.keyboardShortcut(.cancelAction)
                    Button("Share folder") { sending = true }
                        .accessibilityIdentifier("vapor.files.folder.send")
                }.disabled(sending)
            } else {
                if let message { Text(verbatim: message) }
                Button("Share a folder with iPhone…") { picking = true }
                    .disabled(source.reading?.offer != nil || publisher.sharing || picked != nil)
                    .accessibilityIdentifier("vapor.files.folder.choose")
            }
        }
        .font(VaporFont.reading(12))
        .fixedSize(horizontal: false, vertical: true)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { picked = url }
        }
        .task(id: picked) { [picked] in
            guard let picked, !Task.isCancelled else { return }
            let choice = try? await Self.inspect(picked)
            guard !Task.isCancelled, publisher.canShareFolder(for: subject) == visit else { return }
            review = choice
            if choice == nil {
                self.picked = nil
                message = "Choose an accessible folder on this Mac."
            }
        }
        .task(id: sending) { [sending, review] in
            guard sending, let review, !Task.isCancelled else { return }
            defer { self.review = nil; picked = nil; self.sending = false }
            do {
                guard source.reading?.offer == nil, !publisher.sharing else { throw CancellationError() }
                let offer = try await publisher.approveFolder(review, subject: subject, visit: visit)
                guard !Task.isCancelled, self.sending, source.reading?.offer == nil, publisher.folder == offer else {
                    publisher.withdraw(offer)
                    return
                }
                sent = offer
                message = nil
            } catch {
                if !Task.isCancelled { message = "Couldn’t share this folder. Check access and reconnect your iPhone." }
            }
        }
        .onChange(of: publisher.folder) { _, current in
            if let sent, current != sent {
                self.sent = nil
                message = "Folder sharing ended."
            }
        }
        .onDisappear { stop() }
    }

    private func stop() {
        if let sent { publisher.withdraw(sent) }
        sent = nil
        review = nil
        picked = nil
        message = nil
        sending = false
        picking = false
    }
}

private struct ShareFilePreview: View {
    let source: PanelLibrary
    let subject: FieldSubject
    let file: PanelFile
    let selection: NearbyFilePreview.Selection
    let publisher: NearbyFilePreview.Publisher
    let visit: UUID
    @State private var reviewing = false
    @State private var sending = false
    @State private var message: String?
    @State private var sent: NearbyFilePreview.Offer?

    private var reviewedName: String? { NearbyFilePreview.Offer.reviewedName(file.name) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let sent, publisher.offer == sent {
                Button("Stop sharing this preview") { withdraw() }
                    .accessibilityIdentifier("vapor.files.withdraw")
            } else if reviewing {
                Text(file.mime == "image/png"
                     ? "Share this PNG, including any embedded metadata, with the iPhone reading this session?"
                     : "Share this entire document with the iPhone reading this session?")
                    .fixedSize(horizontal: false, vertical: true)
                if let reviewedName {
                    Text(verbatim: "The iPhone will also see the name “\(reviewedName)”.")
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("The file name will stay on this Mac.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Leaving this file ends sharing. Other files stay private.")
                    .fixedSize(horizontal: false, vertical: true)
                VaporActionRow {
                    Button("Cancel") { reviewing = false }
                    Button("Share this preview") { sending = true }
                        .accessibilityIdentifier("vapor.files.send")
                }.disabled(sending)
            } else {
                if let message { Text(verbatim: message).fixedSize(horizontal: false, vertical: true) }
                Button("Share preview with iPhone…") { reviewing = true }
                    .accessibilityIdentifier("vapor.files.share")
            }
        }
        .font(VaporFont.reading(12))
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .task(id: sending) {
            guard sending else { return }
            defer { sending = false; reviewing = false }
            do {
                let fresh = try await PanelFile.read(source, subject, id: file.id)
                guard !Task.isCancelled, source.reading?.offer == nil, fresh == file,
                      fresh.name.utf8.elementsEqual(file.name.utf8) else { throw CancellationError() }
                let approved = try await publisher.approve(selection, subject: subject, visit: visit,
                                                           reviewedName: reviewedName)
                guard !Task.isCancelled, source.reading?.offer == nil else {
                    publisher.withdraw(approved)
                    throw CancellationError()
                }
                sent = approved
                message = nil
            } catch {
                message = "This Mac couldn’t share the selected file. Refresh the preview and check access."
            }
        }
        .onChange(of: publisher.offer) { _, offer in
            if let sent, offer != sent { message = "Preview sharing ended." }
        }
        .onDisappear { withdraw() }
    }

    private func withdraw() {
        if let sent { publisher.withdraw(sent) }
        sent = nil
    }
}
#endif
