// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// The encrypted nearby session carries one temporary preview. File identity,
/// paths, the library and the person's authorization stay on the Mac.
public enum NearbyFilePreview {
    public static let blockSize = 256 * 1024
    public static let maximumBytes = 4 * 1024 * 1024

    public enum Format: String, Codable, Sendable {
        case text = "text/plain"
        case markdown = "text/markdown"
        case json = "application/json"
        case png = "image/png"
    }

    public struct Offer: Codable, Sendable, Equatable {
        public let format: Format
        public let bytes: Int
        public var label: String {
            switch format {
            case .png: "Shared PNG"
            case .markdown: "Shared Markdown"
            case .json: "Shared JSON"
            case .text: "Shared text"
            }
        }

        fileprivate let sha256: String
        fileprivate let first: Int

        fileprivate static let start = 3 << 30
        public static func matches(_ request: Int) -> Bool {
            (Self.start...Int(UInt32.max)).contains(request)
        }

        var valid: Bool {
            Self.matches(first) && first.isMultiple(of: 16)
                && (1...maximumBytes).contains(bytes)
                && sha256.utf8.count == 64
                && sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }

        /// A separate, single-image visit has exactly one block. It can
        /// never be expanded into a Files selection or a command.
        package static func turnPNG(bytes: Int, sha256: String) throws -> Self {
            let offer = Self(format: .png, bytes: bytes, sha256: sha256, first: start)
            guard offer.turnRequest != nil else { throw CocoaError(.coderInvalidValue) }
            return offer
        }

        package var turnRequest: Int? {
            valid && format == .png && first == Self.start && bytes <= blockSize ? first : nil
        }

        fileprivate func length(_ index: Int) -> Int {
            guard (0..<16).contains(index) else { return 0 }
            return max(0, min(blockSize, bytes - index * blockSize))
        }
    }

    /// Local CLI input. Only an existing person-selected library row may be
    /// offered. Revalidate on every read, even with the complete file in RAM.
    public struct Selection: Sendable {
        private let file: String
        private let format: Format
        private let bytes: Int
        private let sha256: String

        public init?(file: String, mime: String, bytes: Int, sha256: String) {
            guard ConversationPanel.validFileID(file), let format = Format(rawValue: mime),
                  Offer(format: format, bytes: bytes, sha256: sha256, first: Offer.start).valid else { return nil }
            self.file = file
            self.format = format
            self.bytes = bytes
            self.sha256 = sha256
        }

        fileprivate func offer(_ first: Int) -> Offer {
            Offer(format: format, bytes: bytes, sha256: sha256, first: first)
        }

        public func command(for row: TaskRecord, index: Int?) throws -> Data {
            struct Input: Encodable {
                let host, task, session, provider: String
                let created_at_secs: UInt64
                let file, mime, sha256: String
                let bytes: Int
                let index: Int?
            }
            guard let host = row.hostId, let wrapper = row.sessionId, SharedChapterScope(row) != nil,
                  index.map({ offer(Offer.start).length($0) > 0 }) ?? true else { throw CocoaError(.coderInvalidValue) }
            return try JSONEncoder().encode(Input(host: host, task: row.id, session: wrapper,
                provider: row.provider.rawValue, created_at_secs: row.createdAtSecs, file: file,
                mime: format.rawValue, sha256: sha256, bytes: bytes, index: index))
        }
    }

    @MainActor @Observable public final class Publisher {
        public typealias Read = @MainActor @Sendable (Selection, Int?) async throws -> Data
        public private(set) var offer: Offer?
        private var visit: UUID?
        @ObservationIgnored private var subject: FieldSubject?
        @ObservationIgnored private var read: Read?
        @ObservationIgnored private var selected: Selection?
        @ObservationIgnored private var next = Offer.start
        @ObservationIgnored private var generation = UUID()

        public init() {}

        public func attach(_ visit: UUID, subject: FieldSubject, read: @escaping Read) {
            guard subject.kind == .session else { return }
            retire()
            self.visit = visit
            self.subject = subject
            self.read = read
        }

        public func connection(for scope: FieldSubject) -> UUID? {
            guard let visit, scope == subject else { return nil }
            return visit
        }

        public func detach(_ visit: UUID) {
            guard self.visit == visit else { return }
            retire()
            self.visit = nil
            read = nil
            subject = nil
        }

        private func retire() {
            generation = UUID()
            offer = nil
            selected = nil
        }

        public func withdraw(_ previous: Offer) {
            if offer == previous { retire() }
        }

        public func approve(_ selection: Selection, subject: FieldSubject, visit: UUID) async throws -> Offer {
            guard connection(for: subject) == visit, let read, Offer.matches(next) else { throw CancellationError() }
            retire()
            let approval = generation
            let result = try await read(selection, nil)
            guard result.isEmpty, !Task.isCancelled, generation == approval, connection(for: subject) == visit else {
                throw CancellationError()
            }
            selected = selection
            let approved = selection.offer(next)
            next += 16
            offer = approved
            return approved
        }

        private func checked(_ current: Offer, index: Int?, visit: UUID) async -> Data? {
            guard self.visit == visit, offer == current, let selected, let read else { return nil }
            let generation = generation
            let expected = index.map(current.length) ?? 0
            guard let bytes = try? await read(selected, index), bytes.count == expected,
                  !Task.isCancelled, self.visit == visit, self.generation == generation, offer == current else {
                withdraw(current)
                return nil
            }
            return bytes
        }

        /// Recheck even on a heartbeat. A cached phone view must disappear
        /// when the host withdraws access or the selected file changes.
        public func confirmed(visit: UUID) async -> Offer? {
            guard let current = offer, await checked(current, index: nil, visit: visit) != nil else { return nil }
            return current
        }

        public func frame(_ request: Int, visit: UUID) async -> Data {
            guard let current = offer, Offer.matches(request), current.length(request - current.first) > 0 else { return Data() }
            return await checked(current, index: request - current.first, visit: visit) ?? Data()
        }
    }

    @MainActor @Observable public final class Reader {
        public private(set) var offer: Offer?
        @ObservationIgnored private(set) var presentation = UUID()
        public private(set) var expanded = false
        public private(set) var content: Data?
        private var buffer = Data()

        public init() {}

        public func update(_ incoming: Offer?) {
            guard offer != incoming else { return }
            collapse()
            presentation = UUID()
            offer = incoming?.valid == true ? incoming : nil
        }

        public func open() { expanded = offer != nil }
        public func collapse() {
            buffer = Data()
            content = nil
            expanded = false
        }

        public var request: Int? {
            guard expanded, content == nil, let offer else { return nil }
            return offer.first + buffer.count / blockSize
        }

        public func receive(_ block: Data, for request: Int) throws {
            guard self.request == request, let offer else { return }
            if block.isEmpty { update(nil); return }
            guard block.count == offer.length(request - offer.first) else {
                update(nil)
                throw CocoaError(.fileReadCorruptFile)
            }
            buffer.append(block)
            guard buffer.count == offer.bytes else { return }
            #if canImport(CryptoKit)
            let digest = SHA256.hash(data: buffer).map { String(format: "%02x", $0) }.joined()
            #else
            let digest = TelemetryHash.sha256(Array(buffer)).map { String(format: "%02x", $0) }.joined()
            #endif
            guard digest == offer.sha256 else {
                update(nil)
                throw CocoaError(.fileReadCorruptFile)
            }
            content = buffer
            buffer = Data()
        }
    }
}
