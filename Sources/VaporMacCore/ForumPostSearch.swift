// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// spec[impl forum.page.search]
package struct ForumPostSearch: Decodable, Sendable {
    package struct Hit: Decodable, Sendable, Identifiable {
        package let id: String
        package let thread_id: String
        static let titleLimit = 128
        package let title: String
        package var titleMayBeClipped: Bool { title.unicodeScalars.count == Self.titleLimit }
        package let snippet: String

        package var cursor: ForumThreadPreview.Cursor { .init(post: id, offset: 0) }
    }

    private let host_id: String
    private let project: String
    package let mode: String
    package let partial: Bool
    package let hits: [Hit]

    // A search match is a reference, never a saved post or a reply target.
    package func thread(_ hit: Hit) -> ForumThread {
        ForumThread(id: hit.thread_id, project: project, title: hit.title, status: "",
                    authorLabel: "", createdAt: 0, updatedAt: 0)
    }

    package static func decode(_ bytes: Data, scope: FieldSubject, semantic: Bool) throws -> Self {
        guard bytes.count <= 128 * 1024 else { throw VaporClientError.invalidResponse }
        let page = try JSONDecoder().decode(Self.self, from: bytes)
        guard SessionIdentity.same(page.host_id, scope.host), SessionIdentity.same(page.project, scope.project),
              page.mode == "lexical" || semantic && page.mode == "semantic",
              page.hits.count <= 20, Set(page.hits.map(\.id)).count == page.hits.count,
              page.hits.allSatisfy({ ForumPostReference.accepts($0.id) && ForumPostReference.accepts($0.thread_id)
                  && $0.title.unicodeScalars.count <= Hit.titleLimit && $0.snippet.unicodeScalars.count <= 191 })
        else { throw VaporClientError.invalidResponse }
        return page
    }
}

extension VaporClient {
    func buildPostSearch(_ scope: FieldSubject, text: String, semantic: Bool) throws -> URLRequest {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = scope.project.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mode.isLocalLoopback, let host = scope.host, !host.isEmpty, !project.isEmpty, project != "*",
              !q.isEmpty, q.utf8.count <= 512, !q.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { throw VaporClientError.invalidURL }
        return try buildRequest(method: "GET", path: "/v1/forum/search/posts", queryItems: [
            .init(name: "host_id", value: host), .init(name: "project", value: scope.project),
            .init(name: "q", value: q), .init(name: "semantic", value: String(semantic)), .init(name: "limit", value: "20")
        ])
    }

    #if os(macOS)
    package func searchPosts(_ scope: FieldSubject, text: String, semantic: Bool) async throws -> ForumPostSearch {
        let request = try buildPostSearch(scope, text: text, semantic: semantic)
        try Task.checkCancellation()
        let response = try await executeRaw(request, responseLimit: 128 * 1024)
        try Task.checkCancellation()
        return try ForumPostSearch.decode(response, scope: scope, semantic: semantic)
    }
    #endif
}
