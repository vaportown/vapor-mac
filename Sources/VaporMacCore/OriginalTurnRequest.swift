// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Compare the six wire identifiers byte for byte. Swift string equality
/// would otherwise let different Unicode spellings identify the same reply.
package struct OriginalTurnRequest: Codable, Sendable {
    let host: String
    let row: String
    let session: String
    let trail: String
    let turn: UInt32
    let exchange: String

    package var identity: [Data] {
        [host, row, session, trail, String(turn), exchange].map { Data($0.utf8) }
    }

    enum CodingKeys: String, CodingKey {
        case host = "host_id", row = "task_id", session = "session_id", trail = "trail_session_id"
        case turn, exchange = "exchange_id"
    }

    package struct Attachment: Decodable, Sendable, Identifiable {
        package let id: String
        package let kind: String
        package let label: String
    }

    package struct Reply: Decodable, Sendable {
        let state: String
        package let source_revision: String
        package let response: String
        package let attachments: [Attachment]
    }

    // spec[impl summary.reader.recovery]
    private func verify(_ bytes: Data) throws {
        let other = try JSONDecoder().decode(Self.self, from: bytes)
        guard turn == other.turn, SessionIdentity.same(host, other.host),
              SessionIdentity.same(row, other.row), SessionIdentity.same(session, other.session),
              SessionIdentity.same(trail, other.trail), SessionIdentity.same(exchange, other.exchange)
        else { throw CocoaError(.fileReadCorruptFile) }
    }

    private static func digest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    package func read(_ bytes: Data) throws -> Reply {
        try verify(bytes)
        let reply = try JSONDecoder().decode(Reply.self, from: bytes)
        guard reply.state == "ready", Self.digest(reply.source_revision),
              reply.response.utf8.count <= 65536,
              !reply.attachments.isEmpty || !reply.response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              reply.attachments.count <= 32, Set(reply.attachments.map(\.id)).count == reply.attachments.count,
              reply.attachments.allSatisfy({ attachment in
                  Self.digest(attachment.id) && ["image", "diagram", "video", "audio", "document"].contains(attachment.kind) &&
                      attachment.label.utf8.count <= 384 &&
                      !attachment.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                      !attachment.label.unicodeScalars.contains { $0.properties.generalCategory == .control }
              })
        else { throw CocoaError(.fileReadCorruptFile) }
        return reply
    }

    package func input(for attachment: Attachment, in reply: Reply) throws -> Data {
        struct Query: Encodable {
            let base: OriginalTurnRequest
            let attachmentID: String
            let revision: String
            enum CodingKeys: String, CodingKey { case attachmentID = "attachment_id", revision = "expected_revision" }
            func encode(to encoder: Encoder) throws {
                try base.encode(to: encoder)
                var fields = encoder.container(keyedBy: CodingKeys.self)
                try fields.encode(attachmentID, forKey: .attachmentID)
                try fields.encode(revision, forKey: .revision)
            }
        }
        return try JSONEncoder().encode(Query(base: self, attachmentID: attachment.id, revision: reply.source_revision))
    }

    package func image(_ bytes: Data, for attachment: Attachment, in reply: Reply) throws -> Data {
        struct Payload: Decodable {
            let state: String
            let source_revision: String
            let id: String
            let kind: String
            let media_type: String
            let base64: Data
        }
        try verify(bytes)
        let image = try JSONDecoder().decode(Payload.self, from: bytes)
        guard image.state == "ready", SessionIdentity.same(image.source_revision, reply.source_revision),
              SessionIdentity.same(image.id, attachment.id), image.kind == attachment.kind,
              ["image", "diagram"].contains(image.kind),
              ["image/png", "image/jpeg", "image/webp", "image/gif", "image/heic"].contains(image.media_type),
              !image.base64.isEmpty, image.base64.count <= 12 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
        return image.base64
    }
}
