// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import SwiftUI
import VaporMacCore

public struct FieldQuoteAccess: Sendable {
    public enum Operation: String, Sendable { case prepare, save, search, forget }
    public let host: String
    public let run: @Sendable (Operation, Data) async throws -> Data
    public init(host: String, run: @escaping @Sendable (Operation, Data) async throws -> Data) {
        self.host = host
        self.run = run
    }
}
public extension EnvironmentValues {
    @Entry var vaporFieldQuoteAccess: FieldQuoteAccess? = nil
    @Entry fileprivate var fieldQuoteReadEpoch: Int? = 0
}

/// Recheck only an open Field reader. Dropping focus immediately withdraws its current projection.
struct FieldQuoteVisibility: ViewModifier {
    @State private var active = true
    @State private var generation = 0

    func body(content: Content) -> some View {
        content
            .environment(\.fieldQuoteReadEpoch, active ? generation : nil)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in active = false }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                active = true
                generation += 1
            }
            .task(id: active) {
                guard active else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                    generation += 1
                }
            }
    }
}

private struct SelectablePostText: NSViewRepresentable {
    let bodyText: String
    var initialRange: NSRange? = nil
    @Binding var selected: NSRange

    final class Coordinator: NSObject, NSTextViewDelegate {
        var selected: Binding<NSRange>
        init(_ selected: Binding<NSRange>) { self.selected = selected }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let text = notification.object as? NSTextView else { return }
            selected.wrappedValue = text.selectedRange()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($selected) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let text = scroll.documentView as? NSTextView else { return scroll }
        text.isEditable = false
        text.isRichText = false
        text.allowsUndo = false
        text.drawsBackground = false
        scroll.drawsBackground = false
        text.textColor = NSColor(VaporTheme.ink)
        text.textContainerInset = NSSize(width: 4, height: 4)
        text.setAccessibilityLabel("Forum post passage")
        text.string = bodyText
        if let initialRange {
            text.setSelectedRange(initialRange)
            text.scrollRangeToVisible(initialRange)
        }
        text.delegate = context.coordinator
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView else { return }
        let name = VaporAppearanceModel.shared.typography.reading.registeredPostScriptName ?? VaporFontRegistry.regularPostScriptName
        let font = NSFont(name: name, size: 13) ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
        if text.font != font { text.font = font }
        text.textColor = NSColor(VaporTheme.ink)
    }
}

struct FieldQuotePicker: View {
    let access: FieldQuoteAccess
    let subject: FieldSubject
    let post: ForumPost
    @State private var source: FieldQuoteSource?
    @State private var revision: String?
    @State private var preparing: UUID?
    @State private var editing = false
    @State private var selected = NSRange(location: 0, length: 0)
    @State private var comment = ""
    @State private var id = UUID()
    @State private var pending: FieldQuoteSelection?
    @State private var feedback = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if editing {
                SelectablePostText(bodyText: post.bodyMd, selected: $selected)
                    .frame(height: 115).background(VaporTheme.panelBg)
                TextField("Comment (optional)", text: $comment, axis: .vertical)
                    .textFieldStyle(.plain).font(VaporFont.regular(12)).lineLimit(1...4)
                    .accessibilityLabel("Passage comment")
                HStack {
                    Button("Save to Field") { prepareSave() }.accessibilityIdentifier("vapor.field.quote.save")
                        .disabled(selected.length == 0 || comment.utf8.count > 4096 || pending != nil)
                    Button("Cancel") { reset() }.disabled(pending != nil)
                }
            } else if ForumPostReference.accepts(post.id), ForumPostReference.accepts(post.threadId),
                      !post.bodyMd.isEmpty && post.bodyMd.utf8.count <= 256 * 1024 {
                Button(preparing == nil ? "Quote passage…" : "Checking post…") {
                    reset()
                    preparing = UUID()
                }.disabled(preparing != nil)
                    .accessibilityIdentifier("vapor.field.quote.select")
            }
            if !feedback.isEmpty { Text(feedback).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted) }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .onChange(of: editing || preparing != nil ? Data(post.bodyMd.utf8) : nil) { old, new in
            if let old, let new, old != new { reset(); feedback = "The post changed. Select the passage again." }
        }
        .onChange(of: selected) { _, _ in id = UUID() }
        .onChange(of: comment) { _, _ in id = UUID() }
        .task(id: preparing) {
            guard preparing != nil else { return }
            guard let current = FieldQuoteSource(post: post, subject: subject) else {
                preparing = nil
                feedback = "This post is unavailable."
                return
            }
            do {
                let data = try await access.run(.prepare, JSONEncoder().encode(current))
                try Task.checkCancellation()
                revision = try FieldQuoteSource.revision(data)
                source = current
                editing = true
            } catch {
                guard !Task.isCancelled else { return }
                feedback = "This passage is unavailable. Refresh the Forum to check the current post."
            }
            preparing = nil
        }
        .task(id: pending?.requestId) {
            guard let pending else { return }
            do {
                let data = try await access.run(.save, JSONEncoder().encode(pending))
                try Task.checkCancellation()
                struct Receipt: Decodable { let saved: Bool }
                guard try JSONDecoder().decode(Receipt.self, from: data).saved else { throw CocoaError(.fileReadCorruptFile) }
                reset()
                feedback = "Saved to Field."
            } catch {
                guard !Task.isCancelled else { return }
                self.pending = nil
                feedback = "Couldn’t confirm the save. Check the current post and try again."
            }
        }
    }

    private func prepareSave() {
        guard let source, let revision else { return }
        let item = FieldQuoteSelection.make(post: post, subject: subject, range: selected, comment: comment, requestId: id, source: source, revision: revision)
        if item == nil { feedback = "Select up to 4 KB of this post." }
        pending = item
    }
    private func reset() {
        pending = nil
        preparing = nil
        source = nil
        revision = nil
        editing = false
        selected = NSRange(location: 0, length: 0)
        comment = ""
        feedback = ""
        id = UUID()
    }
}

struct FieldPassageContext: View {
    let subject: FieldSubject
    let post: ForumPost
    let quote: SavedForumQuote
    let access: FieldQuoteAccess
    let back: () -> Void
    let thread: () -> Void
    @Environment(\.fieldQuoteReadEpoch) private var epoch
    private struct SourceRead: Hashable { let bytes: Data; let epoch: Int?; let id: String }
    private struct Lookup: Encodable { let host_id, project, request_id: String }
    @State private var shown: SourceRead?
    @State private var range: NSRange?
    @State private var unavailable = false
    var body: some View {
        let read = SourceRead(bytes: Data(post.bodyMd.utf8), epoch: epoch, id: quote.id)
        let current = shown == read && epoch != nil
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Button("Saved passages", action: back)
                if current, range != nil { Button("Open thread", action: thread) }
            }
            if current, let range {
                Text(verbatim: post.authorLabel).font(VaporFont.bold(12))
                SelectablePostText(bodyText: post.bodyMd, initialRange: range, selected: .constant(range))
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(VaporTheme.panelBg)
            } else if unavailable {
                Text("The saved passage is unavailable in this revision.").font(VaporFont.regular(12))
            } else { ProgressView().controlSize(.small) }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .task(id: read) {
            range = nil
            shown = nil
            unavailable = false
            guard read.epoch != nil else { return }
            do {
                let lookup = Lookup(host_id: access.host, project: subject.project, request_id: quote.id)
                let data = try await access.run(.search, JSONEncoder().encode(lookup))
                try Task.checkCancellation()
                let page = try FieldQuotePage.read(data, subject: subject, before: nil)
                if page.items.count == 1, let fresh = page.items.first, fresh == quote {
                    range = fresh.selectedRange(post: post, subject: subject, revision: fresh.selection.sourceRevision)
                }
                shown = read
                unavailable = range == nil
            } catch { if !Task.isCancelled { unavailable = true } }
        }
    }
}

struct FieldSavedPassages: View {
    private struct Query: Encodable, Hashable {
        let host_id: String
        let project: String
        let q: String
        let before: Int64?
        let refresh: Int
        let epoch: Int?
        enum CodingKeys: String, CodingKey { case host_id, project, q, before }
    }
    private struct Removal: Encodable { let host_id, request_id: String }
    let subject: FieldSubject
    let access: FieldQuoteAccess
    let snapshot: ForumSnapshot
    let open: (SavedForumQuote) -> Void
    @Environment(\.fieldQuoteReadEpoch) private var epoch
    @State private var term = ""
    @State private var cursors: [Int64] = []
    @State private var page: FieldQuotePage?
    @State private var displayed: Query?
    @State private var refresh = 0
    @State private var failed = false
    @State private var confirming: String?
    @State private var removing: String?
    @State private var removalError = false

    var body: some View {
        let query = Query(host_id: access.host, project: subject.project, q: term, before: cursors.last, refresh: refresh, epoch: epoch)
        VStack(alignment: .leading, spacing: 7) {
            TextField("Search passages and comments", text: $term).textFieldStyle(.plain)
                .font(VaporFont.regular(13)).accessibilityLabel("Search passages and comments")
            if query.epoch != nil, query == displayed, let page {
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(page.items) { quote in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: quote.text).font(VaporFont.reading(13)).textSelection(.enabled)
                                if !quote.selection.comment.isEmpty { Text(verbatim: quote.selection.comment).font(VaporFont.reading(12)) }
                                if let field = quote.selection.surface.field {
                                    Text(verbatim: "\(field.kind.capitalized) · \(field.id)").font(VaporFont.regular(11))
                                }
                                HStack {
                                    if snapshot.posts.contains(where: { $0.id == quote.selection.postId && $0.threadId == quote.selection.threadId }) {
                                        Button("Open passage") { open(quote) }.accessibilityIdentifier("vapor.field.quote.open")
                                    }
                                    if confirming == quote.id {
                                        Button("Remove saved passage") { removing = quote.id }.accessibilityIdentifier("vapor.field.quote.remove")
                                        Button("Keep") { confirming = nil }
                                    } else {
                                        Button("Forget…") { confirming = quote.id }.accessibilityIdentifier("vapor.field.quote.forget")
                                    }
                                }.disabled(removing != nil)
                            }
                            VaporHairline(subtle: true)
                        }
                        if page.items.isEmpty {
                            Text(page.nextBefore == nil && cursors.isEmpty ? "No saved passages match." : "No matches on this page.")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    if !cursors.isEmpty { Button("Previous") { cursors.removeLast() } }
                    if let next = page.nextBefore { Button("Older passages") { cursors.append(next) } }
                }
            } else if term.utf8.count > 256 {
                Text("Use a shorter search.")
            } else if failed {
                Button("Search unavailable · Retry") { refresh += 1 }
            } else { ProgressView().controlSize(.small) }
            if removalError { Text("Couldn’t confirm removal. Refresh and try again.") }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .foregroundStyle(VaporTheme.ink)
        .onChange(of: term) { _, _ in cursors = [] }
        .task(id: query) {
            page = nil; displayed = nil; failed = false; confirming = nil
            guard query.epoch != nil, query.q.utf8.count <= 256 else { return }
            do {
                if !query.q.isEmpty { try await Task.sleep(for: .milliseconds(150)) }
                let data = try await access.run(.search, JSONEncoder().encode(query))
                try Task.checkCancellation()
                page = try FieldQuotePage.read(data, subject: subject, before: query.before)
                displayed = query
            } catch { if !Task.isCancelled { failed = true } }
        }
        .task(id: removing) {
            guard let removing else { return }
            do {
                let data = try await access.run(.forget, JSONEncoder().encode(Removal(host_id: access.host, request_id: removing)))
                try Task.checkCancellation()
                struct Receipt: Decodable { let forgotten: Bool }
                guard try JSONDecoder().decode(Receipt.self, from: data).forgotten else { throw CocoaError(.fileReadCorruptFile) }
                removalError = false
            } catch {
                guard !Task.isCancelled else { return }
                removalError = true
            }
            self.removing = nil; refresh += 1
        }
    }
}
#endif
