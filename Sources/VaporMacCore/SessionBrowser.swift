// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation

/// The session list in the main window: what a search matches, where the keyboard moves the
/// selection, and which session is selected when the list changes under it.
public enum SessionBrowser {
    /// Match the desktop's shortest distinguishing folder suffix for
    /// repeated titles. Group and sort only for display. A label or a
    /// shortened ID can never select a session or change its order.
    public static func rowContexts(_ tasks: [TaskRecord]) -> [String: String] {
        var result: [String: String] = [:]
        let titles = Dictionary(grouping: tasks, by: TaskPresentation.title)
        for matches in titles.values where matches.count > 1 {
            let folders = Dictionary(grouping: matches) { task -> [Substring] in
                let parts = task.cwd.split(separator: "/")
                // Never expand the local account name on a phone.
                if task.cwd.first == "/", parts.first == "Users" || parts.first == "home" {
                    return Array(parts.dropFirst(2))
                }
                return parts
            }
            let ordered = folders.keys.sorted { $0.reversed().lexicographicallyPrecedes($1.reversed()) }
            for (index, path) in ordered.enumerated() {
                func shared(_ neighbor: Int) -> Int {
                    guard ordered.indices.contains(neighbor) else { return 0 }
                    return zip(path.reversed(), ordered[neighbor].reversed()).prefix(while: { $0.0 == $0.1 }).count
                }
                let count = 1 + max(shared(index - 1), shared(index + 1))
                let folder = path.suffix(count).joined(separator: "/")
                guard let rows = folders[path] else { continue }
                if rows.count == 1, !folder.isEmpty, let row = rows.first {
                    result[row.hostIdentity] = folder
                    continue
                }
                // Keep a readable discriminator even when two computers
                // reused the same short local ID. Do not show host IDs.
                let prefixes = Dictionary(grouping: rows, by: { String($0.id.prefix(8)) })
                for (prefix, tied) in prefixes {
                    for (id, matches) in Dictionary(grouping: tied, by: \.id) {
                        let stable = matches.sorted { $0.hostIdentity < $1.hostIdentity }
                        let name = tied.count > matches.count ? id : prefix
                        for (offset, task) in stable.enumerated() {
                            let code = stable.count > 1 ? "\(name) #\(offset + 1)" : name
                            result[task.hostIdentity] = [task.provider.displayName, folder, code]
                                .filter { !$0.isEmpty }.joined(separator: " · ")
                        }
                    }
                }
            }
        }
        return result
    }

    /// Sessions in the order they are listed: needs you, working, ready, then recent.
    public static func ordered(_ groups: TaskGroups) -> [TaskRecord] {
        groups.needsYou + groups.working + groups.ready + groups.done
    }

    /// Sessions matching every word of `query`, in any of the places a person might
    /// remember a session by. An empty query matches everything.
    public static func filter(_ tasks: [TaskRecord], query: String) -> [TaskRecord] {
        let words = query
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !words.isEmpty else { return tasks }
        return tasks.filter { task in
            let haystack = [
                TaskPresentation.title(task),
                task.prompt,
                task.project,
                task.cwd,
                task.headline,
                task.attention?.message ?? "",
                task.attention?.kind.label ?? "",
                task.accountId ?? "",
                task.provider.displayName,
                task.model ?? "",
            ]
            .joined(separator: "\n")
            .lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
    }

    /// The selection after an arrow key. With nothing selected, down picks the first row
    /// and up the last. The selection stops at either end.
    public static func move(selection: String?, by delta: Int, in ordered: [TaskRecord]) -> String? {
        move(selection: selection, by: delta, among: ordered.map(\.hostIdentity))
    }

    /// The same over row keys, for a list that also holds rows that are not sessions.
    public static func move(selection: String?, by delta: Int, among ordered: [String]) -> String? {
        guard !ordered.isEmpty else { return nil }
        guard let selection, let index = ordered.firstIndex(of: selection) else {
            return delta >= 0 ? ordered.first : ordered.last
        }
        return ordered[min(max(index + delta, 0), ordered.count - 1)]
    }

    /// The selection to show for the current list. A selection that is still listed stays,
    /// whatever section it moved to. One that is gone gives way to the row that took its
    /// place, so the eye does not have to travel; with no earlier position, the first row.
    /// `queryChanged` says the list changed because the filter text did. A selection the
    /// new query hides then moves to the first match, the one a search is expected to
    /// offer, rather than to whatever row sits where the old one was.
    public static func resolveSelection(
        current: String?,
        previousOrder: [String],
        ordered: [TaskRecord],
        queryChanged: Bool = false
    ) -> String? {
        guard !ordered.isEmpty else { return nil }
        if let current, ordered.contains(where: { $0.hostIdentity == current }) {
            return current
        }
        if queryChanged {
            return ordered.first?.hostIdentity
        }
        if let current, let oldIndex = previousOrder.firstIndex(of: current) {
            return ordered[min(oldIndex, ordered.count - 1)].hostIdentity
        }
        return ordered.first?.hostIdentity
    }
}

/// One labelled fact about a session, for the detail pane.
public struct SessionFact: Equatable, Sendable, Identifiable {
    public let label: String
    public let value: String
    /// The full text when `value` was shortened for display.
    public let detail: String?

    public var id: String { label }

    public init(label: String, value: String, detail: String? = nil) {
        self.label = label
        self.value = value
        self.detail = detail
    }
}

public enum SessionFacts {
    /// What is worth knowing about where and how a session runs, in reading order. Empty
    /// values are left out rather than shown as blanks.
    public static func facts(
        task: TaskRecord,
        accountLabel: String?,
        modelLabel: String?,
        hostName: String?,
        homeDirectory: String?,
        nowSecs: UInt64
    ) -> [SessionFact] {
        var facts: [SessionFact] = []
        func add(_ label: String, _ value: String?, detail: String? = nil) {
            let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            facts.append(SessionFact(label: label, value: trimmed, detail: detail))
        }

        add("Project", task.project)
        add("Folder", abbreviate(path: task.cwd, home: homeDirectory), detail: task.cwd)
        add("Mac", hostName)
        let client = [task.provider.displayName, modelLabel]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        add("Client", client)
        add("Harness", accountLabel ?? task.accountId)
        add("Runs in", location(task))
        add("Started", ago(task.createdAtSecs, nowSecs: nowSecs))
        if task.updatedAtSecs > task.createdAtSecs {
            add("Last change", ago(task.updatedAtSecs, nowSecs: nowSecs))
        }
        return facts
    }

    public static func hasPrompt(_ task: TaskRecord) -> Bool {
        task.prompt.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    /// The heading remains selectable when it contains the whole prompt.
    public static func distinctPrompt(_ task: TaskRecord, title: String) -> String? {
        guard hasPrompt(task), !task.prompt.utf8.elementsEqual(title.utf8) else { return nil }
        return task.prompt
    }

    /// A window label alone does not identify a Rex session.
    public static func hasRex(_ task: TaskRecord) -> Bool {
        !task.rexSession.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || task.rexBlock?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    public static func rexPath(_ task: TaskRecord) -> String? {
        guard hasRex(task) else { return nil }
        return [task.rexSession, task.rexWindow, task.rexBlock]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
    }

    /// The project chip and the Rex path often start with the same name.
    /// Keep the distinct window label in a list, and the full path in detail.
    public static func rowLocation(_ task: TaskRecord, showingProject: Bool) -> String? {
        guard hasRex(task) else { return nil }
        let projectShown = showingProject && !task.project.isEmpty
        if task.rexSession.hasPrefix("session:") {
            guard !projectShown else { return nil }
            let name = task.project.isEmpty ? (task.cwd as NSString).lastPathComponent : task.project
            return name.isEmpty ? nil : name
        }
        let session = task.rexSession.trimmingCharacters(in: .whitespacesAndNewlines)
        let window = task.rexWindow?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if session.isEmpty || (projectShown && session == task.project) {
            return window.isEmpty ? nil : window
        }
        return window.isEmpty ? session : "\(session) / \(window)"
    }

    /// Where the session's terminal runs.
    public static func location(_ task: TaskRecord) -> String {
        guard hasRex(task) else {
            return task.isTerminalSession ? "A terminal outside Rex" : ""
        }
        return "Rex"
    }

    /// A path with the home folder written as `~`.
    public static func abbreviate(path: String, home: String?) -> String {
        guard let home, !home.isEmpty, home != "/" else { return path }
        let prefix = home.hasSuffix("/") ? String(home.dropLast()) : home
        if path == prefix {
            return "~"
        }
        if path.hasPrefix(prefix + "/") {
            return "~" + path.dropFirst(prefix.count)
        }
        return path
    }

    private static func ago(_ secs: UInt64, nowSecs: UInt64) -> String? {
        guard secs > 0 else { return nil }
        if nowSecs <= secs || nowSecs - secs < 10 {
            return "just now"
        }
        return DurationFormatter.formatElapsed(since: secs, nowSecs: nowSecs) + " ago"
    }
}

/// The accounts folded into one line, for surfaces where sessions come first.
public enum AccountsSummary {
    /// Meters describe individual logins. A window on one provider says
    /// nothing about the usage left on another.
    public static func line(accounts: [AccountRecord], mentionsReset: Bool = true) -> String {
        lines(accounts: accounts, mentionsReset: mentionsReset).full
    }

    // spec[impl harness.quota.shared-meters]
    public static func readiness(candidates: [AccountRecord], total: Int, now: UInt64) -> String {
        guard total > 0 else { return "No harnesses yet" }
        let ready = candidates.filter { AccountAvailability.isReady($0, now: now) }.count
        if ready == 0 { return "None ready" }
        return ready == total ? "\(ready) ready" : "\(ready) of \(total) ready"
    }

    public static func lines(accounts: [AccountRecord], mentionsReset: Bool) -> (full: String, readiness: String) {
        let readiness = readiness(candidates: accounts, total: accounts.count, now: UInt64(Date().timeIntervalSince1970))
        var parts = [readiness]
        if mentionsReset, accounts.contains(where: { $0.usage?.earnedResetAvailable == true }) {
            parts.append("reset available")
        }
        return (parts.joined(separator: " · "), readiness)
    }

    /// True when something about the accounts wants the person: none can take work, or a
    /// reset is waiting to be claimed.
    public static func wantsAttention(accounts: [AccountRecord]) -> Bool {
        let now = UInt64(Date().timeIntervalSince1970)
        return !accounts.contains(where: { AccountAvailability.isReady($0, now: now) })
            || accounts.contains(where: { $0.usage?.earnedResetAvailable == true })
    }
}

/// What a daemon of a given version can do, for features newer than the oldest daemon
/// this app still talks to.
public enum DaemonCapabilities {
    /// Compares the leading `major.minor` of a version such as `0.5.1` or `0.5.0-rc1`.
    /// An unknown or unreadable version is treated as too old.
    public static func isAtLeast(_ version: String?, major: Int, minor: Int) -> Bool {
        guard let version else { return false }
        let numbers = version.split(separator: ".").prefix(2).map { part -> Int? in
            Int(part.prefix { $0.isNumber })
        }
        guard numbers.count == 2, let have = numbers[0], let haveMinor = numbers[1] else { return false }
        return have > major || (have == major && haveMinor >= minor)
    }
}
