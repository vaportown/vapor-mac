// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The editable prompt on this device. Attachments are references to files the person chose.
public struct PromptDraftBody: Codable, Equatable, Sendable {
    public var text = ""
    public var attachments: [ComposerAttachment] = []
    public var isEmpty: Bool { text.isEmpty && attachments.isEmpty }
    public init() {}
}

private struct DraftEntries: Codable, Sendable {
    var body = PromptDraftBody()
    var cleared: [PromptDraftBody] = []
    // The first body in a backspace run, including a run interrupted by a relaunch.
    var beforeDeletion: PromptDraftBody?
    static let byteLimit = 4 * 1024 * 1024

    /// Reserve the current writing, then retain complete checkpoints newest first.
    func fittingStorage(limit: Int) throws -> (entries: Self, data: Data, pruned: Bool) {
        let encoder = JSONEncoder()
        var result = Self(body: body)
        var used = try encoder.encode(result).count
        guard used <= limit else { throw CocoaError(.fileWriteOutOfSpace) }
        var retained: [PromptDraftBody] = []
        for item in cleared.reversed() {
            // A JSON string occupies at least its unescaped UTF-8 length.
            guard item.text.utf8.count <= limit - used else { continue }
            let addition = try encoder.encode(item).count + (retained.isEmpty ? 0 : 1)
            if addition <= limit - used {
                used += addition
                retained.append(item)
            }
        }
        result.cleared = retained.reversed()
        if let beforeDeletion, beforeDeletion != body, !retained.contains(beforeDeletion),
           beforeDeletion.text.utf8.count <= limit - used {
            result.beforeDeletion = beforeDeletion
            let data = try encoder.encode(result)
            if data.count <= limit {
                return (result, data, retained.count != cleared.count)
            }
            result.beforeDeletion = nil
        }
        return (result, try encoder.encode(result), retained.count != cleared.count || beforeDeletion != nil)
    }
}

private enum DraftLocation: Sendable {
    case local(URL)
    #if canImport(CryptoKit)
    case paired(PairedDeviceCache)
    #endif

    func read() throws -> DraftEntries? {
        switch self {
        case let .local(url):
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else {
                if errno == ENOENT { return nil }
                throw CocoaError(.fileReadNoPermission)
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            let limit = DraftEntries.byteLimit
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                  info.st_mode & 0o077 == 0, info.st_size <= off_t(limit),
                  let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return try JSONDecoder().decode(DraftEntries.self, from: data)
        #if canImport(CryptoKit)
        case let .paired(cache): return try cache.read(DraftEntries.self, name: "active")
        #endif
        }
    }

    func save(_ entries: DraftEntries, limit: Int) throws -> DraftEntries? {
        let fitting = try entries.fittingStorage(limit: limit)
        switch self {
        case let .local(url): try SessionMarksFile.writePrivately(fitting.data, to: url)
        #if canImport(CryptoKit)
        case let .paired(cache): try cache.write(fitting.entries, name: "active", excludeFromBackup: true)
        #endif
        }
        return fitting.pruned ? fitting.entries : nil
    }
}

/// Skip superseded queued writes. A lifecycle flush joins the same ordered queue.
private final class DraftWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "town.vapor.prompt-draft", qos: .userInitiated)
    private let lock = NSLock()
    private var latest: UInt64 = 0
    private var receipt: (saved: Bool, retained: DraftEntries?) = (true, nil) // Used only on queue.
    let location: DraftLocation
    let limit: Int

    init(_ location: DraftLocation, limit: Int) {
        self.location = location
        self.limit = limit
    }

    func save(_ entries: DraftEntries, completion: @escaping @Sendable (Bool, DraftEntries?) -> Void) {
        let revision = lock.withLock { latest &+= 1; return latest }
        queue.async { [self] in
            guard lock.withLock({ latest == revision }) else { return }
            do { receipt = (true, try location.save(entries, limit: limit)) }
            catch { receipt = (false, nil) }
            completion(receipt.saved, receipt.retained)
        }
    }

    func flush() -> (saved: Bool, retained: DraftEntries?) { queue.sync { receipt } }
}

/// The same connection can return while its submission or dictation still owns the editor.
@MainActor public final class ActiveDraftScopes {
    private final class Entry {
        weak var draft: CurrentPromptDraft?
        init(_ draft: CurrentPromptDraft) { self.draft = draft }
    }
    private var entries: [RelayConnectionMode: Entry] = [:]
    public init() {}
    public func draft(for mode: RelayConnectionMode, create: () -> CurrentPromptDraft) -> CurrentPromptDraft {
        if let existing = entries[mode]?.draft { return existing }
        entries = entries.filter { $0.value.draft != nil }
        let draft = create()
        entries[mode] = Entry(draft)
        return draft
    }
}

@Observable @MainActor
public final class CurrentPromptDraft {
    private var entries = DraftEntries()
    @ObservationIgnored private var writer: DraftWriter?
    public private(set) var storageUnavailable = false
    /// Changes with every edit, including another edit back to identical text.
    public private(set) var revision: UInt64 = 0
    public private(set) var lastDictation: UUID?
    public var body: PromptDraftBody { entries.body }
    // A closed composer can undo its most recent send during this app run, without retaining sent history on disk.
    private var submitted: PromptDraftBody?
    public var canRestoreSubmitted: Bool { submitted != nil }
    public var hasClearedDraft: Bool { !entries.cleared.isEmpty }
    public private(set) var hadSavedState = false

    public init(file: URL? = nil) {
        if let file { open(.local(file)) }
    }

    init(file: URL, writeLimit: Int) {
        open(.local(file), limit: min(DraftEntries.byteLimit, writeLimit))
    }

    #if canImport(CryptoKit)
    public init(paired mode: RelayConnectionMode, root: URL? = nil) {
        let base = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        if let base, let cache = PairedDeviceCache(mode: mode,
                  directory: base.appendingPathComponent("Vapor/PromptDrafts", isDirectory: true),
                  domain: "town.vapor.prompt-draft.v1") {
            open(.paired(cache))
        }
    }
    #endif

    private func open(_ location: DraftLocation, limit: Int = DraftEntries.byteLimit) {
        do {
            if let saved = try location.read() { entries = saved; hadSavedState = true }
            writer = DraftWriter(location, limit: limit)
        } catch {
            // Keep unreadable bytes in place. The composer can still hold edits in memory.
            storageUnavailable = true
        }
    }

    public func edit(text: String, dictation: UUID? = nil) {
        guard text != body.text else { return }
        lastDictation = dictation
        if !text.isEmpty && text.utf8.count < body.text.utf8.count {
            if entries.beforeDeletion == nil { entries.beforeDeletion = body }
        } else if !text.isEmpty { entries.beforeDeletion = nil }
        var next = body
        next.text = text
        edit(next)
    }

    public func edit(attachments: [ComposerAttachment]) {
        lastDictation = nil
        var next = body
        next.attachments = attachments
        edit(next)
    }

    /// Capture the source of a select-all replacement or an explicit composer transform.
    public func checkpointBeforeReplacement() {
        guard !body.isEmpty, entries.cleared.last != body else { return }
        entries.cleared.append(body)
        persist()
    }

    private func edit(_ next: PromptDraftBody) {
        guard body != next else { return }
        if (next.isEmpty || (next.text.isEmpty && !body.text.isEmpty)), !body.isEmpty {
            if entries.cleared.last != body { entries.cleared.append(body) }
            if let first = entries.beforeDeletion, first != body, entries.cleared.last != first {
                entries.cleared.append(first)
            }
            entries.beforeDeletion = nil
        }
        entries.body = next
        persist()
    }

    /// Sending an observed revision never consumes the draft created while the request was in flight.
    @discardableResult
    public func consume(revision sent: UInt64) -> Bool {
        guard revision == sent, !body.isEmpty else { return false }
        submitted = body
        entries.beforeDeletion = nil
        lastDictation = nil
        entries.body = PromptDraftBody()
        persist()
        return true
    }

    public func restoreSubmittedDraft() {
        guard let submitted else { return }
        if !body.isEmpty, entries.cleared.last != body { entries.cleared.append(body) }
        self.submitted = nil
        entries.beforeDeletion = nil
        entries.body = submitted
        lastDictation = nil
        persist()
    }

    /// Keep anything written in the meantime available when switching back.
    public func recoverClearedDraft() {
        guard let cleared = entries.cleared.popLast() else { return }
        lastDictation = nil
        if !body.isEmpty { entries.cleared.insert(body, at: 0) }
        entries.beforeDeletion = nil
        entries.body = cleared
        persist()
    }

    private func persist() {
        revision &+= 1
        let edited = revision
        writer?.save(entries) { [weak self] saved, retained in
            Task { @MainActor in
                guard let self, self.revision == edited else { return }
                if let retained { self.entries = retained }
                self.storageUnavailable = !saved
            }
        }
    }

    @discardableResult
    public func flush() -> Bool {
        guard let writer else { return !storageUnavailable }
        let receipt = writer.flush()
        if let retained = receipt.retained { entries = retained }
        storageUnavailable = !receipt.saved
        return receipt.saved
    }
}
