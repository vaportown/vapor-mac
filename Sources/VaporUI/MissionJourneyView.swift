// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import SwiftUI
import VaporMacCore

/// Shared synthetic ledger projection for the real Mac and iPhone Mission detail views.
public struct MissionJourneyView: View {
    public enum Scene { case detail, recovery, poolUpdate, answerReceived, passFuel }
    let scene: Scene
    let report: (Bool) -> Void
    @State private var model: MissionWorkspaceModel

    public init(_ scene: Scene, report: @escaping (Bool) -> Void = { _ in }) {
        self.scene = scene
        self.report = report
        let client = VaporClient(mode: .local(.defaultLocal))
        let model = MissionWorkspaceModel(client: client, host: "studio")
        let payload = scene == .answerReceived ? #"""
        {"id":"guide","host":"studio","revision":5,"status":"active","balance_microfuel":-99965278,"pending_wake":false,
         "brief":{"title":"Keep the synth guide playable","instructions":"Review the opening sound in the guide.","project":"sample",
          "cwd":"/work/sample","work_class":"taste","daily_microfuel":200000000,"capacity_microfuel":400000000,"estimate_microfuel":200000000,
          "wake":{"kind":"question","question_id":"q-preset"}},"last_result":"Repaired the opening preset.","goals":[{"title":"Repair sample","done":true}]}
        """# : #"""
        {"id":"onboarding","host":"studio","revision":7,"status":"active","balance_microfuel":65000000,"pending_wake":false,"funding_pool":"release",
         "brief":{"title":"Keep onboarding clear","instructions":"Review the first five minutes for new users.","project":"app",
          "cwd":"/work/app","work_class":"taste","daily_microfuel":40000000,"capacity_microfuel":80000000,"estimate_microfuel":15000000,
          "wake":{"kind":"question","question_id":"q-23"}},"last_result":"Reviewed the welcome screen.","goals":[{"title":"Review sign-in","done":false}]}
        """#
        do {
            let mission = try MissionWire.decode(VaporMission.self, from: Data(payload.utf8))
            let question = scene == .answerReceived
                ? #"{"id":"q-preset","project":"sample","audience":"owner","author":"mission","question":"Which preset opens the guide?","answer":"Lantern","answered_by":"owner","promoted_decision_id":"decision-1","created_at_secs":12,"updated_at_secs":23}"#
                : #"{"id":"q-23","project":"app","audience":"owner","author":"designer","question":"Can people try the app before they sign in?","created_at_secs":12,"updated_at_secs":12}"#
            model.current = mission
            model.rows = [mission]
            model.loaded = true
            model.screen = .detail
            model.question = try JSONDecoder().decode(ForumQuestion.self, from: Data(question.utf8))
            switch scene {
            case .detail:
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
            case .answerReceived: break
            }
        } catch { preconditionFailure("Invalid Mission journey fixture: \(error)") }
        _model = State(initialValue: model)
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
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("Missions").font(VaporFont.bold(15)); Spacer(); Text("Mac Studio").font(VaporFont.regular(12)) }
            if scene == .passFuel, let mission = model.current {
                VStack(alignment: .leading, spacing: 8) {
                    MissionPassHistory(model: model, mission: mission)
                }.font(VaporFont.regular(13))
            } else {
                MissionPageView(journey: model)
            }
        }.padding(14).background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink).allowsHitTesting(scene == .passFuel)
            .onAppear {
                let consistent = model.current?.brief.wake.questionId == model.question?.id && model.question?.project == model.current?.brief.project
                let valid: Bool
                switch scene {
                case .detail: valid = model.pending == nil && model.fuelPool?.weights[model.current?.id ?? ""] == 2
                case .recovery: valid = model.pending?.missionId == model.current?.id && model.pending?.expectedRevision == 7
                case .poolUpdate: valid = model.pending == nil && model.fuelPool == nil && model.alert?.contains("vapor mission pool") == true
                case .passFuel:
                    let ranks = model.passes.map { model.recentPassFuel.comparison(for: $0).percentile }
                    valid = ranks == [1, 0.3, 0, nil, nil, nil]
                case .answerReceived:
                    valid = model.current.map { MissionWorkspaceModel.state($0, question: model.linkedQuestion) } == "Forum answer received"
                        && model.linkedQuestion?.answer == "Lantern" && model.current?.pendingWake == false
                }
                report(consistent && valid)
            }
    }
}
#endif
