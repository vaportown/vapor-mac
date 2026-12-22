// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The routing projection omits native facets and prompts. Both signed-in devices
/// must resolve the same current row. Only the Mac can resolve its private trail.
public struct SharedChapterScope: Hashable, Sendable {
    private let fields: [String]
    private let selection: SessionSummaryRequest.Selection

    public init?(_ task: TaskRecord) {
        guard let host = task.hostId, SessionSummaryRequest.validID(host),
              let wrapper = task.sessionId, let selection = SessionSummaryRequest.Selection(task, host: host)
        else { return nil }
        if case .unknown = task.provider { return nil }
        self.selection = selection
        fields = [host, task.id, wrapper, task.provider.rawValue, String(task.createdAtSecs)]
    }

    /// Reject an ambiguous row even if one of the candidates matches the wrapper.
    public func resolve(in state: PoolState) -> TaskRecord? {
        let host = fields[0]
        guard state.uniqueHost(host)?.online == true else { return nil }
        var rows = state.filteredTasks.lazy.filter {
            SessionIdentity.same($0.hostId, host) && SessionIdentity.same($0.id, selection.taskID)
        }.makeIterator()
        guard let row = rows.next(), rows.next() == nil, Self(row) == self else { return nil }
        return row
    }

    /// No credential, account identifier, or routing identifier goes in the code.
    public func binding(owner: String?) throws -> Data {
        guard let owner, (1...256).contains(owner.utf8.count) else { throw CocoaError(.fileReadNoPermission) }
        let bytes = try JSONEncoder().encode(fields + [owner])
        return Data(TelemetryHash.sha256(Array(bytes)))
    }
}

/// Sent only inside an authenticated chapter page. This proves that the
/// separately scanned public code was shown for this exact conversation.
/// It contains no locator, recipient, or authority to open a reader or act.
public struct SharedChapterInput: Codable, Hashable, Sendable {
    private let digest: Data

    public init(_ locator: PairedInputLocator) throws {
        digest = Data(TelemetryHash.sha256(Array(try locator.json)))
    }

    public func matches(_ code: String) -> Bool {
        (try? Self(PairedInputLocator(code: code))) == self
    }

    fileprivate var valid: Bool { digest.count == 32 }
}

/// A sign-out and another sign-in can occur before SwiftUI draws a frame.
/// Retire the current grant synchronously and only once, including during setup.
/// spec[impl session.live.revocation]
@MainActor public final class SharedChapterAccess {
    private let scope: SharedChapterScope
    private var withdraw: (() -> Void)?
    private var shown: (code: SharedChapterInput, expires: Date)?

    public var input: SharedChapterInput? {
        guard withdraw != nil, let shown, shown.expires > Date() else { return nil }
        return shown.code
    }

    /// Only the Mac that owns the read grant can associate a reviewed code.
    public func showInput(_ locator: PairedInputLocator, for task: TaskRecord, until expires: Date) {
        guard withdraw != nil, SharedChapterScope(task) == scope,
              SessionIdentity.same(locator.host_id, task.hostId), task.state.isActive,
              expires > Date(), expires.timeIntervalSinceNow <= 301,
              let code = try? SharedChapterInput(locator) else { return }
        shown = (code, expires)
    }

    public func hideInput(_ locator: PairedInputLocator) {
        if shown?.code == (try? SharedChapterInput(locator)) { shown = nil }
    }

    public init(scope: SharedChapterScope, withdraw: @escaping () -> Void) {
        self.scope = scope
        self.withdraw = withdraw
    }

    public func observe(_ state: PoolState) {
        if scope.resolve(in: state) == nil { revoke() }
    }

    public func revoke() {
        let end = withdraw
        withdraw = nil
        shown = nil
        end?()
    }
}

/// The chapter projection has no slot for the pending request,
/// an excerpt, the original reply, a path, a title, or a local identifier.
/// spec[impl session.summary.relay-form] spec[impl session.timeline.not-stored]
public struct SharedChapterHistory: Codable, Equatable, Sendable {
    public struct Chapter: Codable, Equatable, Sendable {
        public let first: Int
        public let last: Int
        public let summary: String?
        /// The latest turn has a dedicated position below the current chapter.
        public let turns: [String?]?

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.first == rhs.first && lhs.last == rhs.last && SessionIdentity.same(lhs.summary, rhs.summary)
                && lhs.turns?.count == rhs.turns?.count
                && (lhs.turns ?? []).elementsEqual(rhs.turns ?? [], by: SessionIdentity.same)
        }
    }

    public private(set) var chapters: [Chapter]
    public let latest: String?
    public let pending: Bool
    public let input: SharedChapterInput?
    /// Only set by a separate, per-article action on the Mac.
    public var reading: NearbyReading.Offer?
    /// Only after a separate, person-approved preview check on the host.
    public var preview: NearbyFilePreview.Offer?
    /// An explicit folder choice carries no names or local handles.
    public var folder: NearbyFolder.Offer?

    /// The reader keeps a page until it changes. Preserve corrections to exact
    /// text and link destinations even when Swift considers two spellings equal.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pending == rhs.pending && lhs.input == rhs.input && lhs.reading == rhs.reading
            && lhs.preview == rhs.preview && lhs.folder == rhs.folder
            && SessionIdentity.same(lhs.latest, rhs.latest) && lhs.chapters == rhs.chapters
    }

    /// Only generated histories can be shared. Their gap starts immediately
    /// after the last completed turn, even when older chapters were omitted.
    public var firstMissingTurn: Int? {
        guard pending, let last = chapters.last?.last, last > 0, last < Int(UInt32.max) else { return nil }
        return last + 1
    }

    private static let limit = 384 * 1024
    private static let chapterLimit = 24
    public static let turnLimit = 96

    /// Fail closed for the entire field. Never shorten a fallback into something
    /// that could be mistaken for a generated summary. Leave file references local.
    private static func permitted(_ value: String, limit: Int) -> Bool {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, value.unicodeScalars.count <= limit,
              SessionChapters.isGenerated(text), !text.contains("Excerpt ·"),
              !text.hasPrefix("Summary unavailable"),
              !text.contains("/"), !text.contains("\\"), !text.contains("~"),
              !text.localizedCaseInsensitiveContains("file:"),
              !text.localizedCaseInsensitiveContains("%2f"), !text.localizedCaseInsensitiveContains("%5c")
        else { return false }
        return true
    }

    package static func permitsTurnSummary(_ value: String) -> Bool {
        permitted(value, limit: 512)
    }

    public init(_ page: SessionChapters, prompt: String, input: SharedChapterInput? = nil) throws {
        self.input = input
        guard page.source == .summaries, let turn = page.latestTurn else { throw CocoaError(.fileReadNoPermission) }
        let request = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        func safe(_ value: String, limit: Int) -> String? {
            guard Self.permitted(value, limit: limit),
                  request.isEmpty || !value.localizedCaseInsensitiveContains(request) else { return nil }
            return value
        }
        chapters = try page.chapters.suffix(Self.chapterLimit).map { row in
            var turns: [String?]?
            if row.turns != nil {
                let expanded = page.expandedTurns(for: row)
                guard expanded.count <= Self.turnLimit else { throw CocoaError(.fileReadTooLarge) }
                turns = expanded.map { safe($0.summary, limit: 512) }
            }
            return Chapter(first: row.first, last: row.last, summary: safe(row.summary, limit: 2048), turns: turns)
        }
        latest = safe(turn.summary, limit: 512)
        pending = page.pendingFrom != nil
    }

    /// Older peers can send any UInt32 chapter index. Preserve those
    /// sessions and withhold additional tabs if the ranges would overlap.
    public var acceptsTabs: Bool { chapters.allSatisfy { $0.last < 1 << 31 } }

    private var validTab: Bool {
        let count = [reading != nil, preview != nil, folder != nil].filter { $0 }.count
        return count == 0 || (count == 1 && acceptsTabs && reading?.valid != false &&
            preview?.valid != false && folder?.valid != false)
    }

    public func encode() throws -> Data {
        guard validTab else { throw CocoaError(.coderInvalidValue) }
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.limit else { throw CocoaError(.fileWriteOutOfSpace) }
        return data
    }

    public static func read(_ data: Data, expand: Int?) throws -> Self {
        guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        let page = try JSONDecoder().decode(Self.self, from: data)
        guard page.input?.valid != false, (1...chapterLimit).contains(page.chapters.count), page.validTab,
              page.latest.map({ permitted($0, limit: 512) }) ?? true,
              page.chapters.filter({ $0.turns != nil }).map(\.first) == expand.map({ [$0] }) ?? []
        else { throw CocoaError(.fileReadCorruptFile) }
        var previous = 0
        for chapter in page.chapters {
            guard chapter.first > 0, chapter.last >= chapter.first, chapter.last <= Int(UInt32.max),
                  previous == 0 || chapter.first == previous + 1,
                  chapter.summary.map({ permitted($0, limit: 2048) }) ?? true
            else { throw CocoaError(.fileReadCorruptFile) }
            if let turns = chapter.turns {
                let offset = page.chapters.last?.first == chapter.first ? 0 : 1
                guard turns.count == chapter.last - chapter.first + offset, turns.count <= turnLimit,
                      turns.compactMap({ $0 }).allSatisfy({ permitted($0, limit: 512) })
                else { throw CocoaError(.fileReadCorruptFile) }
            }
            previous = chapter.last
        }
        return page
    }

    /// Validate the entire response against the request on the wire. A tap
    /// during transit can retire the expansion, but never an offer withdrawal.
    public static func read(_ data: Data, requested: Int?, displaying: Int?) throws -> Self {
        var page = try read(data, expand: requested)
        if let requested, requested != displaying,
           let index = page.chapters.firstIndex(where: { $0.first == requested }) {
            let row = page.chapters[index]
            page.chapters[index] = Chapter(first: row.first, last: row.last, summary: row.summary, turns: nil)
        }
        return page
    }

    public func permits(_ first: Int) -> Bool {
        guard let chapter = chapters.first(where: { $0.first == first }) else { return false }
        let count = chapter.last - chapter.first + (chapters.last?.first == first ? 0 : 1)
        return (1...Self.turnLimit).contains(count)
    }
}
