// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// The session grid's checkpoints for the `session-grid` and `menu-bar-opens-app` journeys:
/// zero, one, twelve, and two hundred sessions, the panel, a cell's menu, the archive, and
/// the window a menu bar row opens. Marks live in memory; nothing reads or writes the
/// person's marks file.
extension SnapshotRenderer {
    static func gridSpecs(baseNow: UInt64) -> [WindowSpec] {
        let size = MainWindowMetrics.defaultSize
        let wide = CGSize(width: 1280, height: 800)
        func store(_ tasks: [TaskRecord], marks: SessionMarks = SessionMarks()) -> PoolStore {
            let s = makeStore(nowSecs: baseNow, tasks: tasks)
            s.marks.replaceForJourney(marks, now: Date(timeIntervalSince1970: TimeInterval(baseNow)))
            installChapterExamples(in: s)
            return s
        }
        let twelve = gridTasks(count: 12, nowSecs: baseNow, showingArchive: true)
        let twelveMarks = gridMarks(twelve, nowSecs: baseNow)
        return [
            ("70-grid-empty.png", size, { makeMainWindow(store: store([])) }),
            ("71-grid-one.png", size, { makeMainWindow(store: store(gridTasks(count: 1, nowSecs: baseNow))) }),
            ("72-grid-twelve.png", wide, { makeMainWindow(store: store(twelve, marks: twelveMarks)) }),
            ("73-grid-two-hundred.png", wide, {
                let tasks = gridTasks(count: 200, nowSecs: baseNow, showingArchive: true)
                return makeMainWindow(store: store(tasks, marks: gridMarks(tasks, nowSecs: baseNow)))
            }),
            ("74-grid-panel.png", wide, {
                let s = store(twelve, marks: twelveMarks)
                return makeMainWindow(store: s) { model, _ in model.select("grid-3", store: s) }
            }),
            ("75-grid-context-menu.png", wide, {
                let s = store(twelve, marks: twelveMarks)
                return makeMainWindow(store: s) { model, coordinator in
                    guard let task = s.state.tasks.first(where: { $0.id == "grid-5" }) else { return }
                    let section = model.layout(s).section(of: task.hostIdentity) ?? .sessions
                    coordinator.open(id: "main.session.\(task.hostIdentity)", anchorRect: CGRect(x: 420, y: 300, width: 1, height: 1),
                                     minWidth: 180, items: GridMenu.items(task: task, store: s, model: model, section: section))
                }
            }),
            ("76-grid-archive.png", wide, {
                let s = store(twelve, marks: twelveMarks)
                return makeMainWindow(store: s) { model, _ in model.request(.archive, store: s) }
            }),
            ("77-grid-archive-menu.png", wide, {
                let s = store(twelve, marks: twelveMarks)
                return makeMainWindow(store: s) { model, coordinator in
                    model.request(.archive, store: s)
                    guard let task = model.layout(s).archived.first else { return }
                    coordinator.open(id: "main.session.\(task.hostIdentity)", anchorRect: CGRect(x: 160, y: 150, width: 1, height: 1),
                                     minWidth: 180, items: GridMenu.items(task: task, store: s, model: model, section: .archived))
                }
            }),
            ("78-grid-compact-cells.png", wide, {
                let s = store(twelve, marks: twelveMarks)
                return makeMainWindow(store: s) { model, _ in model.density = .compact }
            }),
            ("79-grid-large-summary.png", wide, {
                let s = store(twelve, marks: twelveMarks)
                return makeMainWindow(store: s) { model, _ in
                    model.density = .large
                }
            }),
            ("79-menu-session-summaries.png", CGSize(width: 410, height: 530), {
                AnyView(makeRoot(store: store(Array(twelve.prefix(6)))))
            }),
            ("79-menu-session-actions.png", CGSize(width: 340, height: 160), {
                let s = store(twelve)
                let coordinator = VaporOverlayCoordinator()
                return AnyView(VStack(spacing: 3) {
                    ForEach([twelve[0], twelve[2], twelve[6]], id: \.id) { task in
                        TaskRowView(task: task, store: s, showHostBadge: false,
                                    overlayCoordinator: coordinator, isHovering: true)
                    }
                }
                .dynamicTypeSize(.accessibility3)
                .padding(8)
                .frame(width: 340, height: 160)
                .foregroundStyle(VaporTheme.ink)
                .background(VaporTheme.panelBg)
                .preferredColorScheme(.dark))
            }),
            ("79-grid-narrow-composer.png", CGSize(width: 264, height: 148), {
                let s = store([])
                s.dispatchPrompt = "Check the latest signed build."
                s.selectedProvider = .antigravity
                return AnyView(DispatchBar(store: s, overlayCoordinator: VaporOverlayCoordinator())
                    .dynamicTypeSize(.accessibility3)
                    .frame(width: 264, height: 148)
                    .foregroundStyle(VaporTheme.ink)
                    .background(VaporTheme.panelBg)
                    .preferredColorScheme(.dark))
            }),
            ("83-grid-marks-set-aside.png", size, {
                let s = store(twelve)
                s.marks.setAsidePath = "~/Library/Application Support/Vapor/session-marks.json.damaged-1765000000000"
                return makeMainWindow(store: s)
            }),
            ("80-grid-narrow.png", MainWindowMetrics.minimumSize, {
                makeMainWindow(store: store(twelve, marks: twelveMarks)) { model, _ in model.compactLayout = true }
            }),
            // What a click on a menu bar row opens: the controller selects the session the
            // same way (`MainWindowController.show(selecting:)`).
            ("81-menu-bar-opens-session.png", size, {
                let s = store(twelve, marks: twelveMarks)
                return makeMainWindow(store: s) { model, _ in
                    model.select("grid-9", store: s, reveal: true, pushCompactDetail: true)
                }
            }),
        ]
    }

    /// Show the same available actions as the menu bar row.
    static func menuBarRowMenu(baseNow: UInt64) -> AnyView {
        let tasks = gridTasks(count: 6, nowSecs: baseNow)
        let s = makeStore(nowSecs: baseNow, tasks: tasks)
        let coordinator = VaporOverlayCoordinator()
        if let task = tasks.first(where: { $0.id == "grid-2" }) {
            var items = [VaporMenuItem(id: "focus", title: "Open in Rex", detail: VaporShortcut.optionClick, glyph: .external, action: {})]
            if !task.prompt.isEmpty { items.append(VaporMenuItem(id: "copy", title: "Copy prompt", glyph: .copy, action: {})) }
            items.append(VaporMenuItem(id: "archive", title: "Archive", glyph: .archive, isDividerBefore: true, action: {}))
            coordinator.open(id: "task.\(task.id)", anchorRect: CGRect(x: 150, y: 210, width: 1, height: 1), items: items)
        }
        return AnyView(makeRoot(store: s, overlayCoordinator: coordinator))
    }

    /// Exercise the real batch decoder with synthetic chapter and turn text.
    static func installChapterExamples(in store: PoolStore) {
        guard !store.allowConnections else { return }
        let examples: [String: (title: String, chapter: String, latest: String)] = [
            "grid-0": ("Release archive checksums",
                       "The release build signs the archive before computing its checksum. The published hash must describe those same bytes.",
                       "The signed archive matches the download."),
            "grid-3": ("Reconnect after a timeout",
                       "The client keeps a pending request until it can reconcile the reply. A reconnect must not send it again.",
                       "The reconnect test found one request."),
            "grid-5": ("Preview an import",
                       "The import lists the proposed changes before writing them.",
                       "The preview left the sample folder unchanged."),
            "task-042": ("Stabilize sync tests",
                         "A late response could advance the test before both devices had the update.",
                         "Both devices received the same change."),
            "task-043": ("Settings spacing",
                         "Reduced spacing around the settings groups while preserving button hit areas.",
                         "The narrow layout fits the full label."),
            "task-044": ("Update CLI examples",
                         "Checked each example against the current command list.",
                         "The draft covers the new filter."),
            "task-long": ("Keep sessions in place while reading",
                          "A short delay keeps a session in place when its status changes. Sessions waiting for a reply move to the top immediately.",
                          "Three quick updates produce one move.")
        ]
        installChapterExamples(in: store, examples: examples)
    }

    static func installChapterExamples(in store: PoolStore, examples: [String: (title: String, chapter: String, latest: String)]) {
        guard !store.allowConnections else { return }
        var all = store.state.tasks
        for i in all.indices where examples[all[i].id] != nil {
            let native = String(format: "11111111-1111-1111-1111-%012lld", Int64(i))
            all[i].facets["vapor.native_session"] = .object(["provider": .string(all[i].provider.rawValue), "id": .string(native)])
        }
        let tasks = all.filter { examples[$0.id] != nil }
        guard !tasks.isEmpty else { return }
        store.state.tasks = all
        let features = DaemonFeatures(version: nil, features: ["history-session-summaries-v2"], host: "demo")
        guard let request = SessionSummaryRequest(tasks: tasks, features: features, local: true) else {
            preconditionFailure("Invalid example conversation")
        }
        let rows = request.tasks.compactMap { task -> [String: Any]? in
            guard let example = examples[task.taskID] else { return nil }
            var row: [String: Any] = [
                "task_id": task.taskID, "source": "supplied_digests",
                "chapter": ["first_turn": 1, "last_turn": 3, "title": example.title, "summary": example.chapter],
                "latest_turn": ["turn": 3, "exchange_id": "turn3", "summary": example.latest]
            ]
            row["session_id"] = task.sessionID
            row["trail_session_id"] = task.trailID
            if task.taskID == "grid-5" {
                row["pending_from"] = 4
                row["pending_turn"] = ["turn": 4, "exchange_id": "turn4", "request": "Check an empty file.",
                                       "response": "The importer skipped the empty file."]
            }
            return row
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["host_id": "demo", "sessions": rows]),
              let summaries = try? request.read(data) else { preconditionFailure("Invalid example summary") }
        store.summaries.installFixture(summaries, store: store)
    }

    private static let gridProjects = ["vapor", "vapor-mac", "trail", "forum", "relay", "site", "docs", "billing",
                                       "ios", "browser", "spec", "models"]
    private static let gridTitles = [
        "Fix the release asset hash", "Settle session rows after a state change", "Stream turns into the timeline",
        "Answer the reconnect question", "Price cached tokens per model", "Add a dry run to the import route",
        "Retry webhook delivery with backoff", "Draw the archive empty state", "Split the relay frame decoder",
        "Move the notarize step into the shared workflow", "Cache the models list for a day", "Check the appcast signature",
    ]
    private static func gridHeadline(_ state: TaskState, index: Int) -> String {
        switch state {
        case .working: ["Reading files", "Running commands", "Editing files", "Searching"][index % 4]
        case .waiting: "Allow Bash: cargo test --workspace"
        case .idle: "Waiting for your next message"
        case .launching: "Launching"
        default: "Finished"
        }
    }

    private static let archiveExamples = [10, 11]

    /// Synthetic sessions across a dozen projects in every state, newest first.
    static func gridTasks(count: Int, nowSecs: UInt64, showingArchive: Bool = false) -> [TaskRecord] {
        (0..<count).map { i in
            let state: TaskState
            switch i % 9 {
            case _ where showingArchive && archiveExamples.contains(i): state = .exited
            case 0, 3, 6: state = .working
            case 1: state = .waiting
            case 2, 5: state = .idle
            case 4: state = .launching
            default: state = i < 24 ? .working : .exited
            }
            let needsYou = state == .waiting
            let created = nowSecs - UInt64(300 + i * 1_800)
            let project = gridProjects[i % gridProjects.count]
            return TaskRecord(
                id: "grid-\(i)",
                prompt: "\(gridTitles[i % gridTitles.count]) in \(project).",
                title: i % gridTitles.count == i ? gridTitles[i] : "\(gridTitles[i % gridTitles.count]) (\(i))",
                provider: i % 3 == 1 ? .codex : .claude,
                cwd: "/home/dev/src/\(project)",
                project: project,
                rexSession: i % 7 == 6 ? "" : "sess-\(i)",
                rexBlock: i % 7 == 6 ? nil : "blk-\(i)",
                accountId: i % 3 == 1 ? "codex:team" : "claude:work",
                state: state,
                headline: gridHeadline(state, index: i),
                createdAtSecs: created,
                updatedAtSecs: state == .exited ? created + 600 : nowSecs - UInt64(10 + i * 37),
                tier: .frontier,
                model: i % 3 == 1 ? "gpt-5.2-codex" : "claude-opus-4-6",
                attention: needsYou ? TaskAttention(kind: i % 2 == 0 ? .question : .permission,
                                                    message: i % 2 == 0 ? "Should the migration keep the old column?" : "Allow Bash: cargo test --workspace",
                                                    sinceSecs: nowSecs - 95) : nil
            )
        }
    }

    /// Two pins, one manual move, two archived sessions, and project colours in first-seen order.
    static func gridMarks(_ tasks: [TaskRecord], nowSecs: UInt64) -> SessionMarks {
        var marks = SessionMarks()
        let now = Int64(nowSecs) * 1000
        func mark(_ id: String, _ change: (inout SessionMark) -> Void) {
            guard let task = tasks.first(where: { $0.id == id }) else { return }
            marks.update(task, nowMs: now, change)
        }
        mark("grid-7") { $0.pinned = true; $0.gridKey = "V" }
        mark("grid-2") { $0.pinned = true; $0.gridKey = "k" }
        mark("grid-6") { $0.gridKey = "z" }
        for (offset, id) in archiveExamples.enumerated() {
            mark("grid-\(id)") { $0.archivedAtMs = now - 60_000 * Int64(offset + 1) }
        }
        ProjectPalette.assign(&marks.projectColours, sightings: ProjectPalette.sightings(tasks), nowMs: now)
        return marks
    }
}
