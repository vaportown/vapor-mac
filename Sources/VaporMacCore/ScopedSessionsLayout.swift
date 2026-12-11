// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif

/// An effective v1 table document changes presentation; the mounted reader owns the rows.
public struct ScopedSessionsLayout: Codable, Equatable, Sendable {
    public struct Column: Codable, Equatable, Identifiable, Sendable {
        public enum Field: String, Codable, Sendable { case name, status, project }
        public let id: String
        public let field: Field
        public fileprivate(set) var label: String
    }

    private let schema: Int
    private let id: String
    private let revision: UInt64
    private let query: String
    public let title: String
    public private(set) var columns: [Column]

    /// Replay an existing Mac preference over the signed package's shipped document.
    public static func personalHeadings(_ labels: [String: String], hidden: Set<String>) throws -> Data {
        var table = try validated(nil)
        table.columns = table.columns.compactMap { column in
            guard !hidden.contains(column.id) else { return nil }
            var updated = column
            if let label = labels[column.id] { updated.label = label }
            return updated
        }
        return try JSONEncoder().encode(table)
    }

    /// The app-core package supplies the shipped bytes and validates every replacement as a whole.
    public static func validated(_ document: Data?) throws -> Self {
        #if canImport(VaporCoreBindings)
        guard document.map({ $0.count <= 16 * 1024 }) != false else { throw ScopedSessionsReaderError.unavailable }
        let canonical = try sessionsTablePresentation(document: document)
        return try JSONDecoder().decode(Self.self, from: canonical)
        #else
        throw ScopedSessionsReaderError.unavailable
        #endif
    }
}

public enum ScopedSessionsLayoutSource: Equatable, Sendable {
    case shipped
    case document(Data)
    case file(URL)
    case unavailable

    #if compiler(>=6.2)
    @concurrent
    #endif
    public func load() async throws -> ScopedSessionsLayout {
        try Task.checkCancellation()
        switch self {
        case .shipped: return try .validated(nil)
        case .document(let bytes): return try .validated(bytes)
        case .file(let url):
            #if canImport(Darwin)
            let granted = url.startAccessingSecurityScopedResource()
            defer { if granted { url.stopAccessingSecurityScopedResource() } }
            let bytes = try ScopedSessionsFile.read(url, maximum: 16 * 1024, credential: false)
            return try .validated(bytes)
            #else
            throw ScopedSessionsReaderError.unavailable
            #endif
        case .unavailable: throw ScopedSessionsReaderError.unavailable
        }
    }
}
