// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// The `dispatch-failure-recovery` journey's checkpoints: a prompt the daemon is slow to
/// take, one it never answered, one it refused, the panel that explains each, one whose
/// time for a late session has passed, two that Vapor cannot tell apart from one listed
/// session, and the divider dragged to another width. Rows are synthetic and kept in
/// memory.
extension SnapshotRenderer {
    static func dispatchSpecs(baseNow: UInt64) -> [WindowSpec] {
        let size = MainWindowMetrics.defaultSize
        let wide = CGSize(width: 1280, height: 800)
        let sessions = gridTasks(count: 6, nowSecs: baseNow)
        func store(slowDaemon: Bool = false, tasks: [TaskRecord]? = nil, _ rows: (inout PendingDispatchLedger) -> Void) -> PoolStore {
            let s = makeStore(nowSecs: baseNow, page: .pool, tasks: tasks ?? sessions)
            s.marks.replaceForJourney(SessionMarks(), now: Date(timeIntervalSince1970: TimeInterval(baseNow)))
            rows(&s.pendingDispatches)
            if slowDaemon { s.daemonTimeouts = UsageFreshnessFormatter.slowAfterTimeouts }
            return s
        }
        return [
            ("84-dispatch-queued-slow.png", size, {
                makeMainWindow(store: store { ledger in
                    ledger.enqueue(dispatchRow("slow", sentAt: baseNow - 42))
                    ledger.enqueue(dispatchRow("new", sentAt: baseNow - 3))
                })
            }),
            ("85-dispatch-no-answer.png", size, {
                makeMainWindow(store: store(slowDaemon: true) { addSettledRows(to: &$0, baseNow: baseNow) })
            }),
            ("86-dispatch-no-answer-panel.png", wide, {
                let s = store(slowDaemon: true) { addSettledRows(to: &$0, baseNow: baseNow) }
                return makeMainWindow(store: s) { model, _ in model.selectPending("dispatch-slow") }
            }),
            ("87-dispatch-refused-panel.png", wide, {
                let s = store { addSettledRows(to: &$0, baseNow: baseNow) }
                return makeMainWindow(store: s) { model, _ in model.selectPending("dispatch-refused") }
            }),
            ("88-dispatch-queued-panel.png", wide, {
                let s = store { ledger in
                    // A prompt that was queued when the app last quit, and one sent since.
                    ledger.restore([dispatchRow("kept", sentAt: baseNow - 240)],
                                   interruptedMessage: PendingDispatchFile.interruptedMessage)
                    ledger.enqueue(dispatchRow("slow", sentAt: baseNow - 42))
                }
                return makeMainWindow(store: s) { model, _ in
                    model.density = .list
                    model.selectPending("dispatch-slow")
                }
            }),
            ("89-grid-divider-resized.png", wide, {
                let s = store { addSettledRows(to: &$0, baseNow: baseNow) }
                return makeMainWindow(store: s) { model, _ in
                    model.chosenGridWidth = 420
                    model.select("grid-0", store: s)
                }
            }),
            ("92-dispatch-no-session-opened.png", wide, {
                // Sent 20 minutes ago and never answered: past the 15 minutes a late session has.
                let s = store { ledger in
                    ledger.enqueue(dispatchRow("slow", sentAt: baseNow - 1_200))
                    ledger.fail("dispatch-slow", message: VaporClientError.requestTimedOut(.localDaemon).localizedDescription,
                                cause: .timedOut)
                }
                return makeMainWindow(store: s) { model, _ in model.selectPending("dispatch-slow") }
            }),
            ("93-dispatch-may-be-listed.png", wide, {
                // The same prompt sent twice, neither answered, and one session with that
                // prompt in the list: either prompt may have opened it, so both stay.
                let connection = makeStore(nowSecs: baseNow, page: .pool, tasks: []).connectionMode.connectionKey
                let opened = TaskRecord(
                    id: "task-kept", prompt: dispatchPrompts["kept"] ?? "", title: "Release notes for the divider", provider: .claude,
                    cwd: "/home/dev/src/vapor-mac", project: "vapor-mac", rexSession: "vapor-mac", state: .working,
                    headline: "Reading CHANGELOG.md", createdAtSecs: baseNow - 60, updatedAtSecs: baseNow - 20, origin: .dispatch)
                let s = store(tasks: [opened] + sessions) { ledger in
                    for (id, sentAt) in [("dispatch-first", baseNow - 120), ("dispatch-second", baseNow - 90)] {
                        ledger.enqueue(dispatchRow("kept", sentAt: sentAt, id: id, connection: connection))
                        ledger.fail(id, message: VaporClientError.requestTimedOut(.localDaemon).localizedDescription, cause: .timedOut)
                    }
                }
                return makeMainWindow(store: s) { model, _ in model.selectPending("dispatch-second") }
            }),
            ("91-dispatch-narrow-detail.png", MainWindowMetrics.minimumSize, {
                let s = store(slowDaemon: true) { addSettledRows(to: &$0, baseNow: baseNow) }
                return makeMainWindow(store: s) { model, _ in
                    model.compactLayout = true
                    model.selectPending("dispatch-slow", pushCompactDetail: true)
                }
            }),
            ("98-dispatch-check-launch.png", wide, {
                let s = store { ledger in
                    ledger.enqueue(PendingDispatch(id: "dispatch-check", prompt: "Check the build log", composerText: "Check the build log",
                        project: nil, provider: nil, route: .init(), hostId: "studio", launchID: String(repeating: "1", count: 32),
                        connection: RelayConnectionMode.local(.defaultLocal).connectionKey, createdAtSecs: baseNow - 90,
                        phase: .failed("The Mac disconnected before confirming the launch.", .unconfirmed)))
                }
                return makeMainWindow(store: s) { model, _ in model.selectPending("dispatch-check") }
            }),
            ("99-dispatch-unknown-connection.png", wide, {
                let s = store { ledger in
                    ledger.enqueue(dispatchRow("kept", sentAt: baseNow - 2_000, connection: nil))
                    ledger.fail("dispatch-kept", message: "Vapor closed before the request finished.", cause: .interrupted)
                }
                return makeMainWindow(store: s) { model, _ in model.selectPending("dispatch-kept") }
            }),
        ]
    }

    /// The menu bar list with an unanswered prompt, while `vapord` is answering slowly.
    static func menuBarUnansweredDispatch(baseNow: UInt64) -> AnyView {
        let s = makeStore(nowSecs: baseNow, page: .pool, tasks: gridTasks(count: 4, nowSecs: baseNow))
        addSettledRows(to: &s.pendingDispatches, baseNow: baseNow)
        s.pendingDispatches.enqueue(dispatchRow("new", sentAt: baseNow - 14))
        s.daemonTimeouts = UsageFreshnessFormatter.slowAfterTimeouts
        return AnyView(makeRoot(store: s))
    }

    private static let dispatchPrompts: [String: String] = [
        "slow": """
        The usage sync asks vapord again every minute while it is slow. Wait longer after each \
        failed try, and say in the footer that vapord is answering slowly.

        - One minute, then two, then five.
        - A sync started by hand goes back to the usual schedule.
        - Never show the daemon as offline for this.
        """,
        "refused": "Rename the relay frame decoder and move its tests beside it",
        "new": "Check the appcast signature before the update is offered",
        "kept": "Write the release notes for the divider and the prompt panel",
    ]

    private static func dispatchRow(_ name: String, sentAt: UInt64, id: String? = nil,
                                    connection: String? = RelayConnectionMode.local(.defaultLocal).connectionKey) -> PendingDispatch {
        let prompt = dispatchPrompts[name] ?? name
        return PendingDispatch(id: id ?? "dispatch-\(name)", prompt: prompt, composerText: prompt,
                               project: name == "refused" ? "relay" : "vapor-mac",
                               provider: name == "refused" ? .codex : .claude, hostId: nil, connection: connection,
                               knownSessions: connection == nil ? nil : [], createdAtSecs: sentAt)
    }

    /// One prompt the daemon never answered and one it refused, newest first.
    private static func addSettledRows(to ledger: inout PendingDispatchLedger, baseNow: UInt64) {
        ledger.enqueue(dispatchRow("refused", sentAt: baseNow - 260))
        ledger.fail("dispatch-refused", message: """
            Rex could not open a pane in the relay workspace: the workspace has 12 panes, which is its limit. \
            Close a pane in Rex or choose another project, then send the prompt again.
            """, cause: .refused)
        ledger.enqueue(dispatchRow("slow", sentAt: baseNow - 95))
        ledger.fail("dispatch-slow", message: VaporClientError.requestTimedOut(.localDaemon).localizedDescription, cause: .timedOut)
    }
}
