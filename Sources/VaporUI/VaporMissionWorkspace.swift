// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

#if os(macOS)
/// The Mac can offer local diagnostics for a Mission it owns.
public struct VaporMissionHealth: Sendable {
    let content: @MainActor @Sendable (VaporMission) -> AnyView?

    public init(_ content: @escaping @MainActor @Sendable (VaporMission) -> AnyView?) {
        self.content = content
    }
}

public extension EnvironmentValues {
    @Entry var vaporMissionHealth: VaporMissionHealth? = nil
}
#endif

public struct VaporMissionWorkspace: View {
    private let client: VaporClient
    private let hosts: [HostSummary]
    private let projects: [ProjectInfo]
    private let allowFieldReads: Bool
    private let online: Bool
    private let seed: TaskRecord?
    private let initialMission: String?
    private let changed: @MainActor () -> Void
    private let close: () -> Void
    private let openSession: (TaskRecord) -> Void
    @State private var target: String?

    public init(client: VaporClient, hosts: [HostSummary], host: String?, projects: [ProjectInfo], online: Bool, allowFieldReads: Bool = true,
                seed: TaskRecord?, initialMission: String? = nil, changed: @escaping @MainActor () -> Void = {}, close: @escaping () -> Void, openSession: @escaping (TaskRecord) -> Void) {
        self.client = client
        self.hosts = hosts
        self.projects = projects
        self.allowFieldReads = allowFieldReads
        self.online = online
        self.seed = seed
        self.initialMission = initialMission
        self.changed = changed
        self.close = close
        self.openSession = openSession
        self._target = State(initialValue: host ?? seed?.hostId ?? (hosts.count == 1 ? hosts[0].hostId : nil))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The iPhone draws its own header (back, title, host) above this view.
            #if !os(iOS)
            HStack {
                Button(initialMission == nil ? "Back to sessions" : "Close Mission", action: close).buttonStyle(VaporActionButtonStyle(variant: .secondary))
                Spacer()
                if let hostName = hosts.first(where: { $0.hostId == target })?.name {
                    Text(hostName).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
                }
            }
            #endif
            if !online || hosts.first(where: { $0.hostId == target })?.online == false {
                Text("Missions are offline. Reconnect to this host to see its ledger and make changes.")
            } else if client.mode.isCloudRelay && target == nil {
                Text("Choose the host that owns these Missions.").font(VaporFont.bold(15))
                ForEach(hosts) { host in
                    Button(host.name) { target = host.hostId }.buttonStyle(VaporActionButtonStyle(variant: .secondary))
                        .disabled(!host.online)
                }
            } else {
                MissionPageView(client: client, host: target, projects: projects.filter {
                    $0.hostId == target || (!client.mode.isCloudRelay && $0.hostId == nil)
                }, allowFieldReads: allowFieldReads, seed: seed, initialMission: initialMission, changed: changed, openSession: openSession)
                .id(ForumConnection(mode: client.mode, hostId: target))
            }
            Spacer(minLength: 0)
        }
        .padding(14).foregroundStyle(VaporTheme.ink).background(VaporTheme.panelBg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct MissionPageView: View {
    @State var model: MissionWorkspaceModel
    let projects: [ProjectInfo]
    let seed: TaskRecord?
    var initialMission: String?
    let openSession: (TaskRecord) -> Void
    var fieldClient: VaporClient?
    var localSeed = false
    var frozen = false
    @State private var menus = VaporOverlayCoordinator()
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @Environment(\.vaporMissionHealth) private var health
    #endif

    init(client: VaporClient, host: String?, projects: [ProjectInfo], allowFieldReads: Bool = true, seed: TaskRecord?, initialMission: String? = nil, changed: @escaping @MainActor () -> Void = {}, openSession: @escaping (TaskRecord) -> Void) {
        self.fieldClient = allowFieldReads ? client : nil
        self.localSeed = !client.mode.isCloudRelay
        self._model = State(initialValue: MissionWorkspaceModel(client: client, host: host, changed: changed))
        self.projects = projects
        self.seed = seed
        self.initialMission = initialMission
        self.openSession = openSession
    }

    #if DEBUG
    init(journey model: MissionWorkspaceModel) {
        self._model = State(initialValue: model)
        self.projects = []
        self.seed = nil
        self.openSession = { _ in }
        self.frozen = true
    }
    #endif

    var body: some View {
        let subject = model.screen == .detail ? model.current.map(FieldSubject.init) : nil
        VaporFieldDetail(subject: subject, client: fieldClient, projects: projects) { workspace }
            .preference(key: VaporMissionHasInput.self, value: model.hasUnsentInput)
    }

    private var workspace: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let alert = model.alert {
                    Text(alert).foregroundStyle(VaporTheme.warn).textSelection(.enabled)
                }
                if let pending = model.pending {
                    Text("Awaiting confirmation from the host for " + pending.action.kind.rawValue.replacingOccurrences(of: "_", with: " ") + " · " + pending.missionId).textSelection(.enabled)
                    if initialMission == nil || initialMission == pending.missionId {
                        action("Retry the same change") { model.retry() }
                    }
                }
                Group {
                    switch model.screen {
                    case .list:
                        if let initialMission {
                            if !model.busy {
                                action("Reload Mission") { model.work { try await model.openFromGrid(initialMission) } }
                            }
                        } else { list }
                    case .detail: if let m = model.current { detail(m) }
                    case .editor: editor
                    }
                }.disabled(model.pending != nil)
                if model.busy { Text("Contacting host…").foregroundStyle(VaporTheme.inkMuted) }
            }.padding(2).font(VaporFont.regular(13)).frame(maxWidth: 700, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(model.busy)
        .overlay { VaporMenuOverlayHost(coordinator: menus) }
        .coordinateSpace(name: "vaporPanel")
        .onKeyPress { key in menus.handleHardwareKey(key.key) ? .handled : .ignored }
        .onAppear {
            guard !frozen else { return }
            model.work {
                if let initialMission {
                    try await model.openFromGrid(initialMission)
                    return
                }
                try await model.list()
                if model.pending == nil, let seed {
                    if seed.hostId == model.host || (localSeed && seed.hostId == nil) {
                        model.edit(nil, seed: seed, project: projects.first)
                    } else { model.alert = "Choose the host of this session before using it as a Mission brief." }
                }
            }
        }
        .onDisappear { model.stop() }
        .task(id: scenePhase) {
            guard !frozen, scenePhase == .active else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard model.screen == .detail, model.pending == nil, model.answer.isEmpty, !model.confirmingEnd,
                      model.grant.isEmpty, model.notes.isEmpty, model.eventId.isEmpty, !model.showingGrant, !model.busy, let record = model.current else { continue }
                // Only refresh the first history page while the owner is reading the detail.
                if model.passCursor == nil { model.work { try await model.refreshLive(record.id) } }
            }
        }
    }

    @ViewBuilder private var list: some View {
        #if !os(iOS)
        Text("Missions").font(VaporFont.bold(22))
        #endif
        if model.loaded {
            HStack {
                action("New Mission", primary: true) { model.edit(nil, seed: nil, project: projects.first) }
                action("Refresh") { model.work { try await model.list(after: model.listCursor) } }
            }
            if model.rows.isEmpty { Text("No Missions on this page.").foregroundStyle(VaporTheme.inkMuted) }
            ForEach(model.rows) { mission in
                Button {
                    model.work { try await model.open(mission.id) }
                } label: {
                    HStack(spacing: 8) {
                        VaporEntityAvatar(.mission, id: mission.id, size: 18)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(mission.brief.title).font(VaporFont.bold(15))
                            Text(mission.brief.project + " · " + MissionWorkspaceModel.state(mission)).foregroundStyle(VaporTheme.inkMuted)
                        }
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain).accessibilityIdentifier("mission.row." + mission.id)
            }
            if let next = model.nextList {
                action("Next Missions") { model.work { try await model.list(after: next) } }
            }
            if model.listCursor != nil { action("First page") { model.work { try await model.list() } } }
        } else if !model.busy {
            action("Reconnect") { model.work { try await model.list() } }
        }
    }

    @ViewBuilder private func detail(_ m: VaporMission) -> some View {
        HStack {
            if initialMission == nil { action("All Missions") { model.work { try await model.list() } } }
            action("Refresh") { model.work { try await model.open(m.id) } }
        }
        HStack(spacing: 8) {
            VaporEntityAvatar(.mission, id: m.id, size: 20)
            Text(m.brief.title).font(VaporFont.bold(22))
        }
        Text(m.brief.project + " · " + MissionWorkspaceModel.state(m, question: model.linkedQuestion)).foregroundStyle(VaporTheme.accent)
        if let q = model.linkedQuestion {
            VaporHairline()
            Text("Forum question").font(VaporFont.bold(15))
            Text(q.question).textSelection(.enabled)
            if let answer = q.answer { Text(answer).foregroundStyle(VaporTheme.accent).textSelection(.enabled) }
            else if q.isUnansweredOwnerQuestion {
                field("Answer", $model.answer)
                action(model.keep ? "✓ Keep as project decision" : "Keep as project decision") { model.keep.toggle() }
                action("Send answer") { model.submitAnswer() }.disabled(model.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        Text(m.brief.instructions).textSelection(.enabled)
        PublicWorkflowLinks(text: m.brief.instructions)
        Text(m.brief.cwd).foregroundStyle(VaporTheme.inkMuted).textSelection(.enabled)
        Text("Fuel available  " + MissionFuel.format(m.balanceMicrofuel)).font(VaporFont.bold(15))
        Text("Daily " + MissionFuel.format(m.brief.dailyMicrofuel) + "  ·  Cap " + MissionFuel.format(m.brief.capacityMicrofuel) + "  ·  Per pass " + MissionFuel.format(m.brief.estimateMicrofuel))
        #if os(macOS)
        health?.content(m)
        #endif
        if let seed = m.brief.sourceTaskId { Text("Source session  " + seed).textSelection(.enabled) }
        if let spare = m.brief.spareCapacity {
            Text("Spare capacity only · protect " + MissionFuel.format(spare.interactiveReserveMicrofuel) + " fuel · reset within " + String(spare.withinSecs) + "s")
            if m.status != .ended {
                action("Remove spare-capacity condition") { model.issue(.init(.disableSpareCapacity)) }
            }
        }
        if let event = m.pendingEvent { Text("Pending event  " + event.key + " · " + event.eventId) }
        if let pool = m.fundingPool {
            HStack {
                Text("Shared budget  " + pool)
                action(model.fuelPool == nil ? "View shares" : "Refresh shares") { model.work { try await model.readFuelShares() } }
            }
            if let ledger = model.fuelPool {
                Text(MissionFuel.format(ledger.dailyMicrofuel) + " fuel per day across " + String(ledger.weights.count) + " Missions")
                ForEach(ledger.weights.keys.sorted(), id: \.self) { id in
                    if let weight = ledger.weights[id] {
                        Text(id + "  ·  " + String(weight) + (weight == 1 ? " share" : " shares")).textSelection(.enabled)
                    }
                }
            }
        }
        Text("Return  " + missionWakeLabel(m.brief.wake))
        if let id = m.activeRunId { Text("Current pass  " + id).textSelection(.enabled) }
        if m.status != .ended {
            ViewThatFits(in: .horizontal) {
                HStack { lifecycle(m) }
                VStack(alignment: .leading) { lifecycle(m) }
            }
            if model.confirmingEnd {
                Text("End this Mission permanently? Its brief and past passes will stay in history.")
                HStack {
                    action("End Mission") { model.issue(.init(.end)) }
                    action("Keep Mission") { model.confirmingEnd = false }
                }
            }
            if m.brief.wake.kind == .event, let key = m.brief.wake.key {
                field("Event occurrence ID", $model.eventId)
                action("Signal " + key) { model.issue(.init(.signal, key: key, eventId: model.eventId)) }
                    .disabled(model.eventId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if model.showingGrant {
                field("Grant fuel", $model.grant)
                HStack {
                    action("Add fuel") {
                        guard let n = MissionFuel.parse(model.grant), n > 0 else { model.alert = "Enter a positive fuel amount."; return }
                        model.issue(.init(.grant, microfuel: n))
                        model.grant = ""
                        model.showingGrant = false
                    }
                    action("Cancel grant") { model.showingGrant = false; model.grant = "" }
                }
            } else { action("Grant fuel…") { model.showingGrant = true } }
        }
        if let last = m.lastResult { Text("Last result").font(VaporFont.bold(15)); Text(last).textSelection(.enabled) }
        if !m.goals.isEmpty {
            Text("Goals").font(VaporFont.bold(15))
            ForEach(Array(m.goals.enumerated()), id: \.offset) { _, g in Text((g.done ? "Complete · " : "Open · ") + g.title + (g.workClass.map { " · " + $0.rawValue } ?? "")) }
        }
        VaporHairline()
        routes(project: m.brief.project, cwd: m.brief.cwd, work: m.nextWorkClass ?? m.brief.workClass)
        MissionPassHistory(model: model, mission: m)
    }

    @ViewBuilder private func lifecycle(_ m: VaporMission) -> some View {
        action("Edit brief") { model.edit(m, seed: nil, project: nil) }
        if m.status == .active {
            action("Wake") { model.issue(.init(.wake)) }
            action("Pause") { model.issue(.init(.pause)) }
        } else { action("Resume") { model.issue(.init(.resume)) } }
        action("End…") { model.confirmingEnd = true }
    }

    @ViewBuilder private var editor: some View {
        Text(model.current == nil ? "New Mission" : "Edit Mission").font(VaporFont.bold(22))
        field("Title", $model.draft.title)
        field("Standing brief", $model.draft.instructions, multiline: true)
        if model.current == nil && model.draft.sourceTaskId == nil && !projects.isEmpty {
            choose("Project", value: model.draft.project, items: projects.map { item in
                VaporMenuItem(id: item.id, title: item.name, detail: item.path, isSelected: item.path == model.draft.cwd) {
                    model.draft.project = item.name; model.draft.cwd = item.path; model.preview = nil
                }
            })
        }
        if model.current != nil || model.draft.sourceTaskId != nil {
            Text("Project  " + model.draft.project)
        } else { field("Project name", $model.draft.project) }
        if model.draft.sourceTaskId != nil { Text(model.draft.cwd).textSelection(.enabled) }
        else { field("Directory on host", $model.draft.cwd) }
        choose("Work class", value: model.draft.workClass.rawValue, items: MissionWork.allCases.map { item in
            VaporMenuItem(id: item.rawValue, title: item.rawValue.capitalized, isSelected: model.draft.workClass == item) {
                model.draft.workClass = item; model.preview = nil
            }
        })
        if let pool = model.current?.fundingPool {
            Text("Shared daily allowance from " + pool + "  ·  " + model.draft.daily)
        } else { field("Fuel per day", $model.draft.daily) }
        field("Savings cap", $model.draft.capacity)
        field("Estimated fuel per pass", $model.draft.estimate)
        if model.current?.brief.spareCapacity != nil {
            Text("Use spare capacity only").font(VaporFont.bold(13))
        } else {
            action(model.draft.spareOnly ? "✓ Use spare capacity only" : "Use spare capacity only") { model.draft.spareOnly.toggle() }
        }
        if model.draft.spareOnly {
            field("Fuel reserved for interactive work", $model.draft.reserve)
            field("Quota reset window in seconds", $model.draft.within)
        }
        choose("Return", value: model.draft.wake.rawValue, items: MissionWakeKind.allCases.map { item in
            VaporMenuItem(id: item.rawValue, title: item.rawValue.capitalized, isSelected: model.draft.wake == item) { model.draft.wake = item }
        })
        if model.draft.wake == .at || model.draft.wake == .interval {
            field("Next time (ISO 8601)", $model.draft.date)
            action("Use current time") { model.draft.date = Date().ISO8601Format() }
        }
        if model.draft.wake == .interval { field("Interval in seconds", $model.draft.interval) }
        if model.draft.wake == .event { field("Event name", $model.draft.event) }
        if model.draft.wake == .question { field("Forum question ID", $model.draft.question) }
        HStack {
            action(model.current == nil ? "Create Mission" : "Save changes", primary: true) {
                do { model.issue(.init(model.current == nil ? .create : .edit, brief: try model.draft.brief())) }
                catch { model.alert = error.localizedDescription }
            }
            action("Cancel") {
                if let id = model.current?.id { model.work { try await model.open(id) } }
                else { model.screen = .list }
            }
        }.disabled(model.pending != nil)
        VaporHairline()
        routes(project: model.draft.project, cwd: model.draft.cwd, work: model.draft.workClass)
    }

    @ViewBuilder private func routes(project: String, cwd: String, work: MissionWork) -> some View {
        Text("Routing").font(VaporFont.bold(15))
        action("Preview \(work.rawValue) routing") { model.quote(project: project, cwd: cwd, workClass: work) }
            .disabled(project.isEmpty || cwd.isEmpty)
        if let prefs = model.routing {
            Text("Taste  " + prefs.taste.joined(separator: " → "))
            Text("Complex  " + prefs.complex.joined(separator: " → "))
            Text("Routine  " + prefs.routine.joined(separator: " → "))
        }
        if let preview = model.preview {
            if preview.routes.isEmpty { Text(preview.reason ?? "Waiting for a supported model and harness.").foregroundStyle(VaporTheme.warn) }
            ForEach(Array(preview.routes.enumerated()), id: \.offset) { _, r in
                Text(r.model + " · " + r.effort + " · " + r.accountId).textSelection(.enabled)
            }
        }
        field("What would you like to work out?", $model.notes, multiline: true)
        ViewThatFits(in: .horizontal) {
            HStack { setupActions(project: project, cwd: cwd) }
            VStack(alignment: .leading) { setupActions(project: project, cwd: cwd) }
        }.disabled(project.isEmpty || cwd.isEmpty)
        if let task = model.interview {
            Text("Interview ready · " + task.title)
            action("Open interview on host") { openSession(task) }
        }
    }

    @ViewBuilder private func setupActions(project: String, cwd: String) -> some View {
        action("Discuss Mission") {
            let brief = model.screen == .editor ? model.draft.instructions : model.current?.brief.instructions ?? ""
            model.interview(.mission, notes: [brief, model.notes].filter { !$0.isEmpty }.joined(separator: "\n"), project: project, cwd: cwd)
        }
        action("Discuss routing") { model.interview(.routing, notes: model.notes, project: project, cwd: cwd) }
        if model.screen == .detail, model.current?.status != .ended {
            action("Discuss shared fuel") { model.interview(.sharedFuel, notes: model.notes, project: project, cwd: cwd) }
        }
    }

    private func field(_ title: String, _ value: Binding<String>, multiline: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
            TextField(title, text: value, axis: multiline ? .vertical : .horizontal)
                .accessibilityLabel(title).textFieldStyle(.plain).lineLimit(multiline ? 2...6 : 1...1)
                .padding(7).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
        }
    }

    private func choose(_ label: String, value: String, items: [VaporMenuItem]) -> some View {
        VaporMenuTrigger(id: "mission-" + label, coordinator: menus, items: { items }) { _, _ in
            HStack { Text(label); Text(value.capitalized).foregroundStyle(VaporTheme.accent); VaporGlyphIcon(glyph: .chevronDown, size: 12) }
                .padding(8).background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
        }
    }
}

struct MissionPassHistory: View {
    let model: MissionWorkspaceModel
    let mission: VaporMission

    var body: some View {
        Text("Pass history").font(VaporFont.bold(15))
        if model.passes.isEmpty { Text("No recorded passes on this page.").foregroundStyle(VaporTheme.inkMuted) }
        ForEach(model.passes) { pass in
            let comparison = model.recentPassFuel.comparison(for: pass)
            HStack(alignment: .top, spacing: 8) {
                VaporFuelGauge(percentile: comparison.percentile, description: fuelDescription(pass, comparison))
                    .accessibilityIdentifier("vapor.mission.pass-fuel." + pass.id)
                VStack(alignment: .leading, spacing: 4) {
                    Text(Date(timeIntervalSince1970: TimeInterval(pass.startedAtSecs)).formatted()).font(VaporFont.bold(13))
                    Text(pass.state?.replacingOccurrences(of: "_", with: " ").capitalized ?? (pass.launchClaimed ? "Launch claimed" : "Reserved for launch"))
                    if let time = pass.retryAtSecs, time > 0, pass.actualMicrofuel == nil {
                        Text("Next check  " + Date(timeIntervalSince1970: TimeInterval(time)).formatted())
                    }
                    if let result = pass.checkpoint?.result { Text(result) }
                    if let eligible = pass.workClass { Text("Work class  " + eligible.rawValue) }
                    if let checkpoint = pass.checkpoint {
                        Text("Next return  " + missionWakeLabel(checkpoint.nextWake))
                        if let id = checkpoint.nextWake.questionId, checkpoint.nextWake.kind == .question {
                            action("Read Forum question") { model.openPastQuestion(id, project: pass.project ?? mission.brief.project) }
                            if let q = model.historicQuestion, q.id == id, q.project == (pass.project ?? mission.brief.project) {
                                Text(q.question).textSelection(.enabled)
                                Text(q.answer ?? "Waiting for an answer").foregroundStyle(VaporTheme.inkMuted).textSelection(.enabled)
                            }
                        }
                    }
                    if let actual = pass.measuredMicrofuel { Text("Measured fuel  " + MissionFuel.format(actual)) }
                    else { Text((pass.estimatedSettlement ? "Estimated fuel  " : "Reserved fuel  ") + MissionFuel.format(pass.reservedMicrofuel)) }
                    ForEach(Array(pass.routes.enumerated()), id: \.offset) { _, route in
                        Text("Requested " + route.requestedModel + " · " + route.requestedEffort)
                        Text(route.observedModel.map { "Observed " + $0 } ?? "Model observation pending").foregroundStyle(VaporTheme.inkMuted)
                    }
                }
            }.padding(.vertical, 4)
        }
        if let next = model.nextPass {
            action("Older passes") { model.work { try await model.history(after: next) } }
        }
        if model.passCursor != nil { action("Latest passes") { model.work { try await model.history(after: nil) } } }
    }

    private func fuelDescription(_ pass: MissionPass, _ comparison: (percentile: Double?, count: Int)) -> String {
        guard let amount = pass.measuredMicrofuel else {
            return "Measured Fuel unavailable for this pass."
        }
        let number = MissionFuel.format(amount) + " Fuel"
        guard let basis = pass.priceBasis, !basis.isEmpty else {
            return "\(number). Price basis unavailable for this pass."
        }
        let reference = "\(comparison.count) other recent measured passes in this mission on price basis \(basis)"
        guard let rank = comparison.percentile else {
            return "\(number). Compared with \(reference). At least 5 are needed for a comparison."
        }
        return "\(number). Percentile \(Int((rank * 100).rounded())) among \(reference)."
    }
}

private func missionWakeLabel(_ wake: MissionWake) -> String {
    func time(_ n: UInt64?) -> String {
        guard let n else { return "Unknown time" }
        return Date(timeIntervalSince1970: TimeInterval(n)).formatted(date: .abbreviated, time: .shortened)
    }
    switch wake.kind {
    case .manual: return "When you wake it"
    case .at: return time(wake.atSecs)
    case .interval: return "Every \(wake.everySecs ?? 0)s · next \(time(wake.nextAtSecs))"
    case .event: return "Event " + (wake.key ?? "")
    case .question: return "Answer to Forum question " + (wake.questionId ?? "")
    }
}

@MainActor
private func action(_ label: String, primary: Bool = false, _ body: @escaping () -> Void) -> some View {
    Button(label, action: body).buttonStyle(VaporActionButtonStyle(variant: primary ? .accent : .secondary))
}

/// Pass only the presence of unsaved input to the enclosing window.
public struct VaporMissionHasInput: PreferenceKey {
    public static let defaultValue = false
    public static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() || value }
}
