// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Keep the account-wide replica distinct from a read on the only listed Mac.
/// Retire old requests even when the selection changes back between view updates.
public struct CompanionForumSelection: Sendable {
    private var selected: String?
    private var restricted = false
    public private(set) var remoteHost: String?
    public private(set) var visit: UInt64 = 0

    public init() {}

    public mutating func invalidate() { visit &+= 1 }

    public mutating func observe(_ state: PoolState) {
        let candidate = state.selectedHostId ?? (state.hosts.count == 1 ? state.hosts[0].hostId : nil)
        let host = candidate.flatMap { id -> String? in
            guard !state.subscriptionRequired, !id.isEmpty,
                  id == id.trimmingCharacters(in: .whitespacesAndNewlines),
                  state.hosts.contains(where: { SessionIdentity.same($0.hostId, id) }) else { return nil }
            return id
        }
        guard !SessionIdentity.same(remoteHost, host) || !SessionIdentity.same(selected, state.selectedHostId)
                || restricted != state.subscriptionRequired else { return }
        selected = state.selectedHostId
        restricted = state.subscriptionRequired
        remoteHost = host
        invalidate()
    }

    public func scope(mode: RelayConnectionMode) -> ForumConnection {
        ForumConnection(mode: mode, hostId: selected, visit: visit)
    }
}

public enum CompanionForumWrite: Sendable {
    case reply(ForumThread, String)
    case answer(ForumQuestion, ForumAnswerRequest)

    public func matches(_ snapshot: ForumSnapshot) -> Bool {
        switch self {
        case let .reply(thread, _): snapshot.containsThread(thread)
        case let .answer(question, _): snapshot.containsOpenQuestion(question)
        }
    }

    #if os(macOS) || os(iOS)
    // spec[impl forum.compat.v1-routes]
    /// A host can redact the submitted text. Verify the record it wrote instead.
    public func send(using client: VaporClient, host: String) async throws -> ForumReplyReceipt? {
        try Task.checkCancellation()
        switch self {
        case let .reply(thread, body):
            let receipt = try await client.createForumPost(.init(threadId: thread.id, bodyMd: body),
                                                           hostId: host, project: thread.project)
            guard SessionIdentity.same(receipt.project, thread.project), SessionIdentity.same(receipt.threadId, thread.id),
                  !receipt.id.isEmpty else { throw VaporClientError.invalidResponse }
            return ForumReplyReceipt(receipt)
        case let .answer(question, payload):
            let receipt = try await client.answerForumQuestion(questionId: question.id, payload: payload,
                                                               hostId: host, project: question.project)
            guard SessionIdentity.same(receipt.project, question.project), SessionIdentity.same(receipt.id, question.id),
                  SessionIdentity.same(receipt.question, question.question), receipt.answer?.isEmpty == false
            else { throw VaporClientError.invalidResponse }
            return nil
        }
    }
    #endif
}

extension PairedOfflineWorkspace {
    /// Check the selected record and save in the same actor turn. A failed local
    /// write must never fall through to a second submission on the host.
    public func saveIfPresent(_ write: CompanionForumWrite) throws -> (saved: Bool, reply: ForumReplyReceipt?) {
        guard let data = try? forum(), write.matches(data) else { return (false, nil) }
        try Task.checkCancellation()
        switch write {
        case let .reply(thread, text):
            let id = try post(project: thread.project, thread: thread.id, body: text)
            return (true, ForumReplyReceipt(thread: thread, id: id))
        case let .answer(question, payload):
            try answer(question: question.id, text: payload.answer, keep: payload.keepDecision)
            return (true, nil)
        }
    }
}
