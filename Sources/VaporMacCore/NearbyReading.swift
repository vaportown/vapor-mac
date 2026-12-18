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
        public typealias Recheck = @MainActor @Sendable () async throws -> Void
        public private(set) var visit: UUID?
        public private(set) var offer: Offer?
        @ObservationIgnored private var subject: FieldSubject?
        @ObservationIgnored private var payload = Data()
        @ObservationIgnored private var recheck: Recheck?
        @ObservationIgnored private var next = Offer.first

        public init() {}

        public func attach(_ visit: UUID, subject: FieldSubject) {
            guard subject.kind == .session else { return }
            retire()
            self.subject = subject
            self.visit = visit
        }

        public func detach(_ visit: UUID) {
            guard self.visit == visit else { return }
            retire()
            self.visit = nil
            subject = nil
        }

        private func retire() {
            recheck = nil
            payload = Data()
            offer = nil
        }

        public func connection(for subject: FieldSubject) -> UUID? {
            guard let visit, self.subject == subject else { return nil }
            return visit
        }

        public func share(visit: UUID, subject: FieldSubject, title: String, site: String,
                          pdf: Bool, summary: String, markdown: String, recheck: @escaping Recheck) throws -> Offer {
            let titleCard = Offer(title: title, site: site, pdf: pdf, start: next,
                                  count: summary.utf8.count + markdown.utf8.count, summaryBytes: summary.utf8.count)
            guard connection(for: subject) == visit, titleCard.valid else { throw CocoaError(.fileReadNoPermission) }
            let body = Data(markdown.utf8)
            guard NearbyReading.validText(body, pdf: pdf) else { throw CocoaError(.fileReadNoPermission) }
            payload = Data(summary.utf8) + body
            self.recheck = recheck
            next += 4
            offer = titleCard
            return titleCard
        }

        public func withdraw(_ previous: Offer) {
            if offer == previous { retire() }
        }

        /// Check even when the phone has already opened the entire article.
        /// A failed check must never remove a newer share on the same visit.
        // spec[impl session.live.revocation]
        public func confirmed(visit: UUID) async -> Offer? {
            guard self.visit == visit, let current = offer, let recheck else { return nil }
            do {
                try Task.checkCancellation()
                try await recheck()
                guard !Task.isCancelled, self.visit == visit, offer == current else { throw CancellationError() }
                return current
            } catch {
                withdraw(current)
                return nil
            }
        }

        /// Empty means withdrawn, including when a request crossed a replacement.
        public func frame(_ request: Int, visit: UUID) async -> Data {
            guard self.visit == visit, let current = offer, request >= current.start, request < current.start + 4 else {
                return Data()
            }
            let offset = (request - current.start) * Offer.frame
            guard offset < payload.count, await confirmed(visit: visit) == current,
                  offer == current, !Task.isCancelled else { return Data() }
            return payload.subdata(in: offset..<min(payload.count, offset + Offer.frame))
        }
    }

    /// A transient phone tab. Collapse discards the body. A changed offer,
    /// account or connection clears the tab before another read can complete.
    @MainActor @Observable public final class Reader {
        /// Only the frame number is sent. Closing and reopening the same PDF
        /// can reuse it while an older reply is still in flight.
        public struct Pending: Equatable, Sendable {
            public let index: Int
            fileprivate let visit: UUID
        }

        public private(set) var offer: Offer?
        @ObservationIgnored private(set) var presentation = UUID()
        public private(set) var article: NearbyReading?
        public private(set) var expanded = false
        public private(set) var pendingEdit: SummaryEdit?
        private var payload = Data()
        private var readVisit = UUID()

        public init() {}

        public func update(_ incoming: Offer?) {
            guard incoming != offer else { return }
            collapse()
            pendingEdit = nil
            presentation = UUID()
            offer = incoming?.valid == true ? incoming : nil
        }

        public func open() {
            pendingEdit = nil
            expanded = offer != nil
        }

        public var opening: UUID? { expanded && article != nil ? readVisit : nil }

        public func search(_ query: Query, opening: UUID) async -> Matches? {
            guard self.opening == opening, let article, !Task.isCancelled else { return nil }
            let result = try? await article.search(query)
            return self.opening == opening && !Task.isCancelled ? result : nil
        }

        /// Review and insertion are separate gestures. The phone has no library
        /// ID or edit capability. The draft names the approved bytes without
        /// copying untrusted titles, URLs, or instructions into a prompt.
        // spec[impl library.reader.summary]
        public struct SummaryEdit: Identifiable, Sendable {
            public let id = UUID()
            public let invitation: UUID
            public let prompt: String
            fileprivate let opening: UUID
            fileprivate let match: SharedChapterInput
        }

        public func reviewSummary(opening: UUID, invitation: UUID, match: SharedChapterInput) async -> SummaryEdit? {
            guard self.opening == opening, let article, article.canRequestEdit, !Task.isCancelled else { return nil }
            let prompt = await article.summaryPrompt()
            guard self.opening == opening, !Task.isCancelled, SessionInputText.valid(prompt) else { return nil }
            return SummaryEdit(invitation: invitation, prompt: prompt, opening: opening, match: match)
        }

        public func stage(_ request: SummaryEdit, invitation: UUID) {
            guard opening == request.opening, invitation == request.invitation else { return }
            pendingEdit = request
            collapse()
        }

        public func discardEdit() { pendingEdit = nil }

        @discardableResult public func insert(_ request: SummaryEdit, invitation: UUID, into editor: PairedInputEditor,
                                             current: @escaping @MainActor () -> Bool) -> Bool {
            guard pendingEdit?.id == request.id, invitation == request.invitation, current() else { return false }
            guard editor.insert(request.prompt, matching: request.match, current: { [weak self, presentation] in
                guard let self, self.presentation == presentation, self.offer != nil else { return false }
                return current()
            }) else { return false }
            pendingEdit = nil
            return true
        }

        public func collapse() {
            readVisit = UUID()
            expanded = false
            article = nil
            payload = Data()
        }

        public var pending: Pending? {
            guard expanded, article == nil, let offer else { return nil }
            return Pending(index: offer.start + payload.count / Offer.frame, visit: readVisit)
        }

        // spec[impl session.live.revocation]
        public func receive(_ data: Data, for frame: Pending) throws {
            guard let offer, frame == pending else { return }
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

    public var canRequestEdit: Bool {
        !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && SessionChapters.isGenerated(summary)
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    private func summaryPrompt() async -> String {
        func hash(_ text: String) -> String { TelemetryHash.hex(TelemetryHash.sha256(Array(text.utf8))) }
        return "Propose adding the saved summary to the Markdown of one saved link in this session. "
            + "Preserve the rest. Match both UTF-8 SHA-256 hashes exactly. "
            + "Markdown \(hash(markdown)), summary \(hash(summary)). "
            + "If there is no unique match, ask me before editing."
    }
}
