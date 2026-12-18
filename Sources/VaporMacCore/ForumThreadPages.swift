// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Select from the same saved posts as the stock index. The newest match
/// supplies the row preview. On refresh only unchanged originals can reopen.
// spec[impl forum.page.search]
package struct SavedForumMatches: Sendable {
    package let preview: ForumPost
    private let originals: [Data: ForumPost]

    static func words(_ filter: String) -> [String] {
        filter.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    package init?(posts: [ForumPost], filter: String) {
        let words = Self.words(filter)
        guard !words.isEmpty else { return nil }
        let counts = Dictionary(grouping: posts, by: { Data($0.id.utf8) })
        let matches = posts.filter { post in
            guard counts[Data(post.id.utf8)]?.count == 1 else { return false }
            let body = post.bodyMd.lowercased()
            return words.allSatisfy { body.contains($0) }
        }
        guard let newest = matches.last else { return nil }
        preview = newest
        originals = Dictionary(uniqueKeysWithValues: matches.map { (Data($0.id.utf8), $0) })
    }

    fileprivate func current(in posts: [ForumPost]) -> [ForumPost] {
        let byID = Dictionary(grouping: posts, by: { Data($0.id.utf8) })
        return posts.reversed().filter { post in
            let key = Data(post.id.utf8)
            guard byID[key]?.count == 1, let saved = originals[key] else { return false }
            return post.createdAt == saved.createdAt && post.threadId.utf8.elementsEqual(saved.threadId.utf8)
                && post.project.utf8.elementsEqual(saved.project.utf8)
                && post.authorLabel.utf8.elementsEqual(saved.authorLabel.utf8)
                && post.bodyMd.utf8.elementsEqual(saved.bodyMd.utf8)
        }
    }
}

extension ForumSnapshot {
    func posts(in thread: ForumThread, from candidates: [ForumPost]? = nil) -> [ForumPost] {
        (candidates ?? posts).filter {
            $0.threadId.utf8.elementsEqual(thread.id.utf8) && $0.project.utf8.elementsEqual(thread.project.utf8)
        }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    /// Keep a saved post whole so selections and embedded panels refer to its original bytes.
    public func postPages(for thread: ForumThread) -> [[ForumPost]] {
        postPages(for: thread, matches: nil)
    }

    package func savedMatches(threadID: String, filter: String) -> SavedForumMatches? {
        guard !filter.isEmpty else { return nil }
        let candidates = threads.filter { $0.id.utf8.elementsEqual(threadID.utf8) }
        guard candidates.count == 1, let thread = candidates.first else { return nil }
        return SavedForumMatches(posts: posts(in: thread), filter: filter)
    }

    package func postPages(for thread: ForumThread, matches: SavedForumMatches?) -> [[ForumPost]] {
        let all = posts(in: thread)
        let posts = matches?.current(in: all) ?? all
        var pages: [[ForumPost]] = []
        var size = 0
        for post in posts {
            let bytes = post.bodyMd.utf8.count
            if pages.isEmpty || pages[pages.count - 1].count == 12 || size + bytes > 24 * 1024 {
                pages.append([])
                size = 0
            }
            pages[pages.count - 1].append(post)
            size += bytes
        }
        return pages
    }
}

/// An extension can rewrite a view. Its text can span pages and must never serve as a source record.
// spec[impl forum.view.documents]
public struct ForumThreadPreview: Sendable {
    public struct Cursor: Decodable, Hashable, Sendable {
        let post: String
        let offset: UInt64
    }

    public struct Segment: Decodable, Identifiable, Sendable {
        public let id: String
        public let author: String
        public let body: String
        public fileprivate(set) var rendersMarkdown = false

        private enum CodingKeys: String, CodingKey { case id, author, body }
    }

    private struct Page: Decodable {
        let kind: String
        let thread_id: String
        var posts: [Segment]
        let start: Cursor?
        let next: Cursor?
    }

    public let posts: [Segment]
    public let next: Cursor?
    static let limit = 128 * 1024

    // A legacy relay may ignore the cursor. Only the exact first page is
    // safe to leave on screen, and it must never be appended a second time.
    package struct RepeatedFirstPage: Error {}

    static func decode(_ data: Data, thread: ForumThread, start: Cursor?, firstPage: Self? = nil) throws -> Self {
        guard data.count <= limit else { throw VaporClientError.invalidResponse }
        var page = try JSONDecoder().decode(Page.self, from: data)
        guard page.kind == "thread_view", page.thread_id.utf8.elementsEqual(thread.id.utf8),
              page.posts.count <= 200,
              page.posts.allSatisfy({ ForumPostReference.accepts($0.id) }),
              Set(page.posts.map(\.id)).count == page.posts.count
        else { throw VaporClientError.invalidResponse }
        if let start, page.start == nil, let firstPage, firstPage.next == start, page.next == start,
           page.posts.elementsEqual(firstPage.posts, by: {
               $0.id == $1.id && $0.author.utf8.elementsEqual($1.author.utf8) && $0.body.utf8.elementsEqual($1.body.utf8)
           }) {
            throw RepeatedFirstPage()
        }
        guard page.start == start, start == nil || page.posts.first?.id == start?.post else {
            throw VaporClientError.invalidResponse
        }
        if let next = page.next {
            guard ForumPostReference.accepts(next.post), let last = page.posts.last else {
                throw VaporClientError.invalidResponse
            }
            if next.offset > 0 {
                let offset = start?.post == last.id ? start?.offset ?? 0 : 0
                guard last.id == next.post, next.offset > offset, next.offset - offset == UInt64(last.body.utf8.count)
                else { throw VaporClientError.invalidResponse }
            } else if page.posts.contains(where: { $0.id == next.post }) {
                throw VaporClientError.invalidResponse
            }
        }
        // Positive byte offsets split a post. A zero offset starts the next whole post.
        // Leave panel markup and structured payloads in their original form.
        for index in page.posts.indices {
            let post = page.posts[index]
            if let start, start.post == post.id, start.offset > 0 { continue }
            if page.next?.post == post.id { continue }
            let text = post.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.hasPrefix("{"), !(text.hasPrefix("[") && text.hasSuffix("]")),
                  !text.contains("```vapor-view-v1") else { continue }
            page.posts[index].rendersMarkdown = true
        }
        return Self(posts: page.posts, next: page.next)
    }
}

extension VaporClient {
    public func canReadForumThread(_ thread: ForumThread, hostId: String?) -> Bool {
        guard ForumPostReference.accepts(thread.id), thread.project != "*",
              !thread.project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              hostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true else { return false }
        return mode.isLocalLoopback || (mode.isCloudRelay && mode.bearerToken != nil && hostId != nil && mode.httpBaseURL != nil)
    }

    func buildForumThreadRequest(_ thread: ForumThread, hostId: String?,
                                 start: ForumThreadPreview.Cursor?) throws -> URLRequest {
        guard canReadForumThread(thread, hostId: hostId) else { throw VaporClientError.invalidURL }
        var query = [URLQueryItem(name: "project", value: thread.project), URLQueryItem(name: "thread", value: thread.id)]
        if let hostId { query.append(URLQueryItem(name: "host_id", value: hostId)) }
        if let start {
            guard ForumPostReference.accepts(start.post) else { throw VaporClientError.invalidURL }
            query.append(URLQueryItem(name: "post", value: start.post))
            query.append(URLQueryItem(name: "offset", value: String(start.offset)))
        }
        return try buildRequest(method: "GET", path: "/v1/forum", queryItems: query)
    }

    #if os(macOS) || os(iOS)
    public func readForumThread(_ thread: ForumThread, hostId: String?, start: ForumThreadPreview.Cursor?,
                                firstPage: ForumThreadPreview? = nil) async throws -> ForumThreadPreview {
        let request = try buildForumThreadRequest(thread, hostId: hostId, start: start)
        try Task.checkCancellation()
        let data = try await executeRaw(request, responseLimit: ForumThreadPreview.limit)
        try Task.checkCancellation()
        return try ForumThreadPreview.decode(data, thread: thread, start: start, firstPage: firstPage)
    }
    #endif
}
