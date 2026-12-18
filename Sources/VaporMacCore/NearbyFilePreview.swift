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

        // Display only. A Mac may include the reviewed basename of this
        // one file. No local path or library identifier belongs in a label.
        public fileprivate(set) var name: String?

        package static func reviewedName(_ value: String) -> String? {
            guard NearbyFolder.safe(value), !value.contains(".."),
                  value.range(of: #"f_[0-9A-Za-z]{26}"#, options: .regularExpression) == nil else { return nil }
            return value
        }

        let sha256: String
        let first: Int
        // An optional comparison inside the authenticated session. A peer
        // without this field can still open the approved preview in Files.
        fileprivate(set) var imageBinding: String?

        func matches(_ image: ForumImage, in subject: FieldSubject) -> Bool {
            guard valid, format == .png, imageBinding?.utf8.count == 64,
                  let selected = Selection(file: image.file, mime: image.mime, bytes: image.bytes, sha256: image.sha256)
            else { return false }
            var expected = selected.offer(first, for: subject)
            expected.name = name
            return self == expected
        }

        fileprivate static let start = 3 << 30
        public static func matches(_ request: Int) -> Bool {
            (Self.start...Int(UInt32.max)).contains(request)
        }

        var valid: Bool { first < NearbyFolder.first && validBounds }

        var validBounds: Bool {
            Self.matches(first) && first.isMultiple(of: 16)
                && name.flatMap(Self.reviewedName) == name
                && (1...maximumBytes).contains(bytes)
                && sha256.utf8.count == 64
                && sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }

        /// A separate turn invitation has exactly one block. It can never
        /// be expanded into a Files selection or a command.
        package static func turn(format: Format, bytes: Int, sha256: String) throws -> Self {
            let offer = Self(format: format, bytes: bytes, sha256: sha256, first: start)
            guard offer.turnRequest != nil else { throw CocoaError(.coderInvalidValue) }
            return offer
        }

        package var turnRequest: Int? {
            guard valid, first == Self.start, imageBinding == nil, name == nil else { return nil }
            switch format {
            case .png: return bytes <= blockSize ? first : nil
            case .markdown: return bytes <= OriginalTurnRequest.maximumReplyBytes ? first : nil
            default: return nil
            }
        }

        func length(_ index: Int) -> Int {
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

        // spec[impl files.preview.from-paired-host] spec[impl forum.page.rich]
        fileprivate func offer(_ first: Int, for subject: FieldSubject? = nil) -> Offer {
            var result = Offer(format: format, bytes: bytes, sha256: sha256, first: first)
            // A session without a named project has only the ordinary Files preview.
            guard format == .png, let subject, subject.kind == .session, let host = subject.forumHost else { return result }
            // Equal PNGs can be separate files. Compare the exact record and
            // session without sending its identifier or trusting the post's text.
            let fields = ["vapor.forum.image.v1", host, subject.id, subject.project,
                          file, format.rawValue, String(bytes), sha256]
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            if let encoded = try? encoder.encode(fields) {
                result.imageBinding = TelemetryHash.hex(TelemetryHash.sha256(Array(encoded)))
            }
            return result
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
        package typealias OpenFolder = @MainActor @Sendable (NearbyFolder.Root) throws -> any NearbyFolder.Channel
        public private(set) var offer: Offer?
        public private(set) var folder: NearbyFolder.Offer?
        public var sharing: Bool { offer != nil || folder != nil }
        private var openFolder: OpenFolder?
        @ObservationIgnored private var directory: NearbyFolder.Visit?
        @ObservationIgnored private var nextFolder = NearbyFolder.first
        private var visit: UUID?
        @ObservationIgnored private var subject: FieldSubject?
        @ObservationIgnored private var read: Read?
        @ObservationIgnored private var selected: Selection?
        @ObservationIgnored private var next = Offer.start
        @ObservationIgnored private var generation = UUID()

        public init() {}

        public func attach(_ visit: UUID, subject: FieldSubject, read: @escaping Read) {
            attach(visit, subject: subject, folder: nil, read: read)
        }

        package func attach(_ visit: UUID, subject: FieldSubject, folder: OpenFolder?, read: @escaping Read) {
            guard subject.kind == .session else { return }
            retire()
            self.visit = visit
            self.subject = subject
            openFolder = folder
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
            openFolder = nil
            subject = nil
        }

        private func retire() {
            generation = UUID()
            offer = nil
            selected = nil
            folder = nil
            let old = directory
            directory = nil
            old?.close()
        }

        package func canShareFolder(for subject: FieldSubject) -> UUID? {
            openFolder == nil ? nil : connection(for: subject)
        }

        public func withdraw(_ previous: NearbyFolder.Offer) {
            if folder == previous { retire() }
        }

        /// A stale summary reply must not revoke another visit. A current
        /// withdrawal also closes the child while its first read is pending.
        package func endFolder(visit: UUID) {
            if self.visit == visit, directory != nil { retire() }
        }

        package func approveFolder(_ root: NearbyFolder.Root, subject: FieldSubject, visit: UUID) async throws -> NearbyFolder.Offer {
            let grant = NearbyFolder.Offer(start: nextFolder)
            guard canShareFolder(for: subject) == visit, grant.valid, let openFolder,
                  !Task.isCancelled else { throw CancellationError() }
            retire()
            let source = try NearbyFolder.Visit(grant, channel: openFolder(root))
            directory = source
            nextFolder += NearbyFolder.span
            do {
                // Leaving Files cancels the consent task. End this child even
                // if its first reply is still in the pipe. A later choice on
                // the same session owns a different directory.
                try await withTaskCancellationHandler {
                    try await source.open()
                } onCancel: { [weak self, weak source] in
                    Task { @MainActor in
                        guard let self, let source, self.directory === source else { return }
                        self.retire()
                    }
                }
                guard !Task.isCancelled, directory === source, connection(for: subject) == visit else {
                    throw CancellationError()
                }
                folder = grant
                return grant
            } catch {
                if directory === source { retire() }
                throw error
            }
        }

        public func confirmedFolder(visit: UUID) async -> NearbyFolder.Offer? {
            guard self.visit == visit, let folder, let directory else { return nil }
            do {
                try await directory.confirm()
                guard self.directory === directory, !Task.isCancelled else { throw CancellationError() }
                return folder
            } catch {
                withdraw(folder)
                return nil
            }
        }

        public func withdraw(_ previous: Offer) {
            if offer == previous { retire() }
        }

        public func approve(_ selection: Selection, subject: FieldSubject, visit: UUID,
                            reviewedName: String? = nil) async throws -> Offer {
            guard connection(for: subject) == visit, let read, next < NearbyFolder.first,
                  reviewedName.flatMap(Offer.reviewedName) == reviewedName else { throw CancellationError() }
            retire()
            let approval = generation
            let result = try await read(selection, nil)
            guard result.isEmpty, !Task.isCancelled, generation == approval, connection(for: subject) == visit else {
                throw CancellationError()
            }
            selected = selection
            var approved = selection.offer(next, for: subject)
            approved.name = reviewedName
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
            if request >= NearbyFolder.first {
                guard self.visit == visit, let folder, let directory,
                      (folder.start..<folder.start + NearbyFolder.span).contains(request) else { return Data() }
                do {
                    let bytes = try await directory.frame(request)
                    guard self.directory === directory, !Task.isCancelled else { throw CancellationError() }
                    return bytes
                } catch {
                    withdraw(folder)
                    return Data()
                }
            }
            guard let current = offer, Offer.matches(request), current.length(request - current.first) > 0 else { return Data() }
            return await checked(current, index: request - current.first, visit: visit) ?? Data()
        }
    }

    @MainActor @Observable public final class Reader {
        /// Only the index crosses the link. A reconnect can reuse an index,
        /// and a person can close a file and reopen it during an earlier read.
        public struct Pending: Equatable, Sendable {
            public let index: Int
            fileprivate let visit: UUID
        }

        public private(set) var offer: Offer?
        public private(set) var folder: NearbyFolder.Offer?
        public private(set) var page: NearbyFolder.Page?
        public private(set) var selected: NearbyFolder.Page.Item?
        public var viewing: Offer? { offer ?? selected?.file }
        public var available: Bool { offer != nil || folder != nil }
        private var listing: Int?
        private var readVisit = UUID()
        @ObservationIgnored private var lastPage = -1
        @ObservationIgnored private(set) var presentation = UUID()
        public private(set) var expanded = false
        public private(set) var content: Data?
        private var buffer = Data()

        public init() {}

        public func update(_ incoming: Offer?, folder: NearbyFolder.Offer? = nil) {
            guard offer != incoming || self.folder != folder else { return }
            collapse()
            presentation = UUID()
            lastPage = -1
            offer = folder == nil && incoming?.valid == true ? incoming : nil
            self.folder = incoming == nil && folder?.valid == true ? folder : nil
        }

        public func open() {
            guard !expanded else { return }
            expanded = available
            listing = folder?.start
        }

        public func collapse() {
            backToFolder()
            page = nil
            listing = nil
            expanded = false
        }

        public func backToFolder() {
            readVisit = UUID()
            buffer = Data()
            content = nil
            selected = nil
        }

        public func choose(_ id: Int) {
            guard expanded, folder != nil, let page, listing == nil, selected == nil else { return }
            if let item = page.items.first(where: { $0.id == id }) {
                if item.file != nil { selected = item; return }
            } else if page.up != id && page.next != id { return }
            self.page = nil
            listing = id
        }

        public var pending: Pending? {
            if let listing { return Pending(index: listing, visit: readVisit) }
            guard expanded, content == nil, let offer = viewing else { return nil }
            return Pending(index: offer.first + buffer.count / blockSize, visit: readVisit)
        }

        // spec[impl session.live.revocation]
        public func receive(_ block: Data, for read: Pending) throws {
            guard read == pending else { return }
            try consume(block, for: read.index)
        }

        /// The original single-file API has no way to identify a folder visit.
        public var request: Int? { folder == nil ? pending?.index : nil }

        public func receive(_ block: Data, for request: Int) throws {
            guard self.request == request else { return }
            try consume(block, for: request)
        }

        private func consume(_ block: Data, for request: Int) throws {
            if block.isEmpty { update(nil); return }
            if let folder, listing == request {
                guard block.count <= NearbyFolder.pageLimit,
                      let next = try? JSONDecoder().decode(NearbyFolder.Page.self, from: block),
                      next.valid(for: folder, after: lastPage) else {
                    update(nil)
                    throw CocoaError(.fileReadCorruptFile)
                }
                lastPage = next.base
                page = next
                listing = nil
                return
            }
            guard let offer = viewing else { return }
            guard block.count == offer.length(request - offer.first) else {
                update(nil)
                throw CocoaError(.fileReadCorruptFile)
            }
            buffer.append(block)
            guard buffer.count == offer.bytes else { return }
            #if canImport(CryptoKit)
            let digest = TelemetryHash.hex(Array(SHA256.hash(data: buffer)))
            #else
            let digest = TelemetryHash.hex(TelemetryHash.sha256(Array(buffer)))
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
