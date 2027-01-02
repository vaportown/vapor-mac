// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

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

    public mutating func includeDeviceLibrary(host: String, mode: RelayConnectionMode, storage: DeviceMeetingNotes,
                                               isCurrent: @escaping @MainActor @Sendable () -> Bool) {
        guard device == .ios, visit != nil, mode.isCloudRelay else { return }
        library = MeetingNoteLibrary(host: host, mode: mode, device: storage, isCurrent: isCurrent)
    }

    public var opening: MeetingNote.Opening?
    package var library: MeetingNoteLibrary?
    let device: MeetingNote.Source
    let connection: MeetingNoteLibrary.Connection?
    let visit: UUID?
    let sessions: @MainActor @Sendable () -> [Destination]
    let save: @MainActor @Sendable (MeetingNote, Destination) async throws -> Void
    private let page: @MainActor @Sendable (MeetingNote.Subject, Int) async throws -> [MeetingNote]
    let read: @MainActor @Sendable (MeetingNote.Subject, String) async throws -> MeetingNote
    let forget: @MainActor @Sendable (MeetingNote.Subject, String) async throws -> Void

    public init(device: MeetingNote.Source, visit: UUID? = nil, sessions: @escaping @MainActor @Sendable () -> [Destination],
                 save: @escaping @MainActor @Sendable (MeetingNote, Destination) async throws -> Void,
                 list: @escaping @MainActor @Sendable (MeetingNote.Subject) async throws -> [MeetingNote],
                 read: @escaping @MainActor @Sendable (MeetingNote.Subject, String) async throws -> MeetingNote,
                 forget: @escaping @MainActor @Sendable (MeetingNote.Subject, String) async throws -> Void) {
        self.init(device: device, connection: nil, visit: visit, sessions: sessions, save: save,
                  page: { subject, _ in try await list(subject) }, read: read, forget: forget)
    }

    package init(device: MeetingNote.Source, connection: MeetingNoteLibrary.Connection?, visit: UUID? = nil,
                 sessions: @escaping @MainActor @Sendable () -> [Destination],
                 save: @escaping @MainActor @Sendable (MeetingNote, Destination) async throws -> Void,
                 page: @escaping @MainActor @Sendable (MeetingNote.Subject, Int) async throws -> [MeetingNote],
                 read: @escaping @MainActor @Sendable (MeetingNote.Subject, String) async throws -> MeetingNote,
                 forget: @escaping @MainActor @Sendable (MeetingNote.Subject, String) async throws -> Void) {
        self.device = device
        self.connection = connection
        self.visit = visit
        self.sessions = sessions
        self.save = save
        self.page = page
        self.read = read
        self.forget = forget
    }

    @MainActor func list(_ subject: MeetingNote.Subject, offset: Int = 0) async throws -> [MeetingNote] {
        if let connection {
            guard SessionIdentity.same(subject.host_id, connection.host),
                  offset >= 0, offset <= Int.max - MeetingNoteLibrary.pageSize else { throw CocoaError(.coderInvalidValue) }
        } else if offset != 0 { throw CocoaError(.coderInvalidValue) }
        try Task.checkCancellation()
        let rows = try await page(subject, offset)
        try Task.checkCancellation()
        guard connection == nil || rows.count <= MeetingNoteLibrary.pageSize,
              rows.allSatisfy({ $0.valid(for: subject, hasText: false) && $0.created_at != nil }),
              Set(rows.map(\.id)).count == rows.count else { throw CocoaError(.fileReadCorruptFile) }
        return rows
    }
}

public extension EnvironmentValues {
    @Entry var meetingNotes: MeetingNoteSource?
}

private let noteRowStep = 32

private struct MeetingSearch: View {
    let label: String
    @Binding var text: String
    let scope: String
    #if os(iOS)
    @FocusState private var editing: Bool
    #endif

    var body: some View {
        #if os(iOS)
        VaporMobileSearch(prompt: label, text: $text, focus: $editing, scope: scope,
                          font: VaporFont.regular(15), caption: VaporFont.regular(12)) {
            editing = false
        }
        #else
        TextField(label, text: $text)
            .font(VaporFont.regular(12)).textFieldStyle(.plain)
            .padding(6).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
        #endif
    }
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
    @State private var limit = noteRowStep
    @State private var chosen: MeetingNoteSource.Destination?
    @State private var sending = false
    @State private var message: String?
    @State private var pending: MeetingNote?

    #if os(iOS)
    @FocusState private var editingTitle: Bool
    #endif

    @ViewBuilder private var titleField: some View {
        #if os(iOS)
        TextField("Meeting title", text: $title)
            .font(VaporFont.regular(15))
            .textInputAutocapitalization(.sentences)
            .textFieldStyle(.plain)
            .submitLabel(.done)
            .focused($editingTitle)
            .onSubmit { editingTitle = false }
            .submitScope()
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minHeight: VaporTheme.actionTouch)
            .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(editingTitle ? VaporTheme.accent : VaporTheme.rule))
            .contentShape(Rectangle())
            .onTapGesture { editingTitle = true }
            .accessibilityLabel("Meeting title")
            .accessibilityIdentifier("vapor.notes.title")
        #else
        TextField("Meeting title", text: $title)
            .font(VaporFont.code(12))
            .textFieldStyle(.plain).padding(6).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
        #endif
    }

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
                Text("Save to Notes").font(VaporFont.bold(13)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Cancel", action: cancel).disabled(sending)
            }
            if let chosen {
                let valid = destinations.contains { $0.matches(chosen) }
                let note = request(chosen)
                let canSave = valid && note != nil && (pending == nil || pending == note)
                Button { self.chosen = nil } label: { row(chosen) }
                    .markdownRowActions().disabled(sending || pending != nil)
                titleField
                    .disabled(sending || pending != nil)
                Text(source.device == .ios
                     ? "This transcript stays on this device until sign-out. No prompt or audio is sent."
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
                            message = source.device == .ios
                                ? "Saved on this device. Reconnect to the session and retry to open this note."
                                : "Saved. Couldn’t open the tab. Check the session, close a tab if needed, then retry."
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
                MeetingSearch(label: "Find a session or project", text: $search, scope: "vapor.notes")
                    .onChange(of: search) { _, _ in limit = noteRowStep }
                let matches = destinations.filter { target in
                    search.isEmpty || target.task.project.localizedCaseInsensitiveContains(search) ||
                        SessionDisplay(target.task).title.localizedCaseInsensitiveContains(search)
                }
                VaporSmoothScrollView(wheelTargetsViewport: true) {
                    VStack(alignment: .leading, spacing: 4) {
                        if matches.isEmpty { Text("No matching sessions.").font(VaporFont.reading(12)) }
                        ForEach(matches.prefix(limit)) { destination in
                            Button { chosen = destination } label: { row(destination) }
                                .markdownRowActions()
                                .accessibilityIdentifier("vapor.notes.session." + destination.subject.id)
                        }
                        if matches.count > limit {
                            VaporPageFooter("More sessions", limit: $limit, step: noteRowStep)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.id(search).frame(height: 116)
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
        .frame(maxWidth: .infinity, minHeight: source.device == .ios ? VaporTheme.actionTouch : nil)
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

    fileprivate init(allNotes source: MeetingNoteSource) {
        self.source = source
        subject = nil
        target = nil
    }

    let source: MeetingNoteSource
    let subject: MeetingNote.Subject?
    let target: String?

    private struct Scope: Hashable {
        let connection: MeetingNoteLibrary.Connection?
        let visit: UUID?
        let subject: MeetingNote.Subject?
        let target: String?
    }

    public var body: some View {
        let connection = subject == nil ? source.library?.connection : source.connection
        MeetingNoteReader(source: source, subject: subject, target: target)
            .id(Scope(connection: connection, visit: source.visit, subject: subject, target: target))
    }
}

private struct MeetingNoteReader: View {
    let source: MeetingNoteSource
    let subject: MeetingNote.Subject?
    let target: String?
    private var library: MeetingNoteLibrary? { subject == nil ? source.library : nil }
    private var active: String? { showIndex ? nil : (selection?.id ?? target) }
    @State private var opened: MeetingNote?
    @State private var index: MeetingNoteIndex?
    @State private var showIndex = false
    @State private var selection: MeetingNote?
    @State private var search = ""
    @State private var confirm = false
    @State private var busy = false
    @State private var failed = false
    @State private var revision = 0
    @State private var limit = noteRowStep
    @State private var loadingOffset: Int?
    @State private var retryPage = false
    @State private var removalUnknown = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if active != nil {
                    Button("All notes") { choose(nil) }
                        .accessibilityIdentifier("vapor.notes.back")
                } else {
                    Text(source.device == .ios ? "Notes on this iPhone" : library == nil ? "Session notes" : "Notes on this Mac")
                        .font(VaporFont.bold(13))
                }
                Spacer()
                if let opened, !confirm {
                    Button("Forget…") { confirm = true }.accessibilityHint("Remove \(opened.title) from Notes.")
                }
                Button("Refresh") { reload() }.accessibilityIdentifier("vapor.notes.refresh")
            }
            .disabled(busy)
            if removalUnknown {
                Text("Couldn’t confirm deletion. Check Notes before retrying.")
                    .font(VaporFont.reading(12))
                    .foregroundStyle(VaporTheme.warn).fixedSize(horizontal: false, vertical: true)
            }
            LibraryViewport(reading: active != nil, hasRows: index != nil) {
                if let index {
                    listing(index)
                } else {
                    status
                }
            } detail: {
                if confirm, let opened {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Delete this note? Its draft and other copies stay unchanged.").font(VaporFont.reading(12))
                        HStack {
                            Button("Cancel") { confirm = false }
                            Button("Delete note") { remove(opened) }
                                .buttonStyle(VaporActionButtonStyle(variant: .destructive))
                        }.disabled(busy)
                    }
                } else if let note = opened, let transcript = note.transcript {
                    VaporSmoothScrollView(wheelTargetsViewport: true) {
                        VStack(alignment: .leading, spacing: 8) {
                            heading(note)
                            // The reader paginates after parsing so a page boundary cannot shorten a URL.
                            VaporMarkdown(transcript, size: 14)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    status
                }
            }
        }
        .font(VaporFont.regular(12))
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: source.device != .ios))
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .privacySensitive()
        .task(id: revision) { await load(revision) }
    }

    @ViewBuilder private var status: some View {
        if failed {
            Text(active == nil ? "Couldn’t load Notes. Refresh to try again."
                 : "This note isn’t available. Check All notes or refresh.")
                .font(VaporFont.reading(12)).fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Opening Notes…")
        }
    }

    private func listing(_ page: MeetingNoteIndex) -> some View {
        let matches = page.matches(search)
        let request = revision
        return VStack(alignment: .leading, spacing: 6) {
            MeetingSearch(label: "Find a note by title", text: $search, scope: "vapor.notes.list")
                .onChange(of: search) { _, _ in
                    limit = noteRowStep
                    loadingOffset = nil
                    revision &+= 1
                }
            VaporSmoothScrollView(wheelTargetsViewport: true) {
                VStack(alignment: .leading, spacing: 10) {
                    if matches.isEmpty {
                        Text(page.rows.isEmpty ? "No saved notes." : page.nextOffset == nil ? "No matching notes." : "No matching notes yet.")
                            .font(VaporFont.reading(12))
                    }
                    ForEach(matches.prefix(limit), id: \.libraryKey) { row in
                        Button { choose(row) } label: { heading(row, preview: true) }
                            .buttonStyle(.plain).markdownRowActions()
                            .accessibilityIdentifier("vapor.notes.open." + row.subject.id + "." + row.id)
                    }
                    if matches.count > limit {
                        VaporPageFooter("More meetings", limit: $limit, step: noteRowStep)
                    } else if let offset = page.nextOffset {
                        VaporPageFooter(search.isEmpty ? "Older notes" : "Search older notes",
                                        id: page.canAdvance(search) ? offset : nil, loading: loadingOffset != nil,
                                        error: retryPage ? "Couldn’t load older notes." : nil) {
                            guard active == nil, revision == request, loadingOffset == nil, index?.nextOffset == offset else { return }
                            loadingOffset = offset
                            retryPage = false
                            revision &+= 1
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.id(search)
        }
    }

    private func load(_ request: Int) async {
        guard !Task.isCancelled, !failed, request == revision else { return }
        do {
            if let active {
                guard opened == nil else { return }
                guard MeetingNote.validID(active) else { throw CocoaError(.coderInvalidValue) }
                let note: MeetingNote
                let expected: MeetingNote.Subject
                if let subject {
                    expected = subject
                    note = try await source.read(subject, active)
                } else if let library, let selection {
                    expected = selection.subject
                    note = try await library.read(selection)
                } else { throw CancellationError() }
                guard !Task.isCancelled, revision == request else { return }
                guard note.id == active, note.valid(for: expected, hasText: true), note.created_at != nil else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                opened = note
            } else if index == nil || loadingOffset != nil {
                let offset = loadingOffset ?? 0
                let values: [MeetingNote]
                if let library { values = try await library.page(offset: offset) }
                else if let subject { values = try await source.list(subject, offset: offset) }
                else { throw CancellationError() }
                guard !Task.isCancelled, revision == request else { return }
                var page = index ?? MeetingNoteIndex()
                try page.append(values, at: offset, paged: library != nil || source.connection != nil)
                index = page
                loadingOffset = nil
            }
        } catch {
            guard !Task.isCancelled, revision == request else { return }
            let temporary = VaporClientError.canRetryRead(error)
            if temporary, loadingOffset != nil {
                retryPage = true
            } else {
                if !temporary { index = nil }
                failed = true
            }
            loadingOffset = nil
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
            if let date = note.started_at ?? note.created_at {
                let when = Date(timeIntervalSince1970: Double(date)).formatted(date: .abbreviated, time: .shortened)
                let stamp = Text(verbatim: when)
                    .accessibilityLabel(note.started_at == nil ? "Saved" : "Started")
                    .accessibilityValue(Text(verbatim: when))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        stamp
                        Text("·").accessibilityHidden(true)
                        recordingDetails(note)
                    }.fixedSize()
                    VStack(alignment: .leading, spacing: 3) {
                        stamp
                        recordingDetails(note)
                    }.fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(VaporTheme.inkMuted)
            }
        }
        .frame(maxWidth: .infinity, minHeight: preview && source.device == .ios ? 44 : nil, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func recordingDetails(_ note: MeetingNote) -> some View {
        let device = note.source == .ios ? "iPhone" : note.source == .menu ? "Menu bar" : note.source == .terminal ? "Terminal" : "Mac"
        return HStack(spacing: 5) {
            if let duration = note.duration_secs {
                let elapsed = TranscriptMarkdown.clock(seconds: Int64(duration))
                Text(verbatim: elapsed)
                    .accessibilityLabel("Duration")
                    .accessibilityValue(Text(verbatim: elapsed))
                Text("·").accessibilityHidden(true)
            }
            Text(verbatim: device)
                .accessibilityLabel("Recorded in")
                .accessibilityValue(Text(verbatim: device))
        }
    }

    private func choose(_ note: MeetingNote?) {
        showIndex = note == nil
        selection = note
        opened = nil
        confirm = false
        loadingOffset = nil
        removalUnknown = false
        // If a read withdrew the list, only Refresh starts another request.
        if index != nil { failed = false }
        revision &+= 1
    }

    private func reload() {
        confirm = false
        opened = nil
        index = nil
        failed = false
        retryPage = false
        limit = noteRowStep
        loadingOffset = nil
        removalUnknown = false
        revision &+= 1
    }

    private func remove(_ note: MeetingNote) {
        guard !busy else { return }
        busy = true
        let request = revision
        Task {
            defer { busy = false }
            do {
                if let subject {
                    try await source.forget(subject, note.id)
                } else if let library {
                    try await library.forget(note)
                } else { throw CancellationError() }
                guard revision == request else { return }
                showIndex = true
                selection = nil
                reload()
            } catch {
                guard revision == request else { return }
                showIndex = true
                selection = nil
                reload()
                failed = true
                removalUnknown = true
            }
        }
    }
}

/// The transcript can still be active after the audio tap closes.
enum MeetingCaptureStatus: Equatable {
    case preparing, listening, finishing

    init?(recording: Bool, active: Bool, finishing: Bool) {
        if finishing { self = .finishing }
        else if recording { self = active ? .listening : .preparing }
        else { return nil }
    }

    var heading: String {
        switch self {
        case .preparing: "Preparing meeting…"
        case .listening: "Meeting · microphone"
        case .finishing: "Finishing meeting transcript…"
        }
    }

    var action: String? {
        switch self {
        case .preparing: "Cancel"
        case .listening: "Stop meeting"
        case .finishing: nil
        }
    }
}

/// The meeting has no send action. Ordinary dictation continues to belong to the prompt.
public struct MeetingControls: View {
    @Environment(\.meetingNotes) private var source
    let meeting: MeetingRecording
    let busy: Bool
    let recording: Bool
    let finishing: Bool
    let canRecord: Bool
    let start: () -> Void
    let stop: () -> Void
    @State private var reviewing = false
    @State private var browsing: MeetingNoteLibrary.Connection?
    @State private var confirming = false
    @State private var discarding = false
    @State private var copyStatus: String?
    @State private var expanded = false

    public init(meeting: MeetingRecording, busy: Bool, recording: Bool, finishing: Bool = false,
                 canRecord: Bool = true, start: @escaping () -> Void, stop: @escaping () -> Void) {
        self.meeting = meeting
        self.busy = busy
        self.recording = recording
        self.finishing = finishing
        self.canRecord = canRecord
        self.start = start
        self.stop = stop
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let status = MeetingCaptureStatus(recording: recording, active: meeting.active, finishing: finishing) {
                HStack {
                    Text(verbatim: status.heading).font(VaporFont.bold(12))
                        .accessibilityIdentifier("vapor.meeting.status")
                    Spacer()
                    if let action = status.action {
                        Button(action) { stop() }
                            .accessibilityIdentifier("vapor.meeting.stop")
                    }
                }
                Text(verbatim: String(meeting.draft.body.text.suffix(160)))
                    .font(VaporFont.reading(12)).lineLimit(2)
            } else if let browsing, let source, browsing == source.library?.connection {
                Button("Back to prompt") { self.browsing = nil }
                    .accessibilityIdentifier("vapor.notes.dismiss")
                MeetingNotesPanel(allNotes: source)
                    .frame(height: source.device == .ios ? 344 : 218)
                    .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                    .id(browsing)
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
                        .disabled(!canRecord || busy || meeting.draft.storageUnavailable)
                        .accessibilityIdentifier("vapor.meeting.start")
                }
            } else if meeting.hasWords {
                if meeting.interrupted {
                    WholePointHeight {
                        Text("Recording was interrupted. Review the transcript for gaps before saving.")
                            .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("vapor.meeting.interrupted")
                    }
                }
                Button(expanded ? "Hide unsaved meeting" : "Review unsaved meeting") { expanded.toggle() }
                if expanded {
                    VaporSmoothScrollView(wheelTargetsViewport: true) {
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
                if !busy { libraryButton }
            } else if !busy {
                VaporActionRow {
                    Button("Transcribe a meeting…") { confirming = true }
                        .accessibilityIdentifier("vapor.meeting.review")
                        .disabled(!canRecord || meeting.draft.storageUnavailable)
                    libraryButton
                }
            }
            if meeting.draft.storageUnavailable {
                Text("Couldn’t keep the transcript. Copy any words before leaving.").font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn)
            }
        }
        .font(VaporFont.regular(12))
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: source?.device != .ios))
        .onChange(of: source?.library?.connection) { _, _ in browsing = nil }
        .onChange(of: source?.visit) { _, _ in browsing = nil }
        .onChange(of: recording) { _, recording in if recording { browsing = nil } }
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
    }

    @ViewBuilder private var libraryButton: some View {
        if let connection = source?.library?.connection {
            Button("All notes") { browsing = connection }
                .accessibilityIdentifier("vapor.notes.library")
                .help(source?.device == .ios ? "Read meetings on this device for the selected computer, including meetings from removed sessions"
                      : "Read saved meetings on this Mac, including meetings from removed sessions")
        } else if source?.device == .ios {
            Text("To read saved notes, choose an online device in the prompt’s Computer menu.")
                .font(VaporFont.reading(12)).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var controls: some View {
        Button("Resume") { copyStatus = nil; confirming = true }
            .disabled(!canRecord)
            .accessibilityIdentifier("vapor.meeting.resume")
        if source != nil, !meeting.exceedsNoteLimit {
            Button("Save to Notes…") { reviewing = true }
                .accessibilityIdentifier("vapor.meeting.save")
        }
        Button("Discard…") { discarding = true }
    }
}

/// Wrapped text can end half a pixel below a whole point. The buttons under it then
/// leave the pixel grid and one can draw a pixel short of its 44-point target.
private struct WholePointHeight: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        let size = text.sizeThatFits(proposal)
        return CGSize(width: size.width, height: size.height.rounded(.up))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}
