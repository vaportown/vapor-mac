import Foundation

/// Where a task is listed on Home, in display order.
public enum TaskSection: String, CaseIterable, Equatable, Hashable, Sendable {
    /// Stopped on a request only a person can answer.
    case needsYou
    /// Launching or running.
    case working
    /// At an empty prompt, waiting for the next instruction.
    case ready
    /// Finished, failed, or its pane was closed: the browsable history of old sessions.
    case done

    public var title: String {
        switch self {
        case .needsYou: return "Needs you"
        case .working: return "Working"
        case .ready: return "Ready"
        case .done: return "Closed"
        }
    }
}

/// The status mark drawn at the start of a task row.
public enum TaskMark: String, Codable, Equatable, Hashable, Sendable {
    case needsYou
    case launching
    case working
    case ready
    case done
    case failed
}

/// Tasks split into Home sections.
public struct TaskGroups: Equatable, Sendable {
    public var needsYou: [TaskRecord] = []
    public var working: [TaskRecord] = []
    public var ready: [TaskRecord] = []
    public var done: [TaskRecord] = []

    public init() {}

    public func tasks(in section: TaskSection) -> [TaskRecord] {
        switch section {
        case .needsYou: return needsYou
        case .working: return working
        case .ready: return ready
        case .done: return done
        }
    }

    /// Sessions that are still alive, in any state.
    public var activeCount: Int {
        needsYou.count + working.count + ready.count
    }
}

/// The control a session row offers on hover: a working session can only be stopped, an
/// open one can be closed (its Rex pane too), and a closed one has neither.
public enum TaskRowControl: Equatable, Sendable {
    case stop
    case close

    /// How long a control must have stayed the same before a click on it counts. Stop and
    /// Close share one spot, and a session that stops working just before the click lands
    /// must not have its pane closed by a click meant for Stop.
    public static let settleSeconds: TimeInterval = 0.8

    public static func acceptsClick(controlChangedAt: Date?, now: Date = Date()) -> Bool {
        guard let changed = controlChangedAt else { return true }
        return now.timeIntervalSince(changed) >= settleSeconds
    }

    public static func control(for task: TaskRecord) -> TaskRowControl? {
        // Both act on the session's pane, so a session outside Rex gets neither. A Mission
        // session's pane belongs to its Mission.
        guard !(task.rexBlock ?? "").isEmpty, !task.id.hasPrefix("mission-") else { return nil }
        switch task.state {
        case .launching, .working: return .stop
        case .waiting, .idle: return .close
        case .exited, .failed, .unknown: return nil
        }
    }
}

/// Pure, testable rules for how a task is titled, grouped and summarized in one line.
public enum TaskPresentation {
    /// Most `done` rows shown before the rest are folded away.
    public static let recentLimit = 5

    public static func section(for task: TaskRecord) -> TaskSection {
        if task.needsYou {
            return .needsYou
        }
        switch task.state {
        case .launching, .working:
            return .working
        case .waiting:
            // A daemon that does not say why a task waits cannot vouch that it needs a
            // person, so the task stays with the running ones instead of raising the alarm.
            return .working
        case .idle:
            // The agent is at an empty prompt, but its pull request is on the way to merging.
            return task.holdsWorking ? .working : .ready
        case .exited, .failed, .unknown:
            return .done
        }
    }

    public static func mark(for task: TaskRecord) -> TaskMark {
        if task.needsYou {
            return .needsYou
        }
        switch task.state {
        case .launching: return .launching
        case .working, .waiting: return .working
        case .idle: return task.holdsWorking ? .working : .ready
        case .exited, .unknown: return .done
        case .failed: return .failed
        }
    }

    /// What a row flashes on: its mark, and the landing phase while one shows on the row.
    /// The checks count is left out, so a check passing updates the line without a flash.
    public static func changeSignal(for task: TaskRecord) -> String {
        let mark = mark(for: task).rawValue
        guard !task.needsYou, let landing = task.landing, landingText(landing) != nil else { return mark }
        return "\(mark)/\(landing.phase.rawValue)"
    }

    /// Groups tasks by section. Needs-you is ordered oldest request first (the one waiting
    /// longest is on top); the rest keep the incoming order (most recently updated first).
    public static func groups(_ tasks: [TaskRecord]) -> TaskGroups {
        var groups = TaskGroups()
        for task in tasks {
            switch section(for: task) {
            case .needsYou: groups.needsYou.append(task)
            case .working: groups.working.append(task)
            case .ready: groups.ready.append(task)
            case .done: groups.done.append(task)
            }
        }
        groups.needsYou.sort(by: waitedLonger)
        return groups
    }

    /// Moves sessions whose pull request is landing from Ready to the front of Working.
    /// The pinned Rust core lists every session at an empty prompt as ready.
    public static func rehomeLanding(_ groups: TaskGroups) -> TaskGroups {
        let held = groups.ready.filter(\.holdsWorking)
        guard !held.isEmpty else { return groups }
        var groups = groups
        groups.ready.removeAll(where: \.holdsWorking)
        groups.working.insert(contentsOf: held, at: 0)
        return groups
    }

    /// Orders needs-you tasks by how long they have been waiting, longest first.
    public static func waitedLonger(_ lhs: TaskRecord, _ rhs: TaskRecord) -> Bool {
        let lhsSince: UInt64 = lhs.attention?.sinceSecs ?? 0
        let rhsSince: UInt64 = rhs.attention?.sinceSecs ?? 0
        if lhsSince != rhsSince {
            return lhsSince < rhsSince
        }
        return lhs.id < rhs.id
    }

    /// What the row is called: the task's title, else the first line of its prompt, else
    /// the folder it runs in.
    public static func title(_ task: TaskRecord) -> String {
        let title = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty {
            return title
        }
        let firstLine = task.prompt
            .split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        if !firstLine.isEmpty {
            return String(firstLine.prefix(80))
        }
        let project = task.project.trimmingCharacters(in: .whitespacesAndNewlines)
        if !project.isEmpty {
            return project
        }
        let folder = URL(fileURLWithPath: task.cwd).lastPathComponent
        return folder.isEmpty ? "Untitled session" : folder
    }

    /// The single muted line under the title: where it runs, on what, and what it last said.
    /// Parts that would repeat the title are dropped.
    public static func metaLine(task: TaskRecord, modelLabel: String?) -> String {
        var parts: [String] = []
        let shownTitle = title(task)

        let project = task.project.trimmingCharacters(in: .whitespacesAndNewlines)
        if !project.isEmpty, project.caseInsensitiveCompare(shownTitle) != .orderedSame {
            parts.append(project)
        }
        if task.isTerminalSession {
            parts.append("terminal")
        }
        if let modelLabel = modelLabel?.trimmingCharacters(in: .whitespaces), !modelLabel.isEmpty {
            parts.append(modelLabel)
        }
        if let status = statusText(task) {
            parts.append(status)
        }
        return parts.joined(separator: " · ")
    }

    /// What the task last reported, cleaned up for one line. `nil` when it adds nothing.
    public static func statusText(_ task: TaskRecord) -> String? {
        if let attention = task.attention, task.needsYou {
            let message = oneLine(attention.message)
            return message.isEmpty ? attention.kind.label : "\(attention.kind.label): \(message)"
        }
        if let landing = task.landing, let text = landingText(landing) {
            return text
        }
        let headline = oneLine(task.headline)
        switch task.state {
        case .launching:
            return headline.isEmpty ? "Launching" : headline
        case .working, .waiting:
            return headline.isEmpty ? nil : headline
        case .idle:
            return headline.isEmpty || headline == "Ready" ? "Waiting for your next message" : headline
        case .failed:
            return headline.isEmpty ? "Failed" : headline
        case .exited:
            return headline.isEmpty || headline.hasPrefix("Exited with status 0") ? "Finished" : headline
        case .unknown(let raw):
            return headline.isEmpty ? raw : headline
        }
    }

    /// Where the session's pull request stands. `nil` for a landing that was given up on or
    /// is in a phase this build does not know, so the row says what the session last did.
    public static func landingText(_ landing: TaskLanding) -> String? {
        let detail = oneLine(landing.detail)
        switch landing.phase {
        case .checking:
            // While it watches, vapord gives a reason only once the checks passed and no
            // merge follows: watch only, a draft, the hold label, or a merge the forge refused.
            if !detail.isEmpty { return "Landing #\(landing.pr) · \(detail)" }
            guard landing.checksTotal > 0 else { return "Landing #\(landing.pr)" }
            return "Landing #\(landing.pr) · \(landing.checksPassed)/\(landing.checksTotal) checks"
        case .merging:
            return "Landing #\(landing.pr) · merge queued"
        case .failed:
            return "Landing #\(landing.pr) · \(detail.isEmpty ? "a check failed" : detail)"
        case .merged:
            // The reason here is a check that failed after the merge.
            return detail.isEmpty ? "Merged #\(landing.pr)" : "Merged #\(landing.pr) · \(detail)"
        case .advisory:
            return "Merged #\(landing.pr) · checks running"
        case .abandoned, .unknown:
            return nil
        }
    }

    /// Collapses whitespace and newlines so a multi-line message fits one truncated line.
    public static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
    }

    /// Title for a section header, with its count when there is more than one row.
    public static func header(for section: TaskSection, count: Int) -> String {
        count > 1 ? "\(section.title) · \(count)" : section.title
    }

    /// Short text for the menu bar badge: the number, capped so the item never grows wide.
    public static func badgeText(count: Int) -> String {
        count > 9 ? "9+" : String(max(count, 0))
    }

    /// Spoken/tooltip description of the menu bar item.
    public static func badgeDescription(_ badge: PoolBadgeState) -> String {
        switch badge {
        case .offline:
            return "Vapor: not connected"
        case .healthy:
            return "Vapor"
        case .needsYou(let count):
            return count == 1 ? "Vapor: 1 session needs you" : "Vapor: \(count) sessions need you"
        }
    }
}
