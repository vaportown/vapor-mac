// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

/// The grid's marks for this Mac: pin, order, archive, the person's titles, and project
/// colours. Kept in `session-marks.json` (see `SessionMarksFile.location`), never sent to
/// the daemon, so nothing here can end, rename on the host, or delete a session.
///
/// This file is a stopgap: slice 13.4 replaces it with synced rows in the daemon's store.
/// Until then, two app processes may share it (a build from source beside the installed app).
/// Each change re-reads the file first when another process wrote it since, then applies
/// only this change on top and writes the whole file atomically. So neither process
/// undoes the other's earlier changes; two changes in the same instant leave the later
/// writer's file, and the other process picks that up on its next change.
@MainActor
@Observable
final class SessionMarksStore {
    private(set) var marks: SessionMarks {
        didSet { lookup = SessionMarks.Lookup(marks) }
    }
    /// One index over the marks, rebuilt when they change, so every cell's reads are
    /// dictionary lookups and never a scan of the stored marks. Observed, since views read
    /// the marks through it.
    private(set) var lookup: SessionMarks.Lookup
    /// This Mac's host id, once the local daemon has said it.
    var localHostId: String? {
        get { marks.localHostId }
        set { if marks.localHostId != newValue { marks.localHostId = newValue } }
    }
    /// Set once when the file could not be read and was moved aside, so the window can say
    /// where the old file went. Cleared when the person dismisses it.
    var setAsidePath: String?

    @ObservationIgnored private let url: URL?
    /// False when the file could not be read or set aside: changes then stay in memory
    /// so the file is left as it was.
    @ObservationIgnored private var writable: Bool
    @ObservationIgnored private let recorder: FlightRecorder?
    @ObservationIgnored private var now: () -> Date
    /// The file as this process last read or wrote it.
    @ObservationIgnored private var knownStamp: String?

    /// `url == nil` keeps everything in memory (renders, journeys, and tests).
    init(url: URL?, recorder: FlightRecorder? = nil, marks: SessionMarks = SessionMarks(), now: @escaping () -> Date = Date.init) {
        self.url = url
        self.recorder = recorder
        self.now = now
        guard let url else {
            self.marks = marks
            self.lookup = SessionMarks.Lookup(marks)
            self.writable = false
            return
        }
        let (loaded, outcome) = SessionMarksFile.load(from: url, now: now())
        self.marks = loaded
        self.lookup = SessionMarks.Lookup(loaded)
        self.knownStamp = SessionMarksFile.stamp(of: url)
        switch outcome {
        case .missing, .loaded:
            self.writable = true
        case .setAside(let path):
            self.writable = true
            self.setAsidePath = path
            recorder?.record(level: .warn, event: "session_marks_set_aside", detail: path)
        case .unwritable:
            self.writable = false
            recorder?.record(level: .error, event: "session_marks_unreadable", detail: url.path)
        }
    }

    /// The file this store reads and writes; nil when it keeps its marks in memory.
    var fileURL: URL? { url }

    /// The marks file for this run of the app: none for a render, a journey, or a test.
    nonisolated static func appURL(arguments: [String] = CommandLine.arguments,
                       environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        SessionMarksFile.location(arguments: arguments, environment: environment,
                                  isTesting: NSClassFromString("XCTestCase") != nil,
                                  defaultURL: { SessionMarksFile.defaultURL() })
    }

    /// Renders draw with prepared marks and a fixed clock, so every render of a fixture
    /// gives the same colours. A store backed by a file refuses.
    func replaceForJourney(_ prepared: SessionMarks, now fixed: Date? = nil) {
        guard url == nil else { return }
        var prepared = prepared
        prepared.localHostId = marks.localHostId
        marks = prepared
        if let fixed { now = { fixed } }
    }

    private var nowMs: Int64 { Int64(now().timeIntervalSince1970 * 1000) }

    // MARK: - Reading

    func title(for task: TaskRecord) -> String { lookup.title(for: task) ?? TaskPresentation.title(task) }
    func personTitle(for task: TaskRecord) -> String? { lookup.title(for: task) }
    func hasPersonTitle(_ task: TaskRecord) -> Bool { lookup.title(for: task) != nil || task.hasPinnedTitle }
    func isArchived(_ task: TaskRecord) -> Bool { lookup.isArchived(task) }
    func isPinned(_ task: TaskRecord) -> Bool { lookup.isPinned(task) }
    func slot(for project: String) -> Int? { project.isEmpty ? nil : marks.projectColours[project]?.slot }

    // MARK: - Changing

    /// Sets the person's title, or with `nil` hands the title back to the automatic one.
    func setTitle(_ task: TaskRecord, to text: String?) {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let stamp = nowMs
        change(event: "session_titled", detail: task.hostIdentity) {
            $0.update(task, nowMs: stamp) {
                $0.title = trimmed.flatMap { $0.isEmpty ? nil : PersonTitle(text: String($0.prefix(200)), setAtMs: stamp) }
            }
        }
    }

    /// spec[impl session.archive.reversible]
    /// Hides the session from the live grid. The session keeps running and its requests
    /// still reach the menu bar and notifications.
    func archive(_ task: TaskRecord) {
        let stamp = nowMs
        change(event: "session_archived", detail: task.hostIdentity) {
            $0.update(task, nowMs: stamp) { $0.archivedAtMs = stamp }
        }
    }

    /// Returns the session to its section, at the place its key gives it.
    func unarchive(_ task: TaskRecord) {
        let stamp = nowMs
        change(event: "session_unarchived", detail: task.hostIdentity) {
            $0.update(task, nowMs: stamp) { $0.archivedAtMs = nil }
        }
    }

    /// Writes a move, pin, or unpin computed by `SessionGrid`.
    func apply(_ grid: GridChange, tasks: [TaskRecord]) {
        let byId = Dictionary(tasks.map { ($0.hostIdentity, $0) }, uniquingKeysWith: { a, _ in a })
        let stamp = nowMs
        let event = grid.pinned == true ? "session_pinned" : grid.pinned == false ? "session_unpinned" : "session_moved"
        change(event: event, detail: "\(grid.subject) \(grid.keys.count) keys") { next in
            for (subject, key) in grid.keys {
                guard let task = byId[subject] else { continue }
                next.update(task, nowMs: stamp) { $0.gridKey = key }
            }
            if let task = byId[grid.subject], grid.clearsKey || grid.pinned != nil {
                next.update(task, nowMs: stamp) {
                    if grid.clearsKey { $0.gridKey = nil }
                    if let pinned = grid.pinned { $0.pinned = pinned }
                }
            }
        }
    }

    /// Gives projects seen for the first time a colour. Called when the session list changes.
    func noteProjects(in tasks: [TaskRecord]) {
        let sightings = ProjectPalette.sightings(tasks)
        let stamp = nowMs
        var colours = marks.projectColours
        guard ProjectPalette.assign(&colours, sightings: sightings, nowMs: stamp) else { return }
        change(event: "project_colours_assigned", detail: "\(sightings.count) projects") {
            ProjectPalette.assign(&$0.projectColours, sightings: sightings, nowMs: stamp)
        }
    }

    /// Applies one change to the newest marks: the file's, when another process wrote it
    /// after this one last did.
    private func change(event: String, detail: String, _ body: (inout SessionMarks) -> Void) {
        var base = marks
        if writable, let url, SessionMarksFile.stamp(of: url) != knownStamp {
            let (onDisk, outcome) = SessionMarksFile.load(from: url, now: now())
            switch outcome {
            case .loaded:
                base = onDisk
                base.localHostId = marks.localHostId
            case .missing: break
            case .setAside(let path):
                setAsidePath = path
                recorder?.record(level: .warn, event: "session_marks_set_aside", detail: path)
            case .unwritable:
                writable = false
                recorder?.record(level: .error, event: "session_marks_unreadable", detail: url.path)
            }
        }
        var next = base
        body(&next)
        guard next != base else {
            if base != marks { marks = base }
            return
        }
        marks = next
        recorder?.record(level: .info, event: event, detail: detail)
        guard writable, let url else { return }
        do {
            try SessionMarksFile.save(next, to: url)
            knownStamp = SessionMarksFile.stamp(of: url)
        } catch {
            // The change holds for this run; the next change tries again.
            recorder?.record(level: .error, event: "session_marks_write_failed", detail: error.localizedDescription)
        }
    }
}
