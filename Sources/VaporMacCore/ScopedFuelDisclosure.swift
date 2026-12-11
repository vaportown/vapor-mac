// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The host's separately enrolled person → existing model capability. A financial
/// reader, Field citation or paired display locator cannot construct this transport.
public struct ScopedFuelDisclosure: Sendable {
    public enum Operation: String, Sendable { case prepare, confirm, status, cancel }
    public enum Confirmation: Equatable, Sendable { case received(Phase), expired, unconfirmed }
    public enum Phase: String, Decodable, Sendable { case prepared, queued, outcome_unknown, delivered, refused }
    public struct Request: Sendable {
        public let host: String
        public let project: String
        public let recipient: String
        public let id: String
        let grant: String
        let mark: String
        let revision: String
        let expectedLine: String
        public init?(source: ScopedFuelSource, mark: ScopedFuelSeries.Mark, project: String, session: String) {
            guard Self.identity(project, limit: 1024), Self.identity(session, limit: 256), project != "*" else { return nil }
            host = source.host
            grant = source.grant
            self.mark = mark.id
            revision = mark.revision
            self.project = project
            recipient = session
            expectedLine = "Vapor: UTC [\(mark.start),\(mark.end)) \(mark.measuredMicrofuel) microfuel (\(mark.measured) priced, \(mark.unpriced) unpriced)"
            id = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        }
        fileprivate static func identity(_ s: String, limit: Int) -> Bool {
            !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && s.utf8.count <= limit &&
            !s.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format || $0.value == 0x2028 || $0.value == 0x2029 }
        }
    }
    public struct Preview: Decodable, Sendable {
        public struct Destination: Decodable, Sendable {
            public let task_id: String
            public let provider: String
            public let model: String?
            public let payer: String
        }
        public let request_id: String
        fileprivate let receipt: String
        public let expires_at: UInt64
        public let destination: Destination
        public let line: String
    }
    private struct Result: Decodable { let request_id: String; let phase: Phase }
    public let mountID = UUID()
    private let transport: @Sendable (String, Operation, Data) async throws -> Data
    public init(transport: @escaping @Sendable (String, Operation, Data) async throws -> Data) { self.transport = transport }

    public func prepare(_ request: Request) async throws -> Preview {
        struct Source: Encodable { let kind, grant_id, mark_id, revision: String }
        struct Recipient: Encodable { let session_id: String }
        struct Form: Encodable { let host_id, project, request_id: String; let source: Source; let recipient: Recipient }
        let form = Form(host_id: request.host, project: request.project, request_id: request.id,
                        source: Source(kind: "reviewed_fuel_mark", grant_id: request.grant, mark_id: request.mark, revision: request.revision),
                        recipient: Recipient(session_id: request.recipient))
        let preview: Preview = try await call(request.host, .prepare, form)
        guard preview.request_id == request.id, preview.destination.task_id.utf8.elementsEqual(request.recipient.utf8),
              ScopedFuelSource.admits(preview.receipt, prefix: "p-"), preview.expires_at > 0, preview.expires_at < (1 << 53),
              Request.identity(preview.destination.provider, limit: 64), Request.identity(preview.destination.payer, limit: 256),
              preview.destination.model.map({ Request.identity($0, limit: 256) }) ?? true,
              preview.line == request.expectedLine else { throw ScopedSessionsReaderError.unavailable }
        return preview
    }

    public func confirm(_ request: Request, preview: Preview, now: Date = Date()) async -> Confirmation {
        // Expiry is known before attempting the person write. A lost transport reply after
        // admission is different and can only be settled by looking up the existing receipt.
        guard Double(preview.expires_at) > now.timeIntervalSince1970 else { return .expired }
        guard preview.request_id == request.id, preview.destination.task_id.utf8.elementsEqual(request.recipient.utf8) else { return .received(.refused) }
        do {
            let result: Result = try await call(request.host, .confirm, ["host_id": request.host, "request_id": request.id,
                "receipt": preview.receipt, "operation": "disclose_to_existing_model"])
            return .received(try phase(result, request))
        } catch { return .unconfirmed }
    }
    public func status(_ request: Request) async throws -> Phase {
        try phase(await call(request.host, .status, ["host_id": request.host, "request_id": request.id]), request)
    }
    public func cancel(_ request: Request) async throws -> Phase {
        try phase(await call(request.host, .cancel, ["host_id": request.host, "request_id": request.id]), request)
    }
    private func phase(_ result: Result, _ input: Request) throws -> Phase {
        guard result.request_id == input.id else { throw ScopedSessionsReaderError.unavailable }
        return result.phase
    }
    private func call<R: Decodable, T: Encodable>(_ host: String, _ op: Operation, _ form: T) async throws -> R {
        try Task.checkCancellation()
        let bytes = try await transport(host, op, JSONEncoder().encode(form))
        try Task.checkCancellation()
        guard bytes.count <= 8192 else { throw ScopedSessionsReaderError.unavailable }
        return try JSONDecoder().decode(R.self, from: bytes)
    }
}
