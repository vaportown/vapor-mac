// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
#if os(macOS)
import Foundation
import VaporMacCore

/// Only the selected local host may resolve a tab. Neither an agent's target
/// nor a piece of Markdown may supply a command, path or destination.
package struct PanelLibrary: Sendable {
    package enum Action: String, Sendable { case files, list, search, read, confirmLink, keep, forget, meta, cat, status, on, off, choices, save }
    package typealias Run = @MainActor @Sendable (FieldSubject, Action, String?, Data) async throws -> Data
    package let links: Bool
    let writingPolicy: Bool
    let reading: NearbyReading.Publisher?
    let preview: NearbyFilePreview.Publisher?
    private let host: Data?
    private let generation: UInt64
    let pdf: (@Sendable (Data) -> CGImage?)?
    package let run: Run

    package init(links: Bool, host: String? = nil, generation: UInt64 = 0, writingPolicy: Bool = false,
                 reading: NearbyReading.Publisher? = nil, preview: NearbyFilePreview.Publisher? = nil,
                 pdf: (@Sendable (Data) -> CGImage?)? = nil,
                 run: @escaping Run) {
        self.reading = reading
        self.preview = preview
        self.pdf = pdf
        self.links = links
        self.writingPolicy = writingPolicy
        self.host = host.map { Data($0.utf8) }
        self.generation = generation
        self.run = run
    }

    /// A reconnect can replace access to the same subject without changing its tab.
    private struct Scope: Hashable {
        let subject: FieldSubject
        let target: String?
        let host: Data?
        let generation: UInt64
        let writingPolicy: Bool
    }

    func scope(_ subject: FieldSubject, target: String?) -> some Hashable {
        Scope(subject: subject, target: target, host: host, generation: generation, writingPolicy: writingPolicy)
    }

    private struct Request: Encodable {
        let subject: [String: String]
        var id: String?
        var revision: UInt64?
        var filter: Filter?
        var semantic: Bool?
        var url: String?
        var `private`: Bool?

        init(_ source: FieldSubject) throws {
            subject = try JSONDecoder().decode([String: String].self, from: ConversationPanel.query(source))
        }
    }

    struct Filter: Encodable, Hashable, Sendable {
        var q = ""
        var format: String?
        var kept: Bool?
        var offset = 0
        let limit = 25
    }

    struct Item: Codable, Sendable, Identifiable {
        let id: String
        let revision: UInt64
        let title: String
        let url: String
        let format: String
        let markdown: String
        let summary: String
        let kept: Bool
        let proposal_for: String?
        let proposal_revision: UInt64?

        var source: String { URLComponents(string: url)?.host ?? url }
        var label: String { kept ? "Saved" : proposal_for == nil ? "Suggestion" : "Proposed edit" }

        static func validID(_ id: String) -> Bool {
            ConversationPanel.validLinkID(id)
        }

        static func validAddress(_ url: String) -> Bool {
            guard url.utf8.count <= 8192, url.utf8.allSatisfy({ (33...126).contains($0) }),
                  let parsed = URLComponents(string: url) else { return false }
            return ["http", "https"].contains(parsed.scheme) && parsed.host?.isEmpty == false
                && parsed.user == nil && parsed.password == nil
        }

        var valid: Bool {
            guard Self.validID(id), revision > 0, revision < UInt64(Int64.max),
                  !title.isEmpty, title.utf8.count <= 512,
                  !title.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || (0x2028...0x202e).contains($0.value) || (0x2066...0x2069).contains($0.value) }),
                  Self.validAddress(url),
                  summary.utf8.count <= 2048, markdown.utf8.count <= 1024 * 1024,
                  format == "article" || format == "pdf" else { return false }
            let breaks = markdown.utf8.reduce(0) { $1 == 12 ? $0 + 1 : $0 }
            guard breaks == 0 || format == "pdf" && breaks < 1024 else { return false }
            if let target = proposal_for {
                guard !kept, target != id, Self.validID(target), let base = proposal_revision else { return false }
                return base > 0 && base < UInt64(Int64.max)
            }
            return proposal_revision == nil
        }

        func replaces(_ original: Self) -> Bool {
            proposal_for == original.id && proposal_revision == original.revision && original.kept
                && original.url.utf8.elementsEqual(url.utf8) && original.format == format
        }

        func confirms(_ proposal: Self) -> Bool {
            kept && id == (proposal.proposal_for ?? proposal.id)
                && revision == (proposal.proposal_revision ?? proposal.revision) + 1
                && url.utf8.elementsEqual(proposal.url.utf8) && format == proposal.format
                && title.utf8.elementsEqual(proposal.title.utf8)
                && summary.utf8.elementsEqual(proposal.summary.utf8)
                && markdown.utf8.elementsEqual(proposal.markdown.utf8)
        }
    }

    struct Hit: Decodable, Sendable {
        let item: Item
        let headings: [String]
        let page: Int?
        let excerpt: String

        // Semantic search folds whitespace before taking 240 Unicode scalars.
        // Lexical search cuts first, so even a short excerpt can end mid-link.
        func excerptEnd(mode: String) -> VaporMarkdownPreview.SourceEnd {
            mode == "semantic" && excerpt.unicodeScalars.count < 240 ? .complete : .unverified
        }

        struct Key: Hashable {
            let itemID: String
            let page: Int?
            let headings: [String]
            let excerpt: String
        }
        var key: Key { Key(itemID: item.id, page: page, headings: headings, excerpt: excerpt) }
    }

    struct Result: Decodable, Sendable {
        let hits: [Hit]
        let mode: String

        // An insertion between offset reads can repeat a hit. Keep other
        // passages in that link, including distinct hits on the same page.
        func appending(_ page: Result) -> Self {
            var seen = Set(hits.map(\.key))
            return Self(hits: hits + page.hits.filter { seen.insert($0.key).inserted }, mode: mode)
        }
    }

    struct Policy: Decodable {
        enum Coverage: String, Decodable { case off, replies, writing }
        let enabled: Bool
        let revision: UInt64?
        let scope: Coverage?
        let host_id: String?
    }

    func policy(_ subject: FieldSubject, change: Bool? = nil, revision: UInt64? = nil) async throws -> Policy {
        struct Setting: Encodable {
            let host_id: String
            let scope = "writing"
            let revision: UInt64?
        }
        guard links else { throw CocoaError(.featureUnsupported) }
        let action: Action = change.map { $0 ? .on : .off } ?? .status
        var input = Data()
        if writingPolicy {
            guard let host, let selected = subject.host, host == Data(selected.utf8),
                  (change == nil) == (revision == nil) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            input = try JSONEncoder().encode(Setting(host_id: selected, revision: revision))
        }
        let bytes = try await run(subject, action, nil, input)
        let state = try JSONDecoder().decode(Policy.self, from: bytes)
        guard change == nil || state.enabled == change else { throw CocoaError(.fileReadCorruptFile) }
        if writingPolicy {
            guard let scope = state.scope, let read = state.revision,
                  SessionIdentity.same(state.host_id, subject.host),
                  state.enabled == (scope != .off), change != true || scope == .writing,
                  !state.enabled || read > 0,
                  revision.map({ $0 < UInt64.max && read == $0 + 1 }) ?? true else { throw CocoaError(.fileReadCorruptFile) }
        }
        return state
    }

    struct Choice: Hashable {
        let url: String
        let personal: Bool
    }

    func choices(_ scope: FieldSubject) async throws -> [Choice] {
        struct Batch: Decodable { let urls: [String]; let private_urls: [String]? }
        guard links, scope.kind == .session else { throw CocoaError(.featureUnsupported) }
        let data = try await run(scope, .choices, nil, JSONEncoder().encode(Request(scope)))
        let batch = try JSONDecoder().decode(Batch.self, from: data)
        let personal = batch.private_urls ?? []
        guard batch.urls.count <= 256, personal.count <= 256, personal.isEmpty || writingPolicy else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let urls = batch.urls.map { Choice(url: $0, personal: false) } + personal.map { Choice(url: $0, personal: true) }
        guard urls.allSatisfy({ Item.validAddress($0.url) }), Set(urls).count == urls.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return urls
    }

    func save(_ scope: FieldSubject, choice: Choice) async throws -> Item {
        let url = choice.url
        guard links, scope.kind == .session, Item.validAddress(url), !choice.personal || writingPolicy else {
            throw CocoaError(.coderInvalidValue)
        }
        var request = try Request(scope)
        request.url = url
        if choice.personal { request.private = true }
        let response = try await run(scope, .save, nil, JSONEncoder().encode(request))
        let saved = try JSONDecoder().decode(Item.self, from: response)
        guard saved.valid, saved.kept, saved.url.utf8.elementsEqual(url.utf8) else { throw CocoaError(.fileReadCorruptFile) }
        return saved
    }

    // spec[impl library.reader.search]
    func find(_ scope: FieldSubject, filter: Filter, semantic: Bool) async throws -> Result {
        guard links, filter.offset >= 0, filter.q.utf8.count <= 512,
              filter.q.split(whereSeparator: \.isWhitespace).count <= 16,
              !filter.q.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw CocoaError(.coderInvalidValue)
        }
        var body = try Request(scope)
        body.filter = filter
        body.semantic = semantic && !filter.q.isEmpty
        let bytes = try await run(scope, filter.q.isEmpty ? .list : .search, nil, JSONEncoder().encode(body))
        let result = try JSONDecoder().decode(Result.self, from: bytes)
        guard result.mode == "lexical" || (result.mode == "semantic" && body.semantic == true),
              result.hits.count <= filter.limit, result.hits.allSatisfy({ hit in
                  hit.item.valid && hit.item.markdown.isEmpty && hit.excerpt.utf8.count <= 8192
                      && (filter.kept == nil || hit.item.kept == filter.kept)
                      && (filter.format == nil || hit.item.format == filter.format)
                      && (hit.page.map { hit.item.format == "pdf" && (1...1024).contains($0) } ?? true)
              }) else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    func read(_ scope: FieldSubject, id: String) async throws -> Item {
        guard links, Item.validID(id) else { throw CocoaError(.coderInvalidValue) }
        return try await Self.article(scope, id: id, action: .read, run: run)
    }

    @concurrent private static func article(_ scope: FieldSubject, id: String, action: Action, run: Run) async throws -> Item {
        var body = try Request(scope)
        body.id = id
        let bytes = try await run(scope, action, nil, JSONEncoder().encode(body))
        let item = try JSONDecoder().decode(Item.self, from: bytes)
        guard item.valid, item.id == id else { throw CocoaError(.fileReadCorruptFile) }
        return item
    }

    /// A reload, a pending edit or a different host must not silently change
    /// what the person agreed to share.
    @MainActor func share(_ scope: FieldSubject, reviewed: Item, visit: UUID) async throws -> NearbyReading.Offer {
        guard links, reviewed.kept, reviewed.valid, let reading, reading.connection(for: scope) == visit, preview?.sharing != true,
              let site = URLComponents(string: reviewed.url)?.host else { throw CancellationError() }
        // The Mac fixes the scope and article at consent. The phone cannot
        // choose another record or substitute new text for an approved page.
        let recheck: NearbyReading.Publisher.Recheck = { [run, weak preview] in
            let fresh = try await Self.article(scope, id: reviewed.id, action: .confirmLink, run: run)
            guard !Task.isCancelled, preview?.sharing != true, fresh.kept, fresh.revision == reviewed.revision,
                  fresh.format == reviewed.format, SessionIdentity.same(fresh.title, reviewed.title),
                  SessionIdentity.same(fresh.url, reviewed.url), SessionIdentity.same(fresh.summary, reviewed.summary),
                  SessionIdentity.same(fresh.markdown, reviewed.markdown) else { throw CancellationError() }
        }
        try await recheck()
        return try reading.share(visit: visit, subject: scope, title: reviewed.title, site: site,
                                 pdf: reviewed.format == "pdf", summary: reviewed.summary, markdown: reviewed.markdown,
                                 recheck: recheck)
    }

    /// Keep and forget both require the precise revision on screen. A stale
    /// edit cannot replace an article reviewed at another revision.
    func apply(_ scope: FieldSubject, item: Item, original: Item?, forget: Bool) async throws -> Item? {
        guard links, item.valid, forget || (!item.kept && (item.proposal_for == nil || original.map(item.replaces) == true)) else {
            throw CocoaError(.coderInvalidValue)
        }
        var body = try Request(scope)
        body.id = item.id
        body.revision = item.revision
        let bytes = try await run(scope, forget ? .forget : .keep, nil, JSONEncoder().encode(body))
        if forget {
            struct Receipt: Decodable { let removed: Bool }
            guard try JSONDecoder().decode(Receipt.self, from: bytes).removed else { throw CocoaError(.fileReadCorruptFile) }
            return nil
        }
        let saved = try JSONDecoder().decode(Item.self, from: bytes)
        guard saved.valid, saved.confirms(item) else { throw CocoaError(.fileReadCorruptFile) }
        return saved
    }
}

package extension EnvironmentValues {
    @Entry var panelLibrary: PanelLibrary?
}
#endif

/// Keep the list's native clip behind the reader. Disabling the covered
/// document also suspends automatic paging until the reader returns.
struct LibraryViewport<Rows: View, Detail: View>: View {
    let reading: Bool
    let hasRows: Bool
    @ViewBuilder let rows: () -> Rows
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        ZStack(alignment: .topLeading) {
            if !reading || hasRows {
                rows()
                    .opacity(reading ? 0 : 1)
                    .disabled(reading)
                    .allowsHitTesting(!reading)
                    .accessibilityHidden(reading)
                    .environment(\.vaporViewportConcealed, reading)
            }
            if reading { detail() }
        }
    }
}
