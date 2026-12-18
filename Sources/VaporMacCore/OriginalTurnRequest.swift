// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Compare the six wire identifiers byte for byte. Swift string equality
/// would otherwise let different Unicode spellings identify the same reply.
package struct OriginalTurnRequest: Codable, Sendable {
    package static let maximumReplyBytes = 65_536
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
        private enum CodingKeys: String, CodingKey { case state, source_revision, response, attachments }
        fileprivate var checkedIdentity: [Data]?

        /// A refresh can keep an already disclosed reply open. It cannot
        /// replace it, even if the history service reuses a revision.
        package func confirms(_ opened: Self) -> Bool {
            guard let checkedIdentity, checkedIdentity == opened.checkedIdentity,
                  SessionIdentity.same(source_revision, opened.source_revision),
                  SessionIdentity.same(response, opened.response),
                  attachments.count == opened.attachments.count else { return false }
            return zip(attachments, opened.attachments).allSatisfy { fresh, previous in
                SessionIdentity.same(fresh.id, previous.id) && fresh.kind == previous.kind &&
                    SessionIdentity.same(fresh.label, previous.label)
            }
        }

        /// Grant text only from a response certified for this exact turn.
        /// A reply consisting solely of attachments has no text to share.
        package func originalText(for request: OriginalTurnRequest) throws -> Data {
            guard checkedIdentity == request.identity, !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  response.utf8.count <= OriginalTurnRequest.maximumReplyBytes else {
                throw CocoaError(.fileReadNoPermission)
            }
            return Data(response.utf8)
        }

        /// Only read(_:) can certify a reply. A second, independently valid
        /// request must not borrow another turn's reviewed attachment.
        package func contains(_ attachment: Attachment, for request: OriginalTurnRequest) -> Bool {
            checkedIdentity == request.identity && attachments.contains {
                SessionIdentity.same($0.id, attachment.id) && $0.kind == attachment.kind
            }
        }
    }

    /// Read the identity and the payload from the same JSON object. Reject a
    /// different turn before asking the decoder for the reply or attachment.
    // spec[impl summary.reader.recovery]
    private struct Checked<Payload: Decodable>: DecodableWithConfiguration {
        let payload: Payload

        init(from decoder: Decoder, configuration request: OriginalTurnRequest) throws {
            let other = try OriginalTurnRequest(from: decoder)
            guard request.turn == other.turn, SessionIdentity.same(request.host, other.host),
                  SessionIdentity.same(request.row, other.row), SessionIdentity.same(request.session, other.session),
                  SessionIdentity.same(request.trail, other.trail), SessionIdentity.same(request.exchange, other.exchange)
            else { throw CocoaError(.fileReadCorruptFile) }
            payload = try Payload(from: decoder)
        }
    }

    private static func digest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    package func read(_ bytes: Data) throws -> Reply {
        var reply = try JSONDecoder().decode(Checked<Reply>.self, from: bytes, configuration: self).payload
        guard reply.state == "ready", Self.digest(reply.source_revision),
              reply.response.utf8.count <= Self.maximumReplyBytes,
              !reply.attachments.isEmpty || !reply.response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              reply.attachments.count <= 32, Set(reply.attachments.map(\.id)).count == reply.attachments.count,
              reply.attachments.allSatisfy({ attachment in
                  Self.digest(attachment.id) && ["image", "diagram", "video", "audio", "document"].contains(attachment.kind) &&
                      attachment.label.utf8.count <= 384 &&
                      !attachment.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                      !attachment.label.unicodeScalars.contains { $0.properties.generalCategory == .control }
              })
        else { throw CocoaError(.fileReadCorruptFile) }
        reply.checkedIdentity = identity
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

    package enum Content: Equatable, Sendable {
        case image(Data)
        case diagramSource(String)
        case pdf(Data)
        case media(Data, mime: String)
    }

    package func content(_ bytes: Data, for attachment: Attachment, in reply: Reply) throws -> Content {
        struct Payload: Decodable {
            let state: String
            let source_revision: String
            let id: String
            let kind: String
            let media_type: String
            let base64: Data
        }
        let payload = try JSONDecoder().decode(Checked<Payload>.self, from: bytes, configuration: self).payload
        let data = payload.base64
        guard payload.state == "ready", SessionIdentity.same(payload.source_revision, reply.source_revision),
              SessionIdentity.same(payload.id, attachment.id), payload.kind == attachment.kind,
              !data.isEmpty, data.count <= 12 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
        switch (payload.kind, payload.media_type) {
        case ("image", "image/png"), ("image", "image/jpeg"), ("image", "image/webp"),
             ("image", "image/gif"), ("image", "image/avif"):
            return .image(data)
        case ("audio", "audio/wav"), ("audio", "audio/mpeg"), ("audio", "audio/mp4"),
             ("video", "video/mp4"), ("video", "video/quicktime"):
            return .media(data, mime: payload.media_type)
        case ("document", "application/pdf") where data.starts(with: "%PDF-".utf8):
            return .pdf(data)
        case ("diagram", "text/vnd.mermaid"), ("diagram", "application/vnd.vapor.diagram+json"),
             ("diagram", "image/svg+xml"):
            guard data.count <= 65536, let text = String(data: data, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return .diagramSource(text)
        default: throw CocoaError(.fileReadCorruptFile)
        }
    }
}
