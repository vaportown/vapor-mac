// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation

/// A Mac can offer a reviewed snapshot to the phone already reading this session.
/// The phone sees the title and site until it requests the text. Library IDs,
/// revisions, URL parameters and other records have no fields in this protocol.
public struct NearbyReading: Sendable, Equatable {
    public let summary: String
    public let markdown: String

    /// The high bit distinguishes an article request from a chapter number.
    /// The low two bits address four frames, enough for a 1 MiB article and
    /// a 2 KiB summary. The encrypted pipe authenticates every request and reply.
    public struct Offer: Codable, Sendable, Equatable {
        public let title: String
        public let site: String
        public let pdf: Bool
        fileprivate let start: Int
        fileprivate let count: Int
        fileprivate let summaryBytes: Int

        fileprivate static let frame = 300 * 1024
        fileprivate static let first = 1 << 31
        private static let end = 3 << 30

        public static func isArticle(_ request: Int?) -> Bool {
            if let request { return (first..<end).contains(request) }
            return false
        }

        var valid: Bool {
            Self.isArticle(start) && start.isMultiple(of: 4)
                && (0...2048).contains(summaryBytes) && count > 0 && count >= summaryBytes
                && count - summaryBytes <= 1024 * 1024
                && (1...512).contains(title.utf8.count)
                && !title.unicodeScalars.contains(where: {
                    $0.properties.generalCategory == .control || (0x2028...0x202e).contains($0.value)
                        || (0x2066...0x2069).contains($0.value)
                })
                && (1...253).contains(site.utf8.count)
                && site.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                    || (97...122).contains($0) || $0 == 45 || $0 == 46 }
        }
    }

    private static let pageBreak = Data([0x0c])

    /// Search the encoded body directly on both devices. Stop at the first
    /// forbidden break, even for a full 1 MiB article on the main actor.
    private static func validText(_ body: Data, pdf: Bool) -> Bool {
        var remaining = pdf ? 1023 : 0
        var start = body.startIndex
        while let match = body.range(of: pageBreak, in: start..<body.endIndex) {
            guard remaining > 0 else { return false }
            remaining -= 1
            start = match.upperBound
        }
        return true
    }

    /// One foreground connection and one offer. A new presentation receives
    /// a distinct range, so a delayed tap cannot retrieve the replacement.
    @MainActor @Observable public final class Publisher {
        public private(set) var visit: UUID?
        public private(set) var offer: Offer?
        @ObservationIgnored private var subject: FieldSubject?
        @ObservationIgnored private var payload = Data()
        @ObservationIgnored private var next = Offer.first

        public init() {}

        public func attach(_ visit: UUID, subject: FieldSubject) {
            guard subject.kind == .session else { return }
            offer = nil
            payload = Data()
            self.subject = subject
            self.visit = visit
        }

        public func detach(_ visit: UUID) {
            guard self.visit == visit else { return }
            offer = nil
            payload = Data()
            self.visit = nil
            subject = nil
        }

        public func connection(for subject: FieldSubject) -> UUID? {
            guard let visit, self.subject == subject else { return nil }
            return visit
        }

        public func share(visit: UUID, subject: FieldSubject, title: String, site: String,
                          pdf: Bool, summary: String, markdown: String) throws -> Offer {
            let titleCard = Offer(title: title, site: site, pdf: pdf, start: next,
                                  count: summary.utf8.count + markdown.utf8.count, summaryBytes: summary.utf8.count)
            guard connection(for: subject) == visit, titleCard.valid else { throw CocoaError(.fileReadNoPermission) }
            let body = Data(markdown.utf8)
            guard NearbyReading.validText(body, pdf: pdf) else { throw CocoaError(.fileReadNoPermission) }
            payload = Data(summary.utf8) + body
            next += 4
            offer = titleCard
            return titleCard
        }

        public func withdraw(_ previous: Offer) {
            guard offer == previous else { return }
            payload = Data()
            offer = nil
        }

        /// Empty means withdrawn, including when a request crossed a replacement.
        public func frame(_ request: Int, visit: UUID) -> Data {
            guard self.visit == visit, let offer, request >= offer.start, request < offer.start + 4 else { return Data() }
            let offset = (request - offer.start) * Offer.frame
            guard offset < payload.count else { return Data() }
            return payload.subdata(in: offset..<min(payload.count, offset + Offer.frame))
        }
    }

    /// A transient phone tab. Collapse discards the body. A changed offer,
    /// account or connection clears the tab before another read can complete.
    @MainActor @Observable public final class Reader {
        public private(set) var offer: Offer?
        @ObservationIgnored private(set) var presentation = UUID()
        public private(set) var article: NearbyReading?
        public private(set) var expanded = false
        private var payload = Data()

        public init() {}

        public func update(_ incoming: Offer?) {
            guard incoming != offer else { return }
            collapse()
            presentation = UUID()
            offer = incoming?.valid == true ? incoming : nil
        }

        public func open() { expanded = offer != nil }

        public func collapse() {
            expanded = false
            article = nil
            payload = Data()
        }

        public var request: Int? {
            guard expanded, article == nil, let offer else { return nil }
            return offer.start + payload.count / Offer.frame
        }

        public func receive(_ data: Data, for frame: Int) throws {
            guard let offer, frame == request else { return }
            if data.isEmpty { update(nil); return }
            guard data.count == min(Offer.frame, offer.count - payload.count) else {
                update(nil)
                throw CocoaError(.fileReadCorruptFile)
            }
            payload.append(data)
            guard payload.count == offer.count else { return }
            let body = payload.dropFirst(offer.summaryBytes)
            guard NearbyReading.validText(body, pdf: offer.pdf),
                  let summary = String(data: payload.prefix(offer.summaryBytes), encoding: .utf8),
                  let markdown = String(data: body, encoding: .utf8) else {
                update(nil)
                throw CocoaError(.fileReadCorruptFile)
            }
            article = NearbyReading(summary: summary, markdown: markdown)
            payload = Data()
        }
    }
}
