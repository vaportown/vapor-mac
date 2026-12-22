// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import SwiftUI
import VaporMacCore
import VaporUI

/// The window walk and the display trace share one real reader, input mount
/// and host lifecycle. Neither talks to a daemon, Rex or the notification center.
extension SnapshotRenderer {
    @MainActor
    final class SceneFixture {
        let store: PoolStore
        let task: TaskRecord
        var selected: String { task.hostIdentity }
        var reads: Int { host.reads }
        var attempts: Int { host.attempts }
        var steerTurn: String? {
            get { host.steerTurn }
            set { host.steerTurn = newValue }
        }
        var submissions: [String] { host.submissions }
        var latest: String { host.latest }
        var emptyReads: Int { host.emptyReads }
        var failRead: Bool {
            get { host.failRead }
            set { host.failRead = newValue }
        }

        private let root: URL
        private let session: URLSession
        private let host: PressHost
        private let includeReplyExcerpts: Bool
        private let surface = UUID()
        private let domain = "town.vapor.scene." + UUID().uuidString
        private let defaults: UserDefaults

        init(count: Int = 100, includeReplyExcerpts: Bool = false, steerTurn: String? = nil) throws {
            self.includeReplyExcerpts = includeReplyExcerpts
            guard (1...1_000).contains(count), let defaults = UserDefaults(suiteName: domain) else {
                throw URLError(.badURL)
            }
            self.defaults = defaults
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [NoSceneNetwork.self]
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.timeoutIntervalForResource = 2
            session = URLSession(configuration: config)
            let now = UInt64(Date().timeIntervalSince1970)
            let rows = Self.rows(count: count, now: now, working: steerTurn != nil)
            task = rows[0]
            let press = PressHost(created: task.createdAtSecs)
            press.steerTurn = steerTurn
            host = press
            store = PoolStore(session: session, environment: [
                "VAPOR_DAEMON_URL": "http://127.0.0.1:1", "VAPOR_BROWSER_URL": "http://127.0.0.1:1",
                "VAPOR_MAC_LOG_PATH": root.appendingPathComponent("log").path,
                "VAPOR_MAC_STATE_PATH": root.appendingPathComponent("state").path
            ], openVerificationURL: { _ in }, loadCloudToken: { nil }, storeCloudToken: { _ in },
               linkCloudHost: { _, _ in throw URLError(.notConnectedToInternet) },
               clearCloudToken: {}, unlinkCloudHost: { _, _ in }, findBrowserExecutable: { nil },
               startBrowserService: { _ in }, installBrowser: {}, connectionModeOverride: .local(.defaultLocal),
               locateRex: { nil }, notificationDefaults: defaults, notificationDelivery: NoSceneAlerts(),
               identityDefaults: defaults, rexPresenter: .init(yieldActivation: {}, present: { _, _ in nil }),
               sessionInputs: SessionInputs(run: press.run),
               summaryRead: { request in try press.summary(request) },
               runModelCLI: { _, _, _ in throw URLError(.notConnectedToInternet) })

            // Open before installing the synthetic connection. Do not start a
            // client, probe an executable or run a session list fetch.
            store.isMainWindowOpen = true
            store.state.connection = .connected(hasInitialSnapshot: true)
            store.state.hosts = [.init(hostId: "studio", name: "Studio", online: true, lastSeenSecs: now,
                                       projectCount: Set(rows.map(\.project)).count,
                                       activeTasks: rows.filter { $0.state.isActive }.count)]
            store.state.accounts = [
                AccountRecord(id: "codex:studio", label: "Studio", provider: .codex, hostId: "studio", readiness: .ready),
                AccountRecord(id: "claude:studio", label: "Print", provider: .claude, hostId: "studio", readiness: .ready)
            ]
            store.state.tasks = rows
            store.sessionsLoaded = true
            var marks = SessionMarks()
            let stamp = Int64(now) * 1_000
            for (row, key) in zip(rows, ["A", "V", "k"]) {
                marks.update(row, nowMs: stamp) { $0.pinned = true; $0.gridKey = key }
            }
            ProjectPalette.assign(&marks.projectColours, sightings: ProjectPalette.sightings(rows), nowMs: stamp)
            store.marks.replaceForJourney(marks, now: Date(timeIntervalSince1970: TimeInterval(now)))
            store.summaries.setVisible([selected], in: surface, reading: true)
            restore()
        }

        /// The fallback panel's approval and phone controls normally poll
        /// installed commands on foreground activation. Keep them dormant even
        /// when the display runner orders this synthetic window on screen.
        func window(_ configure: (MainWindowModel, VaporOverlayCoordinator) -> Void = { _, _ in }) -> AnyView {
            AnyView(SnapshotRenderer.makeMainWindow(store: store, configure: configure)
                .environment(\.scenePhase, .inactive))
        }

        func withholdSummary() {
            host.withholding = true
            store.summaries.update(store: store, force: true)
        }

        func showFallback() {
            host.withholding = false
            host.fallback = true
            store.summaries.update(store: store, force: true)
        }

        func reply(_ turn: Int, withProof: Bool = false, pending: String? = nil,
                   excerpt: String? = nil, gap: Bool = false) throws {
            guard (0...1_000).contains(turn), !gap || (pending == nil && excerpt == nil),
                  excerpt == nil || (includeReplyExcerpts && pending == nil)
            else { throw URLError(.badServerResponse) }
            host.withholding = false
            host.fallback = false
            host.pending = pending
            host.gap = gap
            host.excerpt = excerpt
            host.turn = turn
            host.withProof = withProof
            store.summaries.update(store: store, force: true)
        }

        func withdraw() {
            host.available = false
            store.daemonFeatures = .init(version: "fixture", features: ["history-session-summaries-v2"], host: "studio")
        }

        private(set) var earlierReads = 0
        let earlierAnswers = ["Checked the cover.", "Corrected the page order.", "Measured the bleed."]

        func readEarlier(_ request: SessionChapterRequest) throws -> SessionChapters? {
            guard host.available, host.turn == 1, request.hostID == "studio", request.taskID == "press-proof",
                  request.sessionID == "wrapper", request.expand == 1, request.timeline == nil, request.earlier == nil,
                  let trail = SessionSummaryRequest.Selection(task, host: request.hostID)?.trailID
            else { throw URLError(.badServerResponse) }
            earlierReads += 1
            if earlierReads == 1 { return nil }
            let turns: [[String: Any]] = (earlierAnswers + [latest]).enumerated().map { index, answer in
                ["turn": index + 1, "exchange_id": "proof-\(index + 1)", "summary": answer]
            }
            let chapter: [String: Any] = [
                "first_turn": 1, "last_turn": 4, "title": "Field guide proof", "turns": turns,
                "summary": "We checked the page order and the bird index against the print layout."
            ]
            let page: [String: Any] = [
                "state": "ready", "source": "supplied_digests", "host_id": "studio", "task_id": "press-proof",
                "session_id": "wrapper", "trail_session_id": trail, "chapters": [chapter]
            ]
            return try request.read(JSONSerialization.data(withJSONObject: page))
        }

        private(set) var originalReads = 0
        let originalReply = "I added 2 mm above the trim. The heron and the title are still in place. The printer can use the new cover PDF."

        // The hidden reader has no active app or local command. Certify the
        // reply with the production decoder for this one synthetic exchange.
        func readOriginal(_ request: OriginalTurnRequest) throws -> OriginalTurnRequest.Reply {
            guard host.available, host.turn == 1,
                  let trail = SessionSummaryRequest.Selection(task, host: "studio")?.trailID,
                  request.identity == ["studio", "press-proof", "wrapper", trail, "4", "proof-4"].map({ Data($0.utf8) })
            else { throw URLError(.badServerResponse) }
            originalReads += 1
            if originalReads == 1 { throw URLError(.timedOut) }
            let response: [String: Any] = [
                "host_id": "studio", "task_id": "press-proof", "session_id": "wrapper",
                "trail_session_id": trail, "turn": 4, "exchange_id": "proof-4",
                "state": "ready", "source_revision": String(repeating: "a", count: 64),
                "response": originalReply, "attachments": []
            ]
            return try request.read(JSONSerialization.data(withJSONObject: response))
        }

        func restore() { restore(originals: false) }

        func restore(originals: Bool) {
            host.available = true
            var features = [SessionApprovalMount.feature, SessionInput.feature, "history-session-summaries-v2"]
            if includeReplyExcerpts { features.append(SessionSummaryRequest.replyFeature) }
            if originals { features += ["history-chapters-v1", "history-turn-original-v1"] }
            store.daemonFeatures = .init(version: "fixture", features: features, host: "studio")
        }

        func close() {
            host.available = false
            store.summaries.setVisible([], in: surface)
            store.isMainWindowOpen = false
            store.daemonFeatures = nil
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }

        private static func rows(count: Int, now: UInt64, working: Bool) -> [TaskRecord] {
            let press = TaskRecord(
                id: "press-proof", prompt: "Can we send the field guide to print today, or does the cover still need work?",
                title: "Review the field guide proof", provider: .codex, cwd: "/fixture/fern-press", project: "fern-press",
                rexSession: "proof", accountId: "codex:studio", sessionId: "wrapper", pid: 41, state: working ? .working : .idle,
                headline: "The cover needs another 2 mm of bleed.", createdAtSecs: now - 720, updatedAtSecs: now - 4,
                hostId: "studio", model: "gpt-5.2-codex",
                facets: ["vapor.native_session": .object(["provider": .string("codex"),
                    "id": .string("11111111-1111-1111-1111-111111111111")])])
            let jobs: [(String, String, TaskState, String)] = [
                ("fern-press", "Check the backlist", .launching, "Opening the spring catalog."),
                ("darkroom", "Sort the ferry photos", .waiting, "Keep the foggy frame for the cover?"),
                ("soundroom", "Master the live set", .working, "Matching the encore to the first side."),
                ("route-book", "Label the marsh walk", .idle, "The map now includes the ferry landing."),
                ("radio", "Trim the interview", .working, "Listening for the break before the last song."),
                ("bookshop", "Print pickup slips", .waiting, "Allow printing the six pickup slips?"),
                ("studio", "Reconcile invoices", .idle, "All twelve invoices match the bank statement."),
                ("gallery", "Lay out the invitation", .working, "Fitting the artist credits below the image."),
                ("orchard", "Count the pear harvest", .exited, "The total is 36 crates."),
                ("radio", "Write the show notes", .idle, "Added track names and the guest’s reading list."),
                ("kitchen", "Scale the dinner menu", .working, "Checking quantities for the long table."),
                ("fern-press", "Proof the bird index", .idle, "The kingfisher now points to page 34."),
                ("gallery", "Order the wall labels", .launching, "Opening the exhibition plan."),
                ("soundroom", "Clean up tape noise", .working, "Sampling the silence before the first song."),
                ("bookshop", "Plan the window display", .idle, "Six paperbacks fit on the lower shelf."),
                ("route-book", "Export the bike loop", .exited, "Saved a printable map of the loop.")
            ]
            var rows = [press]
            let mix = [
                ("Master the live set", "Matching the encore to the first side."),
                ("Find the missing verse", "Comparing the two rehearsal tapes."),
                ("Cut a radio edit", "The station needs a three-minute mix."),
                ("Sync the drum mics", "Checking the snare against the overheads."),
                ("Restore the ocean tape", "Removing the wind from the pier recording."),
                ("Tune the pump organ", "Measuring the lowest octave."),
                ("Choose a cover take", "Lining up three versions of the coda."),
                ("Press a test record", "Checking the gap before the final song.")
            ]
            for index in 1..<count {
                let (project, title, state, headline) = jobs[(index - 1) % jobs.count]
                let issue = (index - 1) / jobs.count
                let take = title == mix[0].0 && issue < mix.count ? mix[issue] : nil
                let name = take?.0 ?? (issue == 0 ? title : "\(title) · \(issue + 1)")
                let update = take?.1 ?? headline
                let attention = state == .waiting
                    ? TaskAttention(kind: project == "bookshop" ? .permission : .question,
                                    message: update, sinceSecs: now - 95) : nil
                let codex = index.isMultiple(of: 3)
                rows.append(TaskRecord(
                    id: "studio-\(index)", prompt: name, title: name, provider: codex ? .codex : .claude,
                    cwd: "/fixture/\(project)", project: project, rexSession: "take-\(index)",
                    accountId: codex ? "codex:studio" : "claude:studio", state: state, headline: update,
                    createdAtSecs: now - UInt64(900 + index * 75), updatedAtSecs: now - UInt64(5 + index * 15),
                    hostId: "studio", model: codex ? "gpt-5.2-codex" : "claude-opus-4-6", attention: attention))
            }
            return rows
        }
    }
}

private final class NoSceneNetwork: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        // Render a connected workspace with no Missions. Every request ends
        // here, including the periodic refresh in the mounted display test.
        guard let url = request.url, url.path == "/v1/missions", request.httpMethod == "GET",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"host":"studio","missions":[]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
private final class NoSceneAlerts: SessionNotificationDelivering {
    func post(_ intent: NotificationIntent) {}
    func withdraw(_ identifiers: [String]) {}
    func readIdentifiers(_ receive: @escaping @MainActor (Set<String>) -> Void) { receive([]) }
}

@MainActor
private final class PressHost {
    let subject: SessionApprovalSubject
    var turn = 0
    var withProof = false
    var withholding = false
    var fallback = false
    var pending: String?
    var gap = false
    var excerpt: String?
    var emptyReads = 0
    var reads = 0
    var attempts = 0
    var steerTurn: String?
    var available = false
    var failRead = false
    var submissions = [String]()
    private var requests = Set<String>()

    init(created: UInt64) {
        subject = .init(hostID: "studio", taskID: "press-proof", createdAtSecs: created, sessionID: "wrapper")
    }

    var latest: String {
        switch turn {
        case 0: "Almost. The pages are ready, but the cover needs 2 mm more bleed. I can extend the blue sky without moving the heron or the title."
        case 1: "I extended the sky and left the heron in place. The new proof clears the trim on every side."
        case 2: "I checked the spine against the printer’s template. The lettering sits right in the middle."
        case 3: "The printer wants one PDF for the cover and another for the pages. Both are ready for your review."
        case 4: "The blue looks a little darker on uncoated paper. I put the two samples side by side so you can compare."
        case 5: "I kept the lighter blue. The swallows stand out much better against it."
        default: "I checked the crop marks on proof \(turn). All four corners line up with the printer’s template."
        }
    }

    func summary(_ request: SessionSummaryRequest) throws -> Data {
        guard request.hostID == subject.hostID else { throw URLError(.badServerResponse) }
        var rows = [[String: Any]]()
        if let selection = request.tasks.first(where: { $0.taskID == subject.taskID }),
           let trail = selection.trailID, selection.sessionID == subject.sessionID {
            let number = turn + 3
            let chapter = withProof
                ? "We checked the **bird index** against the [printer’s proof](https://press.invalid/guide/cover#trim)."
                : "We checked the page order and the bird index against the print layout."
            var row: [String: Any] = [
                "task_id": subject.taskID, "session_id": subject.sessionID, "trail_session_id": trail,
                "source": "supplied_digests",
                "chapter": ["first_turn": 1, "last_turn": number, "title": "Field guide proof",
                            "summary": chapter],
                "latest_turn": ["turn": number, "exchange_id": "proof-\(number)", "summary": latest]
            ]
            if fallback {
                row["chapter"] = ["first_turn": 1, "last_turn": 1, "title": "Summary unavailable",
                                  "summary": "The first turn has no generated summary."]
                row["latest_turn"] = ["turn": 1, "exchange_id": "proof-1",
                                      "summary": "Excerpt · The cover needs another 2 mm of bleed."]
            } else if let pending {
                row["pending_from"] = number + 1
                row["pending_turn"] = [
                    "turn": number + 1, "exchange_id": "proof-\(number + 1)",
                    "request": "Can you extend the sky?",
                    "response": pending
                ] as [String: Any]
            } else if gap {
                row["pending_from"] = number + 1
            } else if let excerpt, request.replyIDs.contains(subject.taskID) {
                row["pending_from"] = number + 1
                row["reply_excerpt"] = [
                    "turn": number + 1, "exchange_id": "proof-\(number + 1)", "summary": excerpt
                ] as [String: Any]
            }
            if withholding { emptyReads += 1 } else { rows.append(row) }
        }
        return try JSONSerialization.data(withJSONObject: ["host_id": subject.hostID, "sessions": rows])
    }

    func run(_ args: [String], _ body: Data, _ endpoint: DaemonEndpoint) async throws -> Data {
        guard available, endpoint == .defaultLocal else { throw URLError(.notConnectedToInternet) }
        let decoder = JSONDecoder()
        let target = SessionInput.Target(subject: subject, instance: String(repeating: "1", count: 32),
                                         generation: String(repeating: "2", count: 32))
        if args == ["sessions", "input", "read", "--stdin"] {
            guard try decoder.decode(SessionApprovalSubject.self, from: body) == subject else {
                throw URLError(.badServerResponse)
            }
            reads += 1
            if failRead { return Data("{}".utf8) }
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(target))
            var offer: [String: Any] = ["target": encoded, "idle": steerTurn == nil, "prompt_revision": 7]
            offer["steer_turn"] = steerTurn
            return try JSONSerialization.data(withJSONObject: offer)
        }
        struct Submission: Decodable {
            let target: SessionInput.Target
            let request_id, text, timing: String
            let steer_turn: String?
            let prompt_revision: UInt64
        }
        guard args == ["sessions", "input", "send", "--stdin"] else { throw URLError(.badServerResponse) }
        attempts += 1
        let request = try decoder.decode(Submission.self, from: body)
        guard request.target == target, request.prompt_revision == 7,
              request.timing == (steerTurn == nil ? "reply" : "steer"), request.steer_turn == steerTurn,
              !request.text.isEmpty, !request.request_id.isEmpty, requests.insert(request.request_id).inserted else {
            throw URLError(.badServerResponse)
        }
        submissions.append(request.text)
        return try JSONSerialization.data(withJSONObject: ["request_id": request.request_id, "phase": "submitted"])
    }
}
