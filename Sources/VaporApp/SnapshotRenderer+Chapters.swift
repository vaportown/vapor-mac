// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import os
import SwiftUI
import VaporMacCore
import VaporUI

extension SnapshotRenderer {
    // spec[verify session.summary.generated+2] spec[verify summary.pending.original]
    static func renderChapterChanges(to folder: URL) throws -> [String] {
        let now: UInt64 = 1_765_000_600
        func conversation(_ id: String, state: TaskState = .working, headline: String = "Reading files") -> TaskRecord {
            var task = TaskRecord(id: "release", prompt: "Check the archive", title: "", provider: .codex,
                cwd: "/example", project: "demo", rexSession: "shell", sessionId: "wrapper", state: state,
                headline: headline, createdAtSecs: now - 60, updatedAtSecs: now - 2)
            task.facets["vapor.native_session"] = .object(["provider": .string("codex"), "id": .string(id)])
            return task
        }
        let native = "11111111-1111-1111-1111-111111111111"
        let task = conversation(native)
        let other = conversation("22222222-2222-2222-2222-222222222222")
        let store = makeStore(nowSecs: now, tasks: [task])
        let features = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-session-summaries-v2"], host: "demo")
        guard let request = SessionSummaryRequest(tasks: [task], features: features, local: true),
              let replacement = SessionSummaryRequest(tasks: [other], features: features, local: true),
              let original = SessionChapterRequest(task: task, features: features, local: true),
              let activityOnly = SessionChapterRequest(task: other, features: features, local: true) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let pending = try ChapterSample(request, turn: 3, chapter: "The archive matches the published checksum.",
                                       latest: "Verified the package checksum.", preview: true)
        let behind = pending.rows.map { $0.withoutPreview() }
        let gap = "No summary yet for turn 4."
        let complete = try ChapterSample(request, turn: 4, chapter: "Verified the download and its signing key.",
                                        latest: "Confirmed the release signature.")
        let activity = "1 finished turn with 1 usage record and 2 tool actions recorded."
        let outcome = "Completed. Recorded 1 usage record and 2 tool actions."
        let rebound = try ChapterSample(replacement, turn: 1, chapter: activity, latest: outcome, activity: true)
        store.summaries.installFixture(pending.rows, store: store)
        let size = CGSize(width: 320, height: 640)
        // Simulate a chapter read that lags one batch behind the live row.
        final class History {
            var current: ChapterSample?
            var compactReads = 0
            var pageReads = 0
        }
        let history = History()
        let check = SessionSummaryCache.ReaderCheck(revision: 0, eligible: true, retry: {
            history.compactReads += 1
            guard let current = history.current else { return false }
            if let cached = store.summaries.summary(task), cached.head != behind.first?.head { return false }
            store.summaries.installFixture(current.rows, store: store)
            return false
        })
        let view = ChapterReader(store: store, features: features, check: check, sharing: activityOnly) { scope, _ in
            history.pageReads += 1
            // After withdrawal, the history read deliberately returns the old page.
            var base = scope
            base.expand = nil
            if base != original { return rebound.page }
            let sample = history.current ?? pending
            return scope.expand == 1 ? sample.openPage : sample.page
        }
        .padding(18).frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(VaporTheme.fieldBg).preferredColorScheme(.dark)
        .environment(\.accessibilityEnabled, true)
        let paths = ["pending", "complete", "withdrawn", "rebound"].map {
            folder.appendingPathComponent("session-chapters-" + $0 + ".png")
        }
        let delayed = folder.appendingPathComponent("session-chapters-delayed.png")
        let recovered = folder.appendingPathComponent("session-chapters-recovered.png")
        let older = folder.appendingPathComponent("session-chapters-older.png")
        let caughtUp = folder.appendingPathComponent("session-chapters-confirmed.png")
        let waiting = folder.appendingPathComponent("session-chapters-waiting.png")
        try renderPNG(view: view, to: paths[3], size: size) { host in
            let originals = ["Check the signature too.", "The signature matches the release key."]
            let preview = originals + ["Summarizing turn 4", "Request", "Response"]
            @MainActor func checkOrder(_ lines: [String]) throws {
                try checkChapterOrder(lines, in: host)
            }
            @MainActor func checkPending() throws {
                try checkOrder(["The archive matches the published checksum.", "Latest turn 3",
                                "Verified the package checksum.", originals[0], "Summarizing turn 4", originals[1]])
                try rejectChapterText([gap], in: host)
                for (role, text) in zip(["Request", "Response"], originals) {
                    let group = try element(in: host, text: role)
                    guard chapterText(in: group).contains(text) else { throw CocoaError(.fileReadCorruptFile) }
                }
                // This short follow-up fits on one line. It should hug the
                // trailing edge, leaving more than the minimum reply gutter.
                let ask = try element(in: host, text: originals[0])
                let answer = try element(in: host, text: originals[1])
                guard let question = ask.accessibilityFrame?(), let response = answer.accessibilityFrame?(),
                      question.minX > response.minX + 70, question.maxX <= response.minX + size.width - 36 else {
                    throw NSError(domain: "VaporSnapshotRenderer", code: 9,
                        userInfo: [NSLocalizedDescriptionKey: "The short request lost its trailing alignment."])
                }
            }
            // spec[verify session.live.freshness] spec[verify session.timeline.live-history]
            // spec[verify session.activity.thinking-first] spec[verify session.activity.tools-summarized]
            // Three events within the same second, without another digest read.
            try checkOrder(["Reading files", "The archive matches the published checksum."])
            store.state.tasks = [conversation(native, headline: "Thinking")]
            try checkOrder(["Thinking", "Recent · Reading files", "The archive matches the published checksum."])
            guard !chapterText(in: host).contains("Reading files") else { throw CocoaError(.fileReadCorruptFile) }
            try checkPending()
            let historyButton = try element(in: host, id: "vapor.chapter.previous", enabled: true)
            try rejectChapterText(["Chapter summaries", "The builds agree.", "Compared both builds."], in: host)
            try writePNG(host, to: paths[0], size: size)
            guard historyButton.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
            let earlier = try element(in: host, id: "vapor.chapter.1", enabled: true)
            guard earlier.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
            let first = "Compared both builds."
            _ = try element(in: host, text: first)

            store.state.tasks = [conversation(native, state: .waiting, headline: "Thinking")]
            try checkOrder(["Waiting for client status", "The archive matches the published checksum."])
            try rejectChapterText(["Thinking", "Reading files", "Recent ·"], in: host)
            try checkPending()
            _ = try element(in: host, text: first)
            try writePNG(host, to: waiting, size: size)

            store.state.tasks = [conversation(native, headline: "Searching")]
            store.summaries.installFixture(complete.rows, store: store)
            try checkOrder(["Searching", "Current chapter"])
            try checkOrder(["Current chapter", "Verified the download and its signing key.",
                            "Latest turn 4", "Confirmed the release signature."])
            try rejectChapterText(preview + ["checksum"], in: host)
            _ = try element(in: host, text: "Earlier chapters are catching up.")
            let retry = try element(in: host, text: "Retry chapter history", enabled: true)
            try rejectChapterText([first, "Previous chapters"], in: host)
            try writePNG(host, to: delayed, size: size)
            history.current = complete
            guard retry.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
            let heading = "Current chapter · Turns 2–4"
            let chapterID = "vapor.chapter.2"
            _ = try element(in: host, id: chapterID, text: heading, enabled: true)
            try checkOrder(["Searching", heading, "Latest turn 4", "Previous chapters", first])
            try rejectChapterText(preview + ["checksum", "Retry chapter history"], in: host)
            try writePNG(host, to: paths[1], size: size)

            store.summaries.installFixture([], store: store)
            _ = try element(in: host, text: "Chapter history is unavailable for this session.")
            _ = try element(in: host, text: "Retry chapter history", enabled: true)
            let prior = preview + [first, "Verified", "Confirmed", "checksum", "Latest turn", gap]
            try rejectChapterText(prior, in: host)
            try writePNG(host, to: paths[2], size: size)

            // History alone could not restore the withdrawn text. This click
            // must obtain fresh confirmation without a foreground clock tick.
            // Resolve the live button after the capture has flushed layout.
            let recover = try element(in: host, text: "Retry chapter history", enabled: true)
            let pages = history.pageReads
            guard history.compactReads == 0, recover.accessibilityPerformPress?() == true else {
                throw failure("Expected one explicit request for a missing summary.")
            }
            // The short heading belongs to the temporary compact row.
            // Wait for the expandable history control from the confirmed page.
            _ = try element(in: host, id: chapterID, text: heading, enabled: true)
            try checkOrder([heading, "Verified the download and its signing key.",
                            "Latest turn 4", "Confirmed the release signature.", "Previous chapters"])
            try rejectChapterText(preview + ["checksum", "Retry chapter history", "Chapter history is unavailable"], in: host)
            guard history.compactReads == 1, history.pageReads == pages + 1 else {
                throw failure("Retry must confirm one summary and load one page for the selected session.")
            }
            try writePNG(host, to: recovered, size: size)

            // History has a correction for this same exchange. Neither that
            // correction nor the old signature can appear ahead of the row.
            let correction = "The signature matches the published release key."
            history.current = try ChapterSample(request, turn: 4, chapter: "Verified the download and its signing key.",
                                                latest: correction)
            store.summaries.installFixture(behind, store: store)
            _ = try element(in: host, text: "Chapter history is unavailable for this session.")
            try checkOrder(["The archive matches the published checksum.", "Latest turn 3",
                            "Verified the package checksum.", gap])
            try rejectChapterText(["Latest turn 4", "signature", "signing key", "Previous chapters"], in: host)
            try writePNG(host, to: older, size: size)
            let advance = try element(in: host, text: "Retry chapter history", enabled: true)
            let before = history.pageReads
            guard history.compactReads == 1, advance.accessibilityPerformPress?() == true else {
                throw failure("An older summary needs one explicit retry.")
            }
            _ = try element(in: host, id: chapterID, text: heading, enabled: true)
            try checkOrder([heading, "Latest turn 4", correction, "Previous chapters"])
            try rejectChapterText(["Confirmed the release signature.", "Latest turn 3", "checksum", gap,
                                   "Retry chapter history"], in: host)
            guard history.compactReads == 2, history.pageReads == before + 1 else {
                throw failure("Retry did not refresh exactly one summary and one chapter page.")
            }
            try writePNG(host, to: caughtUp, size: size)

            history.current = nil
            store.summaries.installFixture(pending.rows, store: store)
            try checkPending()
            try rejectChapterText([correction], in: host)
            // Leave the old row in the cache while the same wrapper changes conversations.
            store.state.tasks = [other]
            guard store.summaries.summary(task)?.pendingTurn != nil, store.summaries.summary(other) == nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try checkOrder(["Turn 1 completed", "1 usage record · 2 tool actions"])
            try rejectChapterText(prior + [activity, outcome, "Current chapter", "Recorded activity", "Latest activity"], in: host)
            let beforeShare = history.pageReads
            let share = try element(in: host, id: "vapor.history.share", enabled: true)
            guard share.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
            let allow = try element(in: host, id: "vapor.history.allow", enabled: true)
            guard history.pageReads == beforeShare, allow.accessibilityPerformPress?() == true else {
                throw failure("Sharing must wait for consent.")
            }
            _ = try element(in: host, id: "vapor.history.failure", text: ChapterShareOffer.Failure.noSummary.rawValue)
            _ = try element(in: host, id: "vapor.history.share", enabled: true, excluding: "vapor.history.allow")
            try rejectChapterText(prior + ["One-time summary code", "Sharing ended"], in: host)
            guard history.pageReads == beforeShare + 1 else { throw failure("Expected a single check before sharing.") }
        }
        let newer = try renderNewerReply(in: folder, task: task, now: now, size: size)
        // spec[verify session.menu-bar.summaries] spec[verify session.activity.no-arguments]
        let menuPaths = try [320, 410].map { width in
            let menu = makeStore(nowSecs: now, tasks: [task])
            menu.summaries.installFixture(complete.rows, store: menu)
            let size = CGSize(width: width, height: 104)
            let path = folder.appendingPathComponent("session-menu-tools-\(width).png")
            let paused = folder.appendingPathComponent("session-menu-paused-\(width).png")
            let menuView = ChapterMenuRow(store: menu)
                .padding(8).frame(width: size.width, height: size.height)
                .background(VaporTheme.panelBg).preferredColorScheme(.dark)
                .environment(\.accessibilityEnabled, true)
            try renderPNG(view: menuView, to: paused, size: size) { host in
                @MainActor func checkMenu(_ expected: [String]) throws {
                    let deadline = ContinuousClock.now + .seconds(2)
                    repeat {
                        let row = try element(in: host, id: "vapor.task.release")
                        let label = row.accessibilityLabel?() ?? ""
                        if expected.allSatisfy(label.contains), label.contains("Confirmed the release signature.") { return }
                        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                    } while ContinuousClock.now < deadline
                    throw NSError(domain: "VaporSnapshotRenderer", code: 10,
                        userInfo: [NSLocalizedDescriptionKey: "The menu lost the current activity or the last summary."])
                }
                try checkMenu(["Reading files"])
                menu.state.tasks = [conversation(native, headline: "Running commands")]
                try checkMenu(["Running commands", "Recent tools, Reading files"])
                menu.state.tasks = [conversation(native, headline: "Thinking")]
                try checkMenu(["Thinking", "Recent tools, Reading files, Running commands"])
                try writePNG(host, to: path, size: size)
                menu.state.tasks = [conversation(native, headline: "Running commands /private/example")]
                try checkMenu(["Working"])
                try rejectChapterText(["Thinking", "Recent tools", "Running commands", "/private/example"], in: host)
                menu.state.tasks = [conversation(native, state: .waiting, headline: "Thinking")]
                try checkMenu(["Waiting for client status"])
                try rejectChapterText(["Thinking", "Recent tools", "Reading files", "Running commands"], in: host)
            }
            return [path.path, paused.path]
        }
        return paths.map(\.path) + [waiting.path, delayed.path, recovered.path, older.path, caughtUp.path,
                                    newer.path] + menuPaths.flatMap { $0 }
            + (try renderOriginal(in: folder, row: task, sample: complete))
    }

    private static func checkChapterOrder(_ lines: [String], in host: NSView) throws {
        var previous = CGFloat.greatestFiniteMagnitude
        for line in lines {
            let label = try element(in: host, text: line)
            guard let frame = label.accessibilityFrame?(), frame.maxY <= previous + 1 else {
                throw NSError(domain: "VaporSnapshotRenderer", code: 8,
                    userInfo: [NSLocalizedDescriptionKey: "Chapter text overlaps or appears out of order."])
            }
            previous = frame.minY
        }
    }

    // spec[verify session.timeline.chapter-reader] spec[verify summary.final.fallback]
    private static func renderNewerReply(in folder: URL, task: TaskRecord, now: UInt64, size: CGSize) throws -> URL {
        let features = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-session-summaries-v2",
            "history-reply-excerpt-v1"], host: "demo")
        guard let request = SessionSummaryRequest(tasks: [task], features: features, local: true) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let second = "Downloaded the archive."
        let third = "Verified the package checksum."
        let reply = "I posted the release notes."
        let sample = try ChapterSample(request, turn: 3, chapter: "The archive matches the published checksum.",
                                       latest: third, newerReply: (second, reply))
        let store = makeStore(nowSecs: now, tasks: [task])
        store.summaries.installFixture(sample.rows, store: store)
        let view = ChapterReader(store: store, features: features) { scope, _ in
            scope.expand == 2 ? sample.openPage : sample.page
        }
        .padding(18).frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(VaporTheme.fieldBg).preferredColorScheme(.dark)
        .environment(\.accessibilityEnabled, true)
        let path = folder.appendingPathComponent("session-chapters-newer-reply.png")
        try renderPNG(view: view, to: path, size: size) { host in
            @MainActor func checkTurns(expanded: Bool) throws {
                let earlier = expanded ? ["Turn 2", second] : []
                try checkChapterOrder(earlier + ["Turn 3", third, "Latest reply", reply, "No summary yet for turn 4."], in: host)
                let text = chapterText(in: host)
                guard text.filter({ $0 == second }).count == (expanded ? 1 : 0),
                      text.filter({ $0 == third }).count == 1, text.filter({ $0 == reply }).count == 1 else {
                    throw failure("The chapter lost or repeated a turn beside the latest reply.")
                }
                try rejectChapterText(["Latest turn 3", "Summarizing turn 4"], in: host)
            }
            let chapter = try element(in: host, id: "vapor.chapter.2", enabled: true)
            try checkTurns(expanded: false)
            guard chapter.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
            try checkTurns(expanded: true)
        }
        return path
    }

    @MainActor private final class OriginalSample: ObservableObject {
        @Published var revision: UInt64? = 0
        var timeouts: [Duration] = []
    }

    private struct SampleOriginal: View {
        @ObservedObject var source: OriginalSample
        let request: OriginalTurnRequest
        let summary: String

        var body: some View {
            OriginalReplyView(request: request, label: "Latest turn 4",
                              summary: summary + " [Release](https://example.invalid/release)") { query, timeout in
                source.timeouts.append(timeout)
                let data = try JSONEncoder().encode(query)
                guard var value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                // Deliberately reuse the old revision and attachment ID.
                guard let revision = source.revision else { throw CocoaError(.fileReadNoPermission) }
                let edited = revision > 0
                value["state"] = "ready"
                value["source_revision"] = String(repeating: "a", count: 64)
                value["response"] = "The [checksum](https://example.invalid/checksum) matches. The release signature matches the published key.\n\nI also verified the download from another mirror. Both copies contain the same files. The installation guide links to the signed copy."
                value["attachments"] = [["id": String(repeating: "b", count: 64), "kind": "image",
                                          "label": edited ? "Corrected signature log" : "Signature verification log"]]
                return try query.read(JSONSerialization.data(withJSONObject: value))
            }
            .environment(\.originalReadRevision, source.revision)
        }
    }

    // spec[verify session.timeline.composer] spec[verify summary.reader.disclosure]
    private static func renderOriginal(in folder: URL, row: TaskRecord, sample: ChapterSample) throws -> [String] {
        let features = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-turn-original-v1"], host: "demo")
        guard let chapter = SessionChapterRequest(task: row, features: features, local: true),
              let turn = sample.rows.first?.latest, let request = chapter.original(turn) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let subject = SessionApprovalSubject(hostID: "demo", taskID: row.id, createdAtSecs: row.createdAtSecs, sessionID: "wrapper")
        let editor = SessionInput(subject: subject) { args, input, _ in
            guard args == ["sessions", "input", "read", "--stdin"] else { throw CocoaError(.fileReadCorruptFile) }
            let scope = try JSONSerialization.jsonObject(with: input)
            let target: [String: Any] = ["subject": scope, "instance": String(repeating: "a", count: 32),
                                         "generation": String(repeating: "b", count: 32)]
            return try JSONSerialization.data(withJSONObject: ["target": target, "idle": true, "prompt_revision": 7])
        }
        let source = OriginalSample()
        let reader = SessionConversation {
            VaporSmoothScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Verified the download and its signing key.").font(VaporFont.bold(13))
                    SampleOriginal(source: source, request: request, summary: turn.summary)
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
        } footer: {
            VaporHairline(subtle: true)
            SessionInputControl(editor: editor, boundedFeedback: true, accepting: true, visible: true,
                                state: .idle, current: { true }).padding(12)
        }
        .background(VaporTheme.panelBg).preferredColorScheme(.dark)
        .environment(\.accessibilityEnabled, true)
        let size = NSSize(width: 320, height: 400)
        let opened = folder.appendingPathComponent("session-original-expanded.png")
        let closed = folder.appendingPathComponent("session-original-folded.png")
        let withdrawn = folder.appendingPathComponent("session-original-withdrawn.png")
        let recovered = folder.appendingPathComponent("session-original-recovered.png")
        try renderPNG(view: reader, to: recovered, size: size) { host in
            _ = try element(in: host, id: "vapor.session.input.send")
            guard let edit = visibleReply(in: host, placeholder: "Reply to this session") else {
                throw CocoaError(.fileReadCorruptFile)
            }
            guard let viewport = edit.enclosingScrollView else { throw CocoaError(.fileReadCorruptFile) }
            let before = viewport.convert(viewport.bounds, to: nil)
            // spec[verify markdown.rich.shared] spec[verify markdown.link.target-shown]
            _ = try element(in: host, id: "vapor.markdown.link", text: "Release")
            try rejectChapterText(["checksum"], in: host)
            let button = try element(in: host, id: "vapor.session.original", enabled: true)
            guard button.accessibilityPerformPress?() == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            _ = try element(in: host, text: "Original reply")
            _ = try element(in: host, id: "vapor.markdown.link", text: "checksum")
            guard visibleReply(in: host, placeholder: "Reply to this session") === edit,
                  edit.enclosingScrollView === viewport,
                  abs(viewport.convert(viewport.bounds, to: nil).minY - before.minY) < 1,
                  (24...68).contains(before.minY), before.maxY < 130 else { throw CocoaError(.fileReadCorruptFile) }
            try writePNG(host, to: opened, size: size)
            let close = try element(in: host, id: "vapor.session.original", enabled: true)
            guard close.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            try rejectChapterText(["Original reply", "checksum", "Signature verification log"], in: host)
            _ = try element(in: host, id: "vapor.markdown.link", text: "Release")
            let media = try element(in: host, id: "vapor.session.media", enabled: true)
            guard media.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            _ = try element(in: host, text: "Signature verification log")
            try rejectChapterText(["Original reply", "Both copies"], in: host)
            try writePNG(host, to: closed, size: size)
            let draft = "Check the second mirror"
            editor.draft = draft
            source.revision = nil
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            _ = try element(in: host, text: "Signature verification log")
            guard source.timeouts.count == 2 else { throw CocoaError(.fileReadCorruptFile) }
            source.revision = 1
            _ = try element(in: host, id: "vapor.session.original.retry", enabled: true)
            try rejectChapterText(["Signature verification log", "Corrected signature log", "checksum"], in: host)
            _ = try element(in: host, id: "vapor.markdown.link", text: "Release")
            guard edit.string == draft, source.timeouts == [.seconds(20), .seconds(20), .seconds(4)]
            else { throw CocoaError(.fileReadCorruptFile) }
            try writePNG(host, to: withdrawn, size: size)
            // A later poll alone must not re-open the replacement.
            source.revision = 2
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let retry = try element(in: host, id: "vapor.session.original.retry", enabled: true)
            guard source.timeouts.count == 3, retry.accessibilityPerformPress?() == true
            else { throw CocoaError(.fileReadCorruptFile) }
            _ = try element(in: host, text: "Corrected signature log")
            try rejectChapterText(["Original reply", "Signature verification log", "checksum"], in: host)
            guard edit.string == draft, visibleReply(in: host, placeholder: "Reply to this session") === edit,
                  source.timeouts.count == 4, source.timeouts.last == .seconds(20)
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        return [opened.path, closed.path, withdrawn.path, recovered.path] + (try renderSteering(in: folder, subject: subject))
            + (try renderSessionDecisions(in: folder))
            + (try renderSubmittedReply(in: folder, subject: subject))
    }

    private static func renderSubmittedReply(in folder: URL, subject: SessionApprovalSubject) throws -> [String] {
        let message = "Keep the Friday release date."
        let followUp = "Check the time zone too."
        var sends = 0
        let editor = SessionInput(subject: subject) { args, input, _ in
            let data = try JSONSerialization.jsonObject(with: input)
            if args[2] == "read" {
                let target: [String: Any] = ["subject": data, "instance": String(repeating: "a", count: 32),
                                             "generation": String(repeating: "b", count: 32)]
                return try JSONSerialization.data(withJSONObject: [
                    "target": target, "idle": sends == 0, "prompt_revision": 7 + sends
                ])
            }
            guard args[2] == "send", let body = data as? [String: Any],
                  body["timing"] as? String == "reply", body["text"] as? String == message,
                  let id = body["request_id"] as? String else { throw CocoaError(.fileReadCorruptFile) }
            sends += 1
            return try JSONSerialization.data(withJSONObject: ["request_id": id, "phase": "submitted"])
        }
        let sent = folder.appendingPathComponent("session-reply-submitted.png")
        let next = folder.appendingPathComponent("session-reply-next.png")
        let size = NSSize(width: 320, height: 240)
        let view = SessionInputControl(editor: editor, boundedFeedback: true,
                                       accepting: true, visible: true, state: .idle, current: { true })
            .padding(12).frame(width: size.width, height: size.height, alignment: .bottomLeading)
            .background(VaporTheme.panelBg).preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        try renderPNG(view: view, to: next, size: size) { host in
            _ = try element(in: host, id: "vapor.session.input.send", text: "Reply")
            guard let input = visibleReply(in: host, placeholder: "Reply to this session"),
                  host.window?.makeFirstResponder(input) == true else { throw failure("Expected a reply field") }
            input.insertText(message, replacementRange: input.selectedRange())
            let send = try element(in: host, id: "vapor.session.input.send", text: "Reply", enabled: true)
            guard send.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
            _ = try element(in: host, id: "vapor.session.input.status", text: "Submitted")
            guard sends == 1, let receipt = editor.items.last,
                  editor.submittedReplyID == receipt.id, receipt.text == message else {
                throw failure("The receipt must confirm the exact draft once")
            }
            _ = try element(in: host, id: "vapor.session.input.submitted", text: message)
            _ = try element(in: host, id: "vapor.session.input.send", text: "Queue")
            guard editor.draft.isEmpty, let queue = visibleReply(in: host, placeholder: "Queue for the next turn"),
                  host.window?.makeFirstResponder(queue) == true else { throw failure("Expected a clean next draft") }
            try writePNG(host, to: sent, size: size)
            queue.insertText(followUp, replacementRange: queue.selectedRange())
            let dismiss = try element(in: host, id: "vapor.session.input.dismiss", enabled: true)
            guard dismiss.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
            _ = try element(in: host, id: "vapor.session.input.send", text: "Queue", enabled: true,
                            excluding: "vapor.session.input.submitted")
            guard sends == 1, editor.items.isEmpty, editor.draft == followUp,
                  visibleReply(in: host, placeholder: "Queue for the next turn")?.string == followUp else {
                throw failure("Dismissing a receipt changed the next reply or sent again")
            }
        }
        return [sent.path, next.path]
    }

    // spec[verify notification.answer.seen-version]
    /// Exercise the shared local form in the menu and window. The synthetic
    /// mailbox records a decision only after a separate review and confirm.
    private static func renderSessionDecisions(in folder: URL) throws -> [String] {
        let page = try JSONDecoder().decode(NotificationFormList.self, from: Data(#"""
        {"needs_you":2,"items":[
         {"id":"ntf_preview","title":"Read the build log?","session_id":"release","updated":"2026-12-11T09:00:00.000Z"},
         {"id":"ntf_report","title":"Read the test report?","session_id":"release","updated":"2026-12-11T09:01:00.000Z"}]}
        """#.utf8))
        guard page.items.count == 2 else { throw failure("Expected two session requests") }
        func record(_ item: NotificationFormList.Item, body: String, answer: String? = nil) throws -> NotificationFormRecord {
            let actions = ["allow_once": "Allow once", "reject_once": "Reject once"]
            var json: [String: Any] = ["id": item.id, "title": item.title, "body": body,
                "session_id": "release", "updated": item.updated, "state": answer == nil ? "open" : "resolved",
                "request": ["answer_path": "mailbox", "answer": ["kind": "approval"],
                    "actions": actions.sorted { $0.key < $1.key }.map {
                        ["id": $0.key, "label": $0.value, "surfaces": ["mac"]] as [String: Any]
                    }]]
            if let answer { json["resolution"] = ["reason": "answered", "action": answer] }
            return try JSONDecoder().decode(NotificationFormRecord.self, from: JSONSerialization.data(withJSONObject: json))
        }
        var paths: [String] = []
        let cases = [(320, "reject_once", "Rejected once", false), (560, "allow_once", "Allowed once", false),
                     (320, "allow_once", "Rejected once", true)]
        for (width, action, label, answeredElsewhere) in cases {
            let sent = OSAllocatedUnfairLock(initialState: [String]())
            let item = page.items[answeredElsewhere ? 1 : 0]
            let body = answeredElsewhere ? "Inspect the report for this test run only." : "Inspect the log for this build only."
            let request = try record(item, body: body)
            let receipt = try record(item, body: body, answer: answeredElsewhere ? "reject_once" : action)
            let received = OSAllocatedUnfairLock(initialState: false)
            let (events, signal) = AsyncStream<Void>.makeStream()
            defer { signal.finish() }
            let base = NotificationFormAccess(host: "studio", mountID: "review", surface: "mac",
                receiptKey: { _ in String(repeating: "a", count: 32) },
                list: { _ in page }, show: { id in
                    guard id == request.id else { throw CocoaError(.fileNoSuchFile) }
                    return received.withLock { $0 } || sent.withLock { !$0.isEmpty } ? receipt : request
                }, answer: { id, input in
                    guard id == request.id, input.seen_updated == request.updated else { throw CocoaError(.fileReadCorruptFile) }
                    sent.withLock { $0.append(input.action) }
                    return receipt
                })
            let reader = answeredElsewhere ? base.observing(UUID()) { id in
                if id == item.id { signal.yield(()) }
                return events
            } : base
            guard let access = reader.sessionRequest(item, taskID: "release", isCurrent: { true }), access.list == nil else {
                throw failure("Missing session scope")
            }
            let view = NotificationFormView(access: access, notificationID: item.id)
                .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
            let size = CGSize(width: width, height: 340)
            let review = folder.appendingPathComponent("session-review-\(width).png")
            let done = folder.appendingPathComponent(answeredElsewhere ? "session-peer-answer-320.png" : "session-answer-\(width).png")
            try renderPNG(view: view, to: done, size: size) { host in
                let button = try element(in: host, id: "notification-form-" + action, inScroll: true, enabled: true)
                guard button.accessibilityPerformPress?() == true else { throw failure(action) }
                _ = try element(in: host, id: "notification-form-recipient", text: "Answer to session release", inScroll: true)
                let confirm = try element(in: host, id: "notification-form-confirm", text: "Send answer", inScroll: true, enabled: true)
                guard sent.withLock({ $0.isEmpty }) else { throw failure("Sent before confirmation") }
                if answeredElsewhere {
                    received.withLock { $0 = true }
                    signal.yield(())
                } else {
                    try writePNG(host, to: review, size: size)
                    guard confirm.accessibilityPerformPress?() == true else { throw failure("Expected a separate confirmation") }
                }
                _ = try element(in: host, id: "notification-form-disposition", text: "Answered", inScroll: true,
                                excluding: "notification-form-confirm")
                _ = try element(in: host, id: "notification-form-answer", text: label, inScroll: true)
            }
            guard sent.withLock({ $0 == (answeredElsewhere ? [] : [action]) }) else { throw failure("Unexpected local answer") }
            if !answeredElsewhere { paths.append(review.path) }
            paths.append(done.path)
        }
        return paths
    }

    // spec[verify session.live.steer]
    private static func renderSteering(in folder: URL, subject: SessionApprovalSubject) throws -> [String] {
        let token = String(repeating: "c", count: 32)
        let draft = "Check both mirrors before publishing the release."
        var paths = [String]()
        for width in [320, 560] {
            var sends = 0
            let editor = SessionInput(subject: subject) { args, input, _ in
                let request = try JSONSerialization.jsonObject(with: input)
                if args[2] == "read" {
                    let target: [String: Any] = ["subject": request, "instance": String(repeating: "a", count: 32),
                                                 "generation": String(repeating: "b", count: 32)]
                    var offer: [String: Any] = ["target": target, "idle": false, "prompt_revision": 7]
                    if sends == 0 { offer["steer_turn"] = token }
                    return try JSONSerialization.data(withJSONObject: offer)
                }
                guard args[2] == "send", let body = request as? [String: Any],
                      body["timing"] as? String == "steer", body["steer_turn"] as? String == token,
                      body["text"] as? String == draft, let id = body["request_id"] as? String else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                sends += 1
                return try JSONSerialization.data(withJSONObject: ["request_id": id, "phase": "refused"])
            }
            let size = NSSize(width: width, height: 194)
            let view = SessionInputControl(editor: editor, boundedFeedback: width > 320,
                                           accepting: true, visible: true, state: .working, current: { true })
                .padding(12).frame(width: size.width, height: size.height, alignment: .bottomLeading)
                .background(VaporTheme.panelBg).preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
            let ready = folder.appendingPathComponent("session-steer-\(width).png")
            let retry = folder.appendingPathComponent("session-steer-retry-\(width).png")
            try renderPNG(view: view, to: retry, size: size) { host in
                _ = try element(in: host, id: "vapor.session.input.steer", enabled: false)
                guard let reply = visibleReply(in: host, placeholder: "Queue for the next turn"),
                      !reply.hasMarkedText(), host.window?.makeFirstResponder(reply) == true else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                reply.insertText(draft, replacementRange: reply.selectedRange())
                let steer = try element(in: host, id: "vapor.session.input.steer", text: "Steer now", enabled: true)
                _ = try element(in: host, id: "vapor.session.input.send", text: "Queue", enabled: true)
                try writePNG(host, to: ready, size: size)
                guard steer.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
                _ = try element(in: host, text: "Steer refused. Nothing queued.")
                let check = try element(in: host, id: "vapor.session.input.retry", enabled: true)
                guard check.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
                _ = try element(in: host, id: "vapor.session.input.send", text: "Queue", enabled: true,
                                excluding: "vapor.session.input.steer")
                guard sends == 1, editor.draft == draft,
                      visibleReply(in: host, placeholder: "Queue for the next turn")?.string == draft else { throw CocoaError(.fileReadCorruptFile) }
            }
            paths += [ready.path, retry.path]
        }
        return paths
    }

    static func rejectChapterText(_ forbidden: [String], in host: NSView) throws {
        let text = chapterText(in: host).joined(separator: " ")
        if forbidden.contains(where: text.contains) {
            throw NSError(domain: "VaporSnapshotRenderer", code: 9,
                userInfo: [NSLocalizedDescriptionKey: "The chapter reader displayed stale or redundant text."])
        }
    }

    static func chapterText(in node: AnyObject) -> [String] {
        guard let root = node as? NSObject else { return [] }
        var words: [String] = []
        var pending: [(NSObject, String?)] = [(root, nil)]
        var seen = Set<ObjectIdentifier>()
        while let (item, parentValue) = pending.popLast() {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            func read(_ key: Selector) -> String? {
                guard item.responds(to: key) else { return nil }
                return item.perform(key)?.takeUnretainedValue() as? String
            }
            if let label = read(#selector(NSView.accessibilityLabel)) { words.append(label) }
            let value = read(#selector(NSView.accessibilityValue))
            if let value, !SessionIdentity.same(value, parentValue) { words.append(value) }
            // AppKit can expose one selectable reply on the interaction
            // view and its sole text child. Preserve separate sibling rows.
            let children = accessibilityChildren(of: item)
            for child in children.reversed() {
                pending.append((child, children.count == 1 ? value : nil))
            }
        }
        return words
    }
}

private struct ChapterMenuRow: View {
    let store: PoolStore
    private let coordinator = VaporOverlayCoordinator()

    var body: some View {
        if let task = store.state.tasks.first {
            TaskRowView(task: task, store: store, showHostBadge: false, overlayCoordinator: coordinator)
        }
    }
}

private struct ChapterReader: View {
    let store: PoolStore
    let features: DaemonFeatures
    var check: SessionSummaryCache.ReaderCheck? = nil
    var sharing: SessionChapterRequest? = nil
    @State private var reviewing = false
    @State private var checking = false
    @State private var issue: ChapterShareOffer.Failure?
    private let model = MainWindowModel(defaults: nil)
    let page: (SessionChapterRequest, SessionSummary?) -> Data

    var body: some View {
        if let task = store.state.tasks.first,
           let scope = SessionChapterRequest(task: task, features: features, local: true) {
            let summary = store.summaries.summary(task)
            VStack(alignment: .leading, spacing: 12) {
                SessionDetailView(task: task, store: store, model: model).statusBlock()
                SessionChapterPanel(request: scope, updatedAt: task.updatedAtSecs, summary: summary, check: check) { request in
                    try request.read(page(request, summary))
                }.id(scope)
                if sharing == scope {
                    VStack(alignment: .leading, spacing: 8) {
                        ChapterShareOffer(failure: issue, reviewing: reviewing,
                                          review: { reviewing = true }, allow: { checking = true })
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .task(id: checking) {
                        guard checking else { return }
                        let result = try? await ChapterShareCheck.run(validate: { task }, binding: { Data() }, read: {
                            try scope.read(page(scope, summary))
                        })
                        issue = result == .noSummary ? .noSummary : .ended
                        reviewing = false
                        checking = false
                    }
                }
            }
        }
    }
}

private struct ChapterSample {
    let rows: [SessionSummary]
    let page: Data
    let openPage: Data

    init(_ request: SessionSummaryRequest, turn: Int, chapter: String, latest: String, preview: Bool = false,
         activity: Bool = false, newerReply: (second: String, excerpt: String)? = nil) throws {
        var current: [String: Any] = ["first_turn": activity ? 1 : 2, "last_turn": turn, "summary": chapter]
        let last: [String: Any] = ["turn": turn, "exchange_id": "e\(turn)", "summary": latest]
        var row: [String: Any] = [
            "task_id": "release", "session_id": "wrapper", "source": activity ? "indexed_activity" : "supplied_digests",
            "latest_turn": last, "chapter": current
        ]
        if preview {
            row["pending_from"] = 4
            row["pending_turn"] = ["turn": 4, "exchange_id": "e4", "request": "Check the signature too.",
                                   "response": "The signature matches the release key."]
        } else if let newerReply {
            row["pending_from"] = 4
            row["reply_excerpt"] = ["turn": 5, "exchange_id": "e5", "summary": newerReply.excerpt]
        }
        row["trail_session_id"] = request.tasks.first?.trailID
        rows = try request.read(JSONSerialization.data(withJSONObject: ["host_id": "demo", "sessions": [row]]))
        row["chapter"] = nil
        row["reply_excerpt"] = nil
        row["state"] = "ready"
        row["host_id"] = "demo"
        var previous: [String: Any] = ["first_turn": 1, "last_turn": 1, "title": "Baseline",
                                       "summary": "The builds agree."]
        row["chapters"] = activity ? [current] : [previous, current]
        page = try JSONSerialization.data(withJSONObject: row)
        if let newerReply {
            // The expanded current chapter supplies its last turn in the list.
            row["latest_turn"] = nil
            current["turns"] = [["turn": 2, "exchange_id": "e2", "summary": newerReply.second], last]
        } else {
            previous["turns"] = [["turn": 1, "exchange_id": "e1", "summary": "Compared both builds."]]
        }
        row["chapters"] = [previous, current]
        openPage = try JSONSerialization.data(withJSONObject: row)
    }
}
#endif
