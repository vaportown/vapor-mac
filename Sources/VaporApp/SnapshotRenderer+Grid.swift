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
            let s = makeStore(nowSecs: baseNow, page: .pool, tasks: tasks)
            s.marks.replaceForJourney(marks, now: Date(timeIntervalSince1970: TimeInterval(baseNow)))
            return s
        }
        let twelve = gridTasks(count: 12, nowSecs: baseNow)
        let twelveMarks = gridMarks(twelve, nowSecs: baseNow)
        return [
            ("70-grid-empty.png", size, { makeMainWindow(store: store([])) }),
            ("71-grid-one.png", size, { makeMainWindow(store: store(gridTasks(count: 1, nowSecs: baseNow))) }),
            ("72-grid-twelve.png", wide, { makeMainWindow(store: store(twelve, marks: twelveMarks)) }),
            ("73-grid-two-hundred.png", wide, {
                let tasks = gridTasks(count: 200, nowSecs: baseNow)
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
                return makeMainWindow(store: s) { model, _ in model.toggleArchive() }
            }),
            ("77-grid-archive-menu.png", wide, {
                let s = store(twelve, marks: twelveMarks)
                return makeMainWindow(store: s) { model, coordinator in
                    model.toggleArchive()
                    guard let task = model.layout(s).archived.first else { return }
                    coordinator.open(id: "main.session.\(task.hostIdentity)", anchorRect: CGRect(x: 160, y: 150, width: 1, height: 1),
                                     minWidth: 180, items: GridMenu.items(task: task, store: s, model: model, section: .archived))
                }
            }),
            ("78-grid-compact-cells.png", wide, {
                let s = store(twelve, marks: twelveMarks)
                return makeMainWindow(store: s) { model, _ in model.density = .compact }
            }),
            ("79-grid-large-cells-rename.png", wide, {
                let s = store(twelve, marks: twelveMarks)
                return makeMainWindow(store: s) { model, _ in
                    model.density = .large
                    if let task = s.state.tasks.first(where: { $0.id == "grid-4" }) {
                        model.beginRename(task, store: s, inCell: true)
                    }
                }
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

    /// The menu bar list with a row's menu open: Open in Rex, Rename, Copy Prompt, Archive.
    static func menuBarRowMenu(baseNow: UInt64) -> AnyView {
        let tasks = gridTasks(count: 6, nowSecs: baseNow)
        let s = makeStore(nowSecs: baseNow, page: .pool, tasks: tasks)
        let coordinator = VaporOverlayCoordinator()
        if let task = tasks.first(where: { $0.id == "grid-2" }) {
            var items = [VaporMenuItem(id: "focus", title: "Open in Rex", detail: VaporShortcut.optionClick, glyph: .external, action: {}),
                         VaporMenuItem(id: "rename", title: "Rename…", glyph: .edit, action: {})]
            if !task.prompt.isEmpty { items.append(VaporMenuItem(id: "copy", title: "Copy Prompt", glyph: .copy, action: {})) }
            items.append(VaporMenuItem(id: "archive", title: "Archive", glyph: .archive, isDividerBefore: true, action: {}))
            coordinator.open(id: "task.\(task.id)", anchorRect: CGRect(x: 150, y: 210, width: 1, height: 1), items: items)
        }
        return AnyView(makeRoot(store: s, overlayCoordinator: coordinator))
    }

    private static let gridProjects = ["vapor", "vapor-mac", "trail", "forum", "relay", "site", "docs", "billing",
                                       "ios", "browser", "spec", "models"]
    private static let gridTitles = [
        "Fix the release asset hash", "Settle session rows after a state change", "Stream turns into the timeline",
        "Answer the reconnect question", "Price cached tokens per model", "Add a dry run to the import route",
        "Retry webhook delivery with backoff", "Draw the archive empty state", "Split the relay frame decoder",
        "Move the notarize step into the shared workflow", "Cache the models list for a day", "Check the appcast signature",
    ]
    private static let gridLines = [
        "Editing Sources/VaporMacCore/PoolReducer.swift", "Running cargo test --workspace", "Reading crates/vapord/src/relay.rs",
        "The hash differs because the zip is rebuilt after signing.", "Waiting for your next message", "Finished",
    ]

    /// Synthetic sessions across a dozen projects in every state, newest first.
    static func gridTasks(count: Int, nowSecs: UInt64) -> [TaskRecord] {
        (0..<count).map { i in
            let state: TaskState
            switch i % 9 {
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
                headline: needsYou ? "Allow Bash: cargo test --workspace" : gridLines[i % gridLines.count],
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

    /// Two pinned sessions, one moved by hand, two archived, a person's title, and the
    /// projects' colours in first-seen order.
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
        mark("grid-10") { $0.archivedAtMs = now - 60_000 }
        mark("grid-11") { $0.archivedAtMs = now - 120_000 }
        mark("grid-3") { $0.title = PersonTitle(text: "Release asset hash", setAtMs: now) }
        ProjectPalette.assign(&marks.projectColours, sightings: ProjectPalette.sightings(tasks), nowMs: now)
        return marks
    }
}
