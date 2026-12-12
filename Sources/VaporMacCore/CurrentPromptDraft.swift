// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation

/// The editable prompt on this device. Attachments are references to files the person chose.
public struct PromptDraftBody: Codable, Equatable, Sendable {
    public var text = ""
    public var attachments: [ComposerAttachment] = []
    public var capture: ReviewedCapture?
    public var isEmpty: Bool { text.isEmpty && attachments.isEmpty && capture == nil }
    public init() {}
}

private struct DraftEntries: Codable, Sendable {
    var body = PromptDraftBody()
    var cleared: [PromptDraftBody] = []
    // The original writing displaced when the person started browsing older drafts.
    var recoveryStart: Int?
    // The first body in a backspace run, including a run interrupted by a relaunch.
    var beforeDeletion: PromptDraftBody?
    // Present between the durable append and acknowledgement of the staged item.
    var appliedShareID: UUID?
    static let byteLimit = 4 * 1024 * 1024

    /// Keep the current writing, the last cleared writing and the start of a
    /// backspace run. Older undo entries share the remaining history budget.
    func fittingStorage(limit: Int) throws -> (entries: Self, data: Data, pruned: Bool) {
        let encoder = JSONEncoder()
        let anchor = recoveryStart.flatMap { cleared.indices.contains($0) ? $0 : nil }
        var kept = Set(cleared.indices.suffix(1))
        if let anchor {
            kept.insert(anchor)
            kept.insert(0) // The writing displaced by the most recent Recover.
        }
        func snapshot() -> Self {
            let order = kept.sorted()
            return Self(body: body, cleared: order.map { cleared[$0] },
                        recoveryStart: anchor.flatMap { order.firstIndex(of: $0) }, beforeDeletion: beforeDeletion,
                        appliedShareID: appliedShareID)
        }
        let result = snapshot()
        let required = try encoder.encode(result)
        // Adding older entries may shift the stored anchor to an index with more digits.
        var used = required.count + (anchor == nil ? 0 : String(cleared.count).utf8.count)
        let requiredCount = kept.count
        guard cleared.count > requiredCount, used < limit else { return (result, required, cleared.count > requiredCount) }
        for index in cleared.indices.reversed() where !kept.contains(index) {
            let item = cleared[index]
            // A JSON string occupies at least its unescaped UTF-8 length.
            guard item.text.utf8.count <= limit - used else { continue }
            let addition = try encoder.encode(item).count + 1
            if addition <= limit - used {
                used += addition
                kept.insert(index)
            }
        }
        guard kept.count > requiredCount else { return (result, required, true) }
        let final = snapshot()
        return (final, try encoder.encode(final), kept.count != cleared.count)
    }
}

private enum DraftLocation: Sendable {
    case local(URL)
    #if canImport(CryptoKit)
    case paired(PairedDeviceCache)
    #endif

    func read() throws -> DraftEntries? {
        let data: Data?
        switch self {
        case let .local(url):
            data = try DraftArchive.read(url, legacyLimit: DraftEntries.byteLimit)
        #if canImport(CryptoKit)
        case let .paired(cache): data = try cache.readDraft(name: "active")
        #endif
        }
        return try data.map { try JSONDecoder().decode(DraftEntries.self, from: $0) }
    }

    func save(_ entries: DraftEntries, limit: Int) throws -> DraftEntries? {
        let fitting = try entries.fittingStorage(limit: limit)
        switch self {
        case let .local(url):
            try SessionMarksFile.writePrivately(DraftArchive.encode(fitting.data, legacyLimit: DraftEntries.byteLimit), to: url)
        #if canImport(CryptoKit)
        case let .paired(cache): try cache.writeDraft(fitting.data, name: "active")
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
    public private(set) var shareDestination: String?
    public var appliedShareID: UUID? { entries.appliedShareID }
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
            if writer != nil { shareDestination = cache.shareDestination }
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

    public func edit(capture: ReviewedCapture?) {
        guard body.capture != capture else { return }
        lastDictation = nil
        entries.beforeDeletion = nil
        var next = body
        next.capture = capture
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
        entries.recoveryStart = nil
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
        entries.recoveryStart = nil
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
        entries.recoveryStart = nil
        entries.beforeDeletion = nil
        entries.body = submitted
        lastDictation = nil
        persist()
    }

    /// The staged item remains available until this exact edit is saved. Repeating an
    /// interrupted transfer preserves any writing entered after the first append.
    @discardableResult
    public func appendSharedText(_ text: String, id: UUID) -> Bool {
        appendSharedItem(text, capture: nil, id: id)
    }

    func appendSharedItem(_ text: String, capture: ReviewedCapture?, id: UUID) -> Bool {
        guard writer != nil, !text.isEmpty || capture != nil else { return false }
        guard entries.appliedShareID == nil || entries.appliedShareID == id else { return false }
        if entries.appliedShareID != id {
            guard capture == nil || body.capture == nil else { return false }
            entries.recoveryStart = nil
            entries.beforeDeletion = nil
            lastDictation = nil
            if !body.isEmpty, entries.cleared.last != body { entries.cleared.append(body) }
            if let capture {
                entries.body.capture = capture
            } else {
                if !entries.body.text.isEmpty { entries.body.text += "\n\n" }
                entries.body.text += text
            }
            entries.appliedShareID = id
        }
        persist()
        return flush()
    }

    /// Call after the staging file has been removed. Its identifier has no further use.
    public func acknowledgeSharedText(id: UUID) {
        guard entries.appliedShareID == id else { return }
        entries.appliedShareID = nil
        persist()
    }

    /// Keep anything written in the meantime available when switching back.
    public func recoverClearedDraft() {
        guard let cleared = entries.cleared.popLast() else { return }
        lastDictation = nil
        let anchor = entries.recoveryStart.flatMap { entries.cleared.indices.contains($0) ? $0 : nil }
        entries.recoveryStart = anchor
        if !body.isEmpty {
            entries.cleared.insert(body, at: 0)
            entries.recoveryStart = anchor.map { $0 + 1 } ?? 0
        }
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
