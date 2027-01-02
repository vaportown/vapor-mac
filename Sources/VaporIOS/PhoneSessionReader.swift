// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import AVFoundation
import CryptoKit
import SwiftUI
import VaporML
import VaporMacCore
import VaporTabLink

/// Keep only the draft and the original delivery key. Never persist a board,
/// a pairing code, microphone buffers, or an offer to send to an old prompt.
// spec[impl compose.draft.recover]
private enum ReplyFiles {

    static func file(host: String, row: PhoneSessions.Row) throws -> URL {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        var folder = root.appendingPathComponent("NearbyReplies", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        let owner = try JSONEncoder().encode([host, row.id, String(row.started)])
        let digest = SHA256.hash(data: owner).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(digest)
    }
}

@MainActor @Observable final class PhoneSessionReader {
    typealias Session = PhoneSessions
    let host: String
    let original: Session.Row
    private let phone: Session.Phone?
    private var file: URL?
    private var editor = Session.Editor()
    private var draft: Session.Editor.Draft {
        get { editor.draft }
        set { editor.draft = newValue }
    }
    private(set) var board: Session.Board?
    private(set) var offline = false
    private(set) var sending: Bool {
        get { editor.sending }
        set { editor.sending = newValue }
    }
    private var fetching = false
    private var readAt: UUID?
    private(set) var storageFailed: Bool {
        get { editor.storageFailed }
        set { editor.storageFailed = newValue }
    }
    private(set) var notice: String {
        get { editor.notice }
        set { editor.notice = newValue }
    }
    private(set) var recording = false
    private(set) var finishing: Bool {
        get { editor.finishing }
        set { editor.finishing = newValue }
    }
    private(set) var preview = ""
    private var engine: RealtimeDictationEngine?
    private var permission: UUID?
    private var beforeRecording = ""
    private(set) var readyForSpeech = NativeSpeechBackend.isAvailable()
    private(set) var downloading = false
    var voiceBusy: Bool { recording || finishing || permission != nil }
    typealias Presentation = Session.Editor.Presentation
    var delivery: Session.Editor.Delivery { editor.delivery }
    var presentation: Presentation { editor.presentation }
    func accepts(_ seen: Presentation) -> Bool { !voiceBusy && editor.accepts(seen) }
    var pendingID: String? { editor.nextCheck == nil ? nil : draft.key?.request_id }
    var pending: Bool { draft.key != nil }
    var queued: Bool { draft.phase == .queued }
    var text: String {
        get { draft.text }
        set {
            guard editor.canEdit, !voiceBusy else { return }
            draft.text = newValue
            notice = ""
            save()
        }
    }

    var row: Session.Row { board?.sessions.first ?? original }
    var offer: Session.Offer? {
        offline || row.review ? nil : editor.available(board?.offer, readAt: readAt)
    }
    var replyTarget: Session.ReplyTarget? { Session.ReplyTarget(row: row, offer: offer) }
    var canSend: Bool {
        replyTarget != nil && !voiceBusy && !pending && !sending && !storageFailed
            && Session.canSend(text.trimmingCharacters(in: .whitespaces))
    }

    init(host: String, row: Session.Row, phone: Session.Phone?) {
        self.host = host
        original = row
        self.phone = phone
        guard phone != nil else { return }
        do {
            let url = try ReplyFiles.file(host: host, row: row)
            editor = try Session.Editor.open(owner: Data(url.lastPathComponent.utf8)) {
                guard FileManager.default.fileExists(atPath: url.path) else { return .init() }
                let saved = try JSONDecoder().decode(Session.Editor.Draft.self, from: Data(contentsOf: url))
                if let subject = saved.key?.subject {
                    guard subject.host_id == host, subject.task_id == row.id,
                          subject.created_at_secs == row.started else { throw Session.Failure.invalid }
                }
                return saved
            }
            file = url
        } catch { storageFailed = true }
    }

    @discardableResult private func save(_ value: Session.Editor.Draft? = nil) -> Bool {
        guard phone != nil else { return true }
        guard let file else { storageFailed = true; return false }
        do {
            try JSONEncoder().encode(value ?? draft).write(to: file, options: [.atomic, .completeFileProtection])
            storageFailed = false
            return true
        } catch { storageFailed = true; return false }
    }

    @discardableResult
    func refresh() async -> Bool {
        guard !fetching, !sending, !Task.isCancelled else { return false }
        guard let phone else {
            if board == nil {
                board = NearbyExample.board
                readAt = editor.deliveryRevision
            }
            return true
        }
        fetching = true
        let revision = editor.deliveryRevision
        defer { fetching = false }
        do {
            guard case let .board(value) = try await phone.request(.snapshot(session: original.id)),
                  value.matches(host: host, row: original), let updated = value.sessions.first else {
                throw Session.Failure.invalid
            }
            guard !Task.isCancelled, !sending, revision == editor.deliveryRevision else { return false }
            if value != board || !updated.sameDestination(as: row) { board = value }
            readAt = revision
            offline = false
            return true
        } catch {
            if !Task.isCancelled, revision == editor.deliveryRevision { offline = true }
            return false
        }
    }

    /// The button captures the offer whose label the person saw. Never
    /// reinterpret an idle Reply as Queue, or a correction as a later turn.
    func send(_ timing: Session.Timing, to target: Session.ReplyTarget, seen: Presentation) async {
        guard accepts(seen), canSend, target.matches(replyTarget), let input = Session.Input(
            offer: target.offer, timing: timing, text: seen.text.trimmingCharacters(in: .whitespaces)
        ) else { return }
        guard phone != nil else {
            notice = "Practice reply reviewed. Nothing was sent."
            return
        }
        editor.begin(input)
        guard save() else { draft.key = nil; draft.timing = nil; return }
        await submit(.send(input), key: input.key)
        if !pending { await refresh() }
    }

    // Only status requests repeat. A large snapshot, a lost send response,
    // or returning to this conversation must not interrupt confirmation.
    func follow(_ id: String) async {
        while pendingID == id, let delay = editor.nextCheck {
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, pendingID == id else { return }
            await check(cancel: false, seen: presentation)
        }
    }

    func check(cancel: Bool, seen: Presentation) async {
        guard let key = editor.pendingKey(seen, cancel: cancel) else { return }
        await submit(cancel ? .cancel(key) : .status(key), key: key)
        if !pending { await refresh() }
    }

    private func submit(_ request: Session.Request, key: Session.Key) async {
        guard let phone else { return }
        sending = true
        defer { sending = false }
        let report = IOSTelemetry.reporter()
        let response = try? await phone.request(request)
        guard draft.key == key else { return }
        let before = draft
        if case let .receipt(receipt) = response {
            editor.receive(receipt, for: key)
        } else if !Task.isCancelled {
            editor.receive(nil, for: key)
        }
        // Record the first receipt for a direct reply only. A status check
        // may later reconcile an unknown result without another submission.
        if case .send(let input) = request, input.timing == .reply, !Task.isCancelled {
            switch delivery {
            case .submitted: report(.iosReplySent)
            case .idle: report(.iosReplyFailed)
            default: report(.iosReplyUnknown)
            }
        }
        if before.phase != draft.phase || before.key != draft.key { save() }
    }

    func discardUnconfirmed(_ seen: Presentation) -> Bool {
        editor.discard(seen) { save($0) }
    }

    func installSpeech() async {
        guard !downloading else { return }
        downloading = true
        defer { downloading = false }
        do {
            try await ModelArtifactStore.shared.installDictationModel()
            readyForSpeech = NativeSpeechBackend.isAvailable()
        } catch { notice = "Speech download failed. You can type or use keyboard dictation." }
    }

    func startVoice(_ store: IOSPoolStore) async {
        guard !voiceBusy, !pending, !sending, readyForSpeech else { return }
        let id = UUID()
        permission = id
        let allowed = await store.microphone.requestOnGesture { await AVAudioApplication.requestRecordPermission() }
        guard permission == id else { return }
        permission = nil
        guard allowed, UIApplication.shared.applicationState == .active else {
            notice = "Allow microphone access in Settings, then tap the microphone again."
            return
        }
        let recorder = RealtimeDictationEngine(backend: NativeSpeechBackend.current())
        beforeRecording = draft.text
        recorder.onTranscriptUpdate = { [weak self] confirmed, partial in
            guard let self else { return }
            self.preview = partial
            self.acceptWords(confirmed)
        }
        recorder.onCaptureLost = { [weak self] in self?.stopVoice() }
        do {
            try recorder.startMicrophoneCapture()
            recording = true
            engine = recorder
            notice = ""
        } catch { notice = "Microphone unavailable. Try keyboard dictation or type a reply." }
    }

    private func acceptWords(_ words: String) {
        let value = words.split(whereSeparator: \.isNewline).joined(separator: " ")
        if !value.isEmpty {
            draft.text = [beforeRecording, value].filter { !$0.isEmpty }.joined(separator: " ")
            save()
        }
    }

    func stopVoice() {
        permission = nil
        guard let recorder = engine, recording else { return }
        recorder.onCaptureLost = nil
        recorder.stopCapture()
        recording = false
        finishing = true
        Task {
            await IOSSpeechFinalization.run(recorder) { [self] in
                acceptWords(recorder.committedText)
                return save()
            }
            recorder.onTranscriptUpdate = nil
            preview = ""
            engine = nil
            notice = recorder.lastError != nil ? "Recording interrupted. Check your draft."
                : (beforeRecording == draft.text ? "No words detected." : "Review your words before sending.")
            // A tap that ended dictation cannot also submit the result.
            try? await Task.sleep(for: .milliseconds(450))
            finishing = false
        }
    }
}

/// A local practice session for trying the reader and dictation without a Mac.
enum NearbyExample {
    static let board = try? JSONDecoder().decode(PhoneSessions.Board.self, from: Data(#"""
    {
      "host":"practice",
      "sessions":[{"id":"example","title":"Prepare the release notes","status":"idle","client":"Codex",
        "model":"astra","effort":"high","started":1,"updated":2,"branch":"release-notes","review":false,
        "summary":"Drafted two versions of the release notes."}],
      "chapters":[{"number":1,"title":"Review recent changes","summary":"Grouped fixes by what they help you do.","at":1}],
      "moments":[{"kind":"asked","at":1,"text":"Can you write two versions of the release notes?"},
        {"kind":"said","at":2,"text":"**Short version**\n\nPick a session, review the latest answer, and dictate a reply.\n\n**Long version**\n\nYou can read the original question and answer together. Tap the microphone to start a draft. Stop recording, edit the text, and choose when to send it.\n\nWhich version should I put first?"}],
      "offer":{"prompt_revision":1,"idle":true,"target":{"subject":{"task_id":"example","host_id":"practice","created_at_secs":1,"session_id":"example"},"instance":"example","generation":"example"}}
    }
    """#.utf8))
}
