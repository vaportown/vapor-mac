// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The session list in the main window: what a search matches, where the keyboard moves the
/// selection, and which session is selected when the list changes under it.
public enum SessionBrowser {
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
    /// For example `5 of 6 ready · 5h 82%`: how many accounts can take work, and the
    /// fullest short window among those that can, which is the one that runs out first.
    public static func line(accounts: [AccountRecord], mentionsReset: Bool = true) -> String {
        lines(accounts: accounts, mentionsReset: mentionsReset).full
    }

    /// The narrow version ends before the meter, so it cannot show a partial percentage.
    public static func lines(accounts: [AccountRecord], mentionsReset: Bool) -> (full: String, readiness: String) {
        guard !accounts.isEmpty else {
            let empty = "No harnesses yet"
            return (empty, empty)
        }
        let ready = accounts.filter { $0.readiness.isReady }
        let readiness = ready.count == accounts.count
            ? "\(accounts.count) ready"
            : "\(ready.count) of \(accounts.count) ready"
        var parts = [readiness]
        if let tightest = ready.compactMap({ $0.usage?.fiveHour?.percentUsed }).max() {
            parts.append("5h \(Int(tightest.rounded()))%")
        }
        if mentionsReset, accounts.contains(where: { $0.usage?.earnedResetAvailable == true }) {
            parts.append("reset available")
        }
        return (parts.joined(separator: " · "), readiness)
    }

    /// True when something about the accounts wants the person: none can take work, or a
    /// reset is waiting to be claimed.
    public static func wantsAttention(accounts: [AccountRecord]) -> Bool {
        guard !accounts.isEmpty else { return true }
        return !accounts.contains(where: { $0.readiness.isReady })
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
