// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Public coordinates for exactly one paired-device grant. The current device credential
/// and host both reauthorize them on every operation.
public struct PairedNotificationLocator: Decodable, Sendable {
    public let version: Int
    public let issuer: String
    public let audience: String
    public let host_id: String
    public let device_id: String
    public let grant_id: String
    public let notification_id: String
    public let seen_updated: String

    private enum Keys: String, CodingKey, CaseIterable {
        case version, issuer, audience, host_id, device_id, grant_id, notification_id, seen_updated
    }

    public static func read(_ bytes: Data) throws -> Self {
        guard bytes.count <= 4096, PortableViewJSON.accepts(bytes),
              let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(object.keys) == Set(Keys.allCases.map(\.rawValue)),
              let rawVersion = object["version"] as? NSNumber,
              ["i","s","q","l"].contains(String(cString: rawVersion.objCType)) else { throw PairedNotificationError.unavailable }
        let value = try JSONDecoder().decode(Self.self, from: bytes)
        guard value.version == 1, value.issuer == "https://vapor.town", value.audience == "vapor.notifications.answer.paired.v1",
              identifier(value.host_id), identifier(value.device_id), value.grant_id.hasPrefix("n-"),
              receiptID(String(value.grant_id.dropFirst(2))), NotificationFormRecord.validID(value.notification_id),
              validStamp(value.seen_updated) else { throw PairedNotificationError.unavailable }
        return value
    }

    public var scope: String {
        // The fixed admitted alphabet excludes the separator from every dynamic component.
        [issuer, audience, host_id, device_id, grant_id, notification_id, seen_updated].joined(separator: "|")
    }

    static func receiptID(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static func identifier(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45
        }
    }
    private static func validStamp(_ stamp: String) -> Bool {
        guard stamp.utf8.count == 24 else { return false }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = parser.date(from: stamp) else { return false }
        return parser.string(from: date) == stamp
    }
}

public enum PairedNotificationError: Error { case unavailable, principalChanged }

public enum PairedNotificationDisposition: String, Decodable, Sendable {
    case applied, alreadyResolvedElsewhere = "already_resolved_elsewhere", notApplied = "not_applied"
    case outcomeUnknown = "outcome_unknown", unavailable
}

public struct PairedNotificationAccess: Sendable {
    public let locator: PairedNotificationLocator
    public let subject: NotificationAnswerSubject
    private let formFingerprint: @Sendable (Data) -> String
    private let readForm: @Sendable () async throws -> Data
    private let sendAnswer: @Sendable (Data) async throws -> Data
    private let readStatus: @Sendable (String) async throws -> Data
    /// Save only the opaque submit ID in the device's locator-bound store before first delivery.
    public let remembered: @MainActor @Sendable () throws -> String?
    public let remember: @MainActor @Sendable (String) throws -> Void

    public init(locator: PairedNotificationLocator, principalWitness: String, receiptKey: @escaping @Sendable (Data) -> String,
                readForm: @escaping @Sendable () async throws -> Data,
                sendAnswer: @escaping @Sendable (Data) async throws -> Data,
                readStatus: @escaping @Sendable (String) async throws -> Data,
                remembered: @escaping @MainActor @Sendable () throws -> String?,
                remember: @escaping @MainActor @Sendable (String) throws -> Void) {
        self.locator = locator
        self.formFingerprint = receiptKey
        subject = NotificationAnswerSubject(host: locator.host_id, mountID: locator.scope + "|" + principalWitness, surface: "ios", receiptKey: receiptKey)
        self.readForm = readForm
        self.sendAnswer = sendAnswer
        self.readStatus = readStatus
        self.remembered = remembered
        self.remember = remember
    }

    public struct Shown: Sendable {
        public let form: NotificationFormRecord
        public let fingerprint: String
    }
    public func show() async throws -> Shown {
        let data = try await readForm()
        guard data.count <= 96 * 1024 else { throw PairedNotificationError.unavailable }
        let form = try JSONDecoder().decode(NotificationFormRecord.self, from: data)
        guard form.id == locator.notification_id, form.updated == locator.seen_updated,
              form.resolution == nil, form.state != .resolved, !form.actions(for: "ios").isEmpty,
              (form.request?.answer?.options?.count ?? 0) <= 8 else {
            throw PairedNotificationError.unavailable
        }
        // Only admitted display fields participate. Reserializing identical fields in another
        // key order preserves the review; an edited option under the same timestamp retires it.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var identity = Data("vapor.paired-notification-form.v1\u{0}".utf8)
        identity.append(try encoder.encode(form))
        return Shown(form: form, fingerprint: formFingerprint(identity))
    }

    public func admits(_ submission: NotificationFormSubmission, reviewed: NotificationFormRecord) -> Bool {
        guard reviewed.id == locator.notification_id, reviewed.updated == locator.seen_updated,
              let rebuilt = NotificationFormSubmission(record: reviewed, subject: subject, action: submission.action,
                                                        value: submission.value, text: submission.text) else { return false }
        return rebuilt.request_id == submission.request_id && submission.host_id == locator.host_id &&
            submission.seen_updated == locator.seen_updated
    }

    public func send(_ submission: NotificationFormSubmission, reviewed: NotificationFormRecord) async throws -> PairedNotificationDisposition {
        guard admits(submission, reviewed: reviewed) else { throw PairedNotificationError.unavailable }
        let bytes = try JSONEncoder().encode(submission)
        guard bytes.count <= 24 * 1024 else { throw PairedNotificationError.unavailable }
        return try await Self.disposition(sendAnswer(bytes), expected: submission.request_id)
    }

    public func status(_ id: String) async throws -> PairedNotificationDisposition {
        guard PairedNotificationLocator.receiptID(id) else { throw PairedNotificationError.unavailable }
        return try await Self.disposition(readStatus(id), expected: id)
    }

    private static func disposition(_ data: Data, expected id: String) throws -> PairedNotificationDisposition {
        struct Receipt: Decodable { let request_id: String; let disposition: PairedNotificationDisposition }
        guard data.count <= 512, PortableViewJSON.accepts(data),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["request_id", "disposition"] else { throw PairedNotificationError.unavailable }
        let result = try JSONDecoder().decode(Receipt.self, from: data)
        guard result.request_id == id else { throw PairedNotificationError.unavailable }
        return result.disposition
    }
}
