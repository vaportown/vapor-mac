// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import Observation

/// The editable prompt on this device. Attachments are references to files the person chose.
public struct PromptDraftBody: Codable, Equatable, Sendable {
    public var text = ""
    // Optional for drafts saved before the first recording.
    var segments: [TranscriptSegment]?
    public var attachments: [ComposerAttachment] = []
    public var capture: ReviewedCapture?

    /// An absent destination predates the picker. A chosen Auto destination has a nil host.
    public struct Destination: Codable, Equatable, Sendable {
        public let host: String?
        public let project: String?

        public static func == (lhs: Self, rhs: Self) -> Bool {
            SessionIdentity.same(lhs.host, rhs.host) && SessionIdentity.same(lhs.project, rhs.project)
        }
    }
    public fileprivate(set) var destination: Destination?
    public var isEmpty: Bool { text.isEmpty && attachments.isEmpty && capture == nil }
    public init() {}

    /// Swift String equality folds equivalent spellings. Recovery must keep the bytes
    /// the editor received, including the offsets of recorded words and file paths.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        guard SessionIdentity.same(lhs.text, rhs.text), lhs.capture == rhs.capture, lhs.destination == rhs.destination,
              lhs.segments == rhs.segments, lhs.attachments == rhs.attachments else { return false }
        for (a, b) in zip(lhs.segments ?? [], rhs.segments ?? []) {
            if let old = a.original, let new = b.original, !SessionIdentity.same(old, new) { return false }
        }
        return zip(lhs.attachments, rhs.attachments).allSatisfy { a, b in
            a.path.utf8.elementsEqual(b.path.utf8) && a.displayName.utf8.elementsEqual(b.displayName.utf8)
                && a.id.utf8.elementsEqual(b.id.utf8)
        }
    }
}

private struct DraftWriting: Codable, Sendable {
    var body = PromptDraftBody()
    var meetingTime: MeetingNote.Timing?
    var meetingInterrupted: Bool?
    // The original writing displaced when the person started browsing older drafts.
    var recoveryStart: Int?
    // The first body in a backspace run, including a run interrupted by a relaunch.
    var beforeDeletion: PromptDraftBody?
    // Present between the durable append and acknowledgement of the staged item.
    var appliedShareID: UUID?
    // Only the active body can have an unanswered launch. Undo history never carries it.
    var launchUnconfirmed: Bool?
}

/// Both parts share the original top-level JSON object on disk.
private struct DraftEntries: Codable, Sendable {
    var writing = DraftWriting()
    var cleared: [PromptDraftBody] = []

    private enum CodingKeys: String, CodingKey { case cleared }

    init() {}

    init(from decoder: Decoder) throws {
        writing = try DraftWriting(from: decoder)
        cleared = try decoder.container(keyedBy: CodingKeys.self).decode([PromptDraftBody].self, forKey: .cleared)
    }

    func encode(to encoder: Encoder) throws {
        try writing.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(cleared, forKey: .cleared)
    }

    static let byteLimit = 4 * 1024 * 1024

    /// Keep the current writing, the last cleared writing and the start of a
    /// backspace run. Older undo entries share the remaining history budget.
    func fittingStorage(limit: Int, history: inout DraftHistoryEncoding?) throws -> (entries: Self, data: Data, pruned: Bool) {
        if let data = try history?.saving(self, limit: limit) { return (self, data, false) }
        history = nil
        let encoder = JSONEncoder()
        // One cleared draft is always retained. Avoid making a separate
        // buffer for it when its text alone exceeds the history budget.
        if cleared.count == 1, writing.recoveryStart == nil, cleared[0].text.utf8.count <= limit {
            let sole = try DraftHistoryEncoding(self)
            if let data = try sole.saving(self, limit: .max) {
                if data.count <= limit { history = sole }
                return (self, data, false)
            }
        }
        let anchor = writing.recoveryStart.flatMap { cleared.indices.contains($0) ? $0 : nil }
        var kept = Set(cleared.indices.suffix(1))
        if let anchor {
            kept.insert(anchor)
            kept.insert(0) // The writing displaced by the most recent Recover.
        }
        func snapshot() -> Self {
            let order = kept.sorted()
            var result = self
            result.cleared = order.map { cleared[$0] }
            result.writing.recoveryStart = anchor.flatMap { order.firstIndex(of: $0) }
            return result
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
        // A valid recovery anchor uses the original fitting rules above and
        // the regular encoder below. Its position can change during pruning.
        if kept.count == cleared.count, writing.recoveryStart == nil {
            let complete = try DraftHistoryEncoding(self)
            if let data = try complete.saving(self, limit: limit) {
                history = complete
                return (self, data, false)
            }
        }
        let final = snapshot()
        return (final, try encoder.encode(final), kept.count != cleared.count)
    }
}

/// Used only on the writer queue. Retaining the immutable array makes the
/// storage identity check exact. A change to a body or a recording copies it.
private struct DraftHistoryEncoding {
    private let source: [PromptDraftBody]
    private let data: Data

    init(_ entries: DraftEntries) throws {
        source = entries.cleared
        data = try JSONEncoder().encode(source)
    }

    func saving(_ entries: DraftEntries, limit: Int) throws -> Data? {
        guard entries.writing.recoveryStart == nil, source.count == entries.cleared.count,
              source.withUnsafeBufferPointer({ a in
                  entries.cleared.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress }
              }) else { return nil }

        // Compose two complete JSONEncoder values. Never scan draft text for
        // a key or delimiter, and leave all quoting and escaping to the encoder.
        let field = #","cleared":"#.utf8
        var document = try JSONEncoder().encode(entries.writing)
        guard document.last == UInt8(ascii: "}"), document.count + field.count + data.count <= limit else { return nil }
        document.reserveCapacity(document.count + field.count + data.count)
        document.removeLast()
        document.append(contentsOf: field)
        document.append(data)
        document.append(UInt8(ascii: "}"))
        return document
    }
}

private enum DraftLocation: Sendable {
    case local(URL)
    #if canImport(CryptoKit)
    case paired(PairedDeviceCache, name: String = "active")
    #endif

    func read() throws -> DraftEntries? {
        let data: Data?
        switch self {
        case let .local(url):
            data = try DraftArchive.read(url, legacyLimit: DraftEntries.byteLimit)
        #if canImport(CryptoKit)
        case let .paired(cache, name): data = try cache.readDraft(name: name)
        #endif
        }
        return try data.map { try JSONDecoder().decode(DraftEntries.self, from: $0) }
    }

    func save(_ entries: DraftEntries, limit: Int, history: inout DraftHistoryEncoding?) throws -> DraftEntries? {
        let fitting = try entries.fittingStorage(limit: limit, history: &history)
        switch self {
        case let .local(url):
            try SessionMarksFile.writePrivately(DraftArchive.encode(fitting.data, legacyLimit: DraftEntries.byteLimit), to: url)
        #if canImport(CryptoKit)
        case let .paired(cache, name): try cache.writeDraft(fitting.data, name: name)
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
    private var history: DraftHistoryEncoding? // Used only on queue.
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
            do { receipt = (true, try location.save(entries, limit: limit, history: &history)) }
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
    @ObservationIgnored private var writeSequence: UInt64 = 0
    @ObservationIgnored private var replacementRevision: UInt64?
    public private(set) var storageUnavailable = false
    public var canRetrySave: Bool { writer != nil }
    public private(set) var shareDestination: String?
    public var appliedShareID: UUID? { entries.writing.appliedShareID }
    public var launchUnconfirmed: Bool { entries.writing.launchUnconfirmed == true }
    /// Changes with every edit, including another edit back to identical text.
    public private(set) var revision: UInt64 = 0
    /// While Send waits for recognition, only delivery of the spoken words may change the draft.
    @ObservationIgnored public private(set) var lastNonSpeechRevision: UInt64 = 0
    public private(set) var lastDictation: UUID?
    public private(set) var transcriptChange: TranscriptChange?
    public private(set) var unchangedTranscript: UUID?
    public var transcripts: [TranscriptSegment] { body.segments ?? [] }
    /// Only label an observed capture. A loaded draft or a split take can lack timing.
    private var recordingTimes: [UUID: MeetingNote.Timing] = [:]
    package func timing(for take: UUID) -> MeetingNote.Timing? { recordingTimes[take] ?? entries.writing.meetingTime }

    /// A meeting uses its own file and never acquires the current prompt’s editor or send intent.
    @ObservationIgnored public private(set) lazy var meeting: MeetingRecording = {
        let copy = CurrentPromptDraft()
        switch writer?.location {
        case .local(let file):
            copy.open(.local(file.appendingPathExtension("meeting")))
        #if canImport(CryptoKit)
        case .paired(let cache, _):
            copy.open(.paired(cache, name: "meeting"))
        #endif
        case nil:
            copy.storageUnavailable = storageUnavailable
        }
        return MeetingRecording(draft: copy)
    }()

    fileprivate var meetingTime: MeetingNote.Timing? { entries.writing.meetingTime }
    fileprivate var meetingInterrupted: Bool { entries.writing.meetingInterrupted == true }

    fileprivate func appendMeeting(_ words: String, id: UUID, time: MeetingNote.Timing?) {
        // Save the timestamp and confirmed words together. A clean stop will
        // clear this marker unless an earlier part of the meeting was lost.
        entries.writing.meetingTime = time
        entries.writing.meetingInterrupted = true
        appendSpeech(words, id: id)
    }

    fileprivate func beginMeetingTake() {
        entries.writing.meetingInterrupted = true
        save()
    }

    fileprivate func finishMeeting(_ time: MeetingNote.Timing?, interrupted: Bool) {
        entries.writing.meetingTime = time
        entries.writing.meetingInterrupted = interrupted ? true : nil
        save()
    }

    fileprivate func forgetMeeting() {
        beginNewDocument()
        entries = DraftEntries()
        lastDictation = nil
        submitted = nil
        persist()
        flush()
    }
    public func recordTiming(_ timing: MeetingNote.Timing?, for take: UUID) {
        let active = Set(transcripts.map(\.id))
        recordingTimes = recordingTimes.filter { active.contains($0.key) }
        recordingTimes[take] = timing
    }
    @ObservationIgnored private var documentID = UUID()
    /// Splitting an older take assigns new identifiers to the words on either
    /// side. Keep their delivery revision so a lagging editor can distinguish
    /// them from the words that arrived between them. Loaded words predate any
    /// editor on this draft and start at revision zero.
    @ObservationIgnored private var deliveredAt: [UUID: UInt64] = [:]
    private struct Rewrite {
        let token: UUID
        let source: String
        let action: TranscriptAction
        let task: Task<Void, Never>
        var result: String?
    }
    private var rewrites: [UUID: Rewrite] = [:]
    private var composing: Set<UUID> = []
    public var hasMarkedText: Bool { !composing.isEmpty }
    private var deferredWords: [(UUID, String)] = []
    @ObservationIgnored private var deferredSaves: [(cursor: UUID?, acknowledge: @MainActor () -> Void)] = []
    /// Keep the delivery receipts across a failed write, including the one after marked text.
    private var failedSpeechSaves: [(take: UUID?, acknowledge: @MainActor () -> Void)] = []
    public var hasFailedSpeechSave: Bool { !failedSpeechSaves.isEmpty }
    private var speechCursors: [UUID: SpeechAnchor] = [:]
    /// A sheet may close and reopen while the previous recording finishes.
    public var hasUndeliveredSpeech: Bool { !speechCursors.isEmpty || !deferredWords.isEmpty }
    /// Dispatch must not send a meeting transcript while the person awaits its summary.
    public var hasUnfinishedSpeech: Bool { hasUndeliveredSpeech || !rewrites.isEmpty }
    public var body: PromptDraftBody { entries.writing.body }
    // A closed composer can undo its most recent send during this app run, without retaining sent history on disk.
    private var submitted: PromptDraftBody?
    public var canRestoreSubmitted: Bool { submitted != nil }
    public var hasClearedDraft: Bool { !entries.cleared.isEmpty }

    /// Local recovery is separate from the host's sent-prompt index.
    public enum Previous: CaseIterable, Sendable { case unsent, submitted }

    public struct Preview: Sendable {
        fileprivate let document: UUID
        fileprivate let revision: UInt64
        fileprivate let kind: Previous
        public let body: PromptDraftBody
    }

    public func previous(_ kind: Previous) -> Preview? {
        // A refused send can return this exact draft. Keep the copy for the next edit.
        if kind == .submitted, submitted == body { return nil }
        let candidate = kind == .unsent ? entries.cleared.last : submitted
        return candidate.map { Preview(document: documentID, revision: revision, kind: kind, body: $0) }
    }

    /// A stale click must not replace newer writing, even with the same visible text.
    @discardableResult
    public func use(_ preview: Preview) -> Bool {
        guard !hasMarkedText, !hasUnfinishedSpeech,
              documentID == preview.document, revision == preview.revision else { return false }
        switch preview.kind {
        case .unsent: recoverClearedDraft()
        case .submitted: restoreSubmittedDraft()
        }
        return true
    }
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
            if var saved = try location.read() {
                saved.writing.body.checkRecordingRanges()
                saved.writing.beforeDeletion?.checkRecordingRanges()
                for i in saved.cleared.indices { saved.cleared[i].checkRecordingRanges() }
                entries = saved
                hadSavedState = true
            }
            writer = DraftWriter(location, limit: limit)
        } catch {
            // Keep unreadable bytes in place. The composer can still hold edits in memory.
            storageUnavailable = true
        }
    }

    public func edit(text: String, dictation: UUID? = nil, replacing: NSRange? = nil) {
        // Dictating over a selection creates a new take even if both speakers
        // said the same words. A delayed edit must stay with the old take.
        if SessionIdentity.same(text, body.text) {
            guard dictation != nil, let replacing, replacing.length > 0,
                  text.recordingRange(replacing) != nil else { return }
        }
        transcriptChange = nil
        unchangedTranscript = nil
        lastDictation = dictation
        if !text.isEmpty {
            if isDeletion(to: text, replacing: replacing) {
                if entries.writing.beforeDeletion == nil { entries.writing.beforeDeletion = body }
            } else {
                entries.writing.beforeDeletion = nil
            }
        }
        var next = body
        next.text = text
        if !transcripts.isEmpty || dictation != nil || !speechCursors.isEmpty {
            let edit = PromptTextEdit(from: body.text, to: text, replacing: replacing)
            moveSpeechCursor(with: edit)
            var segments = transcripts.compactMap { record -> TranscriptSegment? in
                var moved = record
                if edit.old.location < NSMaxRange(record.range), NSMaxRange(edit.old) > record.range.location {
                    cancelTransform(record.id)
                }
                guard moved.follow(edit), text.recordingRange(moved.range) != nil else { return nil }
                return moved
            }
            if let dictation {
                cancelTransform(dictation)
                let previous = segments
                next.insertRecording(dictation, edit: edit, into: &segments)
                noteDelivery(dictation, in: edit.new, previous: previous, current: segments)
            }
            next.segments = segments.isEmpty ? nil : segments
        }
        edit(next, dictating: dictation != nil)
    }

    private func noteDelivery(_ take: UUID, in added: NSRange, previous: [TranscriptSegment],
                              current: [TranscriptSegment]) {
        // Both lists use coordinates in the new document. The incoming take
        // occupies the insertion. Any fragments outside it inherit their source.
        var next: [UUID: UInt64] = [:], index = 0
        for record in current {
            if record.id == take, record.range.location >= added.location, NSMaxRange(record.range) <= NSMaxRange(added) {
                next[record.id] = revision &+ 1
                continue
            }
            while index < previous.count, NSMaxRange(previous[index].range) <= record.range.location { index += 1 }
            if index < previous.count, previous[index].range.location <= record.range.location {
                next[record.id] = deliveredAt[previous[index].id] ?? 0
            }
        }
        deliveredAt = next
    }

    /// A notification can change the Sessions filter while the person is away.
    /// Use it to start a blank prompt. Saved writing keeps its own destination.
    // spec[impl compose.draft.recover] spec[impl compose.send.observed-revision]
    public func prepareDestination(host: String?) {
        guard body.isEmpty, !hasMarkedText, !hasUnfinishedSpeech else { return }
        setDestination(host: host, project: nil)
    }

    public func setDestination(host: String?, project: String?) {
        let target = PromptDraftBody.Destination(host: host, project: project)
        guard body.destination != target else { return }
        entries.writing.body.destination = target
        if !body.isEmpty { persist() }
    }

    public func edit(capture: ReviewedCapture?) {
        guard body.capture != capture else { return }
        lastDictation = nil
        entries.writing.beforeDeletion = nil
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

    // spec[impl compose.draft.recover]
    // A shorter paste can leave the same prefix as Backspace. Only deletion
    // removes the entire selected range without inserting any UTF-16 units.
    private func isDeletion(to text: String, replacing range: NSRange?) -> Bool {
        guard text.utf8.count < body.text.utf8.count else { return false }
        if let range {
            return body.text.utf16.count - text.utf16.count == range.length
        }
        // A composer action such as trimming whitespace has no editor range.
        guard replacementRevision != revision else { return false }
        return PromptTextEdit(from: body.text, to: text).new.length == 0
    }

    /// Capture the source of a select-all replacement or an explicit composer transform.
    public func checkpointBeforeReplacement() {
        guard !body.isEmpty else { return }
        if entries.cleared.last != body {
            entries.cleared.append(body)
            persist(preservingSpeechSend: true, preservingLaunch: true)
        }
        replacementRevision = revision
    }

    private func edit(_ next: PromptDraftBody, dictating: Bool = false) {
        guard body != next else { return }
        entries.writing.recoveryStart = nil
        if (next.isEmpty || (next.text.isEmpty && !body.text.isEmpty)), !body.isEmpty {
            if entries.cleared.last != body { entries.cleared.append(body) }
            if let first = entries.writing.beforeDeletion, first != body, entries.cleared.last != first {
                entries.cleared.append(first)
            }
            entries.writing.beforeDeletion = nil
        }
        entries.writing.body = next
        persist(preservingSpeechSend: dictating)
    }

    /// Save the warning with the paired draft before the POST can leave the phone.
    /// A successful send removes both in the same write when it consumes this revision.
    // spec[impl compose.draft.recover] spec[impl compose.send.observed-revision]
    public func prepareLaunch(revision expected: UInt64, confirmedRepeat: Bool) -> Bool {
        guard revision == expected, !body.isEmpty, body.destination != nil,
              !hasMarkedText, !hasUnfinishedSpeech, writer != nil else { return false }
        guard launchUnconfirmed == confirmedRepeat else { return false }
        if confirmedRepeat { return true }
        entries.writing.launchUnconfirmed = true
        save()
        guard flush() else {
            entries.writing.launchUnconfirmed = nil
            return false
        }
        return true
    }

    /// Only an unambiguous refusal of the first attempt can remove its warning.
    public func rejectLaunch(revision sent: UInt64) {
        guard revision == sent, launchUnconfirmed else { return }
        entries.writing.launchUnconfirmed = nil
        save()
        flush()
    }

    /// Sending an observed revision never consumes the draft created while the request was in flight.
    @discardableResult
    public func consume(revision sent: UInt64) -> Bool {
        guard revision == sent, !body.isEmpty, !hasUnfinishedSpeech else { return false }
        beginNewDocument()
        submitted = body
        entries.writing.recoveryStart = nil
        entries.writing.beforeDeletion = nil
        lastDictation = nil
        entries.writing.body = PromptDraftBody()
        persist()
        return true
    }

    public func restoreSubmittedDraft() {
        guard !hasMarkedText, !hasUnfinishedSpeech, let submitted else { return }
        self.submitted = nil
        replaceDocument(submitted)
    }

    /// A prompt opened from another view starts a document. Pending drops
    /// and native undo belong to the document the person was editing.
    public func replaceDocument(text: String, attachments: [ComposerAttachment] = []) -> Bool {
        guard !hasMarkedText, !hasUnfinishedSpeech, !text.isEmpty || !attachments.isEmpty else { return false }
        var next = PromptDraftBody()
        next.text = text
        next.attachments = attachments
        replaceDocument(next)
        return true
    }

    private func replaceDocument(_ next: PromptDraftBody) {
        beginNewDocument()
        if !body.isEmpty, body != next, entries.cleared.last != body { entries.cleared.append(body) }
        entries.writing.recoveryStart = nil
        entries.writing.beforeDeletion = nil
        entries.writing.body = next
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
        guard entries.writing.appliedShareID == nil || entries.writing.appliedShareID == id else { return false }
        let replay = entries.writing.appliedShareID == id
        if !replay {
            guard capture == nil || body.capture == nil else { return false }
            entries.writing.recoveryStart = nil
            entries.writing.beforeDeletion = nil
            lastDictation = nil
            if !body.isEmpty, entries.cleared.last != body { entries.cleared.append(body) }
            if let capture {
                entries.writing.body.capture = capture
            } else {
                if !entries.writing.body.text.isEmpty { entries.writing.body.text += "\n\n" }
                entries.writing.body.text += text
            }
            entries.writing.appliedShareID = id
        }
        persist(preservingLaunch: replay)
        return flush()
    }

    /// Call after the staging file has been removed. Its identifier has no further use.
    public func acknowledgeSharedText(id: UUID) {
        guard entries.writing.appliedShareID == id else { return }
        entries.writing.appliedShareID = nil
        persist(preservingLaunch: true)
    }

    /// Keep anything written in the meantime available when switching back.
    public func recoverClearedDraft() {
        guard !hasMarkedText, !hasUnfinishedSpeech, let cleared = entries.cleared.popLast() else { return }
        beginNewDocument()
        lastDictation = nil
        let anchor = entries.writing.recoveryStart.flatMap { entries.cleared.indices.contains($0) ? $0 : nil }
        entries.writing.recoveryStart = anchor
        if !body.isEmpty {
            entries.cleared.insert(body, at: 0)
            entries.writing.recoveryStart = anchor.map { $0 + 1 } ?? 0
        }
        entries.writing.beforeDeletion = nil
        entries.writing.body = cleared
        persist()
    }

    /// Saving can prune recovery history. A blank prompt can change its target
    /// without a new disk write, so a receipt must never replace the editor body.
    private func adoptHistory(_ retained: DraftEntries?) {
        guard let retained else { return }
        entries.cleared = retained.cleared
        entries.writing.recoveryStart = retained.writing.recoveryStart
    }

    private func persist(preservingSpeechSend: Bool = false, preservingLaunch: Bool = false) {
        if !preservingLaunch { entries.writing.launchUnconfirmed = nil }
        revision &+= 1
        if !preservingSpeechSend { lastNonSpeechRevision = revision }
        save()
    }

    // Saving launch state must not change the editor revision the person reviewed.
    private func save() {
        writeSequence &+= 1
        let sequence = writeSequence
        writer?.save(entries) { [weak self] saved, retained in
            Task { @MainActor in
                guard let self, self.writeSequence == sequence else { return }
                self.adoptHistory(retained)
                self.storageUnavailable = !saved
                if saved { self.acknowledgeRetriedSpeech() }
            }
        }
    }

    @discardableResult
    public func flush() -> Bool {
        guard let writer else { return !storageUnavailable }
        if storageUnavailable && hasFailedSpeechSave { save() }
        let receipt = writer.flush()
        adoptHistory(receipt.retained)
        storageUnavailable = !receipt.saved
        if receipt.saved { acknowledgeRetriedSpeech() }
        return receipt.saved
    }

    private func acknowledgeRetriedSpeech() {
        guard hasFailedSpeechSave else { return }
        let receipts = failedSpeechSaves
        failedSpeechSaves.removeAll()
        for receipt in receipts {
            // A different prompt saved after a clear cannot release this recording.
            if let take = receipt.take, !transcripts.contains(where: { $0.id == take }) { continue }
            receipt.acknowledge()
        }
    }
}

extension CurrentPromptDraft {
    /// Flush speech and completed edits only after the native input method commits its text.
    public func compositionChanged(_ editor: UUID, active: Bool) {
        guard composing.contains(editor) != active else { return }
        if active { composing.insert(editor); return }
        composing.remove(editor)
        guard composing.isEmpty else { return }
        let words = deferredWords
        deferredWords.removeAll()
        for (id, text) in words { appendSpeech(text, id: id) }
        let waiting = deferredSaves
        deferredSaves.removeAll()
        for id in waiting.compactMap(\.cursor) { speechCursors[id] = nil }
        if !waiting.isEmpty {
            let saved = flush()
            for pending in waiting {
                if saved { pending.acknowledge() }
                else if writer != nil { failedSpeechSaves.append((pending.cursor, pending.acknowledge)) }
            }
        }
        for id in Array(rewrites.keys) { applyResult(id) }
    }

    /// Pin the insertion just after the selection. Speech never deletes selected writing.
    public func beginSpeech(_ id: UUID, at selection: NSRange?) {
        var point = body.text.utf16.count
        if let selection, body.text.recordingRange(selection) != nil { point = NSMaxRange(selection) }
        speechCursors[id] = SpeechAnchor(selection: SpeechTextRange(location: point))
    }

    /// Only release the recovery recording once the words have reached durable storage.
    /// Marked text delays both the last insertion and this acknowledgment.
    @discardableResult
    public func endSpeech(_ id: UUID? = nil, afterDeferredSave: @escaping @MainActor () -> Void = {}) -> Bool {
        // AppKit tracks its own insertion point. UIKit supplies the draft's cursor.
        if let id, speechCursors[id] == nil { return false }
        if !deferredWords.isEmpty {
            deferredSaves.append((id, afterDeferredSave))
            return false
        }
        if let id { speechCursors[id] = nil }
        let saved = flush()
        if !saved, writer != nil { failedSpeechSaves.append((id, afterDeferredSave)) }
        return saved
    }

    private func moveSpeechCursor(with change: PromptTextEdit) {
        for id in speechCursors.keys {
            speechCursors[id]?.follow(edit: SpeechTextRange(location: change.old.location, length: change.old.length),
                                      replacementLength: change.new.length)
        }
    }

    public func appendSpeech(_ words: String, id: UUID) {
        guard !words.isEmpty else { return }
        guard composing.isEmpty else {
            deferredWords.append((id, words))
            return
        }
        let end = body.text.utf16.count
        if let cursor = speechCursors[id], cursor.range.location < end,
           case let .replace(change, _) = SpeechInsertion.plan(
                text: body.text, anchor: cursor, transcript: words,
                selection: cursor.range, markedRange: nil, movesCaret: true) {
            edit(text: change.apply(to: body.text), dictation: id, replacing: NSRange(location: change.range.location, length: 0))
        } else {
            edit(text: SpeechInsertion.appended(words, to: body.text), dictation: id,
                 replacing: NSRange(location: end, length: 0))
        }
        if speechCursors[id] != nil, let record = transcripts.first(where: { $0.id == id }) {
            speechCursors[id] = SpeechAnchor(selection: SpeechTextRange(location: NSMaxRange(record.range)))
        }
    }

    public func isTransforming(_ id: UUID) -> Bool { rewrites[id] != nil }

    public func cancelTransform(_ id: UUID) {
        rewrites.removeValue(forKey: id)?.task.cancel()
    }

    private func beginNewDocument() {
        documentID = UUID()
        deliveredAt.removeAll()
        for rewrite in rewrites.values { rewrite.task.cancel() }
        rewrites.removeAll()
        transcriptChange = nil
        unchangedTranscript = nil
    }

    /// Jobs own one recording. Another recording, a paste, or a new caret position can all
    /// arrive before completion. No model gets the surrounding prompt or its attachments.
    @discardableResult
    public func transform(_ id: UUID, with action: TranscriptAction,
                          using operation: @escaping @Sendable (String, TranscriptAction) async -> String) -> Task<Void, Never>? {
        guard rewrites[id] == nil, let source = transcripts.first(where: { $0.id == id })?.text(in: body.text) else { return nil }
        let token = UUID()
        unchangedTranscript = nil
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await operation(source, action)
            guard !Task.isCancelled, let self, self.rewrites[id]?.token == token else { return }
            self.rewrites[id]?.result = result.trimmingCharacters(in: .whitespacesAndNewlines)
            self.applyResult(id)
        }
        rewrites[id] = Rewrite(token: token, source: source, action: action, task: task)
        return task
    }

    public func restoreTranscript(_ id: UUID) {
        guard composing.isEmpty, let segment = transcripts.first(where: { $0.id == id }),
              let original = segment.original else { return }
        cancelTransform(id)
        replace(segment, with: original, action: nil)
    }

    private func applyResult(_ id: UUID) {
        guard composing.isEmpty, let job = rewrites[id], let words = job.result else { return }
        rewrites[id] = nil
        guard let segment = transcripts.first(where: { $0.id == id }),
              SessionIdentity.same(segment.text(in: body.text), job.source) else { return }
        guard !words.isEmpty, words != job.source else { unchangedTranscript = id; return }
        replace(segment, with: words, action: job.action)
    }

    private func replace(_ segment: TranscriptSegment, with words: String, action: TranscriptAction?) {
        guard let range = body.text.recordingRange(segment.range) else { return }
        var next = body
        next.text.replaceSubrange(range, with: words)
        let change = PromptTextEdit(from: body.text, to: next.text, replacing: segment.range)
        moveSpeechCursor(with: change)
        next.segments = transcripts.compactMap { record in
            var moved = record
            if record.id == segment.id {
                moved.range = change.new
                moved.original = action == nil ? nil : record.original ?? String(body.text[range])
                moved.action = action
            } else if !moved.follow(change) { return nil }
            return next.text.recordingRange(moved.range) == nil ? nil : moved
        }
        entries.writing.beforeDeletion = nil
        lastDictation = nil
        unchangedTranscript = nil
        transcriptChange = action == nil ? nil : TranscriptChange(range: change.new)
        edit(next)
    }
}

extension CurrentPromptDraft {
    /// Native undo owns the writing and its recording boundaries. An attachment added
    /// since the edit belongs to the current draft and stays in place.
    public struct EditorState: Equatable, Sendable {
        /// The draft object survives submission and recovery. A native edit and
        /// its undo offsets belong to one document within that object's lifetime.
        public let documentID: UUID
        public let text: String
        fileprivate let recordings: [TranscriptSegment]
        fileprivate let revision: UInt64
        fileprivate let deliveredAt: [UUID: UInt64]

        private func edited(_ text: String, recordings: [TranscriptSegment]) -> Self {
            Self(documentID: documentID, text: text, recordings: recordings, revision: revision, deliveredAt: deliveredAt)
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.documentID == rhs.documentID, SessionIdentity.same(lhs.text, rhs.text),
                  lhs.recordings == rhs.recordings else { return false }
            // Swift string equality also accepts different Unicode spellings.
            return zip(lhs.recordings, rhs.recordings).allSatisfy { a, b in
                guard let original = a.original else { return true }
                return SessionIdentity.same(b.original, original)
            }
        }

        /// Repeated words can make a rewrite look like a deletion in the next sentence.
        /// The recording identifies the replacement. PromptTextEdit verifies both edges.
        public func rewrittenRange(to next: Self) -> NSRange? {
            guard documentID == next.documentID else { return nil }
            for (before, after) in zip(recordings, next.recordings)
            where before.id == after.id && before.range.location == after.range.location
                && (before.action != nil || after.action != nil)
                && before.range.length - after.range.length == text.utf16.count - next.text.utf16.count {
                guard let prior = before.text(in: text), let result = after.text(in: next.text),
                      !SessionIdentity.same(prior, result) else { continue }
                return before.range
            }
            return nil
        }

        /// A native edit can arrive after speech has reached the draft but before
        /// the editor has rendered it. Match recordings by identity so a rewrite
        /// and a new take in the same update stay separate.
        public func rebasing(_ edited: String, replacing hint: NSRange?, onto current: Self)
            -> (visible: Self, ranges: [NSRange], words: String, caret: NSRange)? {
            let typed = PromptTextEdit.characterEdit(from: text, to: edited, replacing: hint)
            let visible = self.edited(edited, recordings: Self.moved(recordings, by: typed))
            guard let insertion = edited.recordingRange(typed.new) else { return nil }
            // A submitted prompt has no shared context with its successor. Carry
            // over only the new typing, never the surrounding, already sent words.
            let fallback = (visible, [NSRange(location: current.text.utf16.count, length: 0)], String(edited[insertion]),
                            NSRange(location: current.text.utf16.count + typed.new.length, length: 0))
            guard documentID == current.documentID, !current.text.isEmpty else { return fallback }
            func indexed(_ state: Self) -> [UUID: TranscriptSegment]? {
                var matches: [UUID: TranscriptSegment] = [:], end = 0
                for record in state.recordings {
                    guard matches[record.id] == nil, record.range.location >= end,
                          record.text(in: state.text) != nil else { return nil }
                    matches[record.id] = record
                    end = NSMaxRange(record.range)
                }
                return matches
            }
            guard let prior = indexed(self), let latest = indexed(current) else { return fallback }
            func arrived(_ record: TranscriptSegment) -> Bool {
                guard let delivery = current.deliveredAt[record.id] else { return prior[record.id] == nil }
                return delivery > revision && deliveredAt[record.id] != delivery
            }
            let arrivals = current.recordings.filter(arrived)
            var start = typed.old.location, end = NSMaxRange(typed.old)
            var shift = 0, growth = 0, protected: [NSRange] = []
            var valid = true
            let old = Array(text.utf16), new = Array(current.text.utf16)
            var nextArrival = 0
            func includeInsertion(at point: Int, range: Range<Int>) {
                guard !range.isEmpty else { return }
                if point <= start {
                    // At the caret the confirmed words precede the new typing.
                    shift += range.count
                } else if point < end {
                    // Only delete text the person could see when making the selection.
                    protected.append(NSRange(location: range.lowerBound, length: range.count))
                    growth += range.count
                }
            }
            func change(_ from: Range<Int>, _ to: Range<Int>, rewrite: Bool = false) {
                var left = from.lowerBound, right = from.upperBound
                var first = to.lowerBound, last = to.upperBound
                if rewrite {
                    guard !old[from].elementsEqual(new[to]) else { return }
                } else {
                    // Two takes can arrive around a handwritten word before the next
                    // frame. Match the original writing up to each take separately.
                    // SpeechInsertion can add one joining space on either side.
                    let initial = nextArrival
                    let space: UInt16 = 0x20
                    while nextArrival < arrivals.count, to.contains(arrivals[nextArrival].range.location) {
                        let span = arrivals[nextArrival].range
                        while left < right, first < span.location, old[left] == new[first] { left += 1; first += 1 }
                        guard first == span.location || (first + 1 == span.location && new[first] == space),
                              NSMaxRange(span) <= last else { valid = false; return }
                        let lower = first
                        first = NSMaxRange(span)
                        if first < last, new[first] == space, left == right || old[left] != space { first += 1 }
                        includeInsertion(at: left, range: lower..<first)
                        nextArrival += 1
                    }
                    if initial != nextArrival {
                        if !old[left..<right].elementsEqual(new[first..<last]) { valid = false }
                        return
                    }
                    while left < right, first < last, old[left] == new[first] { left += 1; first += 1 }
                    while left < right, last > first, old[right - 1] == new[last - 1] { right -= 1; last -= 1 }
                    if right > left, left == from.lowerBound, right == from.upperBound {
                        valid = false
                        return
                    }
                }
                if right == left { includeInsertion(at: left, range: first..<last); return }
                let delta = (last - first) - (right - left)
                if right <= start {
                    shift += delta
                } else if left < end {
                    // A correction to the words the person saw takes precedence
                    // over a rewrite of that recording.
                    start = min(start, left)
                    end = max(end, right)
                    growth += delta
                }
            }
            var a = 0, b = 0
            for record in recordings {
                guard let match = latest[record.id], !arrived(match) else { continue }
                guard record.range.location >= a, match.range.location >= b else { return fallback }
                change(a..<record.range.location, b..<match.range.location)
                change(record.range.location..<NSMaxRange(record.range), match.range.location..<NSMaxRange(match.range),
                       rewrite: record.action != nil || match.action != nil)
                a = NSMaxRange(record.range)
                b = NSMaxRange(match.range)
            }
            change(a..<old.count, b..<new.count)
            let targetEnd = end + shift + growth
            var cursor = start + shift, ranges: [NSRange] = []
            guard valid, nextArrival == arrivals.count, cursor >= 0, targetEnd >= cursor, targetEnd <= new.count else { return fallback }
            for span in protected {
                guard span.location >= cursor, NSMaxRange(span) <= targetEnd else { return fallback }
                ranges.append(NSRange(location: cursor, length: span.location - cursor))
                cursor = NSMaxRange(span)
            }
            ranges.append(NSRange(location: cursor, length: targetEnd - cursor))
            let writing = NSRange(location: start, length: end + typed.delta - start)
            guard ranges.allSatisfy({ current.text.recordingRange($0) != nil }),
                  let words = edited.recordingRange(writing) else { return fallback }
            return (visible, ranges, String(edited[words]), NSRange(location: NSMaxRange(typed.new) + shift, length: 0))
        }

        /// Native undo can reverse several keystrokes in one change notification. Keep
        /// the changed units and save recording metadata only where a reverse text edit
        /// would lose it, such as erasing a whole recording or typing into a summary.
        public struct NativeEdit: Sendable {
            fileprivate let documentID: UUID
            fileprivate let forward: PromptTextEdit
            fileprivate let removed, inserted: [UInt16]
            fileprivate let prior, result: [TranscriptSegment]?
        }

        public func nativeEdit(to next: Self, replacing hint: NSRange?) -> NativeEdit? {
            guard documentID == next.documentID, self != next else { return nil }
            let forward = PromptTextEdit(from: text, to: next.text, replacing: hint)
            let removed = Array(text.utf16.dropFirst(forward.old.location).prefix(forward.old.length))
            let inserted = Array(next.text.utf16.dropFirst(forward.new.location).prefix(forward.new.length))
            return NativeEdit(documentID: documentID, forward: forward, removed: removed, inserted: inserted,
                              prior: Self.moved(next.recordings, by: forward.reversed) == recordings ? nil : recordings,
                              result: Self.moved(recordings, by: forward) == next.recordings ? nil : next.recordings)
        }

        private static func moved(_ recordings: [TranscriptSegment], by edit: PromptTextEdit) -> [TranscriptSegment] {
            recordings.compactMap { record in
                var copy = record
                return copy.follow(edit) ? copy : nil
            }
        }

        /// Consume only the suffix whose exact UTF-16 edits reproduce the native result.
        public func replay(_ history: [NativeEdit], undoing: Bool, to destination: String) -> (state: Self, count: Int)? {
            guard let first = history.last, first.documentID == documentID else { return nil }
            let source = text.utf16, target = destination.utf16
            let span = undoing ? first.forward.new : first.forward.old
            guard NSMaxRange(span) <= source.count else { return nil }
            let (left, right) = PromptTextEdit.contiguousEdges(text, destination) ?? (0, 0)
            var prefix = min(left, span.location)
            var suffix = min(right, source.count - NSMaxRange(span), target.count - prefix)
            var units = Array(source.dropFirst(prefix).dropLast(suffix)), segments = recordings
            for (index, step) in history.reversed().enumerated() {
                let change = undoing ? step.forward.reversed : step.forward
                let end = NSMaxRange(change.old)
                guard step.documentID == documentID, end <= prefix + units.count + suffix else { return nil }
                // Only the untouched edges can be skipped. A grouped edit may reach
                // into either one, including a shared half of a surrogate pair.
                if change.old.location < prefix {
                    units.insert(contentsOf: source.prefix(prefix), at: 0)
                    prefix = 0
                }
                if end > prefix + units.count {
                    units.append(contentsOf: source.suffix(suffix))
                    suffix = 0
                }
                let range = (change.old.location - prefix)..<(end - prefix)
                guard units[range].elementsEqual(undoing ? step.inserted : step.removed) else { return nil }
                units.replaceSubrange(range, with: undoing ? step.removed : step.inserted)
                segments = (undoing ? step.prior : step.result) ?? Self.moved(segments, by: change)
                if prefix + units.count + suffix == target.count,
                   units.elementsEqual(target.dropFirst(prefix).dropLast(suffix)) {
                    return (edited(destination, recordings: segments), index + 1)
                }
            }
            return nil
        }
    }

    public var editorState: EditorState {
        EditorState(documentID: documentID, text: body.text, recordings: transcripts,
                    revision: revision, deliveredAt: deliveredAt)
    }

    /// Reject a delayed native undo when another editor changed the draft, even if
    /// the replacement has the same visible text but refers to a different take.
    public func restoreEditorState(_ saved: EditorState, replacing expected: EditorState) -> Bool {
        guard composing.isEmpty, saved.documentID == documentID, editorState == expected else { return false }
        for (id, job) in rewrites {
            let restored = saved.recordings.first { $0.id == id }
            let current = expected.recordings.first { $0.id == id }
            if !SessionIdentity.same(restored?.text(in: saved.text), job.source)
                || restored?.action != current?.action || restored?.original != current?.original {
                cancelTransform(id)
            }
        }
        var next = body
        next.text = saved.text
        next.segments = saved.recordings.isEmpty ? nil : saved.recordings
        deliveredAt = saved.deliveredAt
        moveSpeechCursor(with: PromptTextEdit(from: body.text, to: next.text,
                                              replacing: expected.rewrittenRange(to: saved)))
        lastDictation = nil
        transcriptChange = nil
        unchangedTranscript = nil
        entries.writing.beforeDeletion = nil
        edit(next)
        return true
    }
}

/// One unsent meeting survives pauses and interruptions. Every microphone start gets a
/// fresh cumulative recognizer but contributes to the same note and idempotency key.
@Observable @MainActor
public final class MeetingRecording {
    public let draft: CurrentPromptDraft
    private var progress = ConfirmedSpeechDraft()
    private var start: Date?
    private var previousTime: MeetingNote.Timing?
    private var previousInterruption = false
    public private(set) var active = false
    public var interrupted: Bool { !active && draft.meetingInterrupted }
    public var hasWords: Bool { !draft.body.text.isEmpty }
    public var exceedsNoteLimit: Bool { draft.body.text.utf8.count > 1_048_576 }

    fileprivate init(draft: CurrentPromptDraft) { self.draft = draft }

    public func begin(_ now: Date) {
        guard !active else { return }
        progress = ConfirmedSpeechDraft(id: draft.transcripts.first?.id ?? UUID())
        previousTime = draft.meetingTime
        previousInterruption = draft.meetingInterrupted
        // A take that ends before its first confirmed words leaves a gap as well.
        if hasWords { draft.beginMeetingTake() }
        active = true
        start = now
    }

    // Recognition reports cumulative text. Always add this take to the
    // duration before it began, excluding any time spent paused.
    private func timing(through end: Date) -> MeetingNote.Timing? {
        guard let start, let take = MeetingNote.Timing(start: start, end: end) else { return draft.meetingTime }
        return previousTime?.adding(take) ?? take
    }

    public func receive(_ committed: String, at time: Date = Date()) {
        guard active else { return }
        let words = progress.takeNewWords(from: committed)
        if !words.isEmpty { draft.appendMeeting(words, id: progress.id, time: timing(through: time)) }
    }

    @discardableResult public func finish(_ end: Date, interrupted: Bool = false) -> Bool {
        guard active else { return false }
        active = false
        if hasWords {
            draft.finishMeeting(timing(through: end), interrupted: interrupted || previousInterruption)
        }
        start = nil
        return hasWords && draft.flush()
    }

    public func discard() {
        guard !active else { return }
        draft.forgetMeeting()
    }
}
