// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import CryptoKit
import SwiftUI
import VaporMacCore

public struct FieldQuoteAccess: Sendable {
    public enum Operation: String, Sendable { case prepare, save, search, forget }
    public let host: String
    // SwiftUI can consider two spellings of a host equal before evaluating the reader's body.
    fileprivate let hostBytes: Data
    public let supportsOriginSession: Bool
    let generation: UInt64
    let interrupted: @MainActor @Sendable () -> Bool
    public let run: @Sendable (Operation, Data) async throws -> Data
    public init(host: String, supportsOriginSession: Bool = false, generation: UInt64 = 0,
                interrupted: @escaping @MainActor @Sendable () -> Bool = { false },
                run: @escaping @Sendable (Operation, Data) async throws -> Data) {
        self.generation = generation
        self.interrupted = interrupted
        self.supportsOriginSession = supportsOriginSession
        self.host = host
        hostBytes = Data(host.utf8)
        self.run = run
    }

    func matches(_ subject: FieldSubject) -> Bool {
        subject.host?.utf8.elementsEqual(hostBytes) == true
    }
}
public extension EnvironmentValues {
    @Entry var vaporFieldQuoteAccess: FieldQuoteAccess? = nil
    @Entry fileprivate var fieldQuoteReadEpoch: Int? = 0
}
package extension EnvironmentValues {
    @Entry var vaporFieldRecord: FieldQuoteRecord? = nil
    @Entry var vaporQuoteRecovery: FieldQuoteRecovery? = nil
}

/// Recheck only an open Field reader. Dropping focus immediately withdraws its current projection.
struct FieldQuoteVisibility: ViewModifier {
    @State private var active = true
    @State private var generation = 0

    func body(content: Content) -> some View {
        content
            .environment(\.fieldQuoteReadEpoch, active ? generation : nil)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                active = false
                // A rapid blur and return can coalesce into one frame. Skip a generation in that case too.
                generation &+= 1
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                active = true
                generation &+= 1
            }
            .task(id: active) {
                guard active else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                    generation &+= 1
                }
            }
    }
}

// spec[ref field.forum.discussions]
private struct FieldReaderScope: Equatable {
    let host, project, id: Data
    let kind: FieldSubject.Kind
    let originSupported: Bool
    let generation: UInt64

    init?(_ subject: FieldSubject, _ access: FieldQuoteAccess) {
        guard access.matches(subject) else { return nil }
        host = access.hostBytes
        project = Data(subject.project.utf8)
        id = Data(subject.id.utf8)
        kind = subject.kind
        originSupported = access.supportsOriginSession
        generation = access.generation
    }
}

private protocol FieldRefresh: Equatable { var epoch: Int? { get set } }

private extension FieldRefresh {
    func follows(_ previous: Self?) -> Bool {
        guard var previous, let prior = previous.epoch else { return false }
        previous.epoch = prior &+ 1
        return self == previous
    }
}

/// Only offsets and the page fingerprint cross a permission check. New reads get
/// their own controller, so a departing AppKit view cannot update its successor.
@MainActor
private final class FieldReadingPosition: NSObject {
    struct Mark {
        var selection: NSRange?
        var y: CGFloat?
        var page: SHA256Digest?
    }

    let controller = VaporScrollController()
    var mark: Mark

    init(_ mark: Mark) {
        self.mark = mark
        super.init()
        controller.didAttach = { [weak self] scroll in self?.attach(scroll) }
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    private func attach(_ scroll: NSScrollView) {
        let clip = scroll.contentView
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: clip)
        guard let y = mark.y else { mark.y = 0; return }
        let original = clip.bounds.origin
        // SwiftUI installs the text and measures the hosted document before the next turn.
        Task { @MainActor [weak self, weak scroll] in
            guard let self, let scroll, self.controller.scrollView === scroll, scroll.window != nil,
                  scroll.contentView.bounds.origin == original else { return }
            self.controller.scrollTo(y: y, animated: false)
        }
    }

    @objc private func moved(_ notification: Notification) {
        guard let clip = notification.object as? NSClipView, clip === controller.scrollView?.contentView,
              clip.window != nil, !clip.bounds.isEmpty else { return }
        mark.y = clip.bounds.minY
    }
}

struct FieldQuoteDraft {
    private(set) var id = UUID()
    var selected = NSRange(location: 0, length: 0) {
        didSet { if selected != oldValue { id = UUID() } }
    }
    var comment = "" {
        didSet { if !comment.utf8.elementsEqual(oldValue.utf8) { id = UUID() } }
    }
    var markers: Set<UUID> { selected.length == 0 && comment.isEmpty ? [] : [id] }
}

/// The same wrapper can be registered again under a different account or conversation.
package enum FieldQuoteRecord: Equatable, Sendable {
    case mission(UInt64)
    case wrapper(UInt64, UInt32?, ProviderKind, [Data?], SessionIdentity.Native)

    package static func session(_ row: TaskRecord) -> Self {
        let ids = [row.hostId, row.id, row.sessionId, row.accountId, row.rexSession, row.rexWindow, row.rexBlock]
        return .wrapper(row.createdAtSecs, row.pid, row.provider, ids.map { $0.map { Data($0.utf8) } }, SessionIdentity.Native(row))
    }
}

/// Only the unsent selection and comment survive an automatic reconnect. The Field
/// must reload its project, then the owner must authorize each exact source again.
@MainActor @Observable
package final class FieldQuoteRecovery {
    struct Visit: Equatable {
        let id = UUID()
        let thread: String
    }
    struct Item {
        let draft: FieldQuoteDraft
        let source: FieldQuoteSource
        let revision: String
    }
    private var subject: FieldSubject?
    private var scope: FieldReaderScope?
    private var record: FieldQuoteRecord?
    private var items = [String: Item]()
    private var visit: Visit?
    package init() {}
    package var markers: Set<UUID> { Set(items.values.map { $0.draft.id }) }

    package func discard() {
        if !items.isEmpty { items.removeAll() }
        subject = nil
        scope = nil
        record = nil
        visit = nil
    }

    func hold(_ draft: FieldQuoteDraft, source: FieldQuoteSource, revision: String,
              subject: FieldSubject, record: FieldQuoteRecord, access: FieldQuoteAccess) {
        guard access.interrupted(), !draft.markers.isEmpty,
              let scope = FieldReaderScope(subject, access),
              SessionIdentity.same(source.hostId, subject.host), SessionIdentity.same(source.project, subject.project)
        else { return }
        if self.scope != scope || self.record != record || items.values.first?.source.threadId != source.threadId { discard() }
        visit = nil
        self.subject = subject
        self.scope = scope
        self.record = record
        items[source.postId] = Item(draft: draft, source: source, revision: revision)
    }

    func begin(_ subject: FieldSubject, record: FieldQuoteRecord?, access: FieldQuoteAccess?) -> Visit? {
        guard let access, self.record == record, self.subject == subject,
              scope == FieldReaderScope(subject, access), let first = items.values.first else { discard(); return nil }
        let ticket = Visit(thread: first.source.threadId)
        visit = ticket
        return ticket
    }

    /// A failed connection says nothing about whether the passage still exists.
    /// Keep the comment hidden until both reads succeed on the same visit.
    func failed(_ ticket: Visit, error: Error, postID: String? = nil) {
        guard visit == ticket else { return }
        guard !VaporClientError.canRetryDraftRead(error) else { return }
        if let postID { items.removeValue(forKey: postID) }
        if postID == nil || items.isEmpty { discard() }
    }

    func reconcile(_ ticket: Visit, posts: [ForumPost]) {
        guard visit == ticket else { return }
        let counts = Dictionary(grouping: posts, by: \.id)
        items = items.filter { id, item in
            guard let matches = counts[id], matches.count == 1, let post = matches.first else { return false }
            return post.threadId == item.source.threadId
        }
        if items.isEmpty { discard() }
    }

    func has(_ ticket: Visit, post: ForumPost) -> Bool {
        visit == ticket && items[post.id]?.source.threadId == post.threadId
    }

    func resume(_ ticket: Visit, post: ForumPost, access: FieldQuoteAccess) async -> Item? {
        guard has(ticket, post: post), let item = items[post.id], let subject else { return nil }
        do {
            guard scope == FieldReaderScope(subject, access),
                  FieldQuoteSource(post: post, subject: subject) == item.source else {
                throw VaporClientError.invalidResponse
            }
            let data = try await access.run(.prepare, JSONEncoder().encode(item.source))
            guard !Task.isCancelled, visit == ticket, items[post.id]?.draft.id == item.draft.id else { return nil }
            guard try FieldQuoteSource.revision(data) == item.revision else { throw VaporClientError.invalidResponse }
            items.removeValue(forKey: post.id)
            if items.isEmpty { discard() }
            return item
        } catch {
            if !Task.isCancelled { failed(ticket, error: error, postID: post.id) }
            return nil
        }
    }
}

struct FieldQuotePicker: View {
    let access: FieldQuoteAccess
    let subject: FieldSubject
    let post: ForumPost
    private struct RestoreRequest: Equatable {
        let visit: FieldQuoteRecovery.Visit?
        let retry: Int
    }
    var restoring: FieldQuoteRecovery.Visit?
    var record: FieldQuoteRecord?
    @Environment(\.vaporQuoteRecovery) private var recovery
    @State private var checking: UUID?
    @State private var retry = 0
    @State private var source: FieldQuoteSource?
    @State private var revision: String?
    @State private var preparing: UUID?
    @State private var editing = false
    @State private var draft = FieldQuoteDraft()
    @State private var pending: FieldQuoteSelection?
    @State private var feedback = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if editing {
                VaporSelectablePassage(bodyText: post.bodyMd, label: "Forum post passage", initialRange: draft.selected, selected: Binding(
                    get: { draft.selected }, set: { if pending == nil { draft.selected = $0 } }
                ))
                    .frame(height: 115).background(VaporTheme.panelBg)
                    .disabled(pending != nil)
                TextField("Comment (optional)", text: $draft.comment, axis: .vertical)
                    .textFieldStyle(.plain).font(VaporFont.reading(12)).lineLimit(1...4)
                    .accessibilityLabel("Passage comment")
                    .disabled(pending != nil)
                HStack {
                    Button(pending == nil ? "Save to Field" : "Saving…") { prepareSave() }.accessibilityIdentifier("vapor.field.quote.save")
                        .disabled(draft.selected.length == 0 || draft.comment.utf8.count > 4096 || pending != nil)
                    Button("Cancel") { reset() }.disabled(pending != nil)
                }
            } else if let restoring, recovery?.has(restoring, post: post) == true {
                Button(checking == nil ? "Retry restoring comment" : "Checking post…") { retry &+= 1 }
                    .disabled(checking != nil)
            } else if ForumPostReference.accepts(post.id), ForumPostReference.accepts(post.threadId),
                      !post.bodyMd.isEmpty && post.bodyMd.utf8.count <= 256 * 1024 {
                Button(preparing == nil && checking == nil ? "Quote passage…" : "Checking post…") {
                    reset()
                    preparing = UUID()
                }.disabled(preparing != nil || checking != nil)
                    .accessibilityIdentifier("vapor.field.quote.select")
            }
            if !feedback.isEmpty { Text(feedback).font(VaporFont.reading(11)).foregroundStyle(VaporTheme.inkMuted) }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .preference(key: VaporFieldDrafts.self, value: draft.markers)
        .onChange(of: editing || preparing != nil || checking != nil ? Data(post.bodyMd.utf8) : nil) { old, new in
            if let old, let new, old != new { reset(); feedback = "The post changed. Select the passage again." }
        }
        .task(id: RestoreRequest(visit: restoring, retry: retry)) {
            guard let restoring, let recovery, recovery.has(restoring, post: post),
                  !editing, preparing == nil, pending == nil else { return }
            checking = restoring.id
            feedback = ""
            let item = await recovery.resume(restoring, post: post, access: access)
            guard !Task.isCancelled, checking == restoring.id, !editing, preparing == nil else { return }
            checking = nil
            guard let item else {
                feedback = recovery.has(restoring, post: post)
                    ? "The host did not respond. Your edits are waiting for verification."
                    : "The host could not verify this passage. Select the passage again."
                return
            }
            draft = item.draft
            source = item.source
            revision = item.revision
            editing = true
        }
        .onDisappear {
            guard access.interrupted() else { return }
            if pending == nil, let record, let source, let revision {
                recovery?.hold(draft, source: source, revision: revision, subject: subject, record: record, access: access)
            }
            reset()
        }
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
                feedback = "This passage is unavailable. Select a passage in the current post."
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
                guard self.pending?.requestId == pending.requestId else { return }
                if draft.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased() == pending.requestId {
                    reset()
                } else {
                    self.pending = nil
                }
                feedback = "Saved to Field."
            } catch {
                guard !Task.isCancelled else { return }
                self.pending = nil
                feedback = "Couldn’t confirm the save. Check the current post and try again."
            }
        }
    }

    private func prepareSave() {
        guard pending == nil, let source, let revision else { return }
        let item = FieldQuoteSelection.make(post: post, subject: subject, range: draft.selected, comment: draft.comment,
                                            requestId: draft.id, source: source, revision: revision)
        if item == nil { feedback = "Select up to 4 KB of this post." }
        pending = item
    }
    private func reset() {
        checking = nil
        pending = nil
        preparing = nil
        source = nil
        revision = nil
        editing = false
        draft = FieldQuoteDraft()
        feedback = ""
    }
}

struct FieldPassageContext: View {
    let subject: FieldSubject
    let access: FieldQuoteAccess
    let back: () -> Void
    let thread: () -> Void
    @Environment(\.fieldQuoteReadEpoch) private var epoch
    // SwiftUI can skip body when two strings are canonically equivalent. Keep
    // the exact source spelling in the view input as well as the read identity.
    private let source: SourceRead
    private struct SourceRead: FieldRefresh {
        let owner: FieldReaderScope?
        let fromSession: Bool
        let post: ForumPost
        let quote: SavedForumQuote
        let postBody, postProject, text, quoteHost, quoteProject, revision: Data
        var epoch: Int?
    }

    init(subject: FieldSubject, post: ForumPost, quote: SavedForumQuote, access: FieldQuoteAccess,
         fromThisSession: Bool, back: @escaping () -> Void, thread: @escaping () -> Void) {
        self.subject = subject
        self.access = access
        self.back = back
        self.thread = thread
        source = SourceRead(owner: FieldReaderScope(subject, access), fromSession: fromThisSession,
                            post: post, quote: quote, postBody: Data(post.bodyMd.utf8), postProject: Data(post.project.utf8),
                            text: Data(quote.text.utf8), quoteHost: Data(quote.selection.hostId.utf8),
                            quoteProject: Data(quote.selection.project.utf8), revision: Data(quote.selection.sourceRevision.utf8))
    }

    private var currentRead: SourceRead {
        var read = source
        read.epoch = epoch
        return read
    }
    private struct Lookup: Encodable { let host_id, project, request_id: String }
    @State private var shown: SourceRead?
    @State private var position: FieldReadingPosition?
    @State private var unavailable = false
    var body: some View {
        let read = currentRead
        let post = read.post
        let quote = read.quote
        let current = shown == read && epoch != nil && read.owner != nil
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Button("Saved passages", action: back)
                if current { Button("Open thread", action: thread) }
            }.vaporPageMargin(.compact)
            if current, let position, let range = position.mark.selection {
                Text(verbatim: post.authorLabel).font(VaporFont.bold(12)).vaporPageMargin(.compact)
                PublicWorkflowLinks(text: quote.text).vaporPageMargin(.compact)
                VaporSelectablePassage(bodyText: post.bodyMd, label: "Forum post passage", initialRange: range, margin: .compact,
                    selected: Binding(get: { position.mark.selection ?? range }, set: { position.mark.selection = $0 }))
                    .controlled(by: position.controller, restoringOffset: position.mark.y != nil)
                    .id(ObjectIdentifier(position))
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(VaporTheme.panelBg)
            } else if unavailable {
                Text("The saved passage is unavailable in this revision.").font(VaporFont.reading(12)).vaporPageMargin(.compact)
            } else { ProgressView().controlSize(.small) }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .task(id: read) {
            let previous = read.follows(shown) ? position?.mark : nil
            position = nil
            shown = nil
            unavailable = false
            guard read.epoch != nil, read.owner != nil else { return }
            do {
                let lookup = Lookup(host_id: access.host, project: subject.project, request_id: quote.id)
                let data = try await access.run(.search, JSONEncoder().encode(lookup))
                try Task.checkCancellation()
                let page = try FieldQuotePage.read(data, subject: subject, before: nil, fromThisSession: read.fromSession)
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                guard page.items.count == 1, let fresh = page.items.first,
                      try encoder.encode(fresh) == encoder.encode(quote),
                      let range = fresh.selectedRange(post: post, subject: subject, revision: quote.selection.sourceRevision)
                else { unavailable = true; return }
                position = FieldReadingPosition(previous ?? .init(selection: range))
                shown = read
            } catch { if !Task.isCancelled { unavailable = true } }
        }
    }
}

/// SwiftUI's String binding can keep the old spelling when a paste changes only Unicode normalization.
private struct FieldPassageSearch: NSViewRepresentable {
    let text: String
    let change: (String) -> Void

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var change: (String) -> Void
        init(_ change: @escaping (String) -> Void) { self.change = change }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            change(field.currentEditor()?.string ?? field.stringValue)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(change) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.placeholderString = "Search passages and comments"
        field.setAccessibilityLabel(field.placeholderString)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byClipping
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.change = change
        if field.currentEditor() == nil, !field.stringValue.utf8.elementsEqual(text.utf8) { field.stringValue = text }
        let name = VaporAppearanceModel.shared.interfaceFontName
        let font = NSFont(name: name, size: 13) ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
        if field.font != font { field.font = font }
        field.textColor = NSColor(VaporTheme.ink)
    }
}

struct FieldSavedPassages: View {
    private struct Query: Encodable, FieldRefresh {
        let host_id: String
        let project: String
        let q: String
        var before: Int64?
        let origin_session_id: String?
        let supported: Bool
        let refresh: Int
        let owner: FieldReaderScope?
        var epoch: Int?
        enum CodingKeys: String, CodingKey { case host_id, project, q, before, origin_session_id }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.before == rhs.before && lhs.refresh == rhs.refresh && lhs.epoch == rhs.epoch && lhs.owner == rhs.owner
                && lhs.supported == rhs.supported && lhs.host_id.utf8.elementsEqual(rhs.host_id.utf8)
                && lhs.project.utf8.elementsEqual(rhs.project.utf8) && lhs.q.utf8.elementsEqual(rhs.q.utf8)
                && lhs.origin_session_id.map { Data($0.utf8) } == rhs.origin_session_id.map { Data($0.utf8) }
        }
    }
    private struct Removal: Encodable { let host_id, request_id: String }
    let subject: FieldSubject
    let access: FieldQuoteAccess
    let snapshot: ForumSnapshot
    @Binding var fromSession: Bool
    let open: (SavedForumQuote) -> Void
    @Environment(\.fieldQuoteReadEpoch) private var epoch
    @State private var searchBytes = Data()
    private struct Results {
        let items: [SavedForumQuote]
        let nextBefore: Int64?
        let digest: SHA256Digest
        let depth: Int
        let madeProgress: Bool
    }
    @State private var page: Results?
    @State private var displayed: Query?
    @State private var position: FieldReadingPosition?
    @State private var refresh = 0
    @State private var failed = false
    @State private var confirming: String?
    @State private var removing: String?
    @State private var removalError = false

    var body: some View {
        let term = String(decoding: searchBytes, as: UTF8.self)
        let origin = fromSession && subject.kind == .session ? subject.id : nil
        let query = Query(host_id: access.host, project: subject.project, q: term, before: nil,
                          origin_session_id: origin, supported: origin == nil || access.supportsOriginSession,
                          refresh: refresh, owner: FieldReaderScope(subject, access), epoch: epoch)
        VStack(alignment: .leading, spacing: 7) {
            FieldPassageSearch(text: term) { text in
                let bytes = Data(text.utf8)
                if bytes != searchBytes {
                    searchBytes = bytes
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .vaporPageMargin(.compact)
            if subject.kind == .session, access.supportsOriginSession || fromSession {
                Toggle("Saved from this session’s Field", isOn: Binding(get: { fromSession }, set: {
                    fromSession = $0
                }))
                .toggleStyle(VaporToggleStyle())
                .accessibilityIdentifier("vapor.field.quote.fromSession").vaporPageMargin(.compact)
            }
            if !query.supported {
                Text("Session filtering is unavailable on this host.").font(VaporFont.reading(12)).vaporPageMargin(.compact)
            } else if query.epoch != nil, query == displayed, let page, let position {
                VaporSmoothScrollView(controller: position.controller) {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(page.items) { quote in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: quote.text).font(VaporFont.reading(13)).textSelection(.enabled)
                                if !quote.selection.comment.isEmpty { VaporMarkdown(quote.selection.comment, size: 12) }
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
                            Text(page.nextBefore == nil ? "No saved passages match." : "No matches on this page.").font(VaporFont.reading(12))
                        }
                        if let next = page.nextBefore {
                            VaporNextPage("Older passages", id: next, failure: "Couldn’t read older passages.",
                                          automatic: page.madeProgress) {
                                do {
                                    let result = try await read(query, after: page)
                                    guard !Task.isCancelled, query == displayed,
                                          self.page?.nextBefore == next else { return }
                                    position.mark.page = result.digest
                                    self.page = result
                                } catch {
                                    guard !Task.isCancelled, query == displayed else { return }
                                    if VaporClientError.canRetryRead(error) { throw error }
                                    self.page = nil
                                    displayed = nil
                                    self.position = nil
                                    failed = true
                                }
                            }.disabled(removing != nil)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).vaporPageMargin(.compact)
                }.id(ObjectIdentifier(position))
            } else if term.utf8.count > 256 {
                Text("Use a shorter search.").font(VaporFont.reading(12)).vaporPageMargin(.compact)
            } else if failed {
                Button("Search unavailable · Retry") { refresh += 1 }.vaporPageMargin(.compact)
            } else { ProgressView().controlSize(.small) }
            if removalError { Text("Couldn’t confirm removal. Check the saved passages before trying again.").font(VaporFont.reading(12)).vaporPageMargin(.compact) }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .foregroundStyle(VaporTheme.ink)
        .task(id: query) {
            let previous = query.follows(displayed) ? position?.mark : nil
            let depth = previous == nil ? 1 : page?.depth ?? 1
            page = nil; displayed = nil; position = nil; failed = false; confirming = nil
            guard query.owner != nil, query.supported, query.epoch != nil, query.q.utf8.count <= 256 else { return }
            do {
                if !query.q.isEmpty { try await Task.sleep(for: .milliseconds(150)) }
                // A permission refresh must reauthorize every page. Only
                // restore the offset for an identical, freshly read sequence.
                var result = try await read(query)
                while result.depth < depth, result.nextBefore != nil {
                    result = try await read(query, after: result)
                }
                let y = previous?.page == result.digest ? previous?.y : nil
                position = FieldReadingPosition(.init(y: y, page: result.digest))
                page = result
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

    private func read(_ query: Query, after previous: Results? = nil) async throws -> Results {
        var request = query
        request.before = previous?.nextBefore
        let data = try await access.run(.search, JSONEncoder().encode(request))
        try Task.checkCancellation()
        let page = try FieldQuotePage.read(data, subject: subject, before: request.before,
                                           fromThisSession: request.origin_session_id != nil)
        let items = previous?.items ?? []
        let ids = Set(items.map(\.id))
        guard page.items.allSatisfy({ !ids.contains($0.id) }) else { throw VaporClientError.invalidResponse }
        struct Page: Encodable { let items: [SavedForumQuote]; let next: Int64? }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var digest = SHA256()
        if let previous { digest.update(data: Data(previous.digest)) }
        digest.update(data: try encoder.encode(Page(items: page.items, next: page.nextBefore)))
        return Results(items: items + page.items, nextBefore: page.nextBefore, digest: digest.finalize(),
                       depth: (previous?.depth ?? 0) + 1, madeProgress: !page.items.isEmpty)
    }
}
#endif
