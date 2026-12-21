// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import os
import SwiftUI
import VaporMacCore

/// Shared synthetic ledger projection for the real Mac and iPhone Mission detail views.
public struct MissionJourneyView: View {
    public enum Scene {
        case detail, recovery, poolUpdate, answerReceived, passFuel, passStops, longBrief, schedule, phoneQuestion, phoneUnconfirmed, phoneNextQuestion, phoneSchedule

        // The simulator window must also allow the gesture through to the page.
        public var acceptsInput: Bool { self == .passFuel || self == .phoneUnconfirmed || self == .phoneSchedule || self == .passStops }
    }
    let scene: Scene
    let localSummaries: Bool
    let report: (Bool) -> Void
    @State private var model: MissionWorkspaceModel

    public init(_ scene: Scene, localSummaries: Bool = false, report: @escaping (Bool) -> Void = { _ in }) {
        self.scene = scene
        self.localSummaries = localSummaries
        self.report = report
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = scene == .phoneSchedule ? [ScheduleJourneyRead.self] : [MissionJourneyReply.self]
        let client = VaporClient(mode: .local(.defaultLocal), session: URLSession(configuration: configuration))
        let model = MissionWorkspaceModel(client: client, host: "studio")
        let release = #"""
        {"id":"release-notes","host":"studio","revision":9,"status":"active","pending_wake":false,"balance_microfuel":240000000,
         "brief":{"title":"Publish the weekly build log","project":"Guides","cwd":"/work/guides","work_class":"taste",
          "instructions":"Review the changes since the previous release and write a short guide to the new features.\n\n## Check the release\n\n1. Run `git log --oneline` in each project.\n2. Match **each change** with a release note.\n3. Test the installation steps on a new workspace.\n   - [x] Confirm the version.\n   - [ ] Verify the first launch.\n\n## Write the guide\n\nExplain who should update and what to try first. Link the relevant step from the [setup guide](https://example.invalid/setup).\n\n> Ask in the Forum if a change needs an owner decision.\n\n| Project | Check |\n| --- | --- |\n| Desktop | Open a saved workspace |\n| Mobile | Continue the same session |\n\n```sh\ncargo test --workspace\n```",
          "daily_microfuel":120000000,"capacity_microfuel":240000000,"estimate_microfuel":40000000,
          "wake":{"kind":"event","key":"release.ready"}},"goals":[],
         "last_result":"The Mac installation passed. One iPhone check remains before publishing.\n\n## Next steps\n\nOpen the same workspace on a phone and confirm the latest session appears. If it does, publish the guide and link the installation notes."}
        """#
        let schedule = #"""
        {"id":"build","host":"studio","revision":4,"status":"active","balance_microfuel":30000000,"pending_wake":false,
         "brief":{"title":"Check the latest build","instructions":"Test the Mac and iPhone build. Report any changes since the previous check.","project":"Releases",
          "cwd":"/work/release","work_class":"taste","daily_microfuel":40000000,"capacity_microfuel":80000000,"estimate_microfuel":10000000,
          "wake":{"kind":"interval","every_secs":7200,"next_at_secs":1830340800}},
         "last_result":"Both Mac builds passed. The iPhone build is still running.\n\n## Checks\n\nThe Mac tests passed on both supported architectures. Check the iPhone result before publishing.",
         "last_summary":"Both Macs passed. The iPhone build is still running.","goals":[]}
        """#
        let payload = scene == .phoneSchedule ? ScheduleJourneyRead.before : scene == .schedule ? schedule : scene == .longBrief ? release : scene == .answerReceived ? #"""
        {"id":"guide","host":"studio","revision":5,"status":"active","balance_microfuel":-99965278,"pending_wake":false,
         "brief":{"title":"Keep the synth guide playable","instructions":"Review the opening sound in the guide.","project":"sample",
          "cwd":"/work/sample","work_class":"taste","daily_microfuel":200000000,"capacity_microfuel":400000000,"estimate_microfuel":200000000,
          "wake":{"kind":"question","question_id":"q-preset"}},"last_result":"Repaired the opening preset.","goals":[{"title":"Repair sample","done":true}]}
        """# : MissionJourneyReply.onboarding
        do {
            let mission = try MissionWire.decode(VaporMission.self, from: Data(payload.utf8), localSummaries: localSummaries)
            let question = scene == .answerReceived
                ? #"{"id":"q-preset","project":"sample","audience":"owner","author":"mission","question":"Which preset opens the guide?","answer":"Lantern","answered_by":"owner","promoted_decision_id":"decision-1","created_at_secs":12,"updated_at_secs":23}"#
                : #"{"id":"q-23","project":"app","audience":"owner","author":"designer","question":"Can people try the app before they sign in?","created_at_secs":12,"updated_at_secs":12}"#
            model.current = mission
            model.rows = [mission]
            model.loaded = true
            model.screen = .detail
            if scene != .longBrief && scene != .schedule && scene != .phoneSchedule {
                model.question = try JSONDecoder().decode(ForumQuestion.self, from: Data(question.utf8))
            }
            switch scene {
            case .phoneNextQuestion:
                model.chatSession = TaskRecord(id: "chat", prompt: "Can we change the schedule?", title: "Mission schedule",
                    provider: .codex, cwd: "/work/app", project: "app", rexSession: "app", state: .working,
                    headline: "", createdAtSecs: 1, updatedAtSecs: 2, hostId: "studio")
                model.chatDraft = "How much fuel is left for this week?"
            case .longBrief, .schedule: break
            case .phoneSchedule: model.chatDraft = ScheduleJourneyRead.draft
            case .phoneQuestion, .phoneUnconfirmed:
                model.chatDraft = MissionJourneyReply.question
                if scene == .phoneUnconfirmed {
                    let request = try MissionJourneyReply.chat(mission)
                    model.chatAttempt = MissionQuestion.Attempt(request, draft: model.chatDraft, previous: nil)
                    model.chatUnconfirmed = true
                }
            case .detail:
                model.showingBudget = true
                let pool = #"{"id":"release","host":"studio","revision":3,"daily_microfuel":60000000,"weights":{"onboarding":2,"guides":1}}"#
                model.fuelPool = try MissionWire.decode(MissionFuelPool.self, from: Data(pool.utf8))
            case .recovery:
                model.pending = .init(missionId: mission.id, host: mission.host, expectedRevision: mission.revision, action: .init(.pause))
                model.alert = "The host disconnected before confirming your change."
            case .poolUpdate:
                let refusal = #"{"error":{"code":"HOST_UPDATE_REQUIRED","message":"Remote fuel pools require a stable Vapor host 0.7.2 or later. Update the selected host or run vapor mission pool and vapor mission share directly on it."}}"#
                model.alert = VaporClient.classifyHTTPError(statusCode: 409, data: Data(refusal.utf8)).localizedDescription
            case .passFuel:
                let passes = try Self.fuelPasses(for: mission.id)
                model.recentPassFuel = RecentPassFuel(passes)
                model.passes = [passes[5], passes[2], passes[0]] + Array(passes.suffix(3))
            case .passStops:
                model.passes = try Self.stopPasses(for: mission.id)
            case .answerReceived: break
            }
        } catch { preconditionFailure("Invalid Mission journey fixture: \(error)") }
        _model = State(initialValue: model)
    }

    /// The third record comes from the host when the wrapper exits before
    /// saving its own result. Preserve the full manual recovery, once.
    private static func stopPasses(for mission: String) throws -> [MissionPass] {
        func pass(_ id: String, _ state: String, _ start: UInt64) -> [String: Any] {
            ["id": id, "mission_id": mission, "started_at_secs": start, "state": state,
             "reserved_microfuel": 2_000_000, "launch_claimed": true, "fuel_stop_requested": true,
             "estimated_settlement": state == "estimated", "routes": []]
        }
        let running = pass("running", "running", 1_750_007_200)
        var saved = pass("saved", "measured", 1_750_003_600)
        saved["actual_microfuel"] = 4_800_000
        saved["checkpoint"] = ["result": "The sign-in guide is ready to review.",
                               "next_wake": ["kind": "question", "question_id": "q-23"]] as [String: Any]
        var recovered = pass("recovered", "estimated", 1_750_000_000)
        recovered["checkpoint"] = [
            "result": "Vapor requested a stop when this pass exceeded the Mission’s fuel budget. The session exited before recording its checkpoint. Check the work and fuel before waking this Mission.",
            "next_wake": ["kind": "manual"]
        ] as [String: Any]
        let data = try JSONSerialization.data(withJSONObject: [running, saved, recovered])
        return try MissionWire.decode([MissionPass].self, from: data)
    }

    private static func fuelPasses(for mission: String) throws -> [MissionPass] {
        // Six peers on one price basis, followed by a legacy measurement, estimate, and reservation.
        let values: [Int?] = [1, 2, 2, 3, 4, 6, 5, nil, nil]
        let records = values.enumerated().map { index, amount -> [String: Any] in
            var row: [String: Any] = [
                "id": "fuel-\(index)", "mission_id": mission, "started_at_secs": 1_750_000_000 + index * 3600,
                "state": index == 8 ? "reserved" : "complete", "reserved_microfuel": 2_000_000,
                "launch_claimed": index != 8, "estimated_settlement": index == 7, "routes": [],
            ]
            if let amount { row["actual_microfuel"] = amount * 1_000_000 }
            if index < 6 { row["price_basis"] = "journey-v1" }
            return row
        }
        return try MissionWire.decode([MissionPass].self, from: JSONSerialization.data(withJSONObject: records))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            #if os(iOS)
            HStack { Text("Missions").font(VaporFont.bold(15)); Spacer(); Text("Mac Studio").font(VaporFont.regular(12)) }
                .vaporPageMargin().padding(.vertical, 10)
            #endif
            if scene == .passFuel || scene == .passStops, let mission = model.current {
                VStack(alignment: .leading, spacing: 8) {
                    MissionPassHistory(model: model, mission: mission)
                }.font(VaporFont.regular(13)).vaporPageMargin().padding(.vertical, 12)
            } else if scene == .phoneSchedule {
                MissionPageView(journey: model, fromGrid: true)
                    .environment(\.phoneMissionAccess, PhoneMissionAccess(schedule: ScheduleJourneyPhone.access,
                                                                         readHere: { _ in }) { $0 == "studio" })
            } else if scene == .phoneQuestion || scene == .phoneUnconfirmed || scene == .phoneNextQuestion {
                MissionPageView(journey: model, fromGrid: true)
                    .environment(\.phoneMissionAccess, PhoneMissionAccess(readHere: { _ in }) { $0 == "studio" })
            } else {
                #if os(macOS)
                MissionPageView(journey: model, fromGrid: true)
                #else
                MissionPageView(journey: model, fromGrid: scene == .longBrief || scene == .schedule)
                #endif
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
        .allowsHitTesting(scene.acceptsInput)
            .onAppear {
                let consistent = model.current?.brief.wake.questionId == model.question?.id && model.question?.project == model.current?.brief.project
                let valid: Bool
                switch scene {
                case .phoneSchedule:
                    valid = model.current?.status == .paused && model.current?.balanceMicrofuel == 0 &&
                        model.current?.brief.wake.everySecs == 3600 && model.chatDraft == ScheduleJourneyRead.draft
                case .phoneNextQuestion:
                    valid = model.chatSession?.id == "chat" && model.current.map { model.canAskFromPhone($0) } == true
                case .phoneQuestion, .phoneUnconfirmed:
                    valid = !model.chatDraft.isEmpty && model.chatUnconfirmed == (scene == .phoneUnconfirmed)
                case .longBrief:
                    valid = model.current?.brief.wake.signalKey == "release.ready" && model.question == nil
                // spec[verify mission.reader.latest]
                case .schedule:
                    valid = model.current.map {
                        MissionOverview($0).state.hasPrefix("Every 2 hours · next ")
                            && MissionFuelMeter.fraction(for: $0) == 0.375
                            && $0.lastSummary == (localSummaries ? "Both Macs passed. The iPhone build is still running." : nil)
                            && MissionResult.folds($0.lastResult ?? "")
                    } == true && !model.showingBudget && model.question == nil
                case .detail: valid = model.pending == nil && model.fuelPool?.weights[model.current?.id ?? ""] == 2
                case .recovery: valid = model.pending?.missionId == model.current?.id && model.pending?.expectedRevision == 7
                case .poolUpdate: valid = model.pending == nil && model.fuelPool == nil && model.alert?.contains("vapor mission pool") == true
                case .passFuel:
                    let ranks = model.passes.map { model.recentPassFuel.comparison(for: $0).percentile }
                    valid = ranks == [1, 0.3, 0, nil, nil, nil]
                case .passStops:
                    valid = model.passes.map(\.state) == ["running", "measured", "estimated"]
                        && model.passes.allSatisfy { $0.fuelStopRequested == true }
                        && model.passes.compactMap(\.fuelStopReview).count == 1
                        && model.passes.compactMap { $0.checkpoint?.nextWake.kind } == [.question, .manual]
                        && model.passes.last?.checkpoint.map { !MissionResult.folds($0.result) } == true
                case .answerReceived:
                    valid = model.current.map { MissionWorkspaceModel.state($0, question: model.linkedQuestion) } == "Forum answer received"
                        && model.linkedQuestion?.answer == "Lantern" && model.current?.pendingWake == false
                }
                report((scene == .longBrief || scene == .schedule || scene == .phoneSchedule || consistent) && valid)
            }
    }
}

/// One synthetic session list. Every other request, including a second
/// dispatch, fails locally even if a real host happens to be running.
private final class MissionJourneyReply: URLProtocol, @unchecked Sendable {
    static let onboarding = #"""
    {"id":"onboarding","host":"studio","revision":7,"status":"active","balance_microfuel":65000000,"pending_wake":false,"funding_pool":"release",
     "brief":{"title":"Keep onboarding clear","instructions":"Review the first five minutes for new users.","project":"app",
      "cwd":"/work/app","work_class":"taste","daily_microfuel":40000000,"capacity_microfuel":80000000,"estimate_microfuel":15000000,
      "wake":{"kind":"question","question_id":"q-23"}},"last_result":"Reviewed the welcome screen.","goals":[{"title":"Review sign-in","done":false}]}
    """#
    // Each simulator replay launches this read-only fixture in a fresh process.
    private static let checked = OSAllocatedUnfairLock(initialState: false)
    static let question = "Could the review run on Tuesday?"
    static func chat(_ mission: VaporMission) throws -> DispatchRequest {
        try MissionQuestion.request(mission, question: question,
                                    chat: UUID(uuidString: "12345678-0000-4000-8000-000000000001")!)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let url = request.url, request.httpMethod == "GET", url.path == "/v1/tasks",
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            else { throw URLError(.unsupportedURL) }
            let mission = try MissionWire.decode(VaporMission.self, from: Data(Self.onboarding.utf8))
            func row(_ id: String, _ launch: DispatchRequest) -> TaskRecord {
                TaskRecord(id: id, prompt: launch.prompt, title: "Tuesday review",
                           provider: .codex, cwd: "/work/app", project: "app", rexSession: "app",
                           rexWindow: "workspace", rexBlock: id, sessionId: id,
                           state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 2,
                           hostId: "studio")
            }
            let earlier = try MissionQuestion.request(mission, question: Self.question,
                                                      chat: UUID(uuidString: "12345678-0000-4000-8000-000000000002")!)
            var tasks = [row("earlier", earlier)]
            if Self.checked.withLock({ previous in let found = previous; previous = true; return found }) {
                tasks.append(row("recovered", try Self.chat(mission)))
            }
            let data = try JSONEncoder().encode(tasks)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}
#endif
