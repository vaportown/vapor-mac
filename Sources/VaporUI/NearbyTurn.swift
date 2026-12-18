// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Foundation
import ImageIO
import Observation
import VaporMacCore

/// One reviewed image or reply for one completed turn. A fresh visit requires a new
/// approval. The caller supplies the authenticated request and close callbacks.
// spec[impl session.content.relay-opt-in] spec[impl session.live.revocation]
public enum NearbyTurn {
    public enum Kind: String, Codable, Sendable {
        case png, reply
        fileprivate var format: NearbyFilePreview.Format { self == .png ? .png : .markdown }
    }

    /// An absent part preserves the original still-image page.
    public enum ImagePart: String, Codable, Sendable {
        case firstPage, firstFrame
    }

    package enum Selection: Sendable {
        case png(OriginalTurnRequest.Attachment, part: ImagePart? = nil)
        case reply
    }

    private static func text(_ data: Data) throws -> String {
        guard (1...OriginalTurnRequest.maximumReplyBytes).contains(data.count),
              let value = String(data: data, encoding: .utf8), value.utf8.elementsEqual(data),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\r" && $0 != "\t"
              }) else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }

    /// Host-only authority. Never encode a request, an account or an attachment
    /// label into the offer. The Mac resolves this again around each local read.
    package struct Source: Equatable, Sendable {
        package let binding: Data
        fileprivate let turn: Int
        private let summaryBytes: Data
        fileprivate var summary: String { String(decoding: summaryBytes, as: UTF8.self) }
        private let visit: UUID
        private let identity: [Data]
        private let revision: String
        private let attachmentID: String?
        fileprivate let part: ImagePart?
        fileprivate let textDigest: Data?
        fileprivate var kind: Kind { textDigest == nil ? .png : .reply }

        package init(visit: UUID, owner: String, row: TaskRecord, features: DaemonFeatures,
                     history: SessionChapters, original: OriginalTurnRequest,
                     reply: OriginalTurnRequest.Reply, selection: Selection) throws {
            guard let scope = SharedChapterScope(row),
                  let request = SessionChapterRequest(task: row, features: features, local: true),
                  history.belongs(to: request), let latest = history.latestTurn, history.current?.last == latest.turn,
                  request.original(latest, trail: history.trailSessionID)?.identity == original.identity
            else { throw CocoaError(.fileReadNoPermission) }
            let page = try SharedChapterHistory(history, prompt: row.prompt)
            guard page.acceptsTabs, let summary = page.latest else { throw CocoaError(.fileReadNoPermission) }
            self.binding = try scope.binding(owner: owner)
            self.visit = visit
            self.turn = latest.turn
            self.summaryBytes = Data(summary.utf8)
            self.identity = original.identity
            self.revision = reply.source_revision
            switch selection {
            case .png(let attachment, let part):
                guard attachment.kind == (part == .firstPage ? "document" : "image"),
                      reply.contains(attachment, for: original) else {
                    throw CocoaError(.fileReadNoPermission)
                }
                attachmentID = attachment.id
                self.part = part
                textDigest = nil
            case .reply:
                let bytes = try reply.originalText(for: original)
                _ = try NearbyTurn.text(bytes)
                attachmentID = nil
                part = nil
                textDigest = Data(SHA256.hash(data: bytes))
            }
        }
    }

    /// Only the approved, generated summary accompanies this block descriptor.
    /// No original text, attachment labels, input proof or library reference.
    // spec[impl session.summary.relay-form] spec[impl summary.media.context]
    private struct Page: Codable, Equatable {
        let turn: Int
        let kind: Kind
        let part: ImagePart?
        let summary: String
        let offer: NearbyFilePreview.Offer

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.turn == rhs.turn && lhs.kind == rhs.kind && lhs.part == rhs.part && lhs.offer == rhs.offer &&
                SessionIdentity.same(lhs.summary, rhs.summary)
        }

        func encode() throws -> Data {
            guard (1..<(1 << 31)).contains(turn), part == nil || kind == .png,
                  offer.format == kind.format, offer.turnRequest != nil,
                  SharedChapterHistory.permitsTurnSummary(summary) else { throw CocoaError(.coderInvalidValue) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(self)
        }

        static func read(_ data: Data) throws -> Self {
            guard data.count <= 4096 else { throw CocoaError(.fileReadTooLarge) }
            let page = try JSONDecoder().decode(Self.self, from: data)
            guard try page.encode() == data else { throw CocoaError(.fileReadCorruptFile) }
            return page
        }
    }

    /// The publisher keeps no copy of the block. Revalidate its digest against the
    /// approved preview on the single read requested by the viewer.
    @MainActor package final class Publisher {
        package typealias Current = @MainActor @Sendable () async throws -> Source
        package typealias Read = @MainActor @Sendable () async throws -> Data
        private var grant: (source: Source, page: Page)?
        private var current: Current?
        private var read: Read?
        private var advertised = false
        private var busy = false

        private init(_ source: Source, offer: NearbyFilePreview.Offer, current: @escaping Current, read: @escaping Read) {
            grant = (source, Page(turn: source.turn, kind: source.kind, part: source.part, summary: source.summary, offer: offer))
            self.current = current
            self.read = read
        }

        private static func offer(_ bytes: Data, kind: Kind) throws -> NearbyFilePreview.Offer {
            guard (1...NearbyFilePreview.blockSize).contains(bytes.count) else { throw CocoaError(.fileReadTooLarge) }
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            return try .turn(format: kind.format, bytes: bytes.count, sha256: digest)
        }

        package static func approve(_ source: Source, reviewed: Data,
                                    current: @escaping Current, read: @escaping Read) async throws -> Publisher {
            let offer = try offer(reviewed, kind: source.kind)
            guard !Task.isCancelled, try await current() == source, !Task.isCancelled else { throw CancellationError() }
            if let expected = source.textDigest {
                guard Data(SHA256.hash(data: reviewed)) == expected else { throw CocoaError(.fileReadCorruptFile) }
            } else {
                guard case .image = await NearbyFileDisplay.decode(reviewed, format: .png) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
            guard !Task.isCancelled,
                  try await current() == source, !Task.isCancelled else { throw CocoaError(.fileReadNoPermission) }
            return Publisher(source, offer: offer, current: current, read: read)
        }

        package func close() {
            grant = nil
            current = nil
            read = nil
            advertised = false
        }

        private func validate() async throws {
            guard let grant, let current, !Task.isCancelled, try await current() == grant.source,
                  self.grant != nil, !Task.isCancelled else { throw CancellationError() }
        }

        package func reply(_ request: Int?) async throws -> Data {
            guard !busy else { close(); throw CancellationError() }
            busy = true
            defer { busy = false }
            do {
                guard let page = grant?.page else { throw CancellationError() }
                guard let request else {
                    try await validate()
                    advertised = true
                    return try page.encode()
                }
                guard advertised, request == page.offer.turnRequest, let read else { throw CancellationError() }
                self.read = nil
                try await validate()
                let bytes = try await read()
                try await validate()
                guard try Self.offer(bytes, kind: page.kind) == page.offer else { throw CocoaError(.fileReadCorruptFile) }
                return bytes
            } catch {
                close()
                throw error
            }
        }
    }

    // spec[impl session.attachment.verified] spec[impl session.timeline.not-stored]
    @MainActor @Observable public final class Reader {
        public struct Preview: Equatable, Sendable {
            public let id: UUID
            public let turn: Int
            public let summary: String
            public let kind: Kind
            public let part: ImagePart?
            public var label: String {
                switch part {
                case .firstPage: "First PDF page from turn \(turn)"
                case .firstFrame: "First frame from turn \(turn)"
                case nil: kind == .png ? "PNG from turn \(turn)" : "Original reply from turn \(turn)"
                }
            }
        }

        public typealias Request = @MainActor @Sendable (Int?) async throws -> Data
        public private(set) var preview: Preview?
        public private(set) var image: CGImage?
        public private(set) var response: String?
        public let kind: Kind
        private var page: Page?
        private var closed = false
        private var busy = false
        private var request: Request?
        private var stop: (@MainActor () -> Void)?

        public init(kind: Kind = .png) { self.kind = kind }

        /// Bind this reader once. Reconnecting requires another code, another
        /// reader, and a fresh tap even if the summary and PNG are identical.
        public func connect(using request: @escaping Request, onClose: @escaping @MainActor () -> Void) async throws {
            guard !closed, self.request == nil else { throw CancellationError() }
            self.request = request
            self.stop = onClose
            try await refresh()
        }

        public func close() {
            guard !closed else { return }
            closed = true
            page = nil
            preview = nil
            image = nil
            response = nil
            request = nil
            let end = stop
            stop = nil
            end?()
        }

        /// A heartbeat can withdraw the one offer. It cannot replace it.
        public func refresh() async throws {
            guard !closed, !busy, let request else { throw CancellationError() }
            busy = true
            defer { busy = false }
            do {
                try Task.checkCancellation()
                let incoming = try Page.read(await request(nil))
                guard !closed, !Task.isCancelled, kind == incoming.kind,
                      page == nil || page == incoming else { throw CancellationError() }
                if page == nil {
                    page = incoming
                    preview = Preview(id: UUID(), turn: incoming.turn, summary: incoming.summary, kind: kind, part: incoming.part)
                }
            } catch {
                close()
                throw error
            }
        }

        public func open(_ selected: Preview) async throws {
            guard !closed, !busy, let request, preview == selected, let page,
                  image == nil, response == nil else { throw CancellationError() }
            busy = true
            defer { busy = false }
            do {
                try Task.checkCancellation()
                let files = NearbyFilePreview.Reader()
                files.update(page.offer)
                files.open()
                guard let index = files.request else { throw CocoaError(.fileReadCorruptFile) }
                let bytes = try await request(index)
                guard !closed, !Task.isCancelled else { throw CancellationError() }
                try files.receive(bytes, for: index)
                guard let data = files.content else { throw CocoaError(.fileReadCorruptFile) }
                switch kind {
                case .png:
                    guard case .image(let image) = await NearbyFileDisplay.decode(data, format: .png),
                          !closed, !Task.isCancelled else { throw CocoaError(.fileReadCorruptFile) }
                    self.image = image
                case .reply:
                    response = try NearbyTurn.text(data)
                }
            } catch {
                close()
                throw error
            }
        }
    }
}
