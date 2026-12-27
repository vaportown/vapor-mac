// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

private final class NoBindingNetwork: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

@MainActor
final class SessionBindingTests: XCTestCase {
    @MainActor private final class Host {
        enum Summary { case current, waiting, newerReply, preview, caughtUp }
        var summary = Summary.current
        var summaryRequests = [[String]]()
        var summaryVisit = UUID()
        var leaveDuringSummaryRead = false
        var pendingText = "Signed."
        var digestText = "Checks passed."
        var replyText = "Uploaded the package."
        var fallback: String?
        var calls = [String]()
        var duringRead: (() -> Void)?
        var steerTurn: String?
        var refused = false
        var idle = true
        var failRead = false
        var submitted = false
        var duringSend: (() -> Void)?
        var sent: [String: Any]?

        func run(_ args: [String], _ body: Data, _ endpoint: DaemonEndpoint) async throws -> Data {
            let verb = args[2]
            XCTAssertEqual(args, ["sessions", "input", verb, "--stdin"])
            XCTAssertEqual(endpoint, .defaultLocal)
            calls.append(verb)
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            if verb == "read" {
                duringRead?()
                if failRead { return Data("{}".utf8) }
                let target: [String: Any] = ["subject": input, "instance": String(repeating: "1", count: 32),
                                             "generation": String(repeating: "2", count: 32)]
                var offer: [String: Any] = ["target": target, "idle": idle, "prompt_revision": 7]
                offer["steer_turn"] = steerTurn
                return try JSONSerialization.data(withJSONObject: offer)
            }
            if verb == "status" {
                XCTAssertEqual(input["request_id"] as? String, sent?["request_id"] as? String)
            } else {
                XCTAssertEqual(verb, "send")
                sent = input
                duringSend?()
            }
            if submitted || refused {
                return try JSONSerialization.data(withJSONObject: ["request_id": try XCTUnwrap(input["request_id"]),
                                                                   "phase": refused ? "refused" : "submitted"])
            }
            throw URLError(.timedOut)
        }
    }

    private func row(_ id: String = "book", native: String = "1", account: String = "desk",
                     attention: TaskAttention? = nil, headline: String = "Reviewed the logs",
                     state: TaskState = .idle) -> TaskRecord {
        TaskRecord(id: id, prompt: "Audit the build", title: "Release checks", provider: .codex,
                   cwd: "/fixture", project: "demo", rexSession: "shell", accountId: account,
                   sessionId: "wrapper", pid: 41, state: state, headline: headline,
                   createdAtSecs: 1, updatedAtSecs: 2, hostId: "studio", attention: attention,
                   facets: ["vapor.native_session": .object(["provider": .string("codex"),
                      "id": .string(native + "1111111-1111-1111-1111-111111111111")])])
    }

    private func withPanel(_ run: (SessionBindings, PoolStore, MainWindowModel, Host) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoBindingNetwork.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let host = Host()
        let inputs = SessionInputs(run: host.run)
        let store = PoolStore(session: session, environment: [
            "VAPOR_DAEMON_URL": "http://127.0.0.1:1",
            "VAPOR_MAC_LOG_PATH": root.appendingPathComponent("log").path,
            "VAPOR_MAC_STATE_PATH": root.appendingPathComponent("state").path
        ], loadCloudToken: { nil }, connectionModeOverride: .local(.defaultLocal), locateRex: { nil },
           sessionInputs: inputs, summaryRead: { batch in
               host.summaryRequests.append(batch.tasks.map(\.taskID))
               if host.leaveDuringSummaryRead { host.summaryVisit = UUID() }
               let selection = try XCTUnwrap(batch.tasks.first)
               let last = host.summary == .caughtUp ? 5 : 3
               var response: [String: Any] = [
                   "task_id": selection.taskID, "session_id": "wrapper",
                   "trail_session_id": try XCTUnwrap(selection.trailID), "source": "supplied_digests",
                   "chapter": ["first_turn": 1, "last_turn": last, "title": "Private title", "summary": "Verified the package."],
                   "latest_turn": ["turn": last, "exchange_id": "e\(last)", "summary": host.digestText]
               ]
               if let fallback = host.fallback {
                   response["chapter"] = ["first_turn": 1, "last_turn": 1, "title": "Summary unavailable",
                                          "summary": "The first turn has no generated summary."]
                   response["latest_turn"] = ["turn": 1, "exchange_id": "e1", "summary": fallback]
               }
               if host.summary != .current && host.summary != .caughtUp { response["pending_from"] = 4 }
               if host.summary == .newerReply {
                   response["reply_excerpt"] = ["turn": 5, "exchange_id": "e5", "summary": host.replyText]
               } else if host.summary == .preview {
                   response["pending_turn"] = ["turn": 4, "exchange_id": "e4", "request": "Sign it.", "response": host.pendingText]
               }
               return try JSONSerialization.data(withJSONObject: ["host_id": batch.hostID, "sessions": [response]])
           })
        store.isMainWindowOpen = true
        defer { store.isMainWindowOpen = false }
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.hosts = [.init(hostId: "studio", name: "Studio", online: true,
                                   lastSeenSecs: 2, projectCount: 1, activeTasks: 1)]
        store.state.tasks = [row()]
        store.sessionsLoaded = true
        store.daemonFeatures = .init(version: "fixture", features: [
            SessionApprovalMount.feature, SessionInput.feature, "history-session-summaries-v2"
        ], host: "studio")
        let model = MainWindowModel(defaults: nil)
        let binding = SessionBindings(store: store, model: model)
        defer { binding.detach() }
        try await run(binding, store, model, host)
    }

    func testOnlyDisplayedRowsMayOpenAndOnlyBoundPrivateTextMayReturn() async throws {
        try await withPanel { bindings, store, model, host in
            let task = row()
            let card = try XCTUnwrap(bindings.card(task))
            XCTAssertEqual(card.epoch, bindings.card(task)?.epoch)
            XCTAssertNil(bindings.card(row("absent")))
            bindings.trim(to: [])
            XCTAssertFalse(bindings.select(card))
            XCTAssertTrue(bindings.select(try XCTUnwrap(bindings.card(task))))
            let first = try XCTUnwrap(bindings.reader())
            XCTAssertTrue(first.canCheckSummaries)
            XCTAssertNotNil(SessionSummaryReview.current(store, model))
            XCTAssertEqual(first.launchPrompt, "Audit the build")
            XCTAssertEqual(first.latest, "Reviewed the logs")
            let surface = UUID()
            store.summaries.setVisible([task.hostIdentity], in: surface)
            defer { store.summaries.setVisible([], in: surface) }
            store.summaries.update(store: store, force: true)
            await store.summaries.refresh?.value
            let updated = try XCTUnwrap(bindings.reader())
            XCTAssertFalse(updated.canCheckSummaries)
            XCTAssertNil(SessionSummaryReview.current(store, model))
            XCTAssertEqual(updated.epoch, first.epoch)
            XCTAssertEqual(updated.title, "Release checks")
            XCTAssertEqual(updated.chapterTitle, "Private title")
            XCTAssertEqual(updated.chapter, "Verified the package.")
            XCTAssertEqual(updated.latestLabel, "Latest turn 3")
            XCTAssertEqual(updated.latest, "Checks passed.")
            let published = try XCTUnwrap(bindings.card(task))
            XCTAssertEqual(published.title, "Release checks")
            XCTAssertEqual(published.detail, updated.latest)
            model.filter = "absent project"
            XCTAssertNil(bindings.card(task))
            XCTAssertNil(bindings.reader())
            XCTAssertFalse(bindings.select(published))
            model.filter = ""
            let before = try XCTUnwrap(bindings.card(task))
            let other = row(native: "2")
            store.state.tasks = [other]
            XCTAssertFalse(bindings.select(before))
            XCTAssertNotEqual(before.epoch, bindings.card(other)?.epoch)
            XCTAssertTrue(try XCTUnwrap(bindings.reader()).chapter.isEmpty)
            XCTAssertNil(bindings.reader()?.chapterTitle)
            XCTAssertTrue(host.calls.isEmpty)
        }
    }

    // spec[verify session.grid.activity] spec[verify markdown.rich.shared]
    func testFirstCardFrameUsesTheCurrentReplyAndRetiresItsOldAccessibleLabel() async throws {
        try await withPanel { bindings, store, _, host in
            let task = row()
            let surface = UUID()
            store.summaries.setVisible([task.hostIdentity], in: surface)
            defer { store.summaries.setVisible([], in: surface) }
            host.summary = .preview
            for (input, line) in [
                ("The new **cover** clears the trim.", "The new cover clears the trim."),
                ("Read [the proof](https://press.invalid/guide). Ready?", "Read the proof. Ready?"),
                ("", "Sign it.")
            ] {
                host.pendingText = input
                store.summaries.update(store: store, force: true)
                let deadline = ContinuousClock.now + .seconds(3)
                while store.summaries.summary(task)?.pendingTurn?.response != input, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                let card = try XCTUnwrap(bindings.card(task))
                XCTAssertEqual(card.status, "Summarizing")
                XCTAssertEqual(card.detail, line)
                XCTAssertEqual(card.latestResult, "Checks passed.")
                XCTAssertEqual(store.summaries.summary(task)?.pendingTurn?.response, input)
                var nodes = [VaporScene.Node]()
                let box = CGRect(x: 0, y: 0, width: 296, height: 120)
                card.place(box, clip: box, selected: true, hovered: false, into: &nodes)
                let key = VaporScene.Card.key(card.id)
                XCTAssertEqual(nodes.first { $0.id == "detail." + key }?.text, line)
                let ax = try XCTUnwrap(nodes.first { $0.id == key }?.label)
                XCTAssertTrue(ax.contains(line))
                XCTAssertFalse(ax.contains("**") || ax.contains("press.invalid"))
                if input.isEmpty { XCTAssertFalse(ax.contains("the proof")) }
            }
        }
    }

    // spec[verify summary.reader.recovery] spec[verify session.live.revocation]
    func testSummaryReviewRereadsOnlyItsSavedTurnAndRejectsAClosedVisit() async throws {
        try await withPanel { bindings, store, model, host in
            let task = row()
            model.select(task.hostIdentity, store: store)
            store.daemonFeatures = .init(version: "fixture", features: [
                SessionApprovalMount.feature, SessionInput.feature, "history-session-summaries-v2",
                "history-reply-excerpt-v1", "history-auto-summaries-v2", "history-chapters-v1"
            ], host: "studio")
            let surface = UUID()
            store.summaries.setVisible([task.hostIdentity], in: surface, reading: true)
            defer { store.summaries.setVisible([], in: surface) }
            host.summary = .newerReply
            store.summaries.update(store: store, force: true)
            await store.summaries.refresh?.value
            XCTAssertEqual(try XCTUnwrap(bindings.reader()).summaryGap, 4)
            let review = try XCTUnwrap(SessionSummaryReview.current(store, model))
            let original = host.summaryVisit
            let check = try XCTUnwrap(review.savedSummary(for: task, store: store, model: model) {
                host.summaryVisit == original
            })
            let retry = try XCTUnwrap(check.retry)
            XCTAssertEqual(host.summaryRequests, [[task.id]])
            let unchanged = await retry()
            XCTAssertTrue(unchanged)
            XCTAssertEqual(review.context(for: task, store: store), .gap(4, reply: 5))

            // Leaving and returning to the same settings page while the
            // single-session request is in flight must retire its result.
            host.summary = .caughtUp
            host.leaveDuringSummaryRead = true
            let abandoned = await retry()
            XCTAssertFalse(abandoned)
            host.leaveDuringSummaryRead = false
            let retired = await retry()
            XCTAssertFalse(retired)
            XCTAssertEqual(host.summaryRequests, Array(repeating: [task.id], count: 3))
            XCTAssertEqual(review.context(for: task, store: store), .gap(4, reply: 5))

            let reopened = host.summaryVisit
            let current = try XCTUnwrap(review.savedSummary(for: task, store: store, model: model) {
                host.summaryVisit == reopened
            })
            let read = try XCTUnwrap(current.retry)
            let sameHead = await read()
            XCTAssertFalse(sameHead)
            let updated = try XCTUnwrap(bindings.reader())
            XCTAssertEqual(updated.latestLabel, "Latest turn 5")
            XCTAssertNil(updated.summaryGap)
            XCTAssertNil(SessionSummaryReview.current(store, model))
            XCTAssertNil(review.savedSummary(for: task, store: store, model: model, while: { true }))
            let again = await read()
            XCTAssertFalse(again)
            XCTAssertEqual(host.summaryRequests, Array(repeating: [task.id], count: 4))
            XCTAssertTrue(host.calls.isEmpty)
        }
    }

    // spec[verify summary.reader.recovery] spec[verify ui.focus.navigation]
    func testOnlyTheOpenSummaryReviewCanFocusThePromptAndBothDraftsSurvive() async throws {
        for compact in [false, true] {
            try await withPanel { bindings, store, model, host in
                let task = row()
                let features = [SessionApprovalMount.feature, SessionInput.feature,
                                "history-session-summaries-v2", "history-auto-summaries-v1"]
                store.daemonFeatures = .init(version: "fixture", features: features, host: "studio")
                model.compactLayout = compact
                model.select(task.hostIdentity, store: store, pushCompactDetail: compact)
                store.summaries.update(store: store)
                let focus = store.promptFocusRequest
                let visit = UUID()
                @MainActor func press(_ review: SessionSummaryReview, from route: SessionScenePanel.Route? = nil) {
                    review.openPrompt(from: route ?? .summaries(review, visit: visit), visit: visit,
                                      task: task, store: store, model: model)
                }
                press(try XCTUnwrap(SessionSummaryReview.current(store, model)))
                XCTAssertEqual(store.promptFocusRequest, focus)

                store.daemonFeatures = .init(version: "fixture", features: features + ["history-auto-summaries-v2"], host: "studio")
                let review = try XCTUnwrap(SessionSummaryReview.current(store, model))
                press(review, from: .history)
                press(review, from: .summaries(review))
                XCTAssertEqual(store.promptFocusRequest, focus)
                store.state.tasks = [row(native: "2")]
                press(review)
                XCTAssertEqual(store.promptFocusRequest, focus)
                store.state.tasks = [task]

                // Leave and return before SwiftUI can replace the old button.
                let held = try XCTUnwrap(SessionSummaryReview.current(store, model))
                model.select("another", store: store, pushCompactDetail: compact)
                model.select(task.hostIdentity, store: store, pushCompactDetail: compact)
                let current = try XCTUnwrap(SessionSummaryReview.current(store, model))
                XCTAssertNotEqual(current, held)
                press(held)
                XCTAssertEqual(store.promptFocusRequest, focus)
                XCTAssertEqual(model.pane, .sessions)

                // Reselecting the same row and refreshing keep this visit.
                model.select(task.hostIdentity, store: store, pushCompactDetail: compact)
                store.summaries.update(store: store)
                await bindings.refresh()
                let reader = try XCTUnwrap(bindings.reader())
                XCTAssertTrue(bindings.edit(reader, text: "Keep my reply"))
                let editor = store.sessionInputs.editor(try XCTUnwrap(store.inputMount(task, listed: true)))
                store.dispatchPrompt = "My separate draft"
                let target = store.attachmentTarget
                XCTAssertEqual(SessionSummaryReview.current(store, model), current)
                press(current)
                XCTAssertEqual(store.promptFocusRequest, focus + 1)
                XCTAssertEqual(model.pane, compact ? .newSession : .sessions)
                XCTAssertFalse(model.compactShowsDetail)
                if !compact { XCTAssertEqual(model.panelSelection, task.hostIdentity) }
                XCTAssertEqual(store.attachmentTarget, target)
                XCTAssertEqual(store.dispatchPrompt, "My separate draft")
                XCTAssertEqual(editor.draft, "Keep my reply")
                XCTAssertEqual(host.calls, ["read"])
            }
        }
    }

    // spec[verify summary.turn.automatic] spec[verify summary.final.fallback]
    func testCheckSummariesStaysAvailableForAnExcerptOrStatusInTheDigest() async throws {
        try await withPanel { bindings, store, model, host in
            let task = row()
            model.select(task.hostIdentity, store: store)
            let surface = UUID()
            store.summaries.setVisible([task.hostIdentity], in: surface, reading: true)
            defer { store.summaries.setVisible([], in: surface) }

            let outcomes: [(String, SessionSummaryContext)] = [
                ("Excerpt · Checked the sample.", .excerpt(1)),
                ("Summary unavailable. Open the original reply.", .status(1, .original)),
                ("Summary unavailable. Turn failed.", .status(1, .failed)),
                ("Summary unavailable. Turn interrupted.", .status(1, .interrupted)),
                ("Summary unavailable. Turn exceeds the size limit.", .status(1, .oversized)),
                ("Summary unavailable. This turn exceeds the helper fuel limit.", .status(1, .fuel))
            ]
            for (fallback, expected) in outcomes {
                host.fallback = fallback
                store.summaries.update(store: store, force: true)
                await store.summaries.refresh?.value
                let summary = try XCTUnwrap(store.summaries.summary(task))
                XCTAssertTrue(summary.hasDigest)
                XCTAssertNil(summary.pendingFrom)
                let reader = try XCTUnwrap(bindings.reader())
                XCTAssertNil(reader.chapterTitle)
                XCTAssertTrue(reader.chapter.isEmpty)
                XCTAssertNil(reader.chapterText)
                XCTAssertEqual(reader.latest, fallback)
                XCTAssertEqual(reader.sourceLabel, "Latest turn 1")
                XCTAssertTrue(reader.canCheckSummaries)
                let review = try XCTUnwrap(SessionSummaryReview.current(store, model))
                XCTAssertEqual(review.context(for: task, store: store), expected)
                XCTAssertFalse(expected.text.contains(fallback))
                XCTAssertFalse(expected.text.contains("Summary unavailable"))
                XCTAssertNil(review.context(for: row(native: "2"), store: store))
                XCTAssertFalse(SessionSummarySetup.offered(provider: .codex, host: "studio", localHost: "remote", summary: summary))
                XCTAssertFalse(SessionSummarySetup.offered(provider: .unknown("future"), host: "studio", localHost: "studio", summary: summary))
            }

            host.fallback = nil
            store.summaries.update(store: store, force: true)
            await store.summaries.refresh?.value
            let generated = try XCTUnwrap(bindings.reader())
            XCTAssertEqual(generated.sourceLabel, "Summary")
            XCTAssertFalse(generated.canCheckSummaries)
            XCTAssertNil(SessionSummaryReview.current(store, model))
            XCTAssertTrue(host.calls.isEmpty)
        }
    }

    // spec[verify summary.turn.automatic] spec[verify summary.final.fallback]
    func testCheckSummariesFollowsAGapAfterAVerifiedChapterUntilPreviewOrCompletion() async throws {
        try await withPanel { bindings, store, model, host in
            let task = row()
            model.select(task.hostIdentity, store: store)
            store.daemonFeatures = .init(version: "fixture", features: [
                SessionApprovalMount.feature, SessionInput.feature, "history-session-summaries-v2", "history-reply-excerpt-v1"
            ], host: "studio")
            let surface = UUID()
            store.summaries.setVisible([task.hostIdentity], in: surface, reading: true)
            defer { store.summaries.setVisible([], in: surface) }
            @MainActor func refresh(_ state: Host.Summary) async throws -> VaporScene.Reader {
                host.summary = state
                store.summaries.update(store: store, force: true)
                await store.summaries.refresh?.value
                return try XCTUnwrap(bindings.reader())
            }
            let waiting = try await refresh(.waiting)
            XCTAssertEqual(waiting.chapter, "Verified the package.")
            XCTAssertEqual(waiting.latest, "Checks passed.")
            XCTAssertEqual(waiting.summaryGap, 4)
            XCTAssertTrue(waiting.canCheckSummaries)
            let review = try XCTUnwrap(SessionSummaryReview.current(store, model))
            XCTAssertEqual(review.context(for: task, store: store), .gap(4, reply: nil))
            let reply = try await refresh(.newerReply)
            XCTAssertEqual(reply.epoch, waiting.epoch)
            XCTAssertEqual(reply.latest, "Uploaded the package.")
            XCTAssertEqual(reply.summaryGap, 4)
            XCTAssertEqual(reply.chapter, waiting.chapter)
            XCTAssertTrue(reply.canCheckSummaries)
            XCTAssertEqual(SessionSummaryReview.current(store, model), review)
            XCTAssertEqual(review.context(for: task, store: store), .gap(4, reply: 5))
            let summary = try XCTUnwrap(store.summaries.summary(task))
            XCTAssertFalse(SessionSummarySetup.offered(provider: .codex, host: "studio", localHost: "remote", summary: summary))
            XCTAssertFalse(SessionSummarySetup.offered(provider: .unknown("future"), host: "studio", localHost: "studio", summary: summary))

            // A live preview schedules follow-up reads. Inspect the first
            // publication and supersede the poll with the completed batch.
            host.summary = .preview
            store.summaries.update(store: store, force: true)
            let deadline = ContinuousClock.now + .seconds(3)
            while store.summaries.summary(task)?.pendingTurn == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let preview = try XCTUnwrap(bindings.reader())
            XCTAssertEqual(preview.preview?.turn, 4)
            XCTAssertNil(preview.summaryGap)
            XCTAssertFalse(preview.canCheckSummaries)
            XCTAssertNil(review.context(for: task, store: store))
            XCTAssertNil(SessionSummaryReview.current(store, model))
            let current = try await refresh(.caughtUp)
            XCTAssertEqual(current.chapter, waiting.chapter)
            XCTAssertEqual(current.latestLabel, "Latest turn 5")
            XCTAssertNil(current.summaryGap)
            XCTAssertFalse(current.canCheckSummaries)
            XCTAssertNil(review.context(for: task, store: store))
            XCTAssertNil(SessionSummaryReview.current(store, model))
            XCTAssertTrue(host.calls.isEmpty)
        }
    }

    private static func certifiedReply(_ request: OriginalTurnRequest, text: String,
                                       media: Bool = false) throws -> OriginalTurnRequest.Reply {
        let query = try JSONEncoder().encode(request)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: query) as? [String: Any])
        object["state"] = "ready"
        object["source_revision"] = String(repeating: "a", count: 64)
        object["response"] = text
        object["attachments"] = media ? [["id": String(repeating: "b", count: 64), "kind": "image", "label": "Cover"]] : []
        return try request.read(JSONSerialization.data(withJSONObject: object))
    }

    // spec[verify summary.reader.disclosure] spec[verify session.live.revocation]
    func testOriginalUsesItsOwnExchangeAndOnlyItsLiveTextCanBeCopied() async throws {
        try await checkOriginalExchanges(reply: "Uploaded the package.")
    }

    // spec[verify summary.reader.disclosure] spec[verify summary.final.fallback]
    func testIdenticalSummaryAndLaterReplyKeepSeparateOriginals() async throws {
        try await checkOriginalExchanges(reply: "Checks passed.")
    }

    private func checkOriginalExchanges(reply text: String) async throws {
        try await withPanel { bindings, store, model, host in
            let task = row()
            host.summary = .newerReply
            host.replyText = text
            model.select(task.hostIdentity, store: store)
            let surface = UUID()
            store.summaries.setVisible([task.hostIdentity], in: surface, reading: true)
            defer { store.summaries.setVisible([], in: surface) }
            store.daemonFeatures = .init(version: "fixture", features: [
                SessionApprovalMount.feature, SessionInput.feature, "history-session-summaries-v2",
                "history-reply-excerpt-v1", "history-chapters-v1", "history-turn-original-v1"
            ], host: "studio")
            await store.summaries.refresh?.value
            var exchanges = [String]()
            bindings.originalActive = { true }
            bindings.readOriginal = { request, timeout in
                XCTAssertEqual(timeout, .seconds(20))
                let exchange = String(decoding: try XCTUnwrap(request.identity.last), as: UTF8.self)
                exchanges.append(exchange)
                return try Self.certifiedReply(request, text: exchange == "e3" ? "" : "See https://press.invalid/cover", media: true)
            }
            let first = try XCTUnwrap(bindings.reader())
            let earlier = try XCTUnwrap(first.original(for: first.completed?.passage))
            let latest = try XCTUnwrap(first.original(for: first.responseText))
            XCTAssertEqual([earlier.turn, latest.turn], [3, 5])
            XCTAssertEqual(earlier.parent.text, "Checks passed.")
            XCTAssertEqual(latest.parent.text, text)
            XCTAssertFalse(earlier.parent === latest.parent)
            XCTAssertTrue(exchanges.isEmpty)
            bindings.original(first, latest)
            bindings.original(first, latest)
            XCTAssertEqual(bindings.reader()?.original(for: latest.parent)?.state, .loading)
            await bindings.originalRead?.value
            let expanded = try XCTUnwrap(bindings.reader())
            let reply = try XCTUnwrap(expanded.original(for: latest.parent)?.passage)
            let link = VaporScene.Target(id: "review", epoch: expanded.epoch, intent: .action("review"),
                                         edit: reply.revision, session: expanded.id)
            XCTAssertEqual(reply.runs.compactMap(\.address), ["https://press.invalid/cover"])
            XCTAssertTrue(bindings.permits(reply))
            XCTAssertTrue(bindings.permits(reply, target: link))
            XCTAssertEqual(exchanges, ["e5"])
            bindings.original(expanded, earlier)
            XCTAssertFalse(bindings.permits(reply))
            XCTAssertFalse(bindings.permits(reply, target: link))
            await bindings.originalRead?.value
            let media = try XCTUnwrap(bindings.reader())
            XCTAssertEqual(media.original(for: earlier.parent)?.state, .expanded(nil, media: 1))
            XCTAssertEqual(media.original(for: latest.parent)?.state, .folded)
            bindings.original(first, latest)
            XCTAssertNil(bindings.originalRead)
            XCTAssertEqual(exchanges, ["e5", "e3"])
            XCTAssertTrue(host.calls.isEmpty)
        }
    }

    // spec[verify summary.reader.disclosure] spec[verify summary.reader.recovery]
    // spec[verify markdown.source.utf8] spec[verify session.live.revocation]
    func testAnOpenOriginalStaysWithItsTurnAsANewerExcerptComesAndGoes() async throws {
        try await withPanel { bindings, store, model, host in
            let task = row(), surface = UUID()
            host.summary = .waiting
            host.digestText = "Checked café."
            host.replyText = host.digestText
            model.select(task.hostIdentity, store: store)
            store.summaries.setVisible([task.hostIdentity], in: surface, reading: true)
            defer { store.summaries.setVisible([], in: surface) }
            let features = [SessionApprovalMount.feature, SessionInput.feature, "history-session-summaries-v2",
                            "history-reply-excerpt-v1", "history-chapters-v1", "history-turn-original-v1"]
            store.daemonFeatures = .init(version: "fixture", features: features, host: "studio")
            await store.summaries.refresh?.value
            @MainActor func publish(_ state: Host.Summary) async throws -> VaporScene.Reader {
                host.summary = state
                store.summaries.update(store: store, force: true)
                await store.summaries.refresh?.value
                return try XCTUnwrap(bindings.reader())
            }
            var reads = [String]()
            bindings.originalActive = { true }
            bindings.readOriginal = { request, _ in
                reads.append(String(decoding: try XCTUnwrap(request.identity.last), as: UTF8.self))
                return try Self.certifiedReply(request, text: "Original proof.")
            }
            let first = try XCTUnwrap(bindings.reader())
            let open = try XCTUnwrap(first.disclosure(at: "response.original"))
            bindings.original(first, open)
            await bindings.originalRead?.value
            let answer = try XCTUnwrap(bindings.reader()?.original(for: open.parent)?.passage)
            let both = try await publish(.newerReply)
            XCTAssertTrue(both.disclosure(at: "turn.summary.original")?.passage === answer)
            let later = try XCTUnwrap(both.disclosure(at: "response.original"))
            XCTAssertEqual(later.turn, 5)
            XCTAssertEqual(later.state, .folded)
            XCTAssertTrue(bindings.permits(answer))

            // A busy excerpt check still returns the unchanged digest.
            let single = try await publish(.waiting)
            XCTAssertTrue(single.disclosure(at: "response.original")?.passage === answer)
            bindings.original(both, later)
            XCTAssertNil(bindings.originalRead)
            XCTAssertFalse(bindings.permits(later.parent))
            XCTAssertEqual(reads, ["e3"])

            // A same-exchange correction can compare equal as a Swift String.
            host.digestText = "Checked cafe\u{301}."
            XCTAssertEqual(host.digestText, host.replyText)
            XCTAssertFalse(host.digestText.utf8.elementsEqual(host.replyText.utf8))
            let corrected = try await publish(.newerReply)
            let fresh = try XCTUnwrap(corrected.disclosure(at: "turn.summary.original"))
            XCTAssertEqual(fresh.state, .folded)
            XCTAssertFalse(bindings.permits(answer))
            host.digestText = host.replyText
            let restored = try await publish(.waiting)
            bindings.original(first, open)
            XCTAssertNil(bindings.originalRead)
            XCTAssertFalse(bindings.permits(answer))
            let offered = try XCTUnwrap(restored.disclosure(at: "response.original"))
            XCTAssertTrue(bindings.permits(offered.parent))
            store.daemonFeatures = .init(version: "fixture", features: features, host: "other")
            bindings.original(restored, offered)
            XCTAssertNil(bindings.originalRead)
            XCTAssertEqual(reads, ["e3"])
            XCTAssertTrue(host.calls.isEmpty)
        }
    }

    // spec[verify summary.reader.disclosure] spec[verify summary.reader.recovery]
    func testOriginalCrossingReaderClockConfirmsBeforeDisclosure() async throws {
        try await withPanel { bindings, store, model, _ in
            let task = row(), surface = UUID()
            model.select(task.hostIdentity, store: store)
            store.summaries.setVisible([task.hostIdentity], in: surface, reading: true)
            defer { store.summaries.setVisible([], in: surface) }
            store.daemonFeatures = .init(version: "fixture", features: [
                SessionApprovalMount.feature, SessionInput.feature, "history-session-summaries-v2",
                "history-chapters-v1", "history-turn-original-v1"
            ], host: "studio")
            await store.summaries.refresh?.value
            var reader = try XCTUnwrap(bindings.reader())
            let summary = try XCTUnwrap(store.summaries.summary(task))
            let parent = try XCTUnwrap(reader.responseText)
            // A second cache supplies only the real reader clock. With no
            // rows to load it cannot launch any competing summary reads.
            var now = ContinuousClock.now
            let clock = SessionSummaryCache(read: { _ in throw CancellationError() }, now: { now })
            let current: @MainActor () -> UInt64? = {
                let check = clock.readerCheck(for: task.hostIdentity, active: true)
                return check.eligible ? check.revision : nil
            }
            var serial: UInt64 = 100
            func next() -> UInt64 { serial += 1; return serial }
            enum Scenario: CaseIterable { case unchanged, replaced, failed, hidden, expired }
            for scenario in Scenario.allCases {
                clock.setVisible([task.hostIdentity], in: surface, reading: true)
                clock.update(local: true, features: store.daemonFeatures, tasks: [])
                let originals = SessionOriginals()
                _ = originals.project(&reader, task: task, summary: summary, store: store, visit: 1, next: next)
                let offer = try XCTUnwrap(reader.original(for: parent))
                let start = try XCTUnwrap(current())
                var deadlines = [Duration]()
                originals.activate(offer, revision: start, recheck: false, next: next, read: { [reader] request, timeout in
                    deadlines.append(timeout)
                    if deadlines.count == 1 {
                        now = now.advanced(by: .seconds(20))
                        clock.recheckIfDue { true }
                        XCTAssertNotEqual(current(), start)
                        if scenario == .hidden { clock.setVisible([], in: surface) }
                        if scenario == .failed { throw URLError(.timedOut) }
                    } else {
                        var waiting = reader
                        _ = originals.project(&waiting, task: task, summary: summary, store: store, visit: 1, next: next)
                        XCTAssertEqual(waiting.original(for: parent)?.state, .loading)
                        if scenario == .expired {
                            now = now.advanced(by: .seconds(20))
                            clock.recheckIfDue { true }
                        }
                    }
                    let text = scenario == .replaced && deadlines.count > 1 ? "Replacement" : "Original"
                    return try Self.certifiedReply(request, text: text)
                }, current: current)
                await originals.pending?.value
                let stopped = scenario == .hidden || scenario == .failed
                XCTAssertEqual(deadlines, stopped ? [.seconds(20)] : [.seconds(20), .seconds(4)])
                _ = originals.project(&reader, task: task, summary: summary, store: store, visit: 1, next: next)
                let result = try XCTUnwrap(reader.original(for: parent))
                if scenario == .unchanged {
                    let text = try XCTUnwrap(result.passage)
                    XCTAssertEqual(text.text, "Original")
                    XCTAssertNil(originals.parent(of: text, revision: start))
                    let confirmed = try XCTUnwrap(current())
                    XCTAssertTrue(originals.parent(of: text, revision: confirmed) === parent)
                } else {
                    XCTAssertEqual(result.state, .unavailable)
                }
                XCTAssertNil(originals.pending)
            }
        }
    }

    // spec[verify summary.reader.disclosure] spec[verify summary.reader.recovery]
    func testFoldWithdrawalAndRebindingRetireOriginalPressesAndLateAnswers() async throws {
        try await withPanel { bindings, store, model, host in
            let task = row()
            model.select(task.hostIdentity, store: store)
            let surface = UUID()
            store.summaries.setVisible([task.hostIdentity], in: surface, reading: true)
            defer { store.summaries.setVisible([], in: surface) }
            let base = [SessionApprovalMount.feature, SessionInput.feature, "history-session-summaries-v2", "history-chapters-v1"]
            let supported = DaemonFeatures(version: "fixture", features: base + ["history-turn-original-v1"], host: "studio")
            let denied = DaemonFeatures(version: "fixture", features: base, host: "studio")
            store.daemonFeatures = denied
            await store.summaries.refresh?.value
            let hidden = try XCTUnwrap(bindings.reader())
            XCTAssertNotNil(hidden.responseText)
            XCTAssertTrue(hidden.originals.isEmpty)
            store.daemonFeatures = supported
            bindings.originalActive = { true }
            var attempts = 0
            bindings.readOriginal = { request, _ in
                attempts += 1
                if attempts == 1 { throw URLError(.timedOut) }
                if attempts == 2 {
                    // Change only the capability and restore it before a frame.
                    store.daemonFeatures = denied
                    store.daemonFeatures = supported
                }
                return try Self.certifiedReply(request, text: "The signed copy.")
            }
            defer { bindings.readOriginal = { _, _ in throw CancellationError() } }
            let first = try XCTUnwrap(bindings.reader())
            let show = try XCTUnwrap(first.originals.first)
            bindings.original(first, show)
            let loading = try XCTUnwrap(bindings.reader())
            let cancel = try XCTUnwrap(loading.originals.first)
            XCTAssertNotEqual(show.binding, 0)
            XCTAssertEqual(cancel.binding, show.binding)
            let inFlight = try XCTUnwrap(bindings.originalRead)
            bindings.original(loading, cancel)
            await inFlight.value
            XCTAssertEqual(attempts, 0)
            let folded = try XCTUnwrap(bindings.reader())
            bindings.original(folded, try XCTUnwrap(folded.originals.first))
            await bindings.originalRead?.value
            let failed = try XCTUnwrap(bindings.reader())
            let retry = try XCTUnwrap(failed.originals.first)
            XCTAssertEqual(retry.state, .unavailable)
            XCTAssertEqual(retry.binding, show.binding)
            XCTAssertNil(bindings.originalRead)
            bindings.original(failed, retry)
            await bindings.originalRead?.value
            let restored = try XCTUnwrap(bindings.reader())
            let fresh = try XCTUnwrap(restored.originals.first)
            XCTAssertEqual(fresh.state, .folded)
            XCTAssertNotEqual(fresh.revision, retry.revision)
            XCTAssertTrue(fresh.parent === retry.parent)
            XCTAssertNotEqual(fresh.binding, retry.binding)
            bindings.original(failed, retry)
            XCTAssertNil(bindings.originalRead)
            bindings.original(restored, fresh)
            await bindings.originalRead?.value
            let visible = try XCTUnwrap(bindings.reader())
            let text = try XCTUnwrap(visible.originals.first?.passage)
            XCTAssertEqual(visible.originals.first?.binding, fresh.binding)
            XCTAssertTrue(bindings.permits(text))
            model.selection = row("other").hostIdentity
            model.selection = task.hostIdentity
            XCTAssertFalse(bindings.permits(text))
            bindings.original(visible, try XCTUnwrap(visible.originals.first))
            let rebound = try XCTUnwrap(bindings.reader()?.originals.first)
            XCTAssertEqual(rebound.state, .folded)
            XCTAssertNotEqual(rebound.binding, fresh.binding)
            XCTAssertEqual(attempts, 3)
            XCTAssertTrue(host.calls.isEmpty)
        }
    }

    // spec[verify session.live.revocation] spec[verify summary.reader.disclosure]
    func testWithdrawingTheLastSummaryLeavesNoOriginalForThePublicHeadline() async throws {
        let fixture = try SnapshotRenderer.SceneFixture(count: 1)
        defer { fixture.close() }
        let store = fixture.store
        let model = MainWindowModel(defaults: nil)
        model.select(fixture.selected, store: store)
        let bindings = SessionBindings(store: store, model: model)
        defer { bindings.detach() }
        fixture.restore(originals: true)
        await store.summaries.refresh?.value
        bindings.originalActive = { true }
        bindings.readOriginal = { _, _ in
            XCTFail("A public headline cannot authorize an original.")
            throw CancellationError()
        }
        let previous = try XCTUnwrap(bindings.reader())
        let offer = try XCTUnwrap(previous.originals.first)
        fixture.withholdSummary()
        await store.summaries.refresh?.value
        bindings.original(previous, offer)
        XCTAssertNil(bindings.originalRead)
        let empty = try XCTUnwrap(bindings.reader())
        XCTAssertEqual(empty.latest, fixture.task.headline)
        XCTAssertNil(empty.responseText)
        XCTAssertTrue(empty.originals.isEmpty)
    }

    // spec[verify summary.reader.recovery] spec[verify summary.final.fallback]
    func testSummaryContextNeverInterpretsAnOriginalAsAHostDecision() throws {
        let features = DaemonFeatures(version: nil, features: [
            "history-session-summaries-v2", "history-reply-excerpt-v1"
        ], host: "studio")
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [row()], features: features, local: true))
        let trail = try XCTUnwrap(request.tasks.first?.trailID)
        let status = "Summary unavailable. This turn exceeds the helper fuel limit."
        var item: [String: Any] = [
            "task_id": "book", "session_id": "wrapper", "trail_session_id": trail, "source": "indexed_activity",
            "chapter": ["first_turn": 1, "last_turn": 2, "summary": "Private chapter"],
            "latest_turn": ["turn": 2, "exchange_id": "e2", "summary": "Recorded activity"]
        ]
        func context() throws -> SessionSummaryContext? {
            let data = try JSONSerialization.data(withJSONObject: ["host_id": "studio", "sessions": [item]])
            return SessionSummaryContext(try XCTUnwrap(request.read(data).first))
        }
        XCTAssertEqual(try context(), .activity(2))
        item["reply_excerpt"] = ["turn": 2, "exchange_id": "e2", "summary": status]
        XCTAssertEqual(try context(), .excerpt(2))
        item["reply_excerpt"] = nil
        item["source"] = "supplied_digests"
        item["latest_turn"] = ["turn": 2, "exchange_id": "e2", "summary": "Excerpt · " + status]
        XCTAssertEqual(try context(), .excerpt(2))
        item["latest_turn"] = ["turn": 2, "exchange_id": "e2", "summary": status + " Private detail."]
        XCTAssertNil(try context())

        // A confirmed fuel limit on turn 3 cannot explain a later gap.
        item["chapter"] = ["first_turn": 1, "last_turn": 3, "summary": "Private chapter"]
        item["latest_turn"] = ["turn": 3, "exchange_id": "e3", "summary": status]
        XCTAssertEqual(try context(), .status(3, .fuel))
        item["pending_from"] = 4
        XCTAssertEqual(try context(), .gap(4, reply: nil))
        item["reply_excerpt"] = ["turn": 5, "exchange_id": "e5", "summary": "Uploaded the package."]
        XCTAssertEqual(try context(), .gap(4, reply: 5))
    }

    // spec[verify session.live.revocation]
    func testCopyRechecksTheDisplayedTaskBeforeTheNextReaderFrame() async throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        if previous != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if previous != .prohibited { _ = app.setActivationPolicy(previous) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected a hidden test") }
        try await withPanel { bindings, store, model, host in
            let task = row(headline: "Reviewed Cafe\u{301}")
            store.state.tasks = [task]
            model.select(task.hostIdentity, store: store)
            let driver = SessionReaderDriver(store: store, model: model, bindings: bindings)
            let view = VaporSceneView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
            driver.attach(view)
            defer { driver.detach() }
            driver.show(task.hostIdentity) { _ in XCTFail("Copy left the reader") }
            view.flushFrame()

            @MainActor func check(_ id: String, _ expected: String, change: () -> Void) throws {
                let slot = try XCTUnwrap(view.slots[id])
                let ax = try XCTUnwrap(slot.element)
                let clip = slot.clip.frame
                XCTAssertNil(slot.node.passage)
                view.selection.begin(slot, at: CGPoint(x: clip.midX, y: clip.midY), count: 3, shift: false)
                view.selection.stop()
                XCTAssertEqual(ax.accessibilitySelectedText(), expected)
                XCTAssertTrue(view.copySelection { XCTAssertEqual(Array($0.utf8), Array(expected.utf8)) })
                change()
                XCTAssertFalse(view.copySelection { _ in XCTFail("Copied text from a retired row") })
                XCTAssertNil(view.selection.slot)
                XCTAssertNil(ax.accessibilitySelectedText())
                XCTAssertEqual(ax.accessibilitySelectedTextRange(), NSRange(location: 0, length: 0))
            }
            try check("response", task.headline) { store.state.tasks = [row(headline: "Reviewed Café")] }
            store.state.tasks = [task]
            try check("response", task.headline) { store.state.tasks = [row(native: "2", headline: task.headline)] }
            store.state.tasks = [task]
            try check("prompt", task.prompt) {
                model.select("another", store: store)
                model.select(task.hostIdentity, store: store)
            }
            XCTAssertTrue(host.calls.isEmpty)
        }
    }

    // spec[verify summary.turn.automatic] spec[verify session.live.revocation]
    func testCheckSummariesRequiresAnExplicitPressForTheSameLocalConversationAndKeepsTheDraft() async throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        if previous != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if previous != .prohibited { _ = app.setActivationPolicy(previous) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected a hidden test") }
        try await withPanel { bindings, store, model, host in
            let task = row()
            model.select(task.hostIdentity, store: store)
            store.summaries.update(store: store)
            await bindings.refresh()
            let ready = try XCTUnwrap(bindings.reader())
            XCTAssertTrue(bindings.edit(ready, text: "Read again"))
            let driver = SessionReaderDriver(store: store, model: model, bindings: bindings)
            let view = VaporSceneView(frame: CGRect(x: 0, y: 0, width: 480, height: 480))
            var destinations = [SessionScenePanel.Route]()
            @MainActor func open() throws -> VaporScene.Target {
                driver.attach(view)
                driver.show(task.hostIdentity) { destinations.append($0) }
                view.flushFrame()
                return try XCTUnwrap(view.slots["reader.summaries"]?.node.target)
            }
            defer { driver.detach() }
            let action = try open()
            XCTAssertTrue(destinations.isEmpty)
            let review = try XCTUnwrap(SessionSummaryReview.current(store, model))
            XCTAssertEqual(review.context(for: task, store: store), .unknown)
            driver.receive(.activate(action))
            XCTAssertEqual(destinations.count, 1)
            XCTAssertEqual(destinations.first?.review, review)
            driver.detach()
            await bindings.refresh()
            XCTAssertEqual(bindings.reader()?.composer?.draft, "Read again")
            let held = try open()
            store.state.tasks = [row(native: "2")]
            XCTAssertNotEqual(SessionSummaryReview.current(store, model), review)
            driver.receive(.activate(held))
            XCTAssertEqual(destinations.count, 1)
            store.state.tasks = [task, row(native: "2")]
            XCTAssertNil(SessionSummaryReview.current(store, model))
            store.state.tasks = [task]
            store.daemonFeatures = nil
            XCTAssertNil(SessionSummaryReview.current(store, model))
            XCTAssertNil(review.context(for: task, store: store))
            XCTAssertTrue(host.calls.allSatisfy { $0 == "read" })
            XCTAssertNil(host.sent)
        }
    }

    // spec[verify ui.focus.navigation] spec[verify summary.turn.automatic]
    func testReturnDuringSummaryReviewDoesNotStealFocusWhenChatReturns() async throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        if previous != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if previous != .prohibited { _ = app.setActivationPolicy(previous) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected a hidden test") }
        try await withPanel { _, store, model, host in
            // Never mount a live settings reader. This host only has the update notice.
            guard store.daemonFeatures?.features.contains(DaemonCapabilitySet.automaticSummaries) == false
                else { return XCTFail("Expected an older host") }
            let task = row()
            let id = task.hostIdentity
            model.select(id, store: store)
            weak var reader: SessionReaderDriver?
            model.observeReaderMount = { owner, _ in reader = owner }
            let panel = NSHostingView(rootView: SessionScenePanel(task: task, store: store, model: model)
                .environment(\.accessibilityEnabled, false).environment(\.scenePhase, .background))
            panel.sizingOptions = []
            panel.frame = NSRect(x: 0, y: 40, width: 480, height: 480)
            let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 36))
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 520))
            root.addSubview(panel)
            root.addSubview(field)
            let window = NSWindow(contentRect: root.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = root
            defer {
                XCTAssertFalse(window.isVisible || window.isKeyWindow)
                model.observeReaderMount = nil
                window.contentView = nil
                window.close()
            }
            @MainActor func settle(until ready: () -> Bool) async throws {
                let limit = ContinuousClock.now + .seconds(3)
                repeat {
                    root.layoutSubtreeIfNeeded()
                    reader?.view?.flushFrame()
                    if ready() { return }
                    try await Task.sleep(for: .milliseconds(5))
                } while ContinuousClock.now < limit
                XCTFail("Timed out waiting for the reader")
            }
            try await settle { reader?.view?.editor != nil }
            let driver = try XCTUnwrap(reader)
            let view = try XCTUnwrap(driver.view)
            let button = try XCTUnwrap(view.slots["reader.summaries"]?.element)
            let editor = try XCTUnwrap(view.editor?.textView)
            XCTAssertTrue(window.makeFirstResponder(editor))
            editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertFalse(button.accessibilityPerformPress())
            XCTAssertTrue(editor.hasMarkedText() && window.firstResponder === editor)
            editor.unmarkText()
            XCTAssertTrue(button.accessibilityPerformPress())
            try await settle { driver.view == nil }
            model.focusGridPanel(store)
            XCTAssertEqual(model.panelFocusRequest, .session(id))
            try await settle { model.panelFocusRequest == nil }
            XCTAssertTrue(window.makeFirstResponder(field))
            let surface = UUID()
            store.summaries.setVisible([id], in: surface, reading: true)
            defer { store.summaries.setVisible([], in: surface) }
            store.summaries.update(store: store, force: true)
            await store.summaries.refresh?.value
            try await settle { reader?.view?.slots["response"]?.node.text == "Checks passed." }
            XCTAssertTrue(window.firstResponder === field)
            XCTAssertEqual(model.panelSelection, id)
            XCTAssertTrue(host.calls.allSatisfy { $0 == "read" })
        }
    }

    // spec[verify session.summary.older-daemon] spec[verify session.summary.generated+2]
    func testChapterOnlyHostKeepsTheFullReaderButAnEmptyBatchKeepsTheSession() async throws {
        try await withPanel { bindings, store, model, host in
            let task = row()
            model.select(task.hostIdentity, store: store)
            store.summaries.update(store: store)
            XCTAssertTrue(store.canReadLocalChapters)
            let base = [SessionApprovalMount.feature, SessionInput.feature]
            store.daemonFeatures = .init(version: "fixture", features: base, host: "studio")
            XCTAssertEqual(bindings.reader()?.latest, task.headline)
            store.daemonFeatures = .init(version: "fixture", features: base + ["history-chapters-v1"], host: "studio")
            XCTAssertNil(bindings.reader())
            XCTAssertNil(bindings.refreshKey())
            store.daemonFeatures = .init(version: "fixture", features: base + [
                "history-chapters-v1", "history-session-summaries-v2"
            ], host: "studio")
            XCTAssertEqual(bindings.reader()?.latest, task.headline)
            XCTAssertTrue(host.calls.isEmpty)
        }
    }

    // spec[verify session.live.steer] spec[verify ui.focus.navigation]
    func testResizingTheMountedSteerEditorKeepsMarkedTextFocusAndCommittedDraft() async throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        if previous != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if previous != .prohibited { _ = app.setActivationPolicy(previous) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected a hidden test") }
        try await withPanel { bindings, store, model, host in
            let task = row(state: .working)
            store.state.tasks = [task]
            host.idle = false
            host.steerTurn = String(repeating: "a", count: 32)
            model.select(task.hostIdentity, store: store)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 560, height: 480),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let view = VaporSceneView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
            window.contentView?.addSubview(view)
            let driver = SessionReaderDriver(store: store, model: model, bindings: bindings)
            driver.attach(view)
            defer {
                driver.detach()
                XCTAssertFalse(window.isVisible || window.isKeyWindow)
                window.close()
            }
            var routes = [SessionScenePanel.Route]()
            driver.show(task.hostIdentity) { routes.append($0) }
            let until = ContinuousClock.now + .seconds(4)
            repeat {
                view.flushFrame()
                if view.editor != nil { break }
                await Task.yield()
            } while routes.isEmpty && ContinuousClock.now < until
            let input = store.sessionInputs.editor(try XCTUnwrap(store.inputMount(task)))
            let field = try XCTUnwrap(view.editor?.textView)
            XCTAssertTrue(window.makeFirstResponder(field))
            let replacement = NSRange(location: NSNotFound, length: 0)
            field.insertText("Cover", replacementRange: replacement)
            view.flushFrame()
            let steer = try XCTUnwrap(view.slots["composer.steer"]?.element)
            let queue = try XCTUnwrap(view.slots["composer.send"]?.element)
            field.setSelectedRange(NSRange(location: 0, length: 0))
            field.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: replacement)
            let marked = field.markedRange()
            let selection = field.selectedRange()
            let sizes = [CGSize(width: 299, height: 480), CGSize(width: 320, height: 480),
                         CGSize(width: 560, height: 480), CGSize(width: 560, height: 223),
                         CGSize(width: 560, height: 180), CGSize(width: 560, height: 480)]
            for size in sizes {
                view.setFrameSize(size)
                view.flushFrame()
                XCTAssertEqual(view.scene?.size, size)
                XCTAssertTrue(routes.isEmpty)
                XCTAssertTrue(field === view.editor?.textView && window.firstResponder === field)
                XCTAssertTrue(field.hasMarkedText())
                XCTAssertEqual(field.markedRange(), marked)
                XCTAssertEqual(field.selectedRange(), selection)
                XCTAssertEqual(field.string, "にCover")
                XCTAssertEqual(input.draft, "Cover")
                XCTAssertTrue(view.slots["composer.steer"]?.element === steer)
                XCTAssertTrue(view.slots["composer.send"]?.element === queue)
                XCTAssertFalse(steer.accessibilityPerformPress())
                XCTAssertFalse(queue.accessibilityPerformPress())
            }
            field.insertText("日本", replacementRange: replacement)
            field.setSelectedRange(NSRange(location: 0, length: 2))
            for size in sizes {
                view.setFrameSize(size)
                view.flushFrame()
                XCTAssertTrue(routes.isEmpty)
                XCTAssertTrue(field === view.editor?.textView && window.firstResponder === field)
                XCTAssertFalse(field.hasMarkedText())
                XCTAssertEqual(field.string, "日本Cover")
                XCTAssertEqual(input.draft, field.string)
                XCTAssertEqual(field.selectedRange(), NSRange(location: 0, length: 2))
            }
            XCTAssertFalse(steer.accessibilityPerformPress())
            XCTAssertFalse(queue.accessibilityPerformPress())
            view.setFrameSize(.init(width: 240, height: 180))
            view.flushFrame()
            XCTAssertEqual(routes, [.controls])
            XCTAssertNil(view.editor)
            XCTAssertEqual(input.draft, "日本Cover")
            XCTAssertEqual(host.calls, ["read"])
        }
    }

    // spec[verify session.live.steer] spec[verify session.live.revocation]
    func testSteerIsBoundToTheLiveOfferAndNeverFallsBackToQueue() async throws {
        for outcome in ["submitted", "refused", "unknown", "queue"] {
            try await withPanel { bindings, store, model, host in
                let task = row(state: .working)
                store.state.tasks = [task]
                model.select(task.hostIdentity, store: store)
                host.idle = false
                host.steerTurn = String(repeating: "a", count: 32)
                host.refused = outcome == "refused"
                host.submitted = outcome == "submitted" || outcome == "queue"
                await bindings.refresh()
                let editor = store.sessionInputs.editor(try XCTUnwrap(store.inputMount(task)))
                let blank = try XCTUnwrap(bindings.reader())
                XCTAssertEqual(blank.composer?.steers, true)
                XCTAssertFalse(bindings.submit(blank, steering: true))
                let text = "Use the blue cover."
                XCTAssertTrue(bindings.edit(blank, text: text))
                let stale = try XCTUnwrap(bindings.reader())
                host.steerTurn = String(repeating: "b", count: 32)
                await editor.read { true }
                XCTAssertFalse(bindings.submit(stale, steering: true))
                let live = try XCTUnwrap(bindings.reader())
                XCTAssertEqual(live.composer?.draft, text)
                XCTAssertEqual(live.composer?.action, "Queue")
                XCTAssertTrue(bindings.submit(live, steering: outcome != "queue"))
                XCTAssertFalse(bindings.submit(live))
                let until = ContinuousClock.now + .seconds(3)
                while host.sent == nil && ContinuousClock.now < until { await Task.yield() }
                XCTAssertEqual(host.calls, ["read", "read", "send"])
                XCTAssertEqual(host.sent?["text"] as? String, text)
                XCTAssertEqual(host.sent?["timing"] as? String, outcome == "queue" ? "queue" : "steer")
                XCTAssertEqual(host.sent?["steer_turn"] as? String, outcome == "queue" ? nil : host.steerTurn)
                if host.submitted {
                    XCTAssertEqual(editor.draft, "")
                    XCTAssertEqual(bindings.reader()?.outgoing, text)
                } else {
                    XCTAssertEqual(editor.draft, text)
                    XCTAssertEqual(editor.items.last?.phase, host.refused ? .refused : .unknown)
                    XCTAssertNil(bindings.reader(), "The full panel owns delivery recovery")
                }
            }
        }
    }

    // spec[verify session.live.steer]
    func testLateSteerUsesTheQueueEditorAndCannotOutliveAVisit() async throws {
        try await withPanel { bindings, store, model, host in
            let task = row(state: .working)
            store.state.tasks = [task, row("other")]
            model.select(task.hostIdentity, store: store)
            host.idle = false
            host.steerTurn = "invalid"
            await bindings.refresh()
            let editor = store.sessionInputs.editor(try XCTUnwrap(store.inputMount(task)))
            host.steerTurn = nil
            var first: VaporScene.Reader?
            await editor.read(in: .working, wait: { delay in
                XCTAssertEqual(delay, .seconds(6))
                guard let reader = bindings.reader() else { return XCTFail("Missing Queue") }
                XCTAssertTrue(bindings.edit(reader, text: "Keep the heron."))
                first = bindings.reader()
                host.steerTurn = String(repeating: "c", count: 32)
            }) { true }
            let queue = try XCTUnwrap(first)
            XCTAssertEqual(queue.composer?.steers, false)
            XCTAssertFalse(bindings.submit(queue, steering: true))
            let steer = try XCTUnwrap(bindings.reader())
            XCTAssertEqual(steer.composer?.epoch, queue.composer?.epoch)
            XCTAssertEqual(steer.composer?.steers, true)
            XCTAssertEqual(steer.composer?.draft, "Keep the heron.")
            XCTAssertTrue(bindings.submit(steer, steering: true))
            model.select(row("other").hostIdentity, store: store)
            model.select(task.hostIdentity, store: store)
            let until = ContinuousClock.now + .seconds(3)
            while bindings.reader()?.composer?.canSubmit == false && ContinuousClock.now < until { await Task.yield() }
            XCTAssertFalse(bindings.submit(steer, steering: true))
            XCTAssertEqual(bindings.reader()?.composer?.canSubmit, true)
            XCTAssertEqual(host.calls, ["read", "read", "read"])
            XCTAssertEqual(editor.draft, "Keep the heron.")
        }
    }

    func testTwoLineDraftStaysEditableWithoutAuthorizingASend() async throws {
        try await withPanel { bindings, _, _, host in
            let card = try XCTUnwrap(bindings.card(row()))
            XCTAssertTrue(bindings.select(card))
            await bindings.refresh()
            let original = try XCTUnwrap(bindings.reader())
            let draft = "Keep the heron.\nSend a proof."
            XCTAssertTrue(bindings.edit(original, text: draft))
            let invalid = try XCTUnwrap(bindings.reader())
            XCTAssertEqual(invalid.composer?.draft, draft)
            XCTAssertEqual(invalid.composer?.note, "Keep the reply on one line.")
            XCTAssertEqual(invalid.composer?.canSubmit, false)
            XCTAssertFalse(bindings.submit(invalid))
            XCTAssertTrue(bindings.edit(invalid, text: "Keep the heron. Send a proof."))
            let corrected = try XCTUnwrap(bindings.reader())
            XCTAssertEqual(corrected.composer?.canSubmit, true)
            XCTAssertEqual(corrected.composer?.note, "")
            XCTAssertEqual(corrected.composer?.epoch, invalid.composer?.epoch)
            XCTAssertNotEqual(corrected.composer?.edit, invalid.composer?.edit)
            XCTAssertFalse(bindings.submit(invalid))
            XCTAssertEqual(host.calls, ["read"])
        }
    }

    func testSharedComposerInvalidatesExternalEditsAndKeepsOneUncertainSend() async throws {
        try await withPanel { bindings, store, _, host in
            let card = try XCTUnwrap(bindings.card(row()))
            XCTAssertTrue(bindings.select(card))
            await bindings.refresh()
            let editor = store.sessionInputs.editor(try XCTUnwrap(store.inputMount(row())))
            let initial = try XCTUnwrap(bindings.reader())
            let key = try XCTUnwrap(bindings.refreshKey())
            XCTAssertTrue(bindings.edit(initial, text: "Run checks"))
            let first = try XCTUnwrap(bindings.reader())
            XCTAssertEqual(first.composer?.epoch, initial.composer?.epoch)
            XCTAssertEqual(key, bindings.refreshKey())
            XCTAssertNotEqual(first.composer?.edit, initial.composer?.edit)
            XCTAssertEqual(editor.draft, "Run checks")
            XCTAssertTrue(bindings.edit(first, text: "New"))
            XCTAssertTrue(bindings.edit(try XCTUnwrap(bindings.reader()), text: "Run checks"))
            XCTAssertFalse(bindings.submit(first))
            let same = try XCTUnwrap(bindings.reader())
            editor.draft = "Menu edit"
            editor.draft = "Run checks"
            XCTAssertFalse(bindings.edit(same, text: "Replace"))
            XCTAssertFalse(bindings.submit(same))
            let fresh = try XCTUnwrap(bindings.reader())
            XCTAssertNotEqual(fresh.composer?.epoch, same.composer?.epoch)
            XCTAssertTrue(bindings.submit(fresh))
            XCTAssertFalse(bindings.submit(fresh))
            let until = ContinuousClock.now + .seconds(3)
            while host.sent == nil && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(host.calls, ["read", "send"])
            XCTAssertEqual(host.sent?["text"] as? String, "Run checks")
            XCTAssertEqual(host.sent?["prompt_revision"] as? Int, 7)
            XCTAssertEqual(host.sent?["timing"] as? String, "reply")
            XCTAssertNil(bindings.reader(), "The full panel owns delivery recovery")
            await bindings.refresh()
            XCTAssertEqual(host.calls, ["read", "send"])
        }
    }

    func testChangingCursorOrPermissionCannotRedirectThePanelDraft() async throws {
        try await withPanel { bindings, store, model, host in
            store.state.tasks = [row(), row("other")]
            model.select(row().hostIdentity, store: store)
            await bindings.refresh()
            XCTAssertTrue(bindings.edit(try XCTUnwrap(bindings.reader()), text: "Keep this draft"))
            let ready = try XCTUnwrap(bindings.reader())
            model.selection = row("other").hostIdentity
            XCTAssertNotEqual(model.selection, model.panelSelection)
            XCTAssertFalse(bindings.submit(ready))
            XCTAssertFalse(bindings.edit(ready, text: "Wrong session"))
            XCTAssertNil(bindings.reader())
            model.select(row().hostIdentity, store: store)
            XCTAssertNil(bindings.reader()?.composer)
            await bindings.refresh()
            let returned = try XCTUnwrap(bindings.reader())
            XCTAssertEqual(returned.composer?.draft, "Keep this draft")
            XCTAssertFalse(bindings.submit(ready))
            let features = store.daemonFeatures
            store.daemonFeatures = nil
            store.daemonFeatures = features
            XCTAssertFalse(bindings.submit(returned))
            await bindings.refresh()
            let refreshed = try XCTUnwrap(bindings.reader())
            XCTAssertTrue(bindings.submit(refreshed))
            bindings.detach()
            await Task.yield()
            XCTAssertNil(host.sent)
            XCTAssertNil(bindings.reader()?.composer)
            await bindings.refresh()
            XCTAssertEqual(bindings.reader()?.composer?.draft, "Keep this draft")
            XCTAssertNil(bindings.card(row("other", native: "4")))
        }
    }

    // spec[verify session.grid.identity] spec[verify session.live.revocation]
    func testRestoringInputRequiresANewCardForTheSameSession() async throws {
        try await withPanel { bindings, store, model, host in
            let task = row()
            let initial = try XCTUnwrap(bindings.card(task))
            XCTAssertTrue(bindings.select(initial))
            await bindings.refresh()
            XCTAssertTrue(bindings.edit(try XCTUnwrap(bindings.reader()), text: "Keep this draft"))
            let before = try XCTUnwrap(bindings.reader())
            XCTAssertEqual(before.composer?.canSubmit, true)
            let features = store.daemonFeatures
            store.daemonFeatures = .init(version: "fixture", features: ["history-session-summaries-v2"], host: "studio")
            model.request(.list(clearSelection: true), store: store)
            let withdrawn = try XCTUnwrap(bindings.card(task))
            XCTAssertNotEqual(initial.epoch, withdrawn.epoch)
            store.daemonFeatures = features
            // Tap before the grid observes the restoration.
            XCTAssertFalse(bindings.select(withdrawn))
            XCTAssertNil(model.panelSelection)
            let fresh = try XCTUnwrap(bindings.card(task))
            XCTAssertNotEqual(fresh.epoch, withdrawn.epoch)
            XCTAssertFalse(bindings.select(initial))
            XCTAssertTrue(bindings.select(fresh))
            XCTAssertEqual(model.panelSelection, task.hostIdentity)
            XCTAssertFalse(bindings.submit(before))
            XCTAssertNil(bindings.reader()?.composer)
            await bindings.refresh()
            XCTAssertEqual(bindings.reader()?.composer?.draft, "Keep this draft")
            XCTAssertFalse(bindings.submit(before))
            XCTAssertEqual(host.calls, ["read", "read"])
        }
    }

    func testInterruptedReadAndChangedOwnerWithdrawTheOffer() async throws {
        try await withPanel { bindings, store, model, host in
            model.select(row().hostIdentity, store: store)
            host.duringRead = { bindings.detach() }
            await bindings.refresh()
            XCTAssertNil(bindings.reader()?.composer)
            host.duringRead = nil
            await bindings.refresh()
            let open = try XCTUnwrap(bindings.reader())
            XCTAssertTrue(bindings.edit(open, text: "Two\nlines"))
            XCTAssertFalse(try XCTUnwrap(bindings.reader()?.composer).canSubmit)
            let editable = try XCTUnwrap(bindings.reader())
            XCTAssertTrue(bindings.edit(editable, text: "Look again"))
            let ready = try XCTUnwrap(bindings.reader())
            store.state.tasks = [row(account: "another")]
            XCTAssertFalse(bindings.submit(ready))
            XCTAssertFalse(bindings.edit(ready, text: "Different login"))
            store.state.tasks = [row(attention: .init(kind: .question, message: "Proceed?", sinceSecs: 3))]
            XCTAssertNil(bindings.reader())
            store.state.subscriptionRequired = true
            XCTAssertNil(bindings.card(store.state.tasks[0]))
            XCTAssertEqual(host.calls, ["read", "read"])
        }
    }

    func testOpeningRequiresOneDisplayedHostRowThroughTheOfferRead() async throws {
        try await withPanel { bindings, store, model, host in
            let task = row()
            var other = row(account: "remote")
            other.hostId = "other"
            let rows = [other, task]
            store.state.tasks = rows
            let card = try XCTUnwrap(bindings.card(task))
            model.filter = "absent project"
            XCTAssertFalse(bindings.select(card))
            XCTAssertNil(model.panelSelection)
            model.filter = ""
            XCTAssertTrue(bindings.select(try XCTUnwrap(bindings.card(task))))
            XCTAssertEqual(model.panelSelection, task.hostIdentity)

            // A second row with the same host and ID invalidates an offer
            // in flight. A matching ID on another Mac is harmless.
            let ambiguous = rows + [row(account: "replacement")]
            var offers = 0
            bindings.observeOfferRead = { _ in offers += 1 }
            host.duringRead = { store.state.tasks = ambiguous }
            defer { host.duringRead = nil }
            await bindings.refresh()
            XCTAssertEqual(offers, 0)
            XCTAssertNil(bindings.reader())
            XCTAssertFalse(bindings.select(card))
            host.duringRead = nil
            store.state.tasks = rows
            await bindings.refresh()
            XCTAssertEqual(offers, 1)
            XCTAssertEqual(bindings.reader()?.composer?.action, "Reply")
            XCTAssertEqual(host.calls, ["read", "read"])
        }
    }

    func testOneVisitCannotConsumeAnotherLoginOrAnotherReadersOffer() async throws {
        try await withPanel { bindings, store, model, host in
            model.select(row().hostIdentity, store: store)
            await bindings.refresh()
            let original = try XCTUnwrap(bindings.reader())
            XCTAssertTrue(bindings.edit(original, text: "Keep the launch private"))
            let ready = try XCTUnwrap(bindings.reader())
            let offer = try XCTUnwrap(bindings.refreshKey())
            let second = SessionBindings(store: store, model: model)
            XCTAssertNil(second.reader()?.composer)
            XCTAssertFalse(second.submit(ready))
            store.state.tasks = [row(account: "another")]
            XCTAssertNotEqual(offer, bindings.refreshKey())
            XCTAssertNil(bindings.reader()?.composer)
            XCTAssertFalse(bindings.submit(ready))
            host.idle = false
            await bindings.refresh()
            let replacement = try XCTUnwrap(bindings.reader())
            XCTAssertEqual(replacement.composer?.action, "Queue")
            XCTAssertNotEqual(replacement.epoch, ready.epoch)
            XCTAssertFalse(bindings.submit(ready))
            store.state.tasks = [row(account: "another"), row(account: "ambiguous")]
            XCTAssertFalse(bindings.submit(replacement))
            XCTAssertNil(bindings.reader())
            XCTAssertEqual(host.calls, ["read", "read"])
        }
    }

    // spec[verify session.live.window] spec[verify session.live.revocation]
    func testReaderChecksTheOfferBeforeItsFirstFrameAndCancelsAClosedVisit() async throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        if previous != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if previous != .prohibited { _ = app.setActivationPolicy(previous) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected a hidden test") }
        try await withPanel { _, store, model, host in
            // No window or display clock. A read blocked on the first frame
            // can never satisfy the first checkpoint.
            let view = VaporSceneView(frame: CGRect(x: 0, y: 0, width: 480, height: 400))
            let driver = SessionReaderDriver(store: store, model: model)
            defer {
                host.duringRead = nil
                driver.detach()
            }
            let id = row().hostIdentity
            let editor = store.sessionInputs.editor(try XCTUnwrap(store.inputMount(row())))
            @MainActor func open() {
                model.select(id, store: store)
                driver.attach(view)
                driver.show(id) { _ in XCTFail("Unexpected fallback") }
                driver.show(id) { _ in XCTFail("Unexpected fallback") }
            }
            host.duringRead = {
                XCTAssertNil(view.scene)
                model.request(.list(clearSelection: true), store: store)
                driver.detach()
            }
            open()
            let closed = ContinuousClock.now + .seconds(3)
            while editor.readRequest == 0 && ContinuousClock.now < closed {
                try await Task.sleep(for: .milliseconds(5))
            }
            host.duringRead = nil
            XCTAssertEqual(host.calls, ["read"])
            XCTAssertNil(editor.timing)
            XCTAssertNil(view.scene)
            guard driver.view == nil else { return XCTFail("The closed view was retained") }
            open()
            let ready = ContinuousClock.now + .seconds(3)
            while editor.timing == nil && ContinuousClock.now < ready {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(editor.timing, .reply)
            XCTAssertNil(view.scene)
            view.flushFrame()
            XCTAssertEqual(view.editor?.target.session, id)
            XCTAssertEqual(view.scene?.revision, 1)
            XCTAssertEqual(host.calls, ["read", "read"])
            XCTAssertNil(host.sent)
        }
    }

    // spec[verify session.live.window] spec[verify ui.focus.navigation]
    func testFirstAcceptedOfferInstallsTheEditorWithoutAnotherDisplayPulse() async throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        if previous != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if previous != .prohibited { _ = app.setActivationPolicy(previous) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected a hidden test") }
        for (idle, resizeDuringRead) in [(false, false), (true, false), (true, true)] {
            try await withPanel { bindings, store, model, host in
                // A busy prompt on an idle row can still be waiting for a
                // follow-up read. Queue must already be usable at that point.
                host.idle = idle
                let id = row().hostIdentity
                model.select(id, store: store)
                let bounds = CGRect(x: 0, y: 0, width: 480, height: 400)
                let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let view = VaporSceneView(frame: bounds)
                var scheduled = 0
                view.enqueueFrame = { _ in scheduled += 1 }
                window.contentView = view
                let driver = SessionReaderDriver(store: store, model: model, bindings: bindings)
                defer {
                    host.duringRead = nil
                    XCTAssertFalse(window.isVisible || window.isKeyWindow)
                    driver.detach()
                    window.close()
                }
                driver.attach(view)
                driver.show(id) { _ in XCTFail("Unexpected fallback") }
                // Present the loading frame before yielding to the host.
                // No more regular display callbacks will run.
                view.flushFrame()
                XCTAssertNotNil(view.scene)
                XCTAssertNil(view.editor)
                XCTAssertTrue(host.calls.isEmpty)
                XCTAssertTrue(window.makeFirstResponder(view))
                // Change the window after its loading frame but before the reply.
                // With the display clock stopped, the old scene is still installed.
                let size = resizeDuringRead ? CGSize(width: 360, height: 440) : bounds.size
                if resizeDuringRead {
                    host.duringRead = {
                        window.setContentSize(size)
                        XCTAssertEqual(view.bounds.size, size)
                        XCTAssertEqual(view.scene?.size, bounds.size)
                        XCTAssertNil(view.editor)
                    }
                }
                // A queued main-actor job can sit behind the grid resize.
                // A settled, mounted reader should consume this offer inline.
                let draw = try XCTUnwrap(view.onFrame)
                var readTask: Int?
                var editorTask: Int?
                bindings.observeOfferRead = { _ in readTask = withUnsafeCurrentTask { $0?.hashValue } }
                view.onFrame = { [weak view] in
                    draw()
                    if view?.editor != nil, editorTask == nil {
                        editorTask = withUnsafeCurrentTask { $0?.hashValue }
                        XCTAssertEqual(view?.scene?.size, size)
                    }
                }
                let limit = ContinuousClock.now + .seconds(3)
                while view.editor == nil && ContinuousClock.now < limit {
                    try await Task.sleep(for: .milliseconds(5))
                }
                let editor = try XCTUnwrap(view.editor)
                XCTAssertNotNil(readTask)
                XCTAssertNotNil(editorTask)
                if resizeDuringRead {
                    XCTAssertNotEqual(editorTask, readTask)
                } else {
                    XCTAssertEqual(editorTask, readTask)
                }
                try checkEditorHit(view, editor: editor)
                XCTAssertEqual(editor.target.session, id)
                XCTAssertEqual(bindings.reader()?.composer?.action, idle ? "Reply" : "Queue")
                XCTAssertTrue(window.firstResponder === view)
                XCTAssertGreaterThan(scheduled, 0)
                XCTAssertEqual(host.calls, ["read"])
                XCTAssertNil(host.sent)
                XCTAssertTrue(window.makeFirstResponder(editor.textView))
                view.flushFrame()
                XCTAssertTrue(window.firstResponder === editor.textView)
                XCTAssertTrue(view.editor === editor)
                try checkReadingAfterTab(view: view, window: window, editor: editor, store: store)
                XCTAssertTrue(bindings.reader()?.composer?.canSubmit == true)
                try checkEditingThroughResize(view, window: window, editor: editor)
                XCTAssertEqual(host.calls, ["read"])
                XCTAssertNil(host.sent)
            }
        }
    }

    private func checkEditorHit(_ view: VaporSceneView, editor: VaporSceneEditor) throws {
        let box = VaporScene.ReplyLayout.textBox(try XCTUnwrap(view.slots["composer.editor"]?.node.rect))
        let point = CGPoint(x: box.midX, y: box.midY)
        XCTAssertEqual(view.scene?.hit(point), editor.target)
        XCTAssertTrue(editor.textView.isEditable)
        XCTAssertTrue(view.hitTest(view.convert(point, to: view.superview)) === editor.textView)
    }

    // spec[verify session.live.window] spec[verify session.timeline.composer]
    private func checkEditingThroughResize(_ view: VaporSceneView, window: NSWindow, editor: VaporSceneEditor) throws {
        let input = editor.textView
        XCTAssertTrue(window.makeFirstResponder(input))
        let draft = String(repeating: "Check each page of the field guide. ", count: 24)
        input.insertText(draft, replacementRange: NSRange(location: 0, length: input.string.utf16.count))
        view.flushFrame()
        XCTAssertEqual(input.string, draft)
        input.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0),
                            replacementRange: NSRange(location: NSNotFound, length: 0))
        let selection = input.selectedRange()
        for width: CGFloat in [320, 560] {
            window.setContentSize(CGSize(width: width, height: 400))
            view.flushFrame()
            XCTAssertEqual(view.scene?.size.width, width)
            XCTAssertTrue(window.firstResponder === input && view.editor === editor)
            XCTAssertTrue(input.hasMarkedText())
            XCTAssertEqual(input.selectedRange(), selection)
            XCTAssertEqual(input.string, draft + "に")
            XCTAssertEqual(view.slots["composer.editor"]?.node.text, draft)
            try checkEditorHit(view, editor: editor)
        }
    }

    // spec[verify ui.focus.navigation] spec[verify session.timeline.composer]
    private func checkReadingAfterTab(view: VaporSceneView, window: NSWindow, editor: VaporSceneEditor,
                                      store: PoolStore) throws {
        @MainActor func key(_ code: UInt16, _ characters: String) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        let draft = "Check the package."
        editor.textView.insertText(draft, replacementRange: NSRange(location: NSNotFound, length: 0))
        view.flushFrame()
        let tab = try key(48, "\t")
        let activate = try [key(36, "\r"), key(76, "\u{3}"), key(49, " ")]
        editor.textView.keyDown(with: tab)
        view.flushFrame()
        XCTAssertEqual(view.scene?.focus, "composer.send")
        for event in activate { XCTAssertTrue(view.handlesActivation(event)) }

        let text = try XCTUnwrap(view.slots["response"]?.clip.frame)
        let point = view.convert(CGPoint(x: text.minX + 5, y: text.midY), to: nil)
        @MainActor func mouse(_ kind: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: 1,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 2, pressure: 1))
        }
        view.mouseDown(with: try mouse(.leftMouseDown))
        view.mouseUp(with: try mouse(.leftMouseUp))
        XCTAssertEqual(view.selection.value, "Reviewed")
        // There is no display pulse between the selection and these keys.
        for event in activate {
            XCTAssertFalse(view.handlesActivation(event))
            view.keyDown(with: event)
        }
        XCTAssertEqual(view.selection.value, "Reviewed")
        let controller = MainWindowController(store: store, managesActivationPolicy: false,
            canCheckForUpdates: { false }, onCheckForUpdates: {}, onQuit: {})
        let escape = try key(53, "\u{1b}")
        let forwarded = controller.handleKeyDown(escape, in: window)
        XCTAssertTrue(forwarded === escape)
        view.keyDown(with: escape)
        XCTAssertNil(view.selection.slot)
        XCTAssertEqual(editor.textView.string, draft)
        XCTAssertTrue(window.makeFirstResponder(editor.textView))
        view.flushFrame()
        editor.textView.keyDown(with: tab)
        view.flushFrame()
        XCTAssertEqual(view.scene?.focus, "composer.send")
        for event in activate { XCTAssertTrue(view.handlesActivation(event)) }
    }

    // spec[verify ui.focus.navigation]
    func testReturnWakesAnIdleConversationWithoutTakingFocusBackOnTheNextFrame() async throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        if previous != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if previous != .prohibited { _ = app.setActivationPolicy(previous) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected a hidden test") }
        try await withPanel { bindings, store, model, host in
            let id = row().hostIdentity
            model.select(id, store: store)
            let bounds = CGRect(x: 0, y: 0, width: 480, height: 400)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let view = VaporSceneView(frame: bounds)
            window.contentView = view
            let driver = SessionReaderDriver(store: store, model: model, bindings: bindings)
            defer {
                XCTAssertFalse(window.isVisible || window.isKeyWindow)
                driver.detach()
                window.close()
            }
            driver.attach(view)
            driver.show(id) { _ in XCTFail("Unexpected fallback") }
            let input = store.sessionInputs.editor(try XCTUnwrap(store.inputMount(row())))
            let ready = ContinuousClock.now + .seconds(3)
            while input.timing == nil && ContinuousClock.now < ready {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(input.timing, .reply)
            view.flushFrame()
            let field = try XCTUnwrap(view.editor?.textView)
            XCTAssertTrue(window.makeFirstResponder(field))
            // Let the initial read and focus callbacks settle, then request
            // focus directly without changing the selection or draft.
            view.flushFrame()
            await Task.yield()
            view.flushFrame()
            XCTAssertNil(model.panelFocusRequest)
            XCTAssertFalse(view.frameRequested)
            let revision = view.scene?.revision
            model.panelFocusRequest = .session(id)
            let limit = ContinuousClock.now + .seconds(2)
            while model.panelFocusRequest != nil, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(5))
                view.flushFrame()
            }
            XCTAssertNil(model.panelFocusRequest)
            XCTAssertTrue(window.firstResponder === view)
            XCTAssertEqual(view.scene?.revision, revision)
            XCTAssertTrue(window.makeFirstResponder(field))
            await Task.yield()
            view.requestFrame()
            view.flushFrame()
            XCTAssertTrue(window.firstResponder === field)
            XCTAssertEqual(host.calls, ["read"])
        }
    }

    func testARejectedOfferHandsOffToTheFullPanelWithoutRetrying() async throws {
        try await withPanel { bindings, store, model, host in
            model.select(row().hostIdentity, store: store)
            host.failRead = true
            XCTAssertNotNil(bindings.refreshKey())
            await bindings.refresh()
            XCTAssertNil(bindings.reader())
            XCTAssertNil(bindings.refreshKey())
            await bindings.refresh()
            XCTAssertEqual(host.calls, ["read"])
            let editor = store.sessionInputs.editor(try XCTUnwrap(store.inputMount(row())))
            host.failRead = false
            await editor.read { true }
            editor.draft = "Finish in the panel"
            XCTAssertNotNil(editor.intent)
            store.state.tasks = [row(attention: .init(kind: .permission, message: "Run?", sinceSecs: 4))]
            XCTAssertNil(bindings.reader())
            XCTAssertNil(bindings.refreshKey())
            XCTAssertEqual(host.calls, ["read", "read"])
        }
    }

    // spec[verify session.live.outcome]
    func testLateSubmissionStaysInTheFullPanelUntilDismissed() async throws {
        try await withPanel { bindings, store, model, host in
            model.select(row().hostIdentity, store: store)
            await bindings.refresh()
            let editor = store.sessionInputs.editor(try XCTUnwrap(store.inputMount(row())))
            editor.draft = "Keep the example"
            await editor.send(try XCTUnwrap(editor.intent)) { true }
            XCTAssertNil(bindings.reader())
            host.submitted = true
            let turn = try XCTUnwrap(editor.followUp(in: .idle))
            await editor.follow(turn, while: { true }) { _ in }
            let receipt = try XCTUnwrap(editor.items.first)
            XCTAssertEqual(receipt.phase, .submitted)
            XCTAssertNil(bindings.reader(), "Keep the full panel and its confirmation visible")
            editor.dismiss(receipt)
            XCTAssertNotNil(bindings.reader())
            XCTAssertEqual(host.calls, ["read", "send", "status"])
        }
    }

    func testSubmittedTurnStaysInThisReaderOnlyAndTheNextOfferCanFollow() async throws {
        try await withPanel { bindings, store, model, host in
            model.select(row().hostIdentity, store: store)
            host.submitted = true
            let first = try XCTUnwrap(bindings.refreshKey())
            await bindings.refresh()
            let open = try XCTUnwrap(bindings.reader())
            XCTAssertTrue(bindings.edit(open, text: "Inspect the package"))
            host.duringSend = {
                let sending = bindings.reader()
                XCTAssertEqual(sending?.epoch, open.epoch)
                XCTAssertEqual(sending?.status, "◷ Sending reply")
                XCTAssertEqual(sending?.outgoing, "")
                XCTAssertNil(sending?.confirmation)
                XCTAssertNil(sending?.composer)
            }
            XCTAssertTrue(bindings.submit(try XCTUnwrap(bindings.reader())))
            let limit = ContinuousClock.now + .seconds(3)
            while bindings.reader()?.outgoing.isEmpty == true && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(5))
            }
            host.duringSend = nil
            let sent = try XCTUnwrap(bindings.reader())
            XCTAssertEqual(sent.epoch, open.epoch)
            XCTAssertEqual(sent.outgoing, "Inspect the package")
            XCTAssertTrue(sent.status.hasPrefix("✓ Submitted"))
            let confirmation = try XCTUnwrap(sent.confirmation)
            XCTAssertNotEqual(first, bindings.refreshKey())
            await bindings.refresh()
            XCTAssertEqual(bindings.reader()?.outgoing, sent.outgoing)
            XCTAssertEqual(bindings.reader()?.confirmation, confirmation)
            XCTAssertEqual(bindings.reader()?.composer?.draft, "")
            let target = VaporScene.Target(id: "reader", epoch: sent.epoch, intent: .action("read"), session: sent.id)
            let reply = VaporScene.Node(id: "outgoing", rect: .zero, clip: .zero, style: .request,
                                        text: sent.outgoing, role: .text)
            XCTAssertTrue(bindings.permitsCopy(reply, in: target))
            bindings.detach()
            XCTAssertEqual(bindings.reader()?.outgoing, "")
            XCTAssertNil(bindings.reader()?.confirmation)
            XCTAssertFalse(bindings.permitsCopy(reply, in: target))
            XCTAssertEqual(host.calls, ["read", "send", "read"])
        }
    }

    func testGridMenuUsesTheLiveCommandsAndCannotFollowAReplacement() async throws {
        try await withPanel { bindings, store, model, host in
            let app = NSApplication.shared
            let policy = app.activationPolicy()
            if policy != .prohibited { _ = app.setActivationPolicy(.prohibited) }
            defer { if policy != .prohibited { _ = app.setActivationPolicy(policy) } }
            guard app.activationPolicy() == .prohibited else { return XCTFail("The test menu must stay offscreen") }
            let bounds = CGRect(x: 0, y: 0, width: 360, height: 300)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer {
                XCTAssertFalse(window.isVisible || window.isKeyWindow)
                window.close()
            }
            let root = NSView(frame: bounds)
            let surface = VaporSceneView(frame: CGRect(x: 40, y: 20, width: 180, height: 96))
            window.contentView = root
            root.addSubview(surface)
            let overlay = VaporOverlayCoordinator()
            overlay.hostHandle.view = root
            let grid = SessionGridActions(store: store, model: model, bindings: bindings, overlay: overlay)
            defer { grid.detach() }
            let slots = EnvironmentValues().vaporSessionSlotProjection
            let task = row()
            let card = try XCTUnwrap(bindings.card(task))
            let point = CGPoint(x: 7, y: 6)
            for outside in [CGPoint(x: 193, y: 6), CGPoint(x: 180, y: 6), CGPoint(x: -1, y: 6),
                            CGPoint(x: 7, y: -1), CGPoint(x: 7, y: 96)] {
                XCTAssertFalse(grid.showMenu(card, at: outside, in: surface, slots: slots))
                XCTAssertNil(overlay.activeMenu)
            }
            XCTAssertTrue(surface.acceptsScenePoint(CGPoint(x: 179.5, y: 95.5)))
            XCTAssertTrue(grid.showMenu(card, at: point, in: surface, slots: slots))
            XCTAssertEqual(overlay.activeMenu?.anchorRect, CGRect(x: 47, y: 190, width: 1, height: 1))
            let section = try XCTUnwrap(model.layout(store).section(of: card.id))
            let native = GridMenu.items(task: task, store: store, model: model, section: section)
            XCTAssertEqual(overlay.visibleItems.map(\.id), native.map(\.id))
            let pin = try XCTUnwrap(overlay.visibleItems.firstIndex { $0.id == "pin.book" })
            let escaped = overlay.visibleItems[pin]
            overlay.dismiss()
            escaped.action()
            XCTAssertFalse(store.marks.isPinned(task))
            XCTAssertTrue(grid.showMenu(card, at: point, in: surface, slots: slots))
            escaped.action()
            XCTAssertFalse(store.marks.isPinned(task))
            overlay.highlightedIndex = pin
            store.state.tasks = [row(native: "2")]
            XCTAssertTrue(overlay.commitHighlighted())
            XCTAssertFalse(store.marks.isPinned(task))

            let other = try XCTUnwrap(bindings.card(row(native: "2")))
            XCTAssertTrue(grid.showMenu(other, at: point, in: surface, slots: slots))
            let abandoned = try XCTUnwrap(overlay.visibleItems.first { $0.id == "pin.book" })
            grid.reconcile([:], slots: slots)
            XCTAssertNil(overlay.activeMenu)
            abandoned.action()
            XCTAssertFalse(store.marks.isPinned(task))

            XCTAssertTrue(grid.showMenu(other, at: point, in: surface, slots: slots))
            overlay.highlightedIndex = pin
            XCTAssertTrue(overlay.commitHighlighted())
            XCTAssertTrue(store.marks.isPinned(row(native: "2")))
            XCTAssertTrue(host.calls.isEmpty)
        }
    }

    func testDragPinsOnceAndRefusesWithdrawnMovedOrReboundCells() async throws {
        try await withPanel { bindings, store, model, host in
            let a = row(), b = row("guide", native: "2"), c = row("plan", native: "3")
            store.state.tasks = [a, b, c]
            model.togglePin(b, store: store)
            XCTAssertTrue(store.marks.isPinned(b))
            let source = try XCTUnwrap(bindings.card(a))
            let destination = try XCTUnwrap(bindings.card(b))
            let third = try XCTUnwrap(bindings.card(c))
            let grid = SessionGridActions(store: store, model: model, bindings: bindings, overlay: VaporOverlayCoordinator())
            defer { grid.detach() }
            let rect = CGRect(x: 24, y: 3, width: 180, height: 60)
            let middle = CGPoint(x: rect.midX, y: rect.midY)
            let marks = store.marks.revision
            @MainActor func start() {
                XCTAssertTrue(grid.beginDrag(source))
                XCTAssertFalse(grid.hover(source, frame: rect, at: middle))
                XCTAssertTrue(grid.hover(destination, frame: rect, at: middle))
            }
            start()
            XCTAssertFalse(grid.hover(third, frame: rect, at: middle))
            XCTAssertFalse(grid.drop(on: destination, frame: rect, at: middle))
            start()
            XCTAssertFalse(grid.drop(on: destination, frame: rect.offsetBy(dx: 1, dy: 0), at: middle))
            start()
            grid.reconcile([source.id: source], slots: EnvironmentValues().vaporSessionSlotProjection)
            XCTAssertFalse(grid.drop(on: destination, frame: rect, at: middle))
            start()
            store.state.tasks = [row(native: "4"), b, c]
            XCTAssertFalse(grid.drop(on: destination, frame: rect, at: middle))
            store.state.tasks = [a, b, c]
            start()
            store.state.tasks = [a, row("guide", native: "4"), c]
            XCTAssertFalse(grid.drop(on: destination, frame: rect, at: middle))
            XCTAssertEqual(store.marks.revision, marks)
            store.state.tasks = [a, b, c]
            start()
            model.togglePin(c, store: store)
            XCTAssertFalse(grid.drop(on: destination, frame: rect, at: middle))
            XCTAssertFalse(store.marks.isPinned(a))
            start()
            XCTAssertTrue(grid.hover(destination, frame: rect, at: middle))
            XCTAssertTrue(grid.drop(on: destination, frame: rect, at: middle))
            XCTAssertTrue(store.marks.isPinned(a))
            let final = store.marks.revision
            XCTAssertFalse(grid.drop(on: destination, frame: rect, at: middle))
            XCTAssertEqual(store.marks.revision, final)
            XCTAssertTrue(host.calls.isEmpty)
        }
    }
}
