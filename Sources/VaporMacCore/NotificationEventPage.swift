// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

#if os(macOS)
extension VaporClient {
    /// A wakeup contains no form, answer, grant or destination. The local
    /// person helper must still authorize the request when the view rereads it.
    package func notificationEvents(after: UInt64?) async throws -> NotificationEventPage {
        guard mode == .local(.defaultLocal) else { throw VaporClientError.invalidURL }
        var request = try buildRequest(method: "GET", path: "/v2/events", queryItems: [
            URLQueryItem(name: "type", value: "notification."),
            URLQueryItem(name: "after", value: String(after ?? 0)),
            URLQueryItem(name: "limit", value: after == nil ? "1" : "32"),
            URLQueryItem(name: "wait", value: after == nil ? "0" : "10"),
        ])
        request.timeoutInterval = after == nil ? 2 : 13
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let bytes = try await executeRaw(request, responseLimit: 256 * 1024)
        return try JSONDecoder().decode(NotificationEventPage.self, from: bytes)
    }
}

/// Decode only the routing metadata. A delivery does not settle a question.
/// An answer appends both answered and resolved in the same transaction.
package struct NotificationEventPage: Decodable, Sendable {
    private struct Event: Decodable {
        let seq: UInt64
        let host, type, subject: String
    }
    private struct Gap: Decodable { let from, to: UInt64 }
    private let events: [Event]
    private let gap: Gap?
    package let host, log: String
    package let head, next: UInt64
    package var empty: Bool { events.isEmpty && gap == nil }

    /// A nil result asks every listener to reread from its own authority.
    /// This also establishes a fresh cursor before the first form read.
    package func changes(since prior: (log: String, after: UInt64)?) throws -> Set<String>? {
        guard !log.isEmpty, events.count <= 32 else { throw VaporClientError.invalidResponse }
        guard let prior, gap == nil, SessionIdentity.same(log, prior.log), prior.after <= head else { return nil }
        guard next >= prior.after, next <= head, next > prior.after || next == head else {
            throw VaporClientError.invalidResponse
        }
        var previous = prior.after
        var changed = Set<String>()
        for event in events {
            guard event.seq > previous, event.seq <= next, SessionIdentity.same(host, event.host),
                  event.type.hasPrefix("notification."), event.subject.hasPrefix("notification/") else {
                throw VaporClientError.invalidResponse
            }
            previous = event.seq
            let id = String(event.subject.dropFirst("notification/".count))
            guard NotificationFormRecord.validID(id) else { throw VaporClientError.invalidResponse }
            if event.type != "notification.delivered" && event.type != "notification.answered" {
                changed.insert(id)
            }
        }
        return changed
    }
}
#endif
