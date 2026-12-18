// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Share only the public coordinates of one approved form. The fixed SDK endpoint
/// independently reauthorizes the current device against the host on every operation.
public struct PairedQuestionLocator: Encodable, Sendable {
    private static let prefix = "vapor-question-v1:"
    public let version: Int
    public let issuer: String
    public let audience: String
    public let host_id: String
    public let device_id: String
    public let grant_id: String
    public let notification_id: String
    public let seen_updated: String

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case version, issuer, audience, host_id, device_id, grant_id, notification_id, seen_updated
    }

    // A receipt check revalidates each stored locator. Reuse the formatter,
    // never a validation result. Its mutable state stays behind the lock.
    private final class Timestamp: @unchecked Sendable {
        private let lock = NSLock()
        private let parser = ISO8601DateFormatter()

        init() { parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds] }

        func accepts(_ stamp: String) -> Bool {
            lock.withLock {
                guard let date = parser.date(from: stamp) else { return false }
                return parser.string(from: date) == stamp
            }
        }
    }
    private static let timestamp = Timestamp()

    public static func code(for data: Data) throws -> String {
        let locator = try Self(data)
        return prefix + String(decoding: try locator.json, as: UTF8.self)
    }

    public init(code: String, host: String) throws {
        guard code.utf8.count <= 4096 + Self.prefix.utf8.count,
              code.utf8.starts(with: Self.prefix.utf8) else { throw PairedQuestionError.unavailable }
        try self.init(Data(code.utf8.dropFirst(Self.prefix.utf8.count)))
        guard host_id.utf8.elementsEqual(host.utf8) else { throw PairedQuestionError.unavailable }
    }

    public init(_ data: Data) throws {
        guard data.count <= 4096, PortableViewJSON.accepts(data, unsignedIntegersOnly: true),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == Set(CodingKeys.allCases.map(\.rawValue)),
              let number = object["version"] as? NSNumber,
              String(cString: number.objCType) != "c", number.stringValue == "1",
              let issuer = object["issuer"] as? String, issuer == "https://vapor.town",
              let audience = object["audience"] as? String, audience == "vapor.notifications.answer.paired.v1",
              let host = object["host_id"] as? String, Self.identifier(host),
              let phone = object["device_id"] as? String, Self.identifier(phone),
              let grant = object["grant_id"] as? String, grant.hasPrefix("n-"), Self.receiptID(String(grant.dropFirst(2))),
              let notification = object["notification_id"] as? String, NotificationFormRecord.validID(notification),
              let stamp = object["seen_updated"] as? String, stamp.utf8.count == 24,
              Self.timestamp.accepts(stamp) else { throw PairedQuestionError.unavailable }
        version = 1
        self.issuer = issuer
        self.audience = audience
        host_id = host
        device_id = phone
        grant_id = grant
        notification_id = notification
        seen_updated = stamp
    }

    var json: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }
    }

    static func receiptID(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func identifier(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45
        }
    }
}

enum PairedQuestionError: Error { case unavailable }
