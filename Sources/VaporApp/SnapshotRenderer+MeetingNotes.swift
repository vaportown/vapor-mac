// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

private struct MeetingControlFixture: View {
    let capture: MeetingRecording
    static let began = Date(timeIntervalSince1970: 1_765_000_600)
    @State private var finishing = false
    var body: some View {
        MeetingControls(meeting: capture, busy: capture.active, recording: capture.active && !finishing,
                        finishing: capture.active && finishing, start: {
            finishing = false
            capture.begin(Self.began)
            capture.receive("Discussed")
            capture.receive("Discussed the release plan.")
        }, stop: { finishing = true })
    }
}

extension SnapshotRenderer {
    // spec[verify app.notes.save] spec[verify app.notes.open]
    static func renderMeetingNotes(in folder: URL) throws -> [String] {
        let session = TaskRecord(id: "debrief", prompt: "Review the launch", title: "Debrief", provider: .codex,
            cwd: "/example", project: "demo", rexSession: "shell", sessionId: "wrapper", state: .working,
            headline: "Reading files", createdAtSecs: 1, updatedAtSecs: 2)
        let scope = FieldSubject(kind: .session, id: session.id, host: "demo", project: session.project)
        guard let destination = MeetingNoteSource.Destination(session, scope: scope) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let draft = CurrentPromptDraft()
        draft.appendSpeech("First recording", id: UUID())
        draft.edit(text: draft.body.text + "\n\nPrivate instructions\n\n")
        let id = UUID()
        let text = "We agreed to test reconnect in both tunnels.\n\nSam will review the screenshots tomorrow."
        draft.appendSpeech(text, id: id)
        draft.recordTiming(.init(start: Date(timeIntervalSince1970: 1_765_000_600),
                                 end: Date(timeIntervalSince1970: 1_765_004_809)), for: id)
        let prior = draft.body
        @MainActor final class Receipt {
            var note: MeetingNote?
            var attempts = 0
            var offsets: [Int] = []
        }
        let receipt = Receipt()
        let service = MeetingNoteSource(device: .menu, sessions: { [destination] }, save: { note, selection in
            guard selection.matches(destination), note.transcript == text, note.id == id.uuidString.lowercased(),
                  note.duration_secs == 4209, receipt.note == nil || receipt.note == note else {
                throw CocoaError(.fileReadCorruptFile)
            }
            receipt.note = note
            receipt.attempts += 1
            if receipt.attempts == 1 { throw MeetingNoteSource.Failure.savedWithoutTab }
        }, list: { _ in [] }, read: { subject, key in
            guard var note = receipt.note, note.subject == subject, note.id == key else { throw CancellationError() }
            note.created_at = 1_765_004_811
            return note
        }, forget: { _, _ in throw CancellationError() })
        let paths = ["review", "retry", "open", "retry-complete", "captured", "confirmation",
                     "library", "recovered", "changed", "library-retry", "library-continued", "finishing",
                     "phone-library", "phone-recovered", "phone-withdrawn"].map {
            folder.appendingPathComponent("notes-" + $0 + ".png")
        }
        let size = NSSize(width: 364, height: 332)
        let review = TranscriptActions(draft: draft, recording: nil)
            .environment(\.meetingNotes, service).padding(14)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(VaporTheme.panelBg).preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        let recording = MeetingControlFixture(capture: draft.meeting)
            .environment(\.meetingNotes, service).padding(14)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(VaporTheme.panelBg).preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        try renderPNG(view: recording, to: paths[4], size: size) { host in
            @MainActor func press(_ id: String) throws {
                let control = try element(in: host, id: "vapor.meeting." + id, enabled: true)
                guard control.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            }
            try press("review")
            _ = try element(in: host, id: "vapor.meeting.start", enabled: true)
            try writePNG(host, to: paths[5], size: size)
            try press("start")
            try press("stop")
            _ = try element(in: host, text: "Finishing meeting transcript…")
            try rejectChapterText(["Stop meeting", "Meeting · microphone"], in: host)
            try writePNG(host, to: paths[11], size: size)
            draft.meeting.finish(MeetingControlFixture.began.addingTimeInterval(4209))
            _ = try element(in: host, id: "vapor.meeting.resume", enabled: true)
            guard prior == draft.body, draft.meeting.draft.body.text == "Discussed the release plan." else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        try renderPNG(view: review, to: paths[3], size: size) { host in
            @MainActor func press(_ id: String) throws {
                let control = try element(in: host, id: "vapor.notes." + id, enabled: true)
                guard control.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            }
            try press("review")
            try press("session.debrief")
            _ = try element(in: host, id: "vapor.notes.save", enabled: true)
            try writePNG(host, to: paths[0], size: size)
            try press("save")
            _ = try element(in: host, text: "Retry save and open")
            try writePNG(host, to: paths[1], size: size)
            try press("save")
            _ = try element(in: host, id: "vapor.notes.review", enabled: true)
            guard receipt.attempts == 2, prior == draft.body else { throw CocoaError(.fileReadCorruptFile) }
        }
        let panel = MeetingNotesPanel(source: service, subject: destination.subject, target: id.uuidString.lowercased())
            .frame(width: size.width, height: size.height).background(VaporTheme.panelBg)
            .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        try renderPNG(view: panel, to: paths[2], size: size) { host in
            _ = try element(in: host, text: "Meeting")
            _ = try element(in: host, text: "1:10:09")
            try rejectChapterText(["Private instructions", "First recording"], in: host)
        }
        // spec[verify writing.meeting.recovery]
        // The saved note remains. No live session or panel can provide it.
        guard var saved = receipt.note else { throw CocoaError(.fileReadCorruptFile) }
        saved.created_at = 1_765_004_811
        let original = saved
        let recent = (1...100).reversed().map { day in
            var row = MeetingNote(subject: original.subject, id: UUID(), title: "Design review \(day)",
                                  transcript: "Synthetic recording", source: .menu, timing: nil)
            row.created_at = 1_765_004_811 + UInt64(day) * 3600
            return row.indexEntry
        }
        struct Request: Decodable { let offset: Int }
        struct Page: Encodable { let notes: [MeetingNote] }
        var noSessions = MeetingNoteSource(device: .menu, sessions: { [] }, save: { _, _ in throw CancellationError() },
            list: { _ in throw CancellationError() }, read: { _, _ in throw CancellationError() },
            forget: { _, _ in throw CancellationError() })
        noSessions.library = MeetingNoteLibrary(connection: .init(host: "demo", generation: 1),
                                                isCurrent: { true }, run: { action, data in
            switch action {
            case .library:
                let offset = try JSONDecoder().decode(Request.self, from: data).offset
                receipt.offsets.append(offset)
                if receipt.offsets == [0, 100] { throw URLError(.networkConnectionLost) }
                guard [0, 100].contains(offset) else { throw CocoaError(.fileReadCorruptFile) }
                return try JSONEncoder().encode(Page(notes: offset == 0 ? recent : [original.indexEntry]))
            case .read:
                guard receipt.note != nil else { throw CocoaError(.fileNoSuchFile) }
                return try JSONEncoder().encode(original)
            case .forget: throw CancellationError()
            }
        })
        let narrow = NSSize(width: 312, height: 332)
        let archive = MeetingControlFixture(capture: draft.meeting)
            .environment(\.meetingNotes, noSessions).padding(14)
            .frame(width: narrow.width, height: narrow.height, alignment: .topLeading)
            .background(VaporTheme.panelBg).preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        try renderPNG(view: archive, to: paths[8], size: narrow) { host in
            @MainActor func press(_ id: String) throws {
                let control = try element(in: host, id: "vapor.notes." + id, enabled: true)
                guard control.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            }
            try press("library")
            _ = try element(in: host, id: "vapor.notes.open.debrief." + recent[0].id, inScroll: true, enabled: true)
            try writePNG(host, to: paths[6], size: narrow)
            try scrollNoteLibrary(in: host, until: { receipt.offsets.count >= 2 })
            let retry = try element(in: host, text: "Retry", inScroll: true, enabled: true)
            try writePNG(host, to: paths[9], size: narrow)
            guard receipt.offsets == [0, 100], retry.accessibilityPerformPress?() == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try scrollNoteLibrary(in: host, until: { receipt.offsets.count >= 3 })
            _ = try element(in: host, id: "vapor.notes.open.debrief." + original.id, inScroll: true, enabled: true)
            guard receipt.offsets == [0, 100, 100] else { throw CocoaError(.fileReadCorruptFile) }
            try writePNG(host, to: paths[10], size: narrow)
            try press("open.debrief." + original.id)
            _ = try element(in: host, text: "Forget…")
            try rejectChapterText(["Private instructions", "First recording"], in: host)
            try writePNG(host, to: paths[7], size: narrow)
            receipt.note = nil
            try press("refresh")
            _ = try element(in: host, text: "This note isn’t available. Check All notes or refresh.")
            try rejectChapterText(["Meeting", "Private instructions", text], in: host)
            guard prior == draft.body, draft.meeting.draft.body.text == "Discussed the release plan." else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        try renderDeviceNotes(subject: original.subject, paths: Array(paths.suffix(3)))
        return paths.map(\.path)
    }

    /// Exercise the shared phone reader offscreen, using a throwaway encrypted
    /// store. No real account, microphone, connected Mac or session is needed.
    static func renderDeviceNotes(subject: MeetingNote.Subject, paths: [URL]) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = DeviceMeetingNotes(root: directory)
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.example")!, token: "fixture")
        let start = MeetingControlFixture.began
        let entry = MeetingNote(subject: subject, id: UUID(), title: "Planning call",
                                transcript: "Sam will review the release plan.", source: .ios,
                                timing: .init(start: start, end: start.addingTimeInterval(3720)))
        @MainActor final class Visit { var saved = false; var current = true }
        let visit = Visit()
        let seed = Task {
            try await device.save(entry, mode: mode)
            visit.saved = true
        }
        defer { seed.cancel() }
        let end = ContinuousClock.now + .seconds(4)
        while !visit.saved && ContinuousClock.now < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        guard visit.saved else { throw CocoaError(.fileWriteUnknown) }
        var source = MeetingNoteSource(device: .ios, visit: UUID(), sessions: { [] },
            save: { _, _ in throw CancellationError() }, list: { _ in throw CancellationError() },
            read: { _, _ in throw CancellationError() }, forget: { _, _ in throw CancellationError() })
        source.includeDeviceLibrary(host: subject.host_id, mode: mode, storage: device) { visit.current }
        let size = NSSize(width: 320, height: 420)
        let phone = MeetingControlFixture(capture: CurrentPromptDraft().meeting)
            .environment(\.meetingNotes, source).padding(12)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(VaporTheme.panelBg).preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        try renderPNG(view: phone, to: paths[2], size: size) { host in
            @MainActor func press(_ id: String) throws {
                let control = try element(in: host, id: "vapor.notes." + id, enabled: true)
                guard control.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            }
            try press("library")
            _ = try element(in: host, id: "vapor.notes.open." + subject.id + "." + entry.id, inScroll: true, enabled: true)
            try writePNG(host, to: paths[0], size: size)
            try press("open." + subject.id + "." + entry.id)
            _ = try element(in: host, text: "Forget…")
            try writePNG(host, to: paths[1], size: size)
            visit.current = false
            try press("refresh")
            _ = try element(in: host, text: "This note isn’t available. Check All notes or refresh.")
            try rejectChapterText([entry.title, entry.transcript ?? ""], in: host)
        }
    }

    // Scroll the real clip again as each local group expands. Stop after the
    // requested offset arrives and the footer has settled in the viewport.
    static func scrollNoteLibrary(in host: NSView, until loaded: () -> Bool) throws {
        @MainActor func find(_ view: NSView) -> VaporOverlayScrollView? {
            if let scroll = view as? VaporOverlayScrollView { return scroll }
            for child in view.subviews {
                if let match = find(child) { return match }
            }
            return nil
        }
        guard let list = find(host), let document = list.documentView else { throw CocoaError(.fileReadCorruptFile) }
        let deadline = ContinuousClock.now + .seconds(4)
        let clip = list.contentView
        var settled = 0
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            let bottom = max(0, document.bounds.height - clip.bounds.height)
            if loaded(), abs(clip.bounds.minY - bottom) < 1 {
                settled += 1
                if settled == 3 { return }
            } else {
                settled = 0
                clip.scroll(to: NSPoint(x: 0, y: bottom))
                list.reflectScrolledClipView(clip)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        throw CocoaError(.fileReadCorruptFile)
    }
}
#endif
