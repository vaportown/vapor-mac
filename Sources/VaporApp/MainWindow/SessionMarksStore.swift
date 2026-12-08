import Foundation
import Observation
import VaporMacCore

/// The grid's marks for this Mac: pin, order, archive, the person's titles, and project
/// colours. Kept in `~/Library/Application Support/Vapor/session-marks.json`, never sent
/// to the daemon, so nothing here can end, rename on the host, or delete a session.
@MainActor
@Observable
final class SessionMarksStore {
    private(set) var marks: SessionMarks

    @ObservationIgnored private let url: URL?
    /// False when the file could not be read or set aside: changes then stay in memory
    /// so the file is left as it was.
    @ObservationIgnored private var writable: Bool
    @ObservationIgnored private let recorder: FlightRecorder?
    @ObservationIgnored private let now: () -> Date

    /// `url == nil` keeps everything in memory (journeys and tests).
    init(url: URL?, recorder: FlightRecorder? = nil, marks: SessionMarks = SessionMarks(), now: @escaping () -> Date = Date.init) {
        self.url = url
        self.recorder = recorder
        self.now = now
        guard let url else {
            self.marks = marks
            self.writable = false
            return
        }
        let (loaded, outcome) = SessionMarksFile.load(from: url, now: now())
        self.marks = loaded
        switch outcome {
        case .missing, .loaded:
            self.writable = true
        case .setAside(let path):
            self.writable = true
            recorder?.record(level: .warn, event: "session_marks_set_aside", detail: path)
        case .unwritable:
            self.writable = false
            recorder?.record(level: .error, event: "session_marks_unreadable", detail: url.path)
        }
    }

    /// The marks file for this app: `VAPOR_MAC_MARKS_PATH`, else Application Support.
    /// A run that may not touch the person's files gets none.
    static func fileURL(environment: [String: String], allowConnections: Bool) -> URL? {
        if let path = environment["VAPOR_MAC_MARKS_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        guard allowConnections, NSClassFromString("XCTestCase") == nil else { return nil }
        return SessionMarksFile.defaultURL()
    }

    /// Journeys draw with prepared marks. A store backed by a file refuses, so a journey
    /// can never overwrite the person's marks.
    func replaceForJourney(_ prepared: SessionMarks) {
        guard url == nil else { return }
        marks = prepared
    }

    private var nowMs: Int64 { Int64(now().timeIntervalSince1970 * 1000) }

    // MARK: - Reading

    func title(for task: TaskRecord) -> String { marks.title(for: task) ?? TaskPresentation.title(task) }
    func hasPersonTitle(_ task: TaskRecord) -> Bool { marks.title(for: task) != nil || task.hasPinnedTitle }
    func isArchived(_ task: TaskRecord) -> Bool { marks.isArchived(task) }
    func isPinned(_ task: TaskRecord) -> Bool { marks.isPinned(task) }
    func slot(for project: String) -> Int? { project.isEmpty ? nil : marks.projectColours[project]?.slot }

    // MARK: - Changing

    /// Sets the person's title, or with `nil` hands the title back to the automatic one.
    func setTitle(_ task: TaskRecord, to text: String?) {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let stamp = nowMs
        change(task, event: "session_titled") {
            $0.title = trimmed.flatMap { $0.isEmpty ? nil : PersonTitle(text: String($0.prefix(200)), setAtMs: stamp) }
        }
    }

    func setPinned(_ task: TaskRecord, _ pinned: Bool, key: String? = nil) {
        change(task, event: pinned ? "session_pinned" : "session_unpinned") {
            $0.pinned = pinned
            if let key { $0.gridKey = key }
        }
    }

    /// Hides the session from the live grid. The session keeps running and its requests
    /// still reach the menu bar and notifications.
    func archive(_ task: TaskRecord) {
        let stamp = nowMs
        change(task, event: "session_archived") { $0.archivedAtMs = stamp }
    }

    /// Returns the session to its section, at the place its key gives it.
    func unarchive(_ task: TaskRecord) {
        change(task, event: "session_unarchived") { $0.archivedAtMs = nil }
    }

    /// Writes the keys a move computed (`SessionGrid.keysForMove`).
    func applyKeys(_ keys: [String: String], tasks: [TaskRecord], pin: Bool? = nil, moved: String) {
        guard !keys.isEmpty else { return }
        let byId = Dictionary(tasks.map { ($0.hostIdentity, $0) }, uniquingKeysWith: { a, _ in a })
        var next = marks
        let stamp = nowMs
        for (subject, key) in keys {
            guard let task = byId[subject] else { continue }
            next.update(task, nowMs: stamp) {
                $0.gridKey = key
                if subject == moved, let pin { $0.pinned = pin }
            }
        }
        commit(next, event: "session_moved", detail: "\(keys.count) keys")
    }

    /// Gives projects seen for the first time a colour. Called when the session list changes.
    func noteProjects(in tasks: [TaskRecord]) {
        var colours = marks.projectColours
        guard ProjectPalette.assign(&colours, sightings: ProjectPalette.sightings(tasks), nowMs: nowMs) else { return }
        var next = marks
        next.projectColours = colours
        commit(next, event: "project_colours_assigned", detail: "\(colours.count) projects")
    }

    private func change(_ task: TaskRecord, event: String, _ body: (inout SessionMark) -> Void) {
        var next = marks
        next.update(task, nowMs: nowMs, body)
        commit(next, event: event, detail: task.hostIdentity)
    }

    private func commit(_ next: SessionMarks, event: String, detail: String) {
        guard next != marks else { return }
        marks = next
        recorder?.record(level: .info, event: event, detail: detail)
        guard writable, let url else { return }
        do {
            try SessionMarksFile.save(next, to: url)
        } catch {
            // The change holds for this run; the next change tries again.
            recorder?.record(level: .error, event: "session_marks_write_failed", detail: error.localizedDescription)
        }
    }
}
