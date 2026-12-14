// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(Security)
import Security
#endif

package struct SpaceReceipt: Decodable {
    package let ok: Bool
    package let spaceId: String
}

package struct SpacesIndex: Decodable, Sendable {
    package let code: String
    package let spaces: [SpaceSummary]
    package let invites: [SpaceInvite]
}

package struct SpaceSummary: Decodable, Identifiable, Sendable {
    package let id, name: String
    package let archived: Bool
}

package struct SpaceInvite: Decodable, Identifiable, Sendable {
    package let id, spaceId, name: String
    package let code: String?
    package let expiresAtMs: Int
}

package struct SpaceMember: Decodable, Identifiable, Sendable {
    package let id, label, role: String
}

package struct SpaceItem: Decodable, Identifiable, Sendable {
    package let id, author, authorLabel: String
    package let revision: Int
    package let values: NativeAppValues

    private enum CodingKeys: CodingKey { case id, author, authorLabel, revision }

    package init(from decoder: Decoder) throws {
        let body = try decoder.container(keyedBy: CodingKeys.self)
        id = try body.decode(String.self, forKey: .id)
        author = try body.decode(String.self, forKey: .author)
        authorLabel = try body.decode(String.self, forKey: .authorLabel)
        revision = try body.decode(Int.self, forKey: .revision)
        values = try NativeAppValues(from: decoder)
    }

    package func value(_ field: NativeAppDesign.Field) -> String {
        field == .author ? authorLabel : values[field]
    }
}

package struct SpaceOffer: Decodable, Identifiable, Sendable {
    package let id, authorLabel, package: String
}

package struct SpaceDetail: Decodable, Identifiable, Sendable {
    package let id, name, role, me, generation: String
    package let archived: Bool
    package let audience, nowMs: Int
    package let members: [SpaceMember]
    package let invites: [SpaceInvite]
    package let items: [SpaceItem]
    package let offers: [SpaceOffer]
    package let transferTo: String?

    package var owner: Bool { role == "owner" }
}

// spec[impl shared-space.post.address]
package struct SpaceAddress: Equatable {
    package let space, item: String
    package var text: String { "vapor://spaces/\(space)/items/\(item)" }

    package init(space: String, item: String) {
        self.space = space
        self.item = item
    }

    package init?(_ input: String) {
        let parts = input.components(separatedBy: "/")
        guard parts.count == 6, Self.isID(parts[3]), Self.isID(parts[5]) else { return nil }
        self.init(space: parts[3], item: parts[5])
        guard text == input else { return nil }
    }

    package static func isID(_ value: String) -> Bool {
        guard let id = UUID(uuidString: value), id.uuidString.lowercased() == value else { return false }
        return id.uuid.6 >> 4 == 4 && id.uuid.8 >> 6 == 2
    }

    package static func isCode(_ value: String) -> Bool {
        value.hasPrefix("vps_") && value.utf8.count == 36 &&
            value.utf8.dropFirst(4).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

package enum SpaceChange: Sendable {
    case create(String, String), accept(SpaceInvite, String), decline(SpaceInvite)
    case invite(String), revoke(SpaceInvite), remove(SpaceMember), transfer(SpaceMember)
    case acceptTransfer, cancelTransfer, leave, archive
    case add(NativeAppValues), edit(SpaceItem, NativeAppValues), delete(SpaceItem)
    case offer(NativeAppReview)

    package var action: String {
        switch self {
        case .create: "create"
        case .accept: "accept"
        case .decline: "decline"
        case .invite: "invite"
        case .revoke: "revoke"
        case .remove: "remove"
        case .transfer: "transfer"
        case .acceptTransfer: "acceptTransfer"
        case .cancelTransfer: "cancelTransfer"
        case .leave: "leave"
        case .archive: "archive"
        case .add: "add"
        case .edit: "edit"
        case .delete: "delete"
        case .offer: "offer"
        }
    }
}

// spec[impl shared-space.post.preview]
package struct SpaceCommand: Encodable {
    package let requestId = UUID().uuidString.lowercased()
    package let code: String
    package let detail: SpaceDetail?
    package let change: SpaceChange
    package var package: String?

    package init(code: String, detail: SpaceDetail?, change: SpaceChange) {
        self.code = code
        self.detail = detail
        self.change = change
    }

    private enum Key: CodingKey {
        case code, action, requestId, name, label, spaceId, inviteId, generation, audience, reviewedAtMs
        case recipient, memberId, fields, itemId, revision, package
    }

    package func encode(to encoder: Encoder) throws {
        var body = encoder.container(keyedBy: Key.self)
        try body.encode(code, forKey: .code)
        try body.encode(requestId, forKey: .requestId)
        try body.encode(change.action, forKey: .action)
        switch change {
        case .create(let name, let label):
            try body.encode(name, forKey: .name)
            try body.encode(label, forKey: .label)
        case .accept(let invite, _), .decline(let invite):
            try body.encode(invite.spaceId, forKey: .spaceId)
            try body.encode(invite.id, forKey: .inviteId)
            if case .accept(_, let label) = change { try body.encode(label, forKey: .label) }
        default:
            guard let detail else { throw SpaceFailure.unavailable }
            try body.encode(detail.id, forKey: .spaceId)
            try body.encode(detail.generation, forKey: .generation)
            try body.encode(detail.audience, forKey: .audience)
            try body.encode(detail.nowMs, forKey: .reviewedAtMs)
            switch change {
            case .invite(let code): try body.encode(code, forKey: .recipient)
            case .revoke(let invite): try body.encode(invite.id, forKey: .inviteId)
            case .remove(let member), .transfer(let member): try body.encode(member.id, forKey: .memberId)
            case .add(let fields): try body.encode(fields, forKey: .fields)
            case .edit(let item, _), .delete(let item):
                try body.encode(item.id, forKey: .itemId)
                try body.encode(item.revision, forKey: .revision)
                if case .edit(_, let fields) = change { try body.encode(fields, forKey: .fields) }
            case .offer:
                guard let package, package.utf8.count <= 8192 else { throw SpaceFailure.invalid }
                try body.encode(package, forKey: .package)
            case .acceptTransfer, .cancelTransfer, .leave, .archive: break
            case .create, .accept, .decline: throw SpaceFailure.invalid
            }
        }
    }

    package func bytes() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= 32_768 else { throw SpaceFailure.invalid }
        return data
    }
}

package enum SpaceFailure: Error {
    case invalid, signIn, unavailable, stale, limit, retry
}

package enum SpaceRequest: Sendable {
    case index
    case detail(id: String, code: String)
    case submit(Data)
}

package protocol SpaceServing: Sendable {
    func send(_ request: SpaceRequest, token: String) async throws -> Data
}

#if canImport(Darwin)
// spec[impl shared-space.access]
package struct SpaceService: SpaceServing {
    package init() {}
    private static let endpoint = URL(string: "https://vapor.town/api/native/spaces")!

    package static func request(_ operation: SpaceRequest, token: String) throws -> URLRequest {
        guard !token.isEmpty, !token.contains(where: \.isWhitespace) else { throw SpaceFailure.signIn }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        switch operation {
        case .index: break
        case .detail(let id, let code):
            guard SpaceAddress.isID(id), SpaceAddress.isCode(code) else { throw SpaceFailure.unavailable }
            request.setValue(id, forHTTPHeaderField: "X-Vapor-Space")
            request.setValue(code, forHTTPHeaderField: "X-Vapor-Space-Reader")
        case .submit(let bytes):
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = bytes
        }
        return request
    }

    private final class DenyRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    package static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv13
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 25
        return config
    }

    package func send(_ operation: SpaceRequest, token: String) async throws -> Data {
        let request = try Self.request(operation, token: token)
        let session = URLSession(configuration: Self.configuration(), delegate: DenyRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try Task.checkCancellation()
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == Self.endpoint else { throw SpaceFailure.retry }
        switch http.statusCode {
        case 200: break
        case 400: throw SpaceFailure.invalid
        case 401: throw SpaceFailure.signIn
        case 403, 404: throw SpaceFailure.unavailable
        case 409: throw SpaceFailure.stale
        case 429: throw SpaceFailure.limit
        default: throw SpaceFailure.retry
        }
        guard http.mimeType == "application/json" else { throw SpaceFailure.retry }
        var result = Data()
        for try await byte in stream {
            guard result.count < 2_097_152 else { throw SpaceFailure.retry }
            result.append(byte)
        }
        return result
    }
}
#endif
