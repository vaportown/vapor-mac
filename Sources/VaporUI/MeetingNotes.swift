// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

public struct MeetingNoteSource: Sendable {
    public struct Destination: Identifiable, Sendable {
        public let task: TaskRecord
        public let subject: MeetingNote.Subject
        public var id: String { task.hostIdentity }

        public init?(_ task: TaskRecord, scope: FieldSubject) {
            guard let subject = try? MeetingNote.Subject(scope),
                  SessionIdentity.same(task.id, subject.id) else { return nil }
            self.task = task
            self.subject = subject
        }

        public func matches(_ other: Self) -> Bool {
            subject == other.subject && task.hasSameArchiveBinding(as: other.task) &&
                SessionIdentity.Native(task) == SessionIdentity.Native(other.task) &&
                SessionIdentity.same(task.project, other.task.project)
        }
    }

    public enum Failure: Error { case savedWithoutTab }

    let device: MeetingNote.Source
    let sessions: @MainActor @Sendable () -> [Destination]
    let save: @MainActor @Sendable (MeetingNote, Destination) async throws -> Void
    let list: @MainActor @Sendable (MeetingNote.Subject) async throws -> [MeetingNote]
    let read: @MainActor @Sendable (MeetingNote.Subject, String) async throws -> MeetingNote
    let forget: @MainActor @Sendable (MeetingNote.Subject, String) async throws -> Void

    public init(device: MeetingNote.Source, sessions: @escaping @MainActor @Sendable () -> [Destination],
                 save: @escaping @MainActor @Sendable (MeetingNote, Destination) async throws -> Void,
                 list: @escaping @MainActor @Sendable (MeetingNote.Subject) async throws -> [MeetingNote],
                 read: @escaping @MainActor @Sendable (MeetingNote.Subject, String) async throws -> MeetingNote,
                 forget: @escaping @MainActor @Sendable (MeetingNote.Subject, String) async throws -> Void) {
        self.device = device
        self.sessions = sessions
        self.save = save
        self.list = list
        self.read = read
        self.forget = forget
    }
}

public extension EnvironmentValues {
    @Entry var meetingNotes: MeetingNoteSource?
}

// spec[impl app.notes.save]
struct SaveMeetingNote: View {
    let source: MeetingNoteSource
    let draft: CurrentPromptDraft
    let item: TranscriptSegment
    let cancel: () -> Void
    var saved: () -> Void = {}
    @State private var title = "Meeting"
    @State private var search = ""
    @State private var chosen: MeetingNoteSource.Destination?
    @State private var sending = false
    @State private var message: String?
    @State private var pending: MeetingNote?

    private func request(_ destination: MeetingNoteSource.Destination) -> MeetingNote? {
        guard !draft.hasMarkedText, !draft.hasUnfinishedSpeech, !draft.isTransforming(item.id),
              draft.transcripts.contains(item), item.action != .summarize,
              let text = item.text(in: draft.body.text) else { return nil }
        let note = MeetingNote(subject: destination.subject, id: item.id, title: title,
                               transcript: text, source: source.device, timing: draft.timing(for: item.id))
        return note.valid(for: destination.subject, hasText: true) ? note : nil
    }

    var body: some View {
        let destinations = source.sessions()
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Save to Notes").font(VaporFont.bold(13))
                Spacer()
                Button("Cancel", action: cancel).disabled(sending)
            }
            if let chosen {
                let valid = destinations.contains { $0.matches(chosen) }
                let note = request(chosen)
                let canSave = valid && note != nil && (pending == nil || pending == note)
                Button { self.chosen = nil } label: { row(chosen) }
                    .markdownRowActions().disabled(sending || pending != nil)
                TextField("Meeting title", text: $title).font(VaporFont.code(12))
                    .textFieldStyle(.plain).padding(6).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
                    .disabled(sending || pending != nil)
                Text(source.device == .ios
                     ? "Only this transcript stays on this iPhone until sign-out. No prompt or audio is sent."
                     : "Save this transcript on this Mac. Your prompt stays unchanged. No prompt or audio is sent.")
                    .font(VaporFont.reading(12))
                    .foregroundStyle(VaporTheme.inkMuted).fixedSize(horizontal: false, vertical: true)
                if !valid {
                    Text("The session changed. Choose it again.").font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn)
                } else if let message {
                    Text(verbatim: message).font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn).fixedSize(horizontal: false, vertical: true)
                } else if !title.isEmpty && !canSave {
                    Text("Use a single-line title up to 128 characters and a transcript up to 1 MiB.").font(VaporFont.reading(12))
                }
                Button(sending ? "Saving…" : pending == nil ? "Save and open in session" : "Retry save and open") {
                    guard let reviewed = request(chosen), canSave, !sending else { return }
                    pending = reviewed
                    sending = true
                    message = nil
                    Task {
                        defer { sending = false }
                        do {
                            let revision = draft.revision
                            try await source.save(reviewed, chosen)
                            if draft.revision == revision { saved() }
                            cancel()
                        } catch MeetingNoteSource.Failure.savedWithoutTab {
                            message = "Saved. Couldn’t open the tab. Check the session, close a tab if needed, then retry."
                        } catch {
                            message = "Couldn’t confirm the save. Check Notes in this session before retrying."
                        }
                    }
                }.disabled(!canSave || sending)
                    .accessibilityIdentifier("vapor.notes.save")
            } else if destinations.isEmpty {
                Text("Open a session in a registered project on the selected Mac first.")
                    .font(VaporFont.reading(12))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                TextField("Find a session or project", text: $search)
                    .textFieldStyle(.plain).padding(6).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
                let matches = destinations.filter { target in
                    search.isEmpty || target.task.project.localizedCaseInsensitiveContains(search) ||
                        SessionDisplay(target.task).title.localizedCaseInsensitiveContains(search)
                }
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if matches.isEmpty { Text("No matching sessions.").font(VaporFont.reading(12)) }
                        ForEach(matches) { destination in
                            Button { chosen = destination } label: { row(destination) }
                                .markdownRowActions()
                                .accessibilityIdentifier("vapor.notes.session." + destination.subject.id)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 116)
            }
        }
        .font(VaporFont.regular(12))
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: source.device != .ios))
        .padding(.vertical, 4)
        .privacySensitive()
    }

    private func row(_ destination: MeetingNoteSource.Destination) -> some View {
        HStack {
            VaporGlyphIcon(glyph: .terminal, size: 12)
            VaporMarkdownPreview(SessionDisplay(destination.task).titleSource, role: .title).lineLimit(1)
            Spacer(minLength: 2)
            Text(verbatim: destination.task.project).lineLimit(1).foregroundStyle(VaporTheme.inkMuted)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

// spec[impl app.notes.open]
public struct MeetingNotesPanel: View {
    public init(source: MeetingNoteSource, subject: MeetingNote.Subject, target: String?) {
        self.source = source
        self.subject = subject
        self.target = target
    }

    let source: MeetingNoteSource
    let subject: MeetingNote.Subject
    let target: String?
    @State private var opened: MeetingNote?
    @State private var rows: [MeetingNote]?
    @State private var showIndex = false
    @State private var selection: String?
    @State private var search = ""
    @State private var confirm = false
    @State private var busy = false
    @State private var failed = false
    @State private var revision = 0
    @State private var limit = 32
    @State private var removalUnknown = false

    public var body: some View {
        let active = showIndex ? nil : (selection ?? target)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if active != nil {
                    Button("All notes") { showIndex = true; reload() }
                } else {
                    Text(source.device == .ios ? "Notes on this iPhone" : "Session notes").font(VaporFont.bold(13))
                }
                Spacer()
                if let opened, !confirm {
                    Button("Forget…") { confirm = true }.accessibilityHint("Remove \(opened.title) from Notes.")
                }
                Button("Refresh") { reload() }
            }
            .disabled(busy)
            if removalUnknown {
                Text("Couldn’t confirm deletion. Check the session notes before retrying.")
                    .font(VaporFont.reading(12))
                    .foregroundStyle(VaporTheme.warn).fixedSize(horizontal: false, vertical: true)
            }
            if confirm, let opened {
                Text("Delete this note? Its draft and other copies stay unchanged.").font(VaporFont.reading(12))
                HStack {
                    Button("Cancel") { confirm = false }
                    Button("Delete note") { remove(opened) }
                        .buttonStyle(VaporActionButtonStyle(variant: .destructive))
                }.disabled(busy)
            } else if failed {
                Text("This note isn’t available. Check the session notes or refresh.").font(VaporFont.reading(12))
            } else if let note = opened, let transcript = note.transcript {
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        heading(note)
                        // The reader paginates after parsing so a page boundary cannot shorten a URL.
                        VaporMarkdown(transcript, size: 14)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let rows {
                TextField("Find a note by title", text: $search).textFieldStyle(.plain)
                    .padding(6).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
                    .onChange(of: search) { _, _ in limit = 32 }
                let matches = rows.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if matches.isEmpty { Text(rows.isEmpty ? "No saved notes in this session." : "No matching notes.").font(VaporFont.reading(12)) }
                        ForEach(Array(matches.prefix(limit))) { row in
                            Button { selection = row.id; showIndex = false; reload() } label: { heading(row, preview: true) }
                                .buttonStyle(.plain).markdownRowActions()
                        }
                        if matches.count > limit { VaporPageFooter("More meetings", limit: $limit, step: 32) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("Opening Notes…")
            }
        }
        .font(VaporFont.regular(12))
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: source.device != .ios))
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .privacySensitive()
        .task(id: revision) {
            do {
                if let active {
                    guard MeetingNote.validID(active) else { throw CocoaError(.coderInvalidValue) }
                    let note = try await source.read(subject, active)
                    try Task.checkCancellation()
                    guard note.id == active, note.valid(for: subject, hasText: true), note.created_at != nil else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    opened = note
                } else {
                    let values = try await source.list(subject)
                    try Task.checkCancellation()
                    guard Set(values.map(\.id)).count == values.count, values.allSatisfy({
                        $0.valid(for: subject, hasText: false) && $0.created_at != nil
                    }) else { throw CocoaError(.fileReadCorruptFile) }
                    rows = values
                }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func heading(_ note: MeetingNote, preview: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if preview {
                VaporMarkdownPreview(note.title, size: 14, role: .heading)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VaporMarkdown(note.title, size: 14, isTitle: true)
            }
            HStack(spacing: 6) {
                if let date = note.started_at ?? note.created_at {
                    Text(Date(timeIntervalSince1970: Double(date)).formatted(date: .abbreviated, time: .shortened))
                }
                if let duration = note.duration_secs {
                    Text(verbatim: TranscriptMarkdown.clock(seconds: Int64(duration)))
                }
                Text(note.source == .ios ? "iPhone" : note.source == .menu ? "Menu bar" : note.source == .terminal ? "Terminal" : "Mac")
            }.foregroundStyle(VaporTheme.inkMuted)
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

    private func reload() {
        confirm = false
        opened = nil
        rows = nil
        failed = false
        removalUnknown = false
        revision &+= 1
    }

    private func remove(_ note: MeetingNote) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await source.forget(subject, note.id)
                showIndex = true
                reload()
            } catch {
                showIndex = true
                reload()
                removalUnknown = true
            }
        }
    }
}

/// The meeting has no send action. Ordinary dictation continues to belong to the prompt.
public struct MeetingControls: View {
    @Environment(\.meetingNotes) private var source
    let meeting: MeetingRecording
    let busy: Bool
    let recording: Bool
    let start: () -> Void
    let stop: () -> Void
    @State private var reviewing = false
    @State private var confirming = false
    @State private var discarding = false
    @State private var copyStatus: String?
    @State private var expanded = false

    public init(meeting: MeetingRecording, busy: Bool, recording: Bool,
                 start: @escaping () -> Void, stop: @escaping () -> Void) {
        self.meeting = meeting
        self.busy = busy
        self.recording = recording
        self.start = start
        self.stop = stop
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if recording {
                HStack {
                    Text("Meeting · microphone").font(VaporFont.bold(12))
                    Spacer()
                    Button(meeting.active ? "Stop meeting" : "Cancel") { stop() }
                        .accessibilityIdentifier("vapor.meeting.stop")
                }
                Text(verbatim: String(meeting.draft.body.text.suffix(160)))
                    .font(VaporFont.reading(12)).lineLimit(2)
            } else if reviewing, !meeting.exceedsNoteLimit, let source, let item = meeting.draft.transcripts.first {
                SaveMeetingNote(source: source, draft: meeting.draft, item: item, cancel: { reviewing = false },
                                saved: { meeting.discard() })
            } else if discarding {
                Text("Delete the unsaved meeting transcript?").font(VaporFont.reading(12)).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Keep") { discarding = false }
                    Button("Delete transcript") { meeting.discard(); discarding = false }
                }
            } else if confirming {
                Text("Ask everyone first. The mic stays on in other apps until you stop. The transcript stays separate from your prompt.")
                    .font(VaporFont.reading(12))
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Cancel") { confirming = false }
                    Button("Record meeting") { confirming = false; start() }
                        .disabled(busy || meeting.draft.storageUnavailable)
                        .accessibilityIdentifier("vapor.meeting.start")
                }
            } else if meeting.hasWords {
                Button(expanded ? "Hide unsaved meeting" : "Review unsaved meeting") { expanded.toggle() }
                if expanded {
                    VaporSmoothScrollView {
                        VaporMarkdown(meeting.draft.body.text, size: 12)
                    }.frame(height: 88)
                } else {
                    VaporMarkdownPreview(meeting.draft.body.text).lineLimit(2)
                }
                if meeting.exceedsNoteLimit {
                    Text("The transcript exceeds the 1 MiB note limit. Copy it before discarding this draft.")
                        .font(VaporFont.reading(12))
                        .foregroundStyle(VaporTheme.warn).fixedSize(horizontal: false, vertical: true)
                }
                if expanded || meeting.exceedsNoteLimit || meeting.draft.storageUnavailable {
                    Button("Copy full transcript") {
                        let text = meeting.draft.body.text
                        #if os(macOS)
                        let clipboard = NSPasteboard.general
                        clipboard.prepareForNewContents(with: .currentHostOnly)
                        copyStatus = clipboard.setString(text, forType: .string) ? "Copied" : "Couldn’t copy"
                        #else
                        UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
                        copyStatus = "Copied"
                        #endif
                    }.accessibilityIdentifier("vapor.meeting.copy")
                    if let copyStatus { Text(verbatim: copyStatus) }
                }
                ViewThatFits(in: .horizontal) {
                    HStack { controls }.fixedSize()
                    VStack(alignment: .leading) { controls }
                }.disabled(busy)
                if source == nil { Text("Reconnect to save in Notes.").font(VaporFont.reading(12)) }
            } else if !busy {
                Button("Transcribe a meeting…") { confirming = true }
                    .accessibilityIdentifier("vapor.meeting.review")
                    .disabled(meeting.draft.storageUnavailable)
            }
            if meeting.draft.storageUnavailable {
                Text("Couldn’t keep the transcript. Copy any words before leaving.").font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn)
            }
        }
        .font(VaporFont.regular(12))
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: source?.device != .ios))
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
    }

    @ViewBuilder private var controls: some View {
        Button("Resume") { copyStatus = nil; confirming = true }.accessibilityIdentifier("vapor.meeting.resume")
        if source != nil, !meeting.exceedsNoteLimit { Button("Save to Notes…") { reviewing = true } }
        Button("Discard…") { discarding = true }
    }
}
