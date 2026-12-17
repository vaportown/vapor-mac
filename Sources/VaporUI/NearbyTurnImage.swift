// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Foundation
import ImageIO
import Observation
import VaporMacCore

/// One reviewed image for one completed turn. A fresh visit requires a new
/// approval. The caller supplies the authenticated request and close callbacks.
// spec[impl session.content.relay-opt-in] spec[impl session.live.revocation]
public enum NearbyTurnImage {
    /// Host-only authority. Never encode a request, an account or an attachment
    /// label into the offer. The Mac resolves this again around each local read.
    package struct Source: Equatable, Sendable {
        package let binding: Data
        fileprivate let turn: Int
        private let summaryBytes: Data
        fileprivate var summary: String { String(decoding: summaryBytes, as: UTF8.self) }
        private let visit: UUID
        private let identity: [Data]
        private let revision, attachmentID: String

        package init(visit: UUID, owner: String, row: TaskRecord, features: DaemonFeatures,
                     history: SessionChapters, original: OriginalTurnRequest,
                     reply: OriginalTurnRequest.Reply, attachment: OriginalTurnRequest.Attachment) throws {
            guard let scope = SharedChapterScope(row),
                  let request = SessionChapterRequest(task: row, features: features, local: true),
                  history.belongs(to: request), let latest = history.latestTurn, history.current?.last == latest.turn,
                  request.original(latest, trail: history.trailSessionID)?.identity == original.identity,
                  attachment.kind == "image", reply.contains(attachment, for: original)
            else { throw CocoaError(.fileReadNoPermission) }
            let page = try SharedChapterHistory(history, prompt: row.prompt)
            guard page.acceptsTabs, let summary = page.latest else { throw CocoaError(.fileReadNoPermission) }
            self.binding = try scope.binding(owner: owner)
            self.visit = visit
            self.turn = latest.turn
            self.summaryBytes = Data(summary.utf8)
            self.identity = original.identity
            self.revision = reply.source_revision
            self.attachmentID = attachment.id
        }
    }

    /// Only the approved, generated summary goes with the PNG. No earlier
    /// chapters, expanded turns, input proof or library reference.
    // spec[impl session.summary.relay-form] spec[impl summary.media.context]
    private struct Page: Codable, Equatable {
        enum Kind: String, Codable { case png }
        let turn: Int
        let kind: Kind
        let summary: String
        let offer: NearbyFilePreview.Offer

        func encode() throws -> Data {
            guard (1..<(1 << 31)).contains(turn), offer.turnRequest != nil,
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

    /// The host keeps no copy of the PNG. Revalidate its digest against the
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
            grant = (source, Page(turn: source.turn, kind: .png, summary: source.summary, offer: offer))
            self.current = current
            self.read = read
        }

        private static func offer(_ png: Data) throws -> NearbyFilePreview.Offer {
            guard (1...NearbyFilePreview.blockSize).contains(png.count) else { throw CocoaError(.fileReadTooLarge) }
            let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
            return try .turnPNG(bytes: png.count, sha256: digest)
        }

        package static func approve(_ source: Source, png: Data,
                                    current: @escaping Current, read: @escaping Read) async throws -> Publisher {
            let offer = try offer(png)
            guard !Task.isCancelled, try await current() == source, !Task.isCancelled,
                  case .image = await NearbyFileDisplay.decode(png, format: .png), !Task.isCancelled,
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
                let png = try await read()
                try await validate()
                guard try Self.offer(png) == page.offer else { throw CocoaError(.fileReadCorruptFile) }
                return png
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
            public var label: String { "PNG from turn \(turn)" }
        }

        public typealias Request = @MainActor @Sendable (Int?) async throws -> Data
        public private(set) var preview: Preview?
        public private(set) var image: CGImage?
        private var page: Page?
        private var closed = false
        private var busy = false
        private var request: Request?
        private var stop: (@MainActor () -> Void)?

        public init() {}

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
                guard !closed, !Task.isCancelled, page == nil || page == incoming else { throw CancellationError() }
                if page == nil {
                    page = incoming
                    preview = Preview(id: UUID(), turn: incoming.turn, summary: incoming.summary)
                }
            } catch {
                close()
                throw error
            }
        }

        public func open(_ selected: Preview) async throws {
            guard !closed, !busy, let request, preview == selected, let page, image == nil else { throw CancellationError() }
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
                guard let data = files.content,
                      case .image(let image) = await NearbyFileDisplay.decode(data, format: .png),
                      !closed, !Task.isCancelled else { throw CocoaError(.fileReadCorruptFile) }
                self.image = image
            } catch {
                close()
                throw error
            }
        }
    }
}
