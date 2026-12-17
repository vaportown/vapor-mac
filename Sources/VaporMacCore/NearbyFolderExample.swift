// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import Foundation

extension NearbyFolder {
    /// The preview has neither a path nor authority to start a process. It
    /// exercises the same projection, page slots, digest and back navigation.
    @MainActor public static func example(_ publisher: NearbyFilePreview.Publisher,
                                          visit: UUID, subject: FieldSubject) async throws -> Offer {
        publisher.attach(visit, subject: subject, folder: { _ in Example() }) { _, _ in throw CancellationError() }
        return try await publisher.approveFolder(.fixture, subject: subject, visit: visit)
    }

    @MainActor private final class Example: Channel {
        private let root = String(repeating: "1", count: 32)
        private let drafts = String(repeating: "2", count: 32)
        private let text = String(repeating: "3", count: 32)
        private let other = String(repeating: "4", count: 32)
        private let body = Data("Ready for the second review.".utf8)
        private var closed = false

        func exchange(_ line: Data) async throws -> Data {
            struct Query: Decodable { let op: String; let handle, after: String?; let index: Int? }
            guard !closed else { throw CancellationError() }
            let q = try JSONDecoder().decode(Query.self, from: line)
            let reply: [String: Any]
            switch (q.op, q.handle, q.after) {
            case ("open", nil, nil), ("list", root, nil):
                reply = ["kind": "page", "name": "Selected folder", "handle": root, "limited": false, "next": drafts,
                         "entries": [["kind": "folder", "handle": drafts, "name": "Drafts"]]]
            case ("list", drafts, nil):
                let digest = TelemetryHash.sha256(Array(body)).map { String(format: "%02x", $0) }.joined()
                let file: [String: Any] = ["kind": "file", "handle": text, "name": "Review.txt",
                                           "bytes": body.count, "mime": "text/plain", "sha256": digest]
                reply = ["kind": "page", "name": "Drafts", "handle": drafts, "parent": root,
                         "limited": false, "entries": [file]]
            case ("list", root, drafts):
                reply = ["kind": "page", "name": "Selected folder", "handle": root, "limited": false,
                         "entries": [["kind": "folder", "handle": other, "name": "Archives"]]]
            case ("list", other, nil):
                reply = ["kind": "page", "name": "Archives", "handle": other, "parent": root,
                         "limited": true, "entries": []]
            case ("read", text, nil) where q.index == 0:
                reply = ["kind": "block", "handle": text, "index": 0, "data": body.base64EncodedString()]
            case ("check", let handle?, nil) where [root, drafts, text, other].contains(handle):
                reply = ["kind": "current", "handle": handle]
            default:
                throw CocoaError(.fileReadNoPermission)
            }
            return try JSONSerialization.data(withJSONObject: reply)
        }

        func close() { closed = true }
    }
}
#endif
