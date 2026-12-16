// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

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
}

/// Changing account, endpoint or selected host disposes the in-memory historical page.
public struct SessionHistoryScope: Hashable {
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
    public var displayed: SessionHistoryRow?
    public private(set) var error: String?
    public private(set) var revision = UUID()

    public init(hostID: String?) { self.hostID = hostID }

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
        displayed = nil
        revision = UUID()
    }

    public mutating func complete(_ result: Result<SessionHistoryPage, Error>, revision expected: UUID) {
        guard revision == expected else { return }
        switch result {
        case .success(let result): page = result
        case .failure(let failure): error = failure.localizedDescription
        }
    }
}
