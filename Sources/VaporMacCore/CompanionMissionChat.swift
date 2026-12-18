// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A Mission receipt describes a specific dispatch. A host can reuse a
/// task ID, so never act on that ID alone after the person leaves a draft.
public enum CompanionMissionChat {
    public enum Failure: Error { case changed, unsupported }

    /// Lives only for the selected detail. Title, replies and progress
    /// can change, but the original dispatch and its workspace cannot.
    struct Receipt: Equatable, Sendable {
        private let session: PairedQuestionSession
        private let origin: TaskOrigin
        private let project: String
        private let cwd: String
        private let prompt: String

        init(_ row: TaskRecord, attachingTo launch: TaskRecord? = nil) {
            session = launch.map { PairedQuestionSession(row, attachingTo: $0) } ?? PairedQuestionSession(row)
            // vapor-proto omits the default origin on dispatched tasks.
            origin = row.origin ?? .dispatch
            project = row.project
            cwd = row.cwd
            prompt = row.prompt
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.session == rhs.session && lhs.origin == rhs.origin && SessionIdentity.same(lhs.project, rhs.project) &&
                SessionIdentity.same(lhs.cwd, rhs.cwd) && SessionIdentity.same(lhs.prompt, rhs.prompt)
        }

        func accepts(_ row: TaskRecord, attachingTo launch: TaskRecord? = nil) -> Bool {
            origin == .dispatch && row.state.isActive && row.facets["vapor.mission"] == nil &&
                self == Receipt(row, attachingTo: launch)
        }
    }

    public static func sameReceipt(_ row: TaskRecord, as receipt: TaskRecord) -> Bool {
        Receipt(row) == Receipt(receipt)
    }

    public static func canFocus(_ row: TaskRecord) -> Bool {
        guard let block = row.rexBlock, let host = row.hostId, !host.isEmpty, !row.id.isEmpty,
              !row.rexSession.isEmpty,
              !block.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return Receipt(row).accepts(row)
    }

    @MainActor
    public static func open(_ receipt: TaskRecord, alsoOnMac: Bool,
                            authorized: @MainActor () -> Bool,
                            read: @MainActor () async throws -> [TaskRecord],
                            focus: @MainActor (TaskRecord) async throws -> FocusTaskResponse) async throws -> TaskRecord {
        func current() throws {
            guard !Task.isCancelled, authorized() else { throw CancellationError() }
        }
        try current()
        let expected = Receipt(receipt)
        guard let host = receipt.hostId, !host.isEmpty, !receipt.id.isEmpty, expected.accepts(receipt) else {
            throw Failure.changed
        }
        func confirmed(_ binding: Receipt, attachingTo launch: TaskRecord? = nil) async throws -> TaskRecord {
            let rows = try await read()
            try current()
            let sameID = rows.lazy.filter {
                SessionIdentity.same($0.hostId, host) && SessionIdentity.same($0.id, receipt.id)
            }.prefix(2)
            guard sameID.count == 1, let row = sameID.first,
                  binding.accepts(row, attachingTo: launch) else { throw Failure.changed }
            return row
        }

        let target = try await confirmed(expected, attachingTo: canFocus(receipt) ? receipt : nil)
        guard alsoOnMac else { return target }
        guard canFocus(receipt), canFocus(target) else { throw Failure.unsupported }
        do {
            let opened = try await focus(target)
            try current()
            guard opened.focusedBlock, SessionIdentity.same(opened.rexSession, target.rexSession),
                  target.rexWindow == nil || SessionIdentity.same(opened.rexWindow, target.rexWindow),
                  target.rexBlock == nil || SessionIdentity.same(opened.rexBlock, target.rexBlock) else {
                throw Failure.changed
            }
        } catch VaporClientError.httpError(let status, _) where status == 403 || status == 404 {
            try current()
            throw Failure.unsupported
        } catch VaporClientError.httpError(let status, _) where status == 412 {
            try current()
            throw Failure.changed
        } catch VaporClientError.httpError(let status, _) where status == 409 {
            // A newer request owns host focus. Never repeat the focus
            // command. The phone can still open the exact surviving chat.
            try current()
        }
        return try await confirmed(Receipt(target))
    }
}

extension VaporClient {
    /// A separate endpoint keeps an older host from ignoring the selection.
    /// No message or workspace path is copied into the focus request.
    func confirmedFocusRequest(_ task: TaskRecord) throws -> URLRequest {
        guard let host = task.hostId, CompanionMissionChat.canFocus(task) else {
            throw CompanionMissionChat.Failure.unsupported
        }
        func digest(_ text: String) -> String {
            TelemetryHash.hex(TelemetryHash.sha256(Array(text.utf8)))
        }
        func field<T>(_ value: T?) -> Any {
            if let value { return value }
            return NSNull()
        }
        let selection: [String: Any] = [
            "task_id": task.id, "host_id": host, "created_at_secs": task.createdAtSecs,
            "provider": task.provider.rawValue, "session_id": field(task.sessionId),
            "account_id": field(task.accountId), "pid": field(task.pid), "rex_session": task.rexSession,
            "rex_window": field(task.rexWindow), "rex_block": field(task.rexBlock),
            "prompt_sha256": digest(task.prompt), "project_sha256": digest(task.project), "cwd_sha256": digest(task.cwd)
        ]
        let path = "/v1/tasks/\(Self.encodePathSegment(task.id))/focus-confirmed"
        let body = try JSONSerialization.data(withJSONObject: selection, options: [.sortedKeys])
        guard body.count <= 8 * 1024 else { throw CompanionMissionChat.Failure.unsupported }
        var request = try buildRequest(method: "POST", path: path, queryItems: [URLQueryItem(name: "host_id", value: host)],
                                       body: body)
        request.timeoutInterval = Self.focusTimeout
        return request
    }

    #if os(macOS) || os(iOS)
    public func focusConfirmedTask(_ task: TaskRecord) async throws -> FocusTaskResponse {
        let request = try confirmedFocusRequest(task)
        return try JSONDecoder().decode(FocusTaskResponse.self, from: await executeRaw(request))
    }
    #endif
}
