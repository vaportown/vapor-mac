// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if os(macOS)
import Darwin
#endif

/// A folder is a separate grant. The phone can request a row of the current
/// page, never a path, CLI operation or host handle. Each page gets new slots.
public enum NearbyFolder {
    static let first = 7 << 29
    static let span = 1 << 19
    static let stride = 512
    static let pageLimit = 32 * 1024

    /// Hold only the folder the person picked, from review through child exit.
    /// The child compares the opened directory with this identity on every read.
    package final class Root: Sendable {
        package let url: URL
        package let identity: String
        private let scoped: Bool

        #if os(macOS)
        #if compiler(>=6.2)
        @concurrent
        #endif
        package static func selected(_ url: URL) async throws -> Root {
            guard url.isFileURL, url.path != "/", safe(url.lastPathComponent) else {
                throw CocoaError(.fileReadNoPermission)
            }
            let scoped = url.startAccessingSecurityScopedResource()
            do {
                var info = stat()
                let values = try url.resourceValues(forKeys: [.isHiddenKey, .isPackageKey, .isSymbolicLinkKey])
                guard values.isHidden == false, values.isPackage == false, values.isSymbolicLink == false,
                      url.withUnsafeFileSystemRepresentation({ path in
                          guard let path else { return false }
                          return lstat(path, &info) == 0
                      }), info.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileReadNoPermission) }
                let identity = "\(UInt32(bitPattern: info.st_dev)):\(info.st_ino)"
                return Root(url, identity, scoped)
            } catch {
                if scoped { url.stopAccessingSecurityScopedResource() }
                throw error
            }
        }

        deinit { if scoped { url.stopAccessingSecurityScopedResource() } }
        #endif

        private init(_ url: URL, _ identity: String, _ scoped: Bool) {
            self.url = url
            self.identity = identity
            self.scoped = scoped
        }

        #if DEBUG
        /// The in-memory channel has no device or inode. The real CLI denies it.
        package static let fixture = Root(URL(fileURLWithPath: "/fixture"), "", false)
        #endif
    }

    public struct Offer: Codable, Equatable, Sendable {
        let start: Int
        var valid: Bool {
            (first...Int(UInt32.max)).contains(start) && start.isMultiple(of: span)
        }
    }

    public struct Page: Codable, Sendable, Equatable {
        public struct Item: Codable, Sendable, Equatable, Identifiable {
            public let name: String
            public let id: Int
            public let file: NearbyFilePreview.Offer?
        }

        public let name: String
        public let items: [Item]
        public let limited: Bool
        let base: Int
        let parent: Bool
        let more: Bool
        public var up: Int? { parent ? base + 1 : nil }
        public var next: Int? { more ? base + 2 : nil }

        func valid(for offer: Offer, after previous: Int) -> Bool {
            guard offer.valid, base > previous, base >= offer.start, base < offer.start + span,
                  base.isMultiple(of: stride), items.count <= 16, !more || !items.isEmpty,
                  safe(name), parent || name == "Selected folder",
                  Set(items.map(\.name)).count == items.count else { return false }
            for (index, item) in items.enumerated() {
                guard safe(item.name), item.id == base + 16 * (index + 1) else { return false }
                if let file = item.file, !file.validBounds || file.first != item.id { return false }
            }
            return true
        }
    }

    private static func safe(_ name: String) -> Bool {
        guard (1...255).contains(name.utf8.count), !name.hasPrefix("."), !name.contains("/"),
              !name.contains("\\"), !name.contains(":"),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return !name.unicodeScalars.contains {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: true
            default: false
            }
        }
    }

    /// A visit owns one process and one temporary file access scope. The
    /// caller rechecks the session and local person before and after each call.
    @MainActor package protocol Channel: AnyObject {
        func exchange(_ line: Data) async throws -> Data
        func close()
    }

    private struct Request: Encodable {
        let op: String
        var handle: String?
        var after: String?
        var index: Int?
    }

    private struct Listing: Decodable {
        struct Entry: Decodable {
            let name, kind, handle: String
            let mime, sha256: String?
            let bytes: Int?

            func item(_ id: Int) throws -> Page.Item {
                if kind == "folder", mime == nil, sha256 == nil, bytes == nil {
                    return .init(name: name, id: id, file: nil)
                }
                guard kind == "file", let mime, let format = NearbyFilePreview.Format(rawValue: mime),
                      let bytes, let sha256 else { throw CocoaError(.fileReadCorruptFile) }
                return .init(name: name, id: id, file: .init(format: format, bytes: bytes, sha256: sha256, first: id))
            }
        }

        let kind, handle, name: String
        let parent, next: String?
        let limited: Bool
        let entries: [Entry]

        func project(_ base: Int, for offer: Offer) throws -> Page {
            let handles = [handle] + [parent].compactMap { $0 } + entries.map(\.handle)
            guard kind == "page", entries.count <= 16, Set(handles).count == handles.count,
                  handles.allSatisfy({ $0.utf8.count == 32 && $0.utf8.allSatisfy {
                      (48...57).contains($0) || (97...102).contains($0)
                  }}), next == nil || next == entries.last?.handle else { throw CocoaError(.fileReadCorruptFile) }
            let items = try entries.enumerated().map { try $0.element.item(base + 16 * ($0.offset + 1)) }
            let page = Page(name: name, items: items, limited: limited, base: base, parent: parent != nil, more: next != nil)
            guard page.valid(for: offer, after: -1) else { throw CocoaError(.fileReadCorruptFile) }
            return page
        }
    }

    @MainActor final class Visit {
        let offer: Offer
        private let channel: any Channel
        private var closed = false
        private var root: String?
        private var shown: (Listing, Page)?
        private var checking: String?
        private var next: Int

        init(_ offer: Offer, channel: any Channel) {
            self.offer = offer
            self.channel = channel
            next = offer.start
        }

        func close() {
            guard !closed else { return }
            closed = true
            root = nil
            shown = nil
            checking = nil
            channel.close()
        }

        private func query<T: Decodable>(_ request: Request, limit: Int = pageLimit) async throws -> T {
            guard !closed, !Task.isCancelled else { throw CancellationError() }
            let line = try JSONEncoder().encode(request)
            guard line.count <= 512 else { throw CocoaError(.coderInvalidValue) }
            let response = try await channel.exchange(line)
            guard !closed, !Task.isCancelled, response.count <= limit else { throw CancellationError() }
            return try JSONDecoder().decode(T.self, from: response)
        }

        func open() async throws {
            let listing: Listing = try await query(.init(op: "open"))
            guard listing.parent == nil else { throw CocoaError(.fileReadNoPermission) }
            _ = try listing.project(next, for: offer)
            checking = listing.handle
            root = listing.handle
        }

        func confirm() async throws {
            struct Check: Decodable { let kind, handle: String }
            guard let checking else { throw CancellationError() }
            let reply: Check = try await query(.init(op: "check", handle: checking))
            guard reply.kind == "current", reply.handle == checking else { throw CocoaError(.fileReadNoPermission) }
        }

        func frame(_ request: Int) async throws -> Data {
            guard let root else { throw CancellationError() }
            if request == offer.start { return try await list(root) }
            guard let (listing, page) = shown else { return Data() }
            if request == page.up, let parent = listing.parent { return try await list(parent) }
            if request == page.next, let cursor = listing.next { return try await list(listing.handle, after: cursor) }
            guard let index = page.items.firstIndex(where: { ($0.id..<$0.id + 16).contains(request) }) else {
                return Data()
            }
            let entry = listing.entries[index]
            let row = page.items[index]
            guard let file = row.file else {
                guard request == row.id else { return Data() }
                return try await list(entry.handle)
            }
            let offset = request - row.id
            guard file.length(offset) > 0 else { return Data() }
            struct Block: Decodable { let kind, handle: String; let index: Int; let data: Data }
            let block: Block = try await query(.init(op: "read", handle: entry.handle, index: offset), limit: 352 * 1024)
            guard block.kind == "block", block.handle == entry.handle, block.index == offset,
                  block.data.count == file.length(offset) else { throw CocoaError(.fileReadCorruptFile) }
            checking = entry.handle
            return block.data
        }

        private func list(_ handle: String, after: String? = nil) async throws -> Data {
            let listing: Listing = try await query(.init(op: "list", handle: handle, after: after))
            guard listing.handle == handle, (handle == root) == (listing.parent == nil),
                  after == nil || listing.next != after else { throw CocoaError(.fileReadCorruptFile) }
            let page = try listing.project(next, for: offer)
            let data = try JSONEncoder().encode(page)
            guard data.count <= pageLimit else { throw CocoaError(.fileReadTooLarge) }
            shown = (listing, page)
            checking = handle
            next += stride
            return data
        }
    }
}
