// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The extension stages explicit selections. Only the containing app can choose which paired draft receives one.
public struct PromptShareInbox: Sendable {
    public static let group = "group.town.vapor.prompt-share"
    public static let maxTextBytes = 4 * 1024 * 1024
    public enum Kind: String, Codable, Sendable { case text, link, attachment }
    public struct Item: Identifiable, Codable, Sendable {
        public let id: UUID
        public let kind: Kind
        public let body: String
        public let capture: ReviewedCapture?
    }
    public enum InboxError: Error { case tooLarge, invalidItem, unavailable }
    private let root: URL
    public init(root: URL) { self.root = root }

    #if os(iOS)
    public static var device: Self? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
            .map { Self(root: $0.appendingPathComponent("PromptShares", isDirectory: true)) }
    }
    #endif

    private var pending: URL { root.appendingPathComponent("pending", isDirectory: true) }
    private func claimed(_ destination: String) throws -> URL {
        guard destination.utf8.count == 64, destination.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw InboxError.invalidItem
        }
        return root.appendingPathComponent(destination, isDirectory: true)
    }

    private func directory(_ folder: URL) throws {
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.complete
        #endif
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: attributes)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: attributes)
        #if os(iOS)
        var root = self.root
        var options = URLResourceValues()
        options.isExcludedFromBackup = true
        try root.setResourceValues(options)
        #endif
    }

    private func file(_ id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }

    private func validate(_ body: String, kind: Kind, capture: ReviewedCapture?) throws {
        if kind == .attachment {
            guard capture != nil, body.isEmpty else { throw InboxError.invalidItem }
            return
        }
        guard capture == nil else { throw InboxError.invalidItem }
        guard !body.isEmpty else { throw InboxError.invalidItem }
        guard body.utf8.count <= Self.maxTextBytes else { throw InboxError.tooLarge }
        if kind == .link {
            guard let url = URL(string: body), ["https", "http"].contains(url.scheme?.lowercased()),
                  url.host != nil else { throw InboxError.invalidItem }
        }
    }

    @discardableResult
    public func stage(_ body: String, kind: Kind, capture: ReviewedCapture? = nil) throws -> UUID {
        try validate(body, kind: kind, capture: capture)
        return try write(body, kind: kind, capture: capture, in: pending)
    }

    /// Bind Shortcut input before writing any bytes. Keep one outstanding selection
    /// so an unattended routine cannot fill the device with pending files.
    @MainActor public func stageContext(_ text: String, for destination: String) throws {
        let folder = try claimed(destination)
        guard text.utf8.count <= 4096, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let copy = ReviewedCapture(kind: .text, data: Data(text.utf8)) else { throw InboxError.invalidItem }
        guard try ids(folder).isEmpty else { throw InboxError.unavailable }
        _ = try write("", kind: .attachment, capture: copy, in: folder)
    }

    private func write(_ body: String, kind: Kind, capture: ReviewedCapture?, in folder: URL) throws -> UUID {
        try directory(folder)
        let item = Item(id: UUID(), kind: kind, body: body, capture: capture)
        let data = try JSONEncoder().encode(item)
        #if os(iOS)
        try data.write(to: file(item.id, in: folder), options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: file(item.id, in: folder), options: .atomic)
        #endif
        return item.id
    }

    private func ids(_ folder: URL) throws -> [UUID] {
        do {
            let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey],
                                                                  options: [.skipsHiddenFiles])
            let dated = try urls.compactMap { url -> (Date, UUID)? in
                guard url.pathExtension == "json", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { return nil }
                return (try url.resourceValues(forKeys: [.creationDateKey]).creationDate ?? .distantPast, id)
            }
            return dated.sorted { ($0.0, $0.1.uuidString) < ($1.0, $1.1.uuidString) }.map(\.1)
        } catch let e as NSError where e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError { return [] }
    }

    /// Finish an interrupted claim before a new selection. Other pairings' folders are never enumerated.
    public func next(for destination: String) throws -> UUID? {
        try ids(claimed(destination)).first ?? ids(pending).first
    }

    public func isClaimed(_ id: UUID, for destination: String) throws -> Bool {
        let url = try file(id, in: claimed(destination))
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG else { throw InboxError.invalidItem }
            return true
        }
        if errno == ENOENT { return false }
        throw InboxError.unavailable
    }

    public func read(_ id: UUID, for destination: String) throws -> Item {
        let url = try file(id, in: isClaimed(id, for: destination) ? claimed(destination) : pending)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw InboxError.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              let bytes = Int(exactly: info.st_size), bytes > 0, bytes <= 6 * Self.maxTextBytes + 512
        else { throw InboxError.invalidItem }
        var data = Data()
        while data.count < bytes {
            guard let block = try handle.read(upToCount: min(65536, bytes - data.count)), !block.isEmpty
            else { throw InboxError.invalidItem }
            data.append(block)
        }
        guard (try handle.read(upToCount: 1))?.isEmpty != false else { throw InboxError.invalidItem }
        let item = try JSONDecoder().decode(Item.self, from: data)
        guard item.id == id else { throw InboxError.invalidItem }
        try validate(item.body, kind: item.kind, capture: item.capture)
        return item
    }

    /// Atomic same-container move binds the selection to a pairing before the draft changes.
    public func claim(_ id: UUID, for destination: String) throws -> Item {
        let folder = try claimed(destination)
        try directory(folder)
        if try !isClaimed(id, for: destination) {
            try FileManager.default.moveItem(at: file(id, in: pending), to: file(id, in: folder))
        }
        return try read(id, for: destination)
    }

    public func finish(_ id: UUID, for destination: String) throws {
        try FileManager.default.removeItem(at: file(id, in: claimed(destination)))
    }

    public func discard(_ id: UUID, for destination: String) throws {
        let folder = try isClaimed(id, for: destination) ? claimed(destination) : pending
        try FileManager.default.removeItem(at: file(id, in: folder))
    }
}
