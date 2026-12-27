// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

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
    case ready
    case failed
    case launching
    case done
    case needsYou
    case working
}

/// Tasks split into Home sections.
public struct TaskGroups: Equatable, Sendable {
    public var needsYou: [TaskRecord] = []
    public var working: [TaskRecord] = []
    public var ready: [TaskRecord] = []
    public var done: [TaskRecord] = []
    /// Short display names supplied by the SDK for this viewport and its sibling projects.
    public var projectLabels: [String: String] = [:]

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
        case .idle:
            guard task.holdsWorking else { return .ready }
            // The agent is at an empty prompt and its landing cannot go on: a failed check
            // or a refused merge is marked like a failure, where it is listed stays the same.
            return task.landing?.isStuck == true ? .failed : .working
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

    /// Prefer the automatic title, then the first prompt line, project, or folder.
    public static func title(_ task: TaskRecord) -> String {
        sessionTitle(task.title, prompt: task.prompt, project: task.project, cwd: task.cwd).display
    }

    /// Only the plain label has a character limit. Markdown needs the intact
    /// first line so a link destination survives truncation during layout.
    static func sessionTitle(_ name: String, prompt: String, project: String, cwd: String = "")
        -> (display: String, source: String) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return (title, title) }
        // A recycled card may have a whole pasted document but needs only
        // its first nonblank line. Stop scanning there. The Unicode newline
        // scalars match Character.isNewline. CRLF leaves one more empty line.
        var rest = prompt.unicodeScalars[...]
        while !rest.isEmpty {
            let end = rest.firstIndex { scalar in
                switch scalar {
                case "\n", "\r", "\u{B}", "\u{C}", "\u{85}", "\u{2028}", "\u{2029}": true
                default: false
                }
            } ?? rest.endIndex
            let first = String(rest[..<end]).trimmingCharacters(in: .whitespaces)
            if !first.isEmpty { return (String(first.prefix(80)), first) }
            rest = rest[end...].dropFirst()
        }
        let project = project.trimmingCharacters(in: .whitespacesAndNewlines)
        if !project.isEmpty { return (project, project) }
        // An empty path must not resolve to this app’s working directory.
        let folder = (cwd as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = folder.isEmpty ? "Untitled session" : folder
        return (fallback, fallback)
    }

    /// The parts of the muted line under the title: where the session runs, on what, and
    /// what it last said. A part that would repeat the title, or has nothing to say, is empty.
    public struct MetaSegments: Equatable, Sendable {
        public var place: String
        public var model: String
        public var status: String

        public var line: String {
            [place, model, status].filter { !$0.isEmpty }.joined(separator: " · ")
        }

        /// What comes before the status, from whole to nothing, for a row that keeps its
        /// status whole: the place is cut first and then the model, each down to three
        /// characters, and then they go, the place first. Each ends with the separator.
        public var leads: [String] {
            func cut(_ text: String, _ length: Int) -> String {
                text.count <= length + 1 ? text : "\(text.prefix(length))…"
            }
            func lead(_ place: String, _ model: String) -> String {
                [place, model].filter { !$0.isEmpty }.map { "\($0) · " }.joined()
            }
            let lengths = [16, 12, 8, 5, 3]
            var leads = [lead(place, model)]
            leads += lengths.map { lead(cut(place, $0), model) }
            leads += lengths.suffix(2).map { lead(cut(place, 3), cut(model, $0)) }
            leads += [lead("", cut(model, 3)), ""]
            return leads.reduce(into: []) { kept, next in
                if kept.last != next { kept.append(next) }
            }
        }
    }

    public static func metaSegments(task: TaskRecord, modelLabel: String?) -> MetaSegments {
        var place: [String] = []
        let project = task.project.trimmingCharacters(in: .whitespacesAndNewlines)
        if !project.isEmpty, project.caseInsensitiveCompare(title(task)) != .orderedSame {
            place.append(project)
        }
        if task.isTerminalSession {
            place.append("terminal")
        }
        return MetaSegments(
            place: place.joined(separator: " · "),
            model: modelLabel?.trimmingCharacters(in: .whitespaces) ?? "",
            status: statusText(task) ?? ""
        )
    }

    /// The single muted line under the title: where it runs, on what, and what it last said.
    /// Parts that would repeat the title are dropped.
    public static func metaLine(task: TaskRecord, modelLabel: String?) -> String {
        metaSegments(task: task, modelLabel: modelLabel).line
    }

    /// Where the session's pull request stands, when that is what its row reports: a request
    /// for a person outranks it, and a landing that shows nothing is not reported.
    public static func landingStatus(_ task: TaskRecord) -> String? {
        guard !task.needsYou, task.state != .failed, let landing = task.landing else { return nil }
        return landingText(landing)
    }

    // spec[impl session.grid.activity] spec[impl session.activity.no-arguments]
    static func activity(_ headline: String) -> String? {
        switch headline {
        case "Working", "Thinking", "Reading files", "Editing files", "Running commands", "Searching", "Calling tools":
            return headline
        default: return nil
        }
    }

    static let switchingLogin = "Looking for a login with room"

    /// These host states interrupt tool activity. Older hosts included a
    /// reason in the headline. Show the same public label for both formats.
    // spec[impl session.live.activity] spec[impl session.activity.no-arguments]
    static func currentActivity(_ headline: String) -> String? {
        if headline == switchingLogin || headline.hasPrefix("Switching harness: ") { return switchingLogin }
        if headline == "Compacting the conversation" { return headline }
        return activity(headline)
    }

    /// State and headline can arrive separately. Retire the host's previous
    /// status, including the older switch format with its private reason.
    package static func isActivityHeadline(_ headline: String) -> Bool {
        currentActivity(headline) != nil || headline == "Waiting for client status"
    }

    /// When an older wrapper resumes without a new activity, the headline can
    /// contain the question the person answered. Keep only host status reports.
    private static func workingStatus(_ task: TaskRecord) -> String? {
        if let label = currentActivity(task.headline) { return label }
        for prefix in ["Running on ", "Continued on "] where task.headline.hasPrefix(prefix) {
            let account = task.headline.dropFirst(prefix.count)
            if let current = task.accountId {
                return account.utf8.elementsEqual(current.utf8) ? oneLine(task.headline) : nil
            }
            // Older records can name the harness only in the headline.
            let provider = task.provider.rawValue + ":"
            if account.hasPrefix(provider), account.utf8.count > provider.utf8.count,
               account.dropFirst(provider.count).allSatisfy({ $0.isLetter || $0.isNumber || "-_.+@".contains($0) }) {
                return task.headline
            }
        }
        return nil
    }

    package static let idleStatus = "Waiting for your next message"

    /// What the task last reported, cleaned up for one line. `nil` when it adds nothing.
    public static func statusText(_ task: TaskRecord) -> String? {
        if let attention = task.attention, task.needsYou {
            let message = oneLine(attention.message)
            return message.isEmpty ? attention.kind.label : "\(attention.kind.label): \(message)"
        }
        if let text = landingStatus(task) {
            return text
        }
        // spec[impl session.live.freshness]
        // Status and headline can arrive in separate events. A previous tool
        // label would contradict Waiting, Ready or Finished until the next one.
        let headline: String
        if task.state == .working {
            headline = workingStatus(task) ?? ""
        } else if isActivityHeadline(task.headline) {
            headline = ""
        } else {
            headline = oneLine(task.headline)
        }
        switch task.state {
        case .launching:
            return headline.isEmpty ? "Launching" : headline
        case .working, .waiting:
            return headline.isEmpty ? nil : headline
        case .idle:
            return headline.isEmpty || headline == "Ready" ? idleStatus : headline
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
    /// A landing vapord only watches opens with Watching, so it never reads as a merge on the way.
    public static func landingText(_ landing: TaskLanding) -> String? {
        let detail = oneLine(landing.detail)
        let lead = "\(landing.merge ? "Landing" : "Watching") #\(landing.pr)"
        switch landing.phase {
        case .checking:
            // While it watches, vapord gives a reason only once the checks passed and no
            // merge follows: watch only, a draft, the hold label, or a merge the forge refused.
            // The refusal is said in two words so it fits the menu bar panel beside a project.
            if landing.isStuck { return "\(lead) · merge refused" }
            if !detail.isEmpty { return "\(lead) · \(detail)" }
            guard landing.checksTotal > 0 else { return lead }
            return "\(lead) · \(landing.checksPassed)/\(landing.checksTotal) checks"
        case .merging:
            return "\(lead) · merge queued"
        case .failed:
            return "\(lead) · \(detail.isEmpty ? "a check failed" : detail)"
        case .merged:
            // The reason here is a check that failed after the merge, which Merged says already.
            let afterMerge = " after the merge"
            let reason = detail.hasSuffix(afterMerge) ? String(detail.dropLast(afterMerge.count)) : detail
            return reason.isEmpty ? "Merged #\(landing.pr)" : "Merged #\(landing.pr) · \(reason)"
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
