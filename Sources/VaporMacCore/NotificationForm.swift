// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// A local person can read the host's bounded list. A paired phone receives one
/// previously approved notification and has no list operation.
public struct NotificationFormAccess: Sendable {
    package typealias Changes = @MainActor @Sendable (String?) -> AsyncStream<Void>
    private var changes: Changes?
    private var visit: UUID?
    private let receiptKey: @Sendable (Data) -> String
    public let host: String
    /// Stable for one authenticated connection or exact paired grant generation.
    public let mountID: String
    public let surface: String
    public let list: (@Sendable (String?) async throws -> NotificationFormList)?
    public let show: @Sendable (String) async throws -> NotificationFormRecord
    private let send: @Sendable (String, NotificationFormSubmission) async throws -> NotificationFormRecord

    public init(host: String, mountID: String, surface: String,
                receiptKey: @escaping @Sendable (Data) -> String,
                list: (@Sendable (String?) async throws -> NotificationFormList)? = nil,
                show: @escaping @Sendable (String) async throws -> NotificationFormRecord,
                answer: @escaping @Sendable (String, NotificationFormSubmission) async throws -> NotificationFormRecord) {
        self.host = host
        self.mountID = mountID
        self.receiptKey = receiptKey
        self.surface = surface
        self.list = list
        self.show = show
        self.send = answer
    }

    /// The host records the task ID in a declared question's session reference.
    /// A terminal attention label alone never grants an answer.
    public func question(_ item: NotificationFormList.Item, taskID: String,
                         isCurrent: @escaping @Sendable () async -> Bool) -> Self? {
        scoped(item, taskID: taskID, includeApproval: false, isCurrent: isCurrent)
    }

    /// Only the local Requests reader can open a declared one-time approval.
    /// The session detail checks the live task again before sending an answer.
    // spec[impl notification.needs-you.declared] spec[impl notification.answer.seen-version]
    public func sessionRequest(_ item: NotificationFormList.Item, taskID: String,
                               isCurrent: @escaping @Sendable () async -> Bool) -> Self? {
        scoped(item, taskID: taskID, includeApproval: true, isCurrent: isCurrent)
    }

    private func scoped(_ item: NotificationFormList.Item, taskID: String, includeApproval: Bool,
                        isCurrent: @escaping @Sendable () async -> Bool) -> Self? {
        guard surface == "mac", list != nil, NotificationFormRecord.validID(item.id),
              item.session_id?.utf8.elementsEqual(taskID.utf8) == true else { return nil }
        let base = self
        @Sendable func verify(_ record: NotificationFormRecord) throws -> NotificationFormRecord {
            guard record.id == item.id, record.session_id?.utf8.elementsEqual(taskID.utf8) == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if record.resolution != nil { return record }
            let actions = record.actions(for: base.surface)
            let approval = record.request?.answer?.kind == "approval"
            let allowed = approval ? ["allow_once", "reject_once", "approve", "decline", "dismiss"]
                                   : ["reply", "choose", "choose_many", "dismiss"]
            guard record.updated == item.updated, !actions.isEmpty,
                  !approval || includeApproval, actions.allSatisfy({ allowed.contains($0.id) }),
                  Set(actions.map(\.id)).count == actions.count else { throw CocoaError(.fileReadCorruptFile) }
            return record
        }
        @Sendable func current(_ id: String) async throws -> NotificationFormRecord {
            guard id == item.id, !Task.isCancelled, await isCurrent() else { throw CancellationError() }
            let record = try verify(await base.show(id))
            guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
            return record
        }
        var scoped = Self(host: host, mountID: mountID, surface: surface, receiptKey: receiptKey,
                    show: current, answer: { id, submission in
            let fresh = try await current(id)
            guard fresh.updated == submission.seen_updated, submission.matchesApproval(fresh),
                  fresh.actions(for: base.surface).contains(where: { $0.id == submission.action }),
                  !Task.isCancelled, await isCurrent() else { throw CocoaError(.fileReadCorruptFile) }
            return try verify(await base.answer(id, submission))
        })
        if let changes {
            scoped.visit = visit
            scoped.changes = { _ in changes(item.id) }
        }
        return scoped
    }

    /// Replacing a local reader remounts its view without changing the
    /// receipt key for a submitted answer. A paired grant has no list.
    package func observing(_ visit: UUID, changes: @escaping Changes) -> Self {
        guard surface == "mac", list != nil else { return self }
        var local = self
        local.visit = visit
        local.changes = changes
        return local
    }

    package func readerIdentity(for id: String) -> [Data] {
        guard let visit else { return identity(for: id) }
        return identity(for: id) + [Data(visit.uuidString.utf8)]
    }

    /// Seed the cursor before the first read so a change during that read
    /// cannot be lost. A failed read falls back to the previous cadence.
    @MainActor package func follow(_ id: String? = nil, read: @MainActor () async -> Bool) async {
        while !Task.isCancelled {
            if let changes {
                var retry = false
                for await _ in changes(id) {
                    guard !Task.isCancelled else { return }
                    if !(await read()) { retry = true; break }
                }
                if !retry { return }
            } else {
                _ = await read()
            }
            // Older readers and interrupted local reads keep the previous cadence.
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    public func identity(for id: String) -> [Data] {
        subject.identity(for: id)
    }

    public func answer(_ id: String, _ submission: NotificationFormSubmission) async throws -> NotificationFormRecord {
        guard submission.matches(id, access: self) else { throw CocoaError(.fileReadCorruptFile) }
        return try await send(id, submission)
    }
    public var subject: NotificationAnswerSubject {
        NotificationAnswerSubject(host: host, mountID: mountID, surface: surface, receiptKey: receiptKey)
    }

    #if canImport(CryptoKit)
    private static let receiptSaltKey = "notificationForm.receiptSalt.v1"

    /// A random device-local salt conceals low-entropy answers. Only the salt is
    /// persisted. The host revalidates authorization, version and answer independently.
    public static func deviceReceiptKey(defaults: UserDefaults) -> @Sendable (Data) -> String {
        let salt: Data
        if let existing = defaults.data(forKey: Self.receiptSaltKey), existing.count == 32 { salt = existing }
        else {
            let new = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            defaults.set(new, forKey: Self.receiptSaltKey)
            salt = new
        }
        let key = SymmetricKey(data: salt)
        return { bytes in HMAC<SHA256>.authenticationCode(for: bytes, using: key).prefix(16).map { String(format: "%02x", $0) }.joined() }
    }
    #endif

}

/// A reviewed answer is bound to one host, connection or grant, and surface.
/// This value carries no permission to list requests, read an answer or send it.
public struct NotificationAnswerSubject: Sendable {
    public let host: String
    let mountID: String
    public let surface: String
    let receiptKey: @Sendable (Data) -> String

    func identity(for id: String) -> [Data] {
        [host, mountID, surface, id].map { Data($0.utf8) }
    }

    fileprivate func requestID(record: NotificationFormRecord, action: String, value: NotificationChoiceValue?, text: String?) -> String {
        // The host and device receive the same opaque ID when the person explicitly
        // re-enters an identical answer to a still-current generation after relaunch.
        var parts = ["notification.answer.v1", host, mountID, record.id, record.updated, action]
        switch value {
        case .single(let option): parts += ["one", option]
        case .multiple(let options): parts += ["many"] + options
        case nil: parts += text.map { ["text", $0] } ?? ["action"]
        }
        var bytes = Data()
        for part in parts {
            var length = UInt64(part.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
            bytes.append(contentsOf: part.utf8)
        }
        return receiptKey(bytes)
    }
}

public struct NotificationFormList: Decodable, Sendable {
    public struct Item: Decodable, Identifiable, Sendable, Equatable {
        public let id: String
        public let title: String
        public let mission_id: String?
        public let session_id: String?
        public let updated: String
    }
    public let items: [Item]
    public let needs_you: Int
    public let next_before: String?
}

public struct NotificationFormRecord: Decodable, Sendable {
    public enum State: String, Decodable, Sendable { case open, acknowledged, resolved }
    public struct Request: Decodable, Sendable {
        public struct Action: Decodable, Sendable {
            public let id: String
            public let label: String
            public let surfaces: [String]?
        }
        public struct Answer: Decodable, Sendable { public let kind: String; public let options: [String]? }
        public let answer: Answer?
        public let actions: [Action]
        public let answer_path: String
        public let expires: String?
        fileprivate let deadline: Date?

        private enum CodingKeys: String, CodingKey { case answer, actions, answer_path, expires }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            answer = try fields.decodeIfPresent(Answer.self, forKey: .answer)
            actions = try fields.decode([Action].self, forKey: .actions)
            answer_path = try fields.decode(String.self, forKey: .answer_path)
            expires = try fields.decodeIfPresent(String.self, forKey: .expires)
            // Keep the original bytes for receipts. Parse once for this record,
            // then compare the deadline with the current time on every use.
            deadline = expires.flatMap { value in
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return formatter.date(from: value)
            }
        }
    }
    public struct Resolution: Decodable, Sendable {
        public let reason: String
        public let action: String?
        public let text: String?
        public let value: NotificationChoiceValue?

        /// Keep user answers literal, even if they happen to match an action ID.
        public var answerLabel: String? {
            if let text { return text }
            if let value { return value.display }
            guard reason == "answered" else { return action }
            switch action {
            case "allow_once": return "Allowed once"
            case "reject_once": return "Rejected once"
            default: return action
            }
        }
    }
    public let id: String
    public let mission_id: String?
    public let session_id: String?
    public let title: String
    public let body: String?
    public let detail: String?
    public let updated: String
    public let state: State
    public let request: Request?
    public let resolution: Resolution?
    public let snoozed_until: String?

    package var answerDeadline: Date? { request?.deadline }

    public func actions(for surface: String, now: Date = Date()) -> [Request.Action] {
        guard state != .resolved, resolution == nil, let request, request.answer_path == "mailbox",
              ["mac", "ios"].contains(surface), request.actions.count <= 8 else { return [] }
        if request.expires != nil {
            guard let expiration = answerDeadline, expiration > now else { return [] }
        }
        return request.actions.filter { action in
            let surfaces = action.surfaces ?? []
            return (surfaces.isEmpty || surfaces.contains(surface)) &&
                ["allow_once", "allow_always", "reject_once", "reject_always", "approve", "decline", "choose", "choose_many", "reply", "dismiss"].contains(action.id)
        }
    }

    /// One reviewed session decision. Require both alternatives, including
    /// their literal labels. A generic approval or terminal hint is local.
    public var isPairedDecision: Bool {
        guard session_id?.isEmpty == false, mission_id == nil,
              let request, request.answer?.kind == "approval",
              request.answer?.options?.isEmpty != false,
              request.actions.count == 2 else { return false }
        let actions = actions(for: "ios")
        return actions.count == 2
            && actions.contains { $0.id == "allow_once" && $0.label == "Allow once" }
            && actions.contains { $0.id == "reject_once" && $0.label == "Reject once" }
    }

    public static func validID(_ id: String) -> Bool {
        id.hasPrefix("ntf_") && (5...64).contains(id.utf8.count) && id.utf8.dropFirst(4).allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 95
        }
    }
}

public enum NotificationChoiceValue: Codable, Equatable, Sendable {
    case single(String), multiple([String])
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let s = try? container.decode(String.self) { self = .single(s) }
        else { self = .multiple(try container.decode([String].self)) }
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .single(let value): try container.encode(value)
        case .multiple(let values): try container.encode(values)
        }
    }
    public var display: String {
        switch self {
        case .single(let value): value
        case .multiple(let values): values.joined(separator: ", ")
        }
    }
}

public struct NotificationFormSubmission: Encodable, Sendable {
    // These local bindings prevent a reviewed answer moving between requests or
    // connections. The host receives the record ID in the route, not the body.
    private let identity: [Data]
    private let reviewedApproval: [Data?]?
    private enum CodingKeys: String, CodingKey { case host_id, request_id, seen_updated, action, value, text }
    public let host_id: String
    public let request_id: String
    public let seen_updated: String
    public let action: String
    public let value: NotificationChoiceValue?
    public let text: String?

    public func matches(_ id: String, access: NotificationFormAccess) -> Bool {
        identity == access.identity(for: id)
    }

    func matches(_ id: String, subject: NotificationAnswerSubject) -> Bool {
        identity == subject.identity(for: id)
    }

    // Keep the command and the decision byte-exact, even if an invalid host
    // response reuses a revision. These fields never enter the answer payload.
    private static func approval(_ record: NotificationFormRecord, action: String) -> [Data?]? {
        guard record.request?.answer?.kind == "approval" else { return nil }
        let label = record.request?.actions.first { $0.id == action }?.label
        return [record.mission_id, record.title, record.body, record.detail, label, record.request?.expires]
            .map { $0.map { Data($0.utf8) } }
    }

    fileprivate func matchesApproval(_ record: NotificationFormRecord) -> Bool {
        reviewedApproval == Self.approval(record, action: action)
    }

    public init?(record: NotificationFormRecord, access: NotificationFormAccess, action: String,
                 value: NotificationChoiceValue? = nil, text: String? = nil, now: Date = Date()) {
        self.init(record: record, subject: access.subject, action: action, value: value, text: text, now: now)
    }

    public init?(record: NotificationFormRecord, subject access: NotificationAnswerSubject, action: String,
                 value: NotificationChoiceValue? = nil, text: String? = nil, now: Date = Date()) {
        guard record.actions(for: access.surface, now: now).contains(where: { $0.id == action }),
              !access.host.isEmpty, access.host.utf8.count <= 256, NotificationFormRecord.validID(record.id) else { return nil }
        let options = Set((record.request?.answer?.options ?? []).map { Data($0.utf8) })
        switch (action, value, text) {
        case ("choose", .single(let selected), nil): guard options.contains(Data(selected.utf8)) else { return nil }
        case ("choose_many", .multiple(let selected), nil):
            let choices = Set(selected.map { Data($0.utf8) })
            guard !choices.isEmpty, choices.count == selected.count, choices.isSubset(of: options) else { return nil }
        case ("reply", nil, .some(let reply)): guard !reply.isEmpty, reply.unicodeScalars.count <= 4000 else { return nil }
        case ("choose", _, _), ("choose_many", _, _), ("reply", _, _): return nil
        case (_, nil, nil): break
        default: return nil
        }
        identity = access.identity(for: record.id)
        reviewedApproval = Self.approval(record, action: action)
        host_id = access.host
        let key = access.requestID(record: record, action: action, value: value, text: text)
        guard key.utf8.count == 32, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        request_id = key
        seen_updated = record.updated
        self.action = action
        self.value = value
        self.text = text
    }
}
