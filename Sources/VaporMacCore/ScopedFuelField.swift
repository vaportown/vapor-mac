// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif

/// A person-only capability supplied by the Mac's local client. Scoped readers and the
/// paired device display transport do not implement it.
public struct ScopedFuelField: Sendable {
    public let mountID = UUID()
    public enum Operation: String, Sendable { case prepare, save, status, search, forget }
    public enum State: String, Decodable, Sendable { case prepared, saved, unavailable }
    public struct Reference: Codable, Equatable, Sendable {
        public let host_id: String
        public let project: String
        public let grant_id: String
        public let mark_id: String
        public let revision: String
    }
    public struct Surface: Codable, Equatable, Sendable {
        public let view_id: String
        public let instance_id: String
        public let revision: UInt32
        public let component_id: String
    }
    public struct Selection: Codable, Equatable, Sendable {
        public let request_id: String
        public let source: Reference
        public let comment: String
        public let surface: Surface

        public init?(source: ScopedFuelSource, point: ScopedFuelSeries.Mark, project: String, comment: String,
                     instance: UUID, layoutRevision: UInt64) {
            guard !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, project != "*",
                  project.utf8.count <= 1024, !project.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  comment.utf8.count <= 4096, let revision = UInt32(exactly: layoutRevision), revision > 0 else { return nil }
            request_id = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            self.source = Reference(host_id: source.host, project: project, grant_id: source.grant,
                                    mark_id: point.id, revision: point.revision)
            self.comment = comment
            surface = Surface(view_id: "sessions", instance_id: instance.uuidString.lowercased(),
                              revision: revision, component_id: point.id)
        }
    }
    public struct Preview: Decodable, Sendable {
        private struct Mark: Decodable, Sendable {
            let id: String, revision: String, measured_microfuel: String
            let start_secs: UInt64
            let measured_passes: UInt16, unpriced_passes: UInt16
        }
        public let request_id: String
        public let receipt: String
        private let mark: Mark
        private let end_secs: UInt64

        public func matches(_ item: ScopedFuelSeries.Mark) -> Bool {
            mark.id == item.id && mark.revision == item.revision && mark.start_secs == item.start &&
                end_secs == item.end && mark.measured_microfuel == item.measuredMicrofuel &&
                Int(mark.measured_passes) == item.measured && Int(mark.unpriced_passes) == item.unpriced
        }
    }
    public struct Saved: Decodable, Identifiable, Sendable {
        public let request_id: String
        public let source: Reference
        public let comment: String
        public let surface: Surface
        private struct Point: Decodable, Sendable {
            let start_secs: UInt64, measured_microfuel: String
            let measured_passes: Int, unpriced_passes: Int
        }
        private let mark: Point
        private let end_secs: UInt64
        public var id: String { request_id }
        public var interval: String { ScopedFuelSeries.interval(mark.start_secs, end_secs) }
        public var quantity: String { ScopedFuelSeries.quantity(mark.measured_microfuel, mark.measured_passes, mark.unpriced_passes) }
    }
    public struct Page: Decodable, Sendable {
        public let items: [Saved]
        public let next_before: Int64?
    }
    public func search(host: String, project: String, query: String, before: Int64? = nil) async throws -> Page {
        struct Form: Encodable { let host_id: String, project: String, q: String; let before: Int64? }
        return try await request(.search, Form(host_id: host, project: project, q: query, before: before), as: Page.self)
    }
    public func forget(host: String, request: String) async throws -> State {
        try await self.request(.forget, ["host_id": host, "request_id": request], as: Acknowledgement.self).state
    }
    private let send: @Sendable (Operation, Data) async throws -> Data
    public init(transport: @escaping @Sendable (Operation, Data) async throws -> Data) { send = transport }

    private func request<T: Encodable, R: Decodable>(_ operation: Operation, _ form: T, as type: R.Type) async throws -> R {
        #if canImport(VaporCoreBindings)
        let op: FuelFieldOperation = switch operation {
        case .prepare: .prepare
        case .save: .save
        case .status: .status
        case .search: .search
        case .forget: .forget
        }
        let body = try canonicalFuelFieldRequest(operation: op, body: JSONEncoder().encode(form))
        try Task.checkCancellation()
        let answer = try await send(operation, body)
        try Task.checkCancellation()
        let result = try canonicalFuelFieldReply(operation: op, request: body, reply: answer)
        return try JSONDecoder().decode(type, from: result)
        #else
        throw ScopedSessionsReaderError.unavailable
        #endif
    }

    public func prepare(_ selection: Selection) async throws -> Preview {
        try await request(.prepare, selection, as: Preview.self)
    }

    private struct Acknowledgement: Decodable { let state: State }
    public func save(_ selection: Selection, preview: Preview) async throws -> State {
        guard selection.request_id == preview.request_id else { throw ScopedSessionsReaderError.unavailable }
        return try await request(.save, ["host_id": selection.source.host_id, "request_id": selection.request_id,
                                          "receipt": preview.receipt], as: Acknowledgement.self).state
    }

    public func status(host: String, request: String) async throws -> State {
        try await self.request(.status, ["host_id": host, "request_id": request], as: Acknowledgement.self).state
    }
}
