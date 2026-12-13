// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
import Foundation

public struct FieldQuoteSource: Encodable, Equatable, Sendable {
    public let hostId, project, threadId, postId, bodySHA256: String

    public static func == (lhs: Self, rhs: Self) -> Bool {
        SessionIdentity.same(lhs.hostId, rhs.hostId) && SessionIdentity.same(lhs.project, rhs.project)
            && lhs.threadId == rhs.threadId && lhs.postId == rhs.postId && lhs.bodySHA256 == rhs.bodySHA256
    }

    enum CodingKeys: String, CodingKey {
        case hostId = "host_id", project, threadId = "thread_id", postId = "post_id", bodySHA256 = "body_sha256"
    }

    public init?(post: ForumPost, subject: FieldSubject) {
        guard let host = subject.host, !host.isEmpty, post.project.utf8.elementsEqual(subject.project.utf8),
              ForumPostReference.accepts(post.id), ForumPostReference.accepts(post.threadId),
              !post.bodyMd.isEmpty, post.bodyMd.utf8.count <= 256 * 1024 else { return nil }
        hostId = host
        project = post.project
        threadId = post.threadId
        postId = post.id
        bodySHA256 = SHA256.hash(data: Data(post.bodyMd.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func revision(_ data: Data) throws -> String {
        struct Receipt: Decodable { let source_revision: String }
        let id = try JSONDecoder().decode(Receipt.self, from: data).source_revision
        guard id.utf8.count == 32, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw CocoaError(.fileReadCorruptFile) }
        return id
    }
}

public struct FieldQuoteSelection: Codable, Equatable, Sendable {
    public struct Surface: Codable, Equatable, Sendable {
        public struct Origin: Codable, Equatable, Sendable {
            public let kind: String
            public let id: String
        }

        public let field: Origin?
        public let viewId, instanceId, componentId: String
        public let revision: Int
        enum CodingKeys: String, CodingKey {
            case field, revision, viewId = "view_id", instanceId = "instance_id", componentId = "component_id"
        }
    }

    public let hostId, requestId, postId, threadId, project, bodySHA256, sourceRevision: String
    public let surface: Surface
    public let startUTF8, endUTF8: Int
    public let comment: String
    enum CodingKeys: String, CodingKey {
        case hostId = "host_id", requestId = "request_id", postId = "post_id", threadId = "thread_id"
        case sourceRevision = "source_revision", bodySHA256 = "body_sha256", startUTF8 = "start_utf8", endUTF8 = "end_utf8", project, surface, comment
    }

    /// AppKit reports UTF-16 offsets. Convert the actual selected occurrence using the exact displayed bytes.
    public static func make(post: ForumPost, subject: FieldSubject, range: NSRange, comment: String,
                            requestId: UUID, source: FieldQuoteSource, revision: String) -> Self? {
        guard let host = subject.host, FieldQuoteSource(post: post, subject: subject) == source,
              !subject.id.isEmpty, subject.id.utf8.count <= 256,
              range.location != NSNotFound, range.location >= 0, range.length > 0,
              post.bodyMd.utf8.count <= 256 * 1024, comment.utf8.count <= 4096,
              range.location <= post.bodyMd.utf16.count, range.length <= post.bodyMd.utf16.count - range.location,
              !comment.contains("\0"), let selection = Range(range, in: post.bodyMd),
              let lo = selection.lowerBound.samePosition(in: post.bodyMd.utf8),
              let hi = selection.upperBound.samePosition(in: post.bodyMd.utf8) else { return nil }
        let bytes = post.bodyMd.utf8
        let start = bytes.distance(from: bytes.startIndex, to: lo)
        let end = bytes.distance(from: bytes.startIndex, to: hi)
        guard (1...4096).contains(end - start) else { return nil }
        let origin = Surface.Origin(kind: subject.kind == .mission ? "mission" : "session", id: subject.id)
        return Self(hostId: host, requestId: requestId.uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                    postId: post.id, threadId: post.threadId, project: post.project,
                    bodySHA256: source.bodySHA256, sourceRevision: revision,
                    surface: Surface(field: origin, viewId: "forum-post-reader", instanceId: "shipped-field",
                                     componentId: "post-body", revision: 1),
                    startUTF8: start, endUTF8: end, comment: comment)
    }
}

public struct SavedForumQuote: Codable, Equatable, Sendable, Identifiable {
    public let selection: FieldQuoteSelection
    public let text: String
    public var id: String { selection.requestId }

    public func selectedRange(post: ForumPost, subject: FieldSubject, revision: String) -> NSRange? {
        let s = selection
        guard let current = FieldQuoteSource(post: post, subject: subject), current.bodySHA256 == s.bodySHA256,
              SessionIdentity.same(s.hostId, current.hostId), SessionIdentity.same(s.project, current.project),
              SessionIdentity.same(s.threadId, post.threadId), SessionIdentity.same(s.postId, post.id),
              s.sourceRevision == revision, s.startUTF8 >= 0, s.startUTF8 < s.endUTF8,
              s.endUTF8 <= post.bodyMd.utf8.count, s.endUTF8 - s.startUTF8 <= 4096 else { return nil }
        let bytes = post.bodyMd.utf8
        let start = bytes.index(bytes.startIndex, offsetBy: s.startUTF8)
        let end = bytes.index(bytes.startIndex, offsetBy: s.endUTF8)
        guard bytes[start..<end].elementsEqual(text.utf8),
              let lo = String.Index(start, within: post.bodyMd), let hi = String.Index(end, within: post.bodyMd) else { return nil }
        return NSRange(lo..<hi, in: post.bodyMd)
    }

}

public struct FieldQuotePage: Decodable, Sendable {
    public let items: [SavedForumQuote]
    public let nextBefore: Int64?
    enum CodingKeys: String, CodingKey { case items, nextBefore = "next_before" }

    public static func read(_ data: Data, subject: FieldSubject, before: Int64?, fromThisSession: Bool = false) throws -> Self {
        let page = try JSONDecoder().decode(Self.self, from: data)
        guard (!fromThisSession || subject.kind == .session), page.items.count <= 16, Set(page.items.map(\.id)).count == page.items.count,
              page.nextBefore.map({ $0 > 0 && $0 < (before ?? Int64.max) }) ?? true,
              page.items.allSatisfy({ quote in
                  let item = quote.selection
                  if fromThisSession {
                      guard let field = item.surface.field, field.kind == "session",
                            field.id.utf8.elementsEqual(subject.id.utf8) else { return false }
                  }
                  return subject.host.map { item.hostId.utf8.elementsEqual($0.utf8) } == true
                      && item.project.utf8.elementsEqual(subject.project.utf8)
                      && ForumPostReference.accepts(item.postId) && ForumPostReference.accepts(item.threadId)
                      && item.requestId.utf8.count == 32 && item.requestId.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                      && (0..<(256 * 1024)).contains(item.startUTF8)
                      && (item.startUTF8 + 1...256 * 1024).contains(item.endUTF8)
                      && (1...4096).contains(quote.text.utf8.count) && item.endUTF8 - item.startUTF8 == quote.text.utf8.count
                      && item.comment.utf8.count <= 4096
              }) else { throw CocoaError(.fileReadCorruptFile) }
        return page
    }
}
#endif
