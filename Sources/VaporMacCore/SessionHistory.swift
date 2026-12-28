// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation

public struct SessionHistoryCursor: Codable, Equatable, Hashable, Sendable {
    public let updatedAtSecs: String
    public let id: String
    enum CodingKeys: String, CodingKey { case updatedAtSecs = "updated_at_secs", id }

    public var isValid: Bool {
        guard let seconds = Int64(updatedAtSecs), seconds >= 0, String(seconds) == updatedAtSecs else { return false }
        return !id.isEmpty && id.utf8.count <= 2048 && !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    public func precedes(_ prior: Self) -> Bool {
        guard let time = Int64(updatedAtSecs), let previous = Int64(prior.updatedAtSecs) else { return false }
        return time < previous || (time == previous && id.utf8.lexicographicallyPrecedes(prior.id.utf8))
    }
}

/// The archive can project large records without opening unbounded prompt or facet data.
public struct SessionHistoryRow: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var identityKey: String { SessionIdentity.component(id) }
    public let updatedAtSecs: UInt64
    public let title: String
    public let project: String
    public let prompt: String
    public let headline: String?
    public let state: TaskState?
    enum CodingKeys: String, CodingKey { case id, title, project, prompt, headline, state, updatedAtSecs = "updated_at_secs" }

    private var sessionTitle: (display: String, source: String) {
        TaskPresentation.sessionTitle(title, prompt: prompt, project: project)
    }

    public var displayTitle: String { sessionTitle.display }
    public var titleSource: String { sessionTitle.source }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: TaskRecord.CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        updatedAtSecs = try fields.decode(UInt64.self, forKey: .updatedAtSecs)
        title = try TaskRecord.automaticTitle(in: fields)
        project = try fields.decode(String.self, forKey: .project)
        prompt = try fields.decode(String.self, forKey: .prompt)
        headline = try fields.decodeIfPresent(String.self, forKey: .headline)
        state = try fields.decodeIfPresent(TaskState.self, forKey: .state)
    }

    public init(_ record: TaskRecord) {
        id = record.id
        title = record.title
        project = record.project
        prompt = record.prompt
        headline = record.headline
        state = record.state
        updatedAtSecs = record.updatedAtSecs
    }
}

public struct SessionHistoryPage: Codable, Equatable, Sendable {
    public let tasks: [SessionHistoryRow]
    public let nextCursor: SessionHistoryCursor?
    public let previewIds: [String]
    /// An on-device presentation flag. Wire data cannot mark its own source as trusted.
    public private(set) var fromDevice = false
    public func markedDeviceCopy() -> Self {
        var page = self
        page.fromDevice = true
        return page
    }
    enum CodingKeys: String, CodingKey { case tasks, nextCursor = "next_cursor", previewIds = "preview_ids" }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        tasks = try values.decode([SessionHistoryRow].self, forKey: .tasks)
        nextCursor = try values.decodeIfPresent(SessionHistoryCursor.self, forKey: .nextCursor)
        previewIds = try values.decodeIfPresent([String].self, forKey: .previewIds) ?? []
    }

    public init(tasks: [SessionHistoryRow], nextCursor: SessionHistoryCursor? = nil, previewIds: [String] = []) {
        self.tasks = tasks
        self.nextCursor = nextCursor
        self.previewIds = previewIds
    }

    fileprivate struct SourceChanged: LocalizedError {
        var errorDescription: String? { "The source of this history changed. Retry to read from the start." }
    }

    /// One gesture may skip a bounded number of empty windows. Even an
    /// empty page owns its cursor. A paired phone and a Mac do not
    /// necessarily have the same records before it.
    @MainActor package static func scan(
        before: SessionHistoryCursor?, fromDevice: Bool?, skips: Int,
        read: (SessionHistoryCursor?) async throws -> Self,
        shouldSkip: (Self) -> Bool
    ) async throws -> Self {
        var cursor = before
        var expected = fromDevice
        var remaining = skips
        while true {
            try Task.checkCancellation()
            let page = try await read(cursor)
            try Task.checkCancellation()
            if let expected, page.fromDevice != expected { throw SourceChanged() }
            expected = page.fromDevice
            guard let next = page.nextCursor else { return page }
            guard next.isValid, cursor.map({ next.precedes($0) }) != false else {
                throw VaporClientError.invalidResponse
            }
            guard remaining > 0, shouldSkip(page) else { return page }
            remaining -= 1
            cursor = next
        }
    }
}

/// Changing account, endpoint or selected host disposes the in-memory historical page.
public struct SessionHistoryScope: Hashable, Sendable {
    private let connection: RelayConnectionMode
    private let endpoint: URL
    private let hostID: String?
    private let hosts: [String]

    public init(client: VaporClient, hostID: String?, hosts: [HostSummary]) {
        connection = client.mode
        endpoint = client.cloudBaseURL
        self.hostID = hostID.map(SessionIdentity.component)
        self.hosts = hosts.map(\.identityKey).sorted()
    }
}

public struct SessionHistoryBrowser: Sendable {
    public var hostID: String?
    public var query = ""
    public private(set) var submitted = ""
    public var cursors: [SessionHistoryCursor] = []
    public private(set) var page: SessionHistoryPage?
    // Build this on the first append and discard it with the loaded rows.
    private var identities: Set<String> = []
    public var displayed: SessionHistoryRow?
    public private(set) var error: String?
    public private(set) var revision = UUID()

    public private(set) var loading: Bool
    public private(set) var madeProgress = true

    public init(hostID: String?, autoStart: Bool = true) {
        self.hostID = hostID
        loading = autoStart
    }

    public mutating func selectHost(_ hostID: String?) {
        self = Self(hostID: hostID)
    }

    public mutating func search() {
        guard query.utf8.count <= 256 else { return }
        submitted = query.trimmingCharacters(in: .whitespacesAndNewlines)
        cursors = []
        reload()
    }

    public mutating func reload() {
        error = nil
        page = nil
        identities = []
        displayed = nil
        loading = true
        madeProgress = true
        revision = UUID()
    }

    /// An interrupted read retries its own cursor. A new search or connection
    /// gets a different revision, so its predecessor cannot append late rows.
    public mutating func requestOlder() {
        guard !loading, page == nil || page?.nextCursor != nil else { return }
        if let cursor = page?.nextCursor, error == nil { cursors.append(cursor) }
        error = nil
        loading = true
        revision = UUID()
    }

    public mutating func complete(_ result: Result<SessionHistoryPage, Error>, revision expected: UUID) {
        guard revision == expected, loading else { return }
        loading = false
        switch result {
        case .success(let incoming):
            guard let previous = page else {
                page = incoming
                madeProgress = !incoming.tasks.isEmpty
                return
            }
            guard incoming.fromDevice == previous.fromDevice else {
                // The iPhone's saved records can have a different cut of history.
                // A cursor from the Mac must not splice the two sources together.
                clearResults()
                error = SessionHistoryPage.SourceChanged().localizedDescription
                return
            }
            if let next = incoming.nextCursor, let before = previous.nextCursor, !next.precedes(before) {
                error = "Couldn’t advance through session history. Retry or start a new search."
                return
            }
            if identities.isEmpty {
                identities = Set(previous.tasks.map(\.identityKey))
            }
            var added = Set<String>()
            let additions = incoming.tasks.filter { row in
                let key = row.identityKey
                guard identities.insert(key).inserted else { return false }
                added.insert(key)
                return true
            }
            let previews = incoming.previewIds.filter { added.contains(SessionIdentity.component($0)) }
            let combined = SessionHistoryPage(tasks: previous.tasks + additions, nextCursor: incoming.nextCursor,
                                              previewIds: previous.previewIds + previews)
            page = previous.fromDevice ? combined.markedDeviceCopy() : combined
            madeProgress = !additions.isEmpty
        case .failure(let failure):
            if !VaporClientError.canRetryRead(failure) { clearResults() }
            error = page == nil ? failure.localizedDescription : "Couldn’t load older sessions. Check your connection."
        }
    }

    private mutating func clearResults() {
        page = nil
        identities = []
        displayed = nil
        cursors = []
    }
}
