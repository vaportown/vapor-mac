// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

// MARK: - Vapor Forum Canonical Wire & SQLite/D1 Projection Models

public enum ForumThreadKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case discussion
    case task
    case decision
    case incident
}

public enum ForumAuthorKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case agent
    case human
}

public enum ForumDecisionStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case proposed
    case kept
    case retired
}

public struct ForumAttachmentRef: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let sha256: String
    public let bytes: UInt64
    public let mime: String
    public let name: String

    public var id: String { sha256 }

    public init(sha256: String, bytes: UInt64, mime: String, name: String) {
        self.sha256 = sha256
        self.bytes = bytes
        self.mime = mime
        self.name = name
    }
}

/// The persisted daemon protocol uses UTC seconds. UI sorting uses the same values.
public struct ForumThread: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let project: String
    public let title: String
    public let status: String
    public let authorLabel: String
    public let createdAt: UInt64
    public let updatedAt: UInt64

    enum CodingKeys: String, CodingKey {
        case id, project, title, status
        case authorLabel = "created_by", createdAt = "created_at_secs", updatedAt = "updated_at_secs"
    }
}

public struct ForumPost: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let threadId: String
    public let project: String
    public let authorLabel: String
    public let bodyMd: String
    public let createdAt: UInt64
    enum CodingKeys: String, CodingKey {
        case id, project, threadId = "thread_id", authorLabel = "author", bodyMd = "body", createdAt = "created_at_secs"
    }
}

/// Post IDs may have been imported or minted by an older writer. Match the CLI's single-segment grammar.
public enum ForumPostReference {
    public static func accepts(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }
}

/// The reader returns these coordinates for both the paired HTTP read and the local CLI read.
public struct ForumPostLocation: Decodable, Sendable {
    public struct Post: Decodable, Sendable {
        public let id: String
        public let threadId: String
        public let project: String

        enum CodingKeys: String, CodingKey { case id, project, threadId = "thread_id" }
    }
    public let host: String
    public let post: Post
}

/// Coordinates the person confirmed. The host constructs the fixed prompt from the post ID.
public struct ForumPostDispatchRequest: Codable, Equatable, Sendable {
    public let hostId: String
    public let threadId: String
    public let project: String
    public let cwd: String

    enum CodingKeys: String, CodingKey { case hostId = "host_id", threadId = "thread_id", project, cwd }

    public init(hostId: String, threadId: String, project: String, cwd: String) {
        self.hostId = hostId
        self.threadId = threadId
        self.project = project
        self.cwd = cwd
    }
}

public struct ForumQuestion: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let project: String
    public let responder: String
    public let question: String
    public let author: String
    public let answer: String?
    public let answeredBy: String?
    public let keptDecisionId: String?
    public let createdAt: UInt64
    public let updatedAt: UInt64
    public var isUnansweredOwnerQuestion: Bool { responder == "owner" && answer == nil }
    enum CodingKeys: String, CodingKey {
        case id, project, question, author, answer, responder = "audience", answeredBy = "answered_by"
        case keptDecisionId = "promoted_decision_id", createdAt = "created_at_secs", updatedAt = "updated_at_secs"
    }
}

public struct ForumDecision: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let project: String
    public let title: String
    public let rationale: String
    public let status: ForumDecisionStatus
    public let author: String
    public let createdAt: UInt64
    public let updatedAt: UInt64
    enum CodingKeys: String, CodingKey {
        case id, project, title, status, author, rationale = "summary"
        case createdAt = "created_at_secs", updatedAt = "updated_at_secs"
    }
}

public struct ForumAnswerRequest: Codable, Equatable, Hashable, Sendable {
    public let answer: String
    public let keepDecision: Bool

    enum CodingKeys: String, CodingKey {
        case answer
        case keepDecision = "keep_decision"
    }

    public init(answer: String, keepDecision: Bool = false) {
        self.answer = answer
        self.keepDecision = keepDecision
    }
}

public struct ForumPostRequest: Codable, Equatable, Hashable, Sendable {
    public let threadId: String
    public let authorKind: ForumAuthorKind
    public let authorLabel: String
    public let bodyMd: String
    public let citations: [String]

    enum CodingKeys: String, CodingKey {
        case threadId = "thread_id"
        case authorKind = "author_kind"
        case authorLabel = "author_label"
        case bodyMd = "body_md"
        case citations
    }

    public init(
        threadId: String,
        authorKind: ForumAuthorKind = .human,
        authorLabel: String = "owner",
        bodyMd: String,
        citations: [String] = []
    ) {
        self.threadId = threadId
        self.authorKind = authorKind
        self.authorLabel = authorLabel
        self.bodyMd = bodyMd
        self.citations = citations
    }
}

public struct ForumClaim: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let project: String
    public let title: String
    public let status: String
    public let assignee: String?
    public let fence: UInt64
}

public struct ForumSnapshot: Codable, Equatable, Hashable, Sendable {
    public var tasks: [ForumClaim]
    public var threads: [ForumThread]
    public var posts: [ForumPost]
    public var questions: [ForumQuestion]
    public var decisions: [ForumDecision]

    public init(
        tasks: [ForumClaim] = [],
        threads: [ForumThread] = [],
        posts: [ForumPost] = [],
        questions: [ForumQuestion] = [],
        decisions: [ForumDecision] = []
    ) {
        self.tasks = tasks
        self.threads = threads
        self.posts = posts
        self.questions = questions
        self.decisions = decisions
    }

    public var unansweredOwnerQuestions: [ForumQuestion] {
        questions.filter(\.isUnansweredOwnerQuestion)
    }
}


/// Identifies the account and host backing a Forum page across asynchronous reconnects.
public struct ForumConnection: Hashable, Sendable {
    public let mode: RelayConnectionMode
    public let hostId: String?
    public let online: Bool

    public init(mode: RelayConnectionMode, hostId: String?, online: Bool = true) {
        self.mode = mode
        self.hostId = hostId
        self.online = online
    }
}
