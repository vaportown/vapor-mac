// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import VaporMacCore

public struct VaporMissionWorkspace: View {
    private let client: VaporClient
    private let hosts: [HostSummary]
    private let projects: [ProjectInfo]
    private let allowFieldReads: Bool
    private let online: Bool
    private let seed: TaskRecord?
    private let prompt: CurrentPromptDraft?
    private let promptReview: Binding<MissionPromptReview?>?
    private let initialMission: String?
    private let answerReview: MissionAnswerReview?
    private let answerAuthorized: (@MainActor () -> Bool)?
    private let changed: @MainActor () -> Void
    private let close: () -> Void
    private let openSession: (TaskRecord) -> Void
    @State private var target: String?
    @State private var interrupted = MissionWorkspaceModel.Interruption()
    private var waitingView: AnyView?
    private var startsBrief = false

    /// A Mac grid already shows the Missions. Its create action goes straight
    /// to an unsent brief after the host checks for a pending command.
    package func startingBrief(_ start: Bool) -> Self {
        var result = self
        result.startsBrief = start && initialMission == nil && seed == nil
        return result
    }

    /// Keep the interrupted editor mounted while its host is being confirmed.
    package func waiting(_ view: AnyView?) -> Self {
        var result = self
        result.waitingView = view
        return result
    }

    public init(client: VaporClient, hosts: [HostSummary], host: String?, projects: [ProjectInfo], online: Bool, allowFieldReads: Bool = true,
                seed: TaskRecord?, prompt: CurrentPromptDraft? = nil, promptReview: Binding<MissionPromptReview?>? = nil, initialMission: String? = nil,
                answerReview: MissionAnswerReview? = nil, answerAuthorized: (@MainActor () -> Bool)? = nil,
                changed: @escaping @MainActor () -> Void = {}, close: @escaping () -> Void, openSession: @escaping (TaskRecord) -> Void) {
        self.client = client
        self.hosts = hosts
        self.projects = projects
        self.allowFieldReads = allowFieldReads
        self.online = online
        self.seed = seed
        self.prompt = prompt
        self.promptReview = promptReview
        self.initialMission = answerReview?.mission ?? initialMission
        self.answerReview = answerReview
        self.answerAuthorized = answerAuthorized
        self.changed = changed
        self.close = close
        self.openSession = openSession
        self._target = State(initialValue: answerReview?.host ?? host ?? seed?.hostId ?? (hosts.count == 1 ? hosts[0].hostId : nil))
    }

    public var body: some View {
        let matching = hosts.filter { SessionIdentity.same($0.hostId, target) }
        let selected = matching.count == 1 ? matching.first : nil
        let offline = !online || selected?.online == false || (client.mode.isCloudRelay && target != nil && selected == nil)
            || (answerReview != nil && answerAuthorized?() != true)
        Group {
            if offline || (client.mode.isCloudRelay && target == nil) {
                VStack(alignment: .leading, spacing: 0) {
                    #if !os(iOS)
                    HStack(spacing: 8) {
                        VaporRecordNavigation(host: selected?.name, backTitle: exitTitle, back: close).controls
                    }.vaporPageMargin().padding(.vertical, 4)
                    #endif
                    VaporSmoothScrollView(wheelTargetsViewport: true) {
                        VStack(alignment: .leading, spacing: 12) {
                            if let waitingView {
                                waitingView
                            } else if offline {
                                Text("Reconnect to this host to see its Missions and make changes.").font(VaporFont.reading(13))
                            } else {
                                Text("Choose the host that owns these Missions.").font(VaporFont.bold(15))
                                ForEach(hosts, id: \.identityKey) { host in
                                    Button(host.name) { target = host.hostId }
                                        .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                                        .disabled(!host.online)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                            .vaporPageMargin().padding(.vertical, 12)
                    }
                }.preference(key: VaporMissionHasInput.self, value: interrupted.protectsInput)
            } else {
                MissionPageView(client: client, host: target, projects: projects.filter {
                    SessionIdentity.same($0.hostId, target) || (!client.mode.isCloudRelay && $0.hostId == nil)
                }, allowFieldReads: allowFieldReads, seed: seed, prompt: prompt, promptReview: promptReview, initialMission: initialMission, startsBrief: startsBrief,
                   answerReview: answerReview, answerAuthorized: answerAuthorized, changed: changed, openSession: openSession, hostName: selected?.name, close: close, interrupted: interrupted)
                .id(ForumConnection(mode: client.mode, hostId: target))
            }
        }
        .foregroundStyle(VaporTheme.ink).background(VaporTheme.panelBg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // A sleeping Mac can confirm the draft when it returns. Losing the
        // Mac or the pairing ends the visit even if the editor is offline.
        .onChange(of: ForumConnection(mode: client.mode, hostId: selected?.hostId)) { previous, current in
            if previous.mode != current.mode || previous.hostId != nil {
                interrupted = MissionWorkspaceModel.Interruption()
            }
        }
    }

    private var exitTitle: String {
        if answerReview != nil { return "Back" }
        return initialMission == nil && !startsBrief ? "Back to sessions" : "Close"
    }
}

// spec[impl mission.reader.composer]
/// Observe the draft here so typing in the chat footer doesn't rebuild the
/// scroll document. Navigation still receives each change to the unsent flag.
private struct MissionInputPreference: ViewModifier {
    let model: MissionWorkspaceModel
    let interrupted: MissionWorkspaceModel.Interruption

    func body(content: Content) -> some View {
        content.preference(key: VaporMissionHasInput.self, value: model.hasUnsentInput || interrupted.hasInput)
    }
}

struct MissionPageView: View {
    @State var model: MissionWorkspaceModel
    @State private var scroll = VaporScrollController()
    private let interrupted: MissionWorkspaceModel.Interruption
    let projects: [ProjectInfo]
    let seed: TaskRecord?
    var prompt: CurrentPromptDraft?
    var promptReview: Binding<MissionPromptReview?>?
    var initialMission: String?
    var startsBrief = false
    var answerAuthorized: (@MainActor () -> Bool)?
    @FocusState private var focusedField: String?
    @State private var requestedAnswerFocus = false
    let openSession: (TaskRecord) -> Void
    var fieldClient: VaporClient?
    var localSeed = false
    var frozen = false
    var hostName: String?
    var close: (() -> Void)?
    @State private var menus = VaporOverlayCoordinator()
    @State private var departure: MissionWorkspaceModel.Departure?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.phoneMissionAccess) private var phoneAccess
    @Environment(\.vaporReadingStyle) private var reading
    #if os(macOS)
    @Environment(\.vaporQuoteRecovery) private var quoteRecovery
    @Environment(\.missionConversation) private var conversation
    #endif

    init(client: VaporClient, host: String?, projects: [ProjectInfo], allowFieldReads: Bool = true, seed: TaskRecord?, prompt: CurrentPromptDraft? = nil, promptReview: Binding<MissionPromptReview?>? = nil, initialMission: String? = nil, startsBrief: Bool = false,
                answerReview: MissionAnswerReview? = nil, answerAuthorized: (@MainActor () -> Bool)? = nil,
                changed: @escaping @MainActor () -> Void = {}, openSession: @escaping (TaskRecord) -> Void,
         hostName: String? = nil, close: (() -> Void)? = nil, interrupted: MissionWorkspaceModel.Interruption = .init()) {
        self.interrupted = interrupted
        self.hostName = hostName
        self.close = close
        self.fieldClient = allowFieldReads ? client : nil
        self.localSeed = !client.mode.isCloudRelay
        self.answerAuthorized = answerAuthorized
        self._model = State(initialValue: MissionWorkspaceModel(client: client, host: host, answerReview: answerReview, changed: changed))
        self.projects = projects
        self.seed = seed
        self.prompt = prompt
        self.promptReview = promptReview
        self.initialMission = initialMission
        self.startsBrief = startsBrief
        self.openSession = openSession
    }

    #if DEBUG
    init(journey model: MissionWorkspaceModel, fromGrid: Bool = false, projects: [ProjectInfo] = [], fieldClient: VaporClient? = nil) {
        self.interrupted = .init()
        self._model = State(initialValue: model)
        self.projects = projects
        self.fieldClient = fieldClient
        self.seed = nil
        self.openSession = { _ in }
        self.frozen = true
        self.hostName = "Mac Studio"
        if fromGrid {
            self.initialMission = model.current?.id
            self.close = {}
        }
    }
    #endif

    var body: some View {
        let subject = model.screen == .detail && model.answerReview == nil ? model.current.map(FieldSubject.init) : nil
        VaporFieldDetail(subject: subject, client: fieldClient, projects: projects) {
            VStack(spacing: 0) {
                workspace
                #if os(iOS)
                if focusedField != nil { VaporFormKeyboard { focusedField = nil } }
                #endif
                if focusedField == nil, let phoneAccess, subject != nil, let current = model.current,
                   phoneAccess.check(current.host) {
                    PhoneMissionQuestion(mission: current, model: model, access: phoneAccess, open: openSession)
                        .id(Data(current.id.utf8))
                }
                #if os(macOS)
                if !frozen, subject != nil, let current = model.current, let conversation,
                   fieldClient?.mode == .local(.defaultLocal), SessionIdentity.same(current.host, conversation.host) {
                    MissionChatFooter(mission: current, source: conversation, model: model)
                        .id(Data(current.id.utf8))
                }
                #endif
            }
        }
            .recordNavigation(navigation)
            #if os(macOS)
            .reviewingMission(model)
            .environment(\.vaporFieldRecord, subject == nil ? nil : model.current.map { .mission($0.revision) })
            #endif
            .modifier(MissionInputPreference(model: model, interrupted: interrupted))
            .onPreferenceChange(VaporFieldDrafts.self) {
                if model.fieldDrafts != $0 { departure = nil; model.fieldDrafts = $0 }
            }
            .alert(departure?.answerOnly == true ? "Discard your answer draft?" : "Discard unsaved edits?", isPresented: Binding(
                get: { departure != nil }, set: { if !$0 { departure = nil } }
            ), presenting: departure) { request in
                Button(request.answerOnly ? "Keep draft" : "Keep editing", role: .cancel) {}
                Button(request.answerOnly ? "Discard draft" : "Discard edits", role: .destructive) { model.discardAndLeave(request) }
            }
            .onAppear {
                guard !frozen else { return }
                if interrupted.attach(model) { recover(); return }
                guard model.needsInitialLoad else { return }
                model.work {
                    if let initialMission {
                        try await model.openFromGrid(initialMission)
                        return
                    }
                    if startsBrief {
                        try await model.startBrief(prompt: prompt, projects: projects)
                        return
                    }
                    try await model.list()
                    if model.pending == nil, let seed {
                        if SessionIdentity.same(seed.hostId, model.host) || (localSeed && seed.hostId == nil) {
                            model.edit(nil, seed: seed, project: projects.first)
                        } else { model.alert = "Choose the host of this session before using it as a Mission brief." }
                    }
                }
            }
            .onChange(of: model.loaded && !model.busy) { _, ready in
                guard ready, let prompt, let review = promptReview?.wrappedValue else { return }
                // Wait for the host and pending command read. Later refreshes cannot reopen the brief.
                promptReview?.wrappedValue = nil
                model.beginBrief(review, prompt: prompt, projects: projects)
            }
            .onDisappear { departure = nil; menus.dismiss(); interrupted.detach(model) }
    }

    private func recover() {
        model.work {
            await interrupted.recover(model, seed: seed)
            #if os(macOS)
            if !Task.isCancelled, !interrupted.hasInput, model.screen != .detail { quoteRecovery?.discard() }
            #endif
        }
    }

    private var navigation: VaporRecordNavigation? {
        var bar = VaporRecordNavigation()
        #if !os(iOS)
        // The iPhone owns its back button and host label outside the workspace.
        bar.host = hostName
        bar.backTitle = initialMission == nil && !startsBrief ? "Back to sessions" : "Close"
        bar.back = close
        if model.answerReview != nil {
            bar.backTitle = "Back"
            return bar
        }
        #else
        if model.answerReview != nil { return nil }
        #endif
        if model.screen == .detail && initialMission == nil && !startsBrief {
            bar.backTitle = "All Missions"
            bar.back = { departure = model.requestDeparture(.list) }
            bar.backDisabled = model.busy
        }
        if model.screen == .list && model.loaded {
            bar.refresh = { model.work { try await model.list() } }
            bar.refreshDisabled = !model.canRefresh
        }
        return bar.back == nil && bar.host == nil && bar.refresh == nil ? nil : bar
    }

    private var workspace: some View {
        let revision = model.navigationRevision
        return VaporSmoothScrollView(scrollToTopTrigger: revision, controller: scroll, wheelTargetsViewport: true) {
            VStack(alignment: .leading, spacing: 12) {
                if let alert = model.alert {
                    Text(verbatim: alert).font(VaporFont.reading(13)).foregroundStyle(VaporTheme.warn).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.screen == .detail, model.canRefresh, let current = model.current {
                        action("Retry") { model.work { try await model.openFromGrid(current.id) } }
                    }
                }
                if let pending = model.pending, !model.busy, model.answerReview != nil {
                    Text(verbatim: "Open Mission " + pending.missionId + " to retry its pending change before answering.").font(VaporFont.reading(13))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } else if let pending = model.pending, !model.busy {
                    let visible = initialMission ?? model.current?.id
                    let same = visible == nil || visible?.utf8.elementsEqual(pending.missionId.utf8) == true
                    if !same || model.alert == nil {
                        let instruction = same ? "The host has not confirmed this change." :
                            "Open Mission " + pending.missionId + " to retry its change before editing this one."
                        Text(verbatim: instruction).font(VaporFont.reading(13)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    if same {
                        action(pending.retryTitle) { model.retry() }
                        if visible == nil {
                            Text(verbatim: "Mission " + pending.missionId).foregroundStyle(VaporTheme.secondaryInk)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                Group {
                    if interrupted.hasInput {
                        if interrupted.waiting {
                            Text("Reconnect to the host to resume your edits.").font(VaporFont.reading(13))
                            action("Check connection") { recover() }
                        }
                    } else {
                        switch model.screen {
                        case .list:
                            if let initialMission {
                                if !model.busy {
                                    action("Reload Mission") { model.work { try await model.openFromGrid(initialMission) } }
                                }
                            } else if startsBrief {
                                if !model.busy && model.pending == nil {
                                    action("Retry") { model.work { try await model.startBrief(prompt: prompt, projects: projects) } }
                                }
                            } else { list }
                        case .detail: if let m = model.current { detail(m) }
                        case .editor: editor
                        }
                    }
                }.disabled(model.pending != nil)
                if model.busy { Text("Contacting host…").foregroundStyle(VaporTheme.inkMuted) }
            }
            .font(VaporFont.regular(13))
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .vaporPageMargin().padding(.vertical, 12)
            .coordinateSpace(name: "missionWorkspace")
            .onPreferenceChange(SelectedSessionFrameKey.self) { frame in
                guard !frame.isEmpty else { return }
                Task { @MainActor in
                    guard model.screen == .list, model.navigationRevision == revision,
                          model.returningMissionID != nil else { return }
                    model.returningMissionID = nil
                    scroll.reveal(top: frame.minY, bottom: frame.maxY)
                }
            }
        }
        .disabled(model.busy)
        .environment(menus)
        .overlay { VaporMenuOverlayHost(coordinator: menus) }
        .coordinateSpace(name: "vaporPanel")
        .onKeyPress { key in menus.handleHardwareKey(key.key, modifiers: key.modifiers) ? .handled : .ignored }
        .onChange(of: model.navigationRevision) { _, _ in focusedField = nil; menus.dismiss() }
        .onChange(of: model.current?.revision) { _, _ in menus.dismiss() }
        .task(id: scenePhase) {
            guard !frozen, scenePhase == .active else { return }
            while !Task.isCancelled {
                if !menus.isMenuOpen { await model.refreshWhileReading() }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
    }

    @ViewBuilder private var list: some View {
        #if !os(iOS)
        Text("Missions").font(VaporFont.bold(22))
        #endif
        if model.loaded {
            if model.rows.isEmpty {
                Text("A Mission gives one or more sessions a goal. Start with a prompt, then set a trigger if you want the work to continue.")
                    .font(VaporFont.reading(14)).foregroundStyle(VaporTheme.secondaryInk)
            }
            if let prompt, let brief = model.briefFromPrompt(prompt, projects: projects) {
                let revision = prompt.revision
                VaporActionRow {
                    action("New Mission from prompt", primary: true) {
                        guard prompt.revision == revision, model.briefFromPrompt(prompt, projects: projects) == brief else { return }
                        model.beginBrief(brief)
                    }
                    .accessibilityHint("Copy your current prompt into a brief to review before saving.")
                    action("Start blank") { model.beginBrief(MissionDraft(project: projects.first)) }
                }
            } else {
                action("New Mission", primary: true) { model.beginBrief(MissionDraft(project: projects.first)) }
            }
            ForEach(model.rows) { mission in
                Button {
                    model.work { try await model.open(mission.id) }
                } label: {
                    HStack(spacing: 8) {
                        VaporEntityAvatar(.mission, id: mission.id, size: 18)
                        VStack(alignment: .leading, spacing: 4) {
                            if let reading {
                                reading.heading(mission.brief.title)
                            } else {
                                VaporMarkdownPreview(mission.brief.title, size: 15, role: .heading)
                            }
                            Text(mission.brief.project + " · " + MissionWorkspaceModel.state(mission)).foregroundStyle(VaporTheme.inkMuted)
                        }
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain).markdownRowActions().accessibilityIdentifier("mission.row." + mission.id)
                .background {
                    if model.returningMissionID == mission.id {
                        GeometryReader { proxy in
                            Color.clear.preference(key: SelectedSessionFrameKey.self,
                                                   value: proxy.frame(in: .named("missionWorkspace")))
                        }
                    }
                }
            }
            if let next = model.nextList {
                VaporNextPage("More Missions", id: next, failure: "Couldn’t read more Missions.") {
                    try await model.moreMissions(after: next)
                }
            }
        } else if !model.busy {
            action("Reconnect") { model.work { try await model.list() } }
        }
    }

    // spec[impl mission.reader.latest]
    @ViewBuilder private func detail(_ m: VaporMission) -> some View {
        let overview = MissionOverview(m, question: model.linkedQuestion)
        HStack(alignment: .top, spacing: 9) {
            VaporEntityAvatar(.mission, id: m.id, size: 20).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                VaporMarkdown(m.brief.title, size: reading?.headingSize ?? 18, isTitle: reading == nil)
                    .fontWeight(reading == nil ? nil : .semibold)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .textSelection(.enabled)
                Text(verbatim: m.brief.project + " · " + overview.state)
                    .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.secondaryInk)
                if model.answerReview == nil {
                    HStack(spacing: 6) {
                        MissionFuelMeter(mission: m)
                        Text(verbatim: MissionWorkspaceModel.fuelBalance(m.balanceMicrofuel))
                            .foregroundStyle(m.balanceMicrofuel < 0 ? VaporTheme.warn : VaporTheme.secondaryInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(VaporFont.regular(12))
                    if let schedule = overview.schedule {
                        Text(verbatim: schedule).font(VaporFont.regular(12))
                            .foregroundStyle(VaporTheme.secondaryInk).textSelection(.enabled)
                    }
                }
            }
        }
        if model.answerReview == nil, let last = m.lastResult, !last.isEmpty {
            MissionResult(title: "Last result", text: last, summary: m.lastSummary).id(last)
        }
        if let question = model.linkedQuestion {
            reply(to: question)
        } else if model.answerReview != nil && !model.busy && model.alert == nil {
            Text("This question has changed. Reopen the Mission to review it.").font(VaporFont.reading(13)).foregroundStyle(VaporTheme.warn)
        }
        if model.answerReview == nil { management(m) }
    }

    @ViewBuilder private func management(_ m: VaporMission) -> some View {
        if m.status != .ended { controls(m) }
        VStack(alignment: .leading, spacing: 5) {
            if let event = m.pendingEvent {
                Text(verbatim: "Pending event  " + event.key + " · " + event.eventId).textSelection(.enabled)
            }
            VaporDisclosure("Budget", expanded: $model.showingBudget) {
                budget(m)
            }
        }
        if !m.goals.isEmpty {
            sectionTitle("Goals")
            ForEach(Array(m.goals.enumerated()), id: \.offset) { _, goal in
                VaporMarkdownPreview(goal.title, size: 13, prefix: goal.done ? "Complete · " : "Open · ",
                                     suffix: goal.workClass.map { " · " + $0.rawValue } ?? "")
            }
        }
        VaporHairline()
        sectionTitle("Brief")
        VaporMarkdown(m.brief.instructions)
        PublicWorkflowLinks(text: m.brief.instructions)
        Text(verbatim: m.brief.cwd).font(VaporFont.code(13)).foregroundStyle(VaporTheme.inkMuted).textSelection(.enabled)
        if let seed = m.brief.sourceTaskId {
            Text(verbatim: "Source session  " + seed).textSelection(.enabled)
        }
        VaporHairline()
        VaporDisclosure("Routing and setup", expanded: $model.showingRouting) {
            if let id = m.activeRunId { Text(verbatim: "Current pass  " + id).textSelection(.enabled) }
            routes(project: m.brief.project, cwd: m.brief.cwd, work: m.nextWorkClass ?? m.brief.workClass)
        }
        VaporHairline()
        MissionPassHistory(model: model, mission: m)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(verbatim: text).font(VaporFont.bold(15)).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func reply(to question: ForumQuestion) -> some View {
        VaporHairline()
        sectionTitle("Forum question")
        VaporMarkdown(question.question)
        if let answer = question.answer {
            sectionTitle("Answer")
            VaporMarkdown(answer)
            if !model.answer.isEmpty || model.keep {
                if model.draftMatchesAnswer {
                    Text("Your draft matches this answer.").font(VaporFont.reading(13)).foregroundStyle(VaporTheme.secondaryInk)
                } else if !model.answer.isEmpty {
                    sectionTitle("Your draft")
                    VaporMarkdown(model.answer, size: 13)
                }
                if model.keep, question.keptDecisionId?.isEmpty != false {
                    Text("The host didn’t confirm a project decision.").font(VaporFont.reading(13)).foregroundStyle(VaporTheme.warn)
                }
                action("Discard draft…") { departure = model.requestDeparture(.discardAnswer) }
            }
        } else if question.isUnansweredOwnerQuestion {
            field("Answer", $model.answer, multiline: true, role: .code)
                .onChange(of: !model.busy, initial: true) { _, ready in
                    guard ready, !requestedAnswerFocus, model.answerReview != nil,
                          model.pending == nil, answerAuthorized?() == true else { return }
                    requestedAnswerFocus = true
                    focusedField = "Answer"
                }
            VaporActionRow {
                Toggle("Keep as project decision", isOn: $model.keep)
                    .toggleStyle(VaporToggleStyle())
                    .font(VaporFont.regular(12))
                let check = model.needsAnswerCheck
                action(check ? "Check answer" : "Send answer", primary: true) {
                    model.submitAnswer(checkOnly: check, authorized: answerAuthorized)
                }
                .disabled((!check && model.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                          || (model.answerReview != nil && answerAuthorized?() != true))
            }
        }
        VaporHairline()
    }

    @ViewBuilder private func controls(_ m: VaporMission) -> some View {
        if model.confirmingEnd {
            Text("End this Mission permanently? Its brief and past passes will stay in history.").font(VaporFont.reading(13))
            VaporActionRow {
                Button("End Mission") { model.issue(.init(.end)) }
                    .buttonStyle(VaporActionButtonStyle(variant: .destructive))
                action("Keep Mission") { model.confirmingEnd = false }
            }
        } else {
            VaporActionRow {
                if m.status == .active {
                    if !m.pendingWake && !m.brief.wake.waitsForReply && model.linkedQuestion?.isUnansweredOwnerQuestion != true {
                        action("Wake", primary: m.brief.wake.kind == .manual) { model.issue(.init(.wake)) }
                    }
                    action("Pause") { model.issue(.init(.pause)) }
                } else {
                    action("Resume", primary: true) { model.issue(.init(.resume)) }
                }
                action("Edit brief") { departure = model.requestDeparture(.edit) }
                moreActions(m)
            }
            if let key = m.brief.wake.signalKey, model.showingSignal {
                field("Occurrence ID for " + key, $model.eventId, role: .code)
                if !model.eventId.isEmpty && !MissionWake.validEventPart(model.eventId) {
                    Text(MissionWake.eventGuidance).font(VaporFont.reading(13)).foregroundStyle(VaporTheme.warn)
                }
                VaporActionRow {
                    action("Signal event", primary: true) {
                        model.issue(.init(.signal, key: key, eventId: model.eventId))
                    }.disabled(!MissionWake.validEventPart(model.eventId))
                    action("Cancel") { model.showingSignal = false; model.eventId = "" }
                }
            }
        }
    }

    private func moreActions(_ m: VaporMission) -> some View {
        let more = VaporActionLabel(.more, at: .compactToolbar, hint: "Show other Mission actions.")
        return VaporMenuTrigger(id: "mission-actions", coordinator: menus,
                                accessibilityId: "vapor.mission.more", items: {
            var items: [VaporMenuItem] = []
            if m.status == .active && !m.pendingWake && model.linkedQuestion?.isUnansweredOwnerQuestion == true {
                items.append(VaporMenuItem(id: "wake", title: "Wake") {
                    guard model.current == m else { return }
                    model.issue(.init(.wake))
                })
            }
            if m.brief.wake.signalKey != nil && !model.showingSignal {
                items.append(VaporMenuItem(id: "signal", title: "Signal event…") {
                    guard model.current == m else { return }
                    model.showingSignal = true
                })
            }
            items.append(VaporMenuItem(id: "end", title: "End Mission…", isDestructive: true, isDividerBefore: !items.isEmpty) {
                guard model.current == m, !model.busy, model.pending == nil else { return }
                model.confirmingEnd = true
            })
            return items
        }) { open, hovered in
            more.content(iconSize: 18)
                .foregroundStyle(VaporTheme.ink)
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                #else
                .frame(minWidth: 28, minHeight: 28)
                #endif
                .background(open || hovered ? VaporTheme.rowHover : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .accessibilityLabel(more.name)
        .accessibilityHint(more.hint)
        .help(more.tooltip)
    }

    @ViewBuilder private func budget(_ m: VaporMission) -> some View {
        Text("Daily " + MissionFuel.format(m.brief.dailyMicrofuel) + "  ·  Cap " + MissionFuel.format(m.brief.capacityMicrofuel)
             + "  ·  Per pass " + MissionFuel.format(m.brief.estimateMicrofuel))
        if let spare = m.brief.spareCapacity {
            Text("Spare capacity only · protect " + MissionFuel.format(spare.interactiveReserveMicrofuel)
                 + " fuel · reset within " + String(spare.withinSecs) + "s")
            if m.status != .ended {
                action("Remove spare-capacity condition") { model.issue(.init(.disableSpareCapacity)) }
            }
        }
        if let pool = m.fundingPool {
            VaporActionRow {
                Text(verbatim: "Shared budget  " + pool)
                if model.fuelPool == nil {
                    action("View shares") { model.work { try await model.readFuelShares() } }
                } else {
                    action("Hide shares") { model.fuelPool = nil }
                }
            }
            if let ledger = model.fuelPool {
                Text(MissionFuel.format(ledger.dailyMicrofuel) + " fuel per day across " + String(ledger.weights.count) + " Missions")
                ForEach(ledger.weights.keys.sorted(), id: \.self) { id in
                    if let weight = ledger.weights[id] {
                        Text(verbatim: id + "  ·  " + String(weight) + (weight == 1 ? " share" : " shares")).textSelection(.enabled)
                    }
                }
            }
        }
        if m.status != .ended {
            if model.showingGrant {
                field("Grant fuel", $model.grant)
                VaporActionRow {
                    action("Add fuel") {
                        guard let n = MissionFuel.parse(model.grant), n > 0 else { model.alert = "Enter a positive fuel amount."; return }
                        model.issue(.init(.grant, microfuel: n))
                    }
                    action("Cancel grant") { model.showingGrant = false; model.grant = "" }
                }
            } else { action("Grant fuel…") { model.showingGrant = true } }
        }
    }

    @ViewBuilder private var editor: some View {
        Text(model.current == nil ? "New Mission" : "Edit Mission").font(VaporFont.bold(18))
        if startsBrief, model.current == nil {
            Text("A Mission keeps a goal across sessions. Choose when to run it and how much fuel it can use.")
                .font(VaporFont.reading(13)).foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        if model.current?.brief.wake.waitsForReply == true {
            Text("Saving this brief withdraws the pending request. Choose a new trigger before you save.").font(VaporFont.reading(13))
                .foregroundStyle(VaporTheme.warn)
        }
        field("Title", $model.draft.title, role: .code)
        field("Brief", $model.draft.instructions, multiline: true, role: .code)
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
        if model.draft.sourceTaskId != nil { Text(model.draft.cwd).font(VaporFont.code(13)).textSelection(.enabled) }
        else { field("Directory on host", $model.draft.cwd, role: .code) }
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
        choose("Trigger", value: model.draft.wake.rawValue, items: MissionWakeKind.allCases.map { item in
            VaporMenuItem(id: item.rawValue, title: item.rawValue.capitalized, isSelected: model.draft.wake == item) { model.draft.wake = item }
        })
        if startsBrief, model.current == nil, model.draft.wake == .manual {
            Text("Manual saves the brief. Choose Wake on the Mission to start a pass.")
                .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        if model.draft.wake == .at || model.draft.wake == .interval {
            field("Next time (ISO 8601)", $model.draft.date)
            action("Use current time") { model.draft.date = Date().ISO8601Format() }
        }
        if model.draft.wake == .interval { field("Interval in seconds", $model.draft.interval) }
        if model.draft.wake == .event { field("Event name", $model.draft.event) }
        if model.draft.wake == .question { field("Forum question ID", $model.draft.question, role: .code) }
        VaporActionRow {
            action(model.current == nil ? "Create Mission" : "Save changes", primary: true) {
                do { model.issue(.init(model.current == nil ? .create : .edit, brief: try model.draft.brief())) }
                catch { model.alert = error.localizedDescription }
            }
            action("Cancel") {
                if startsBrief, model.current == nil, let close { close() }
                else { departure = model.requestDeparture(.cancel) }
            }
        }.disabled(model.pending != nil)
        VaporHairline()
        routes(project: model.draft.project, cwd: model.draft.cwd, work: model.draft.workClass)
    }

    @ViewBuilder private func routes(project: String, cwd: String, work: MissionWork) -> some View {
        if model.screen == .editor { sectionTitle("Routing") }
        action("Preview \(work.rawValue) routing") { model.quote(project: project, cwd: cwd, workClass: work) }
            .disabled(project.isEmpty || cwd.isEmpty)
        if let prefs = model.routing {
            Text("Taste  " + prefs.taste.joined(separator: " → "))
            Text("Complex  " + prefs.complex.joined(separator: " → "))
            Text("Routine  " + prefs.routine.joined(separator: " → "))
        }
        if let preview = model.preview {
            if preview.routes.isEmpty { Text(preview.reason ?? "Waiting for a supported model and harness.").font(VaporFont.reading(13)).foregroundStyle(VaporTheme.warn) }
            ForEach(Array(preview.routes.enumerated()), id: \.offset) { _, r in
                Text(r.model + " · " + r.effort + " · " + r.accountId).textSelection(.enabled)
            }
        }
        field("What would you like to work out?", $model.notes, multiline: true, role: .code)
        VaporActionRow { setupActions(project: project, cwd: cwd) }
            .disabled(project.isEmpty || cwd.isEmpty)
        if let task = model.interview {
            VaporMarkdownPreview(task.title, size: 13, role: .title, prefix: "Interview ready · ")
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

    private func field(_ title: String, _ value: Binding<String>, multiline: Bool = false,
                       role: VaporTextRole = .ui) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
            TextField("", text: value, axis: multiline ? .vertical : .horizontal)
                .preference(key: VaporNestedScrollKey.self, value: multiline)
                #if os(iOS)
                .font(role.font(16))
                #else
                .font(role.font(13))
                #endif
                .accessibilityLabel(title).lineLimit(multiline ? 2...6 : 1...1)
                .vaporFormField(title, focus: $focusedField, inset: 7, radius: 5)
        }
    }

    private func choose(_ label: String, value: String, items: [VaporMenuItem]) -> some View {
        VaporMenuTrigger(id: "mission-" + label, coordinator: menus, accessibilityId: "vapor.mission.choice." + label,
                         items: { items }) { _, _ in
            HStack { Text(label); Text(value.capitalized).foregroundStyle(VaporTheme.accent); VaporGlyphIcon(glyph: .chevronDown, size: 12) }
                .padding(8).frame(minHeight: PanelChoice.rowHeight(0))
                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
    }
}

// Canonically equivalent project names can refer to different host records.
private struct MissionHistoryProject: Equatable {
    let name: String
    static func == (lhs: Self, rhs: Self) -> Bool { SessionIdentity.same(lhs.name, rhs.name) }
}

struct MissionPassHistory: View {
    let model: MissionWorkspaceModel
    private let project: MissionHistoryProject

    init(model: MissionWorkspaceModel, mission: VaporMission) {
        self.model = model
        self.project = MissionHistoryProject(name: mission.brief.project)
    }

    var body: some View {
        Text("Pass history").font(VaporFont.bold(15))
        if model.passes.isEmpty { Text("No recorded passes.").font(VaporFont.reading(13)).foregroundStyle(VaporTheme.inkMuted) }
        ForEach(model.passes) { pass in
            MissionPassRow(pass: pass, project: pass.project.map(MissionHistoryProject.init) ?? project, model: model,
                           comparison: model.recentPassFuel.comparison(for: pass))
        }
        if let next = model.nextPass {
            VaporNextPage("Older passes", id: next, failure: "Couldn’t read older passes.") {
                try await model.history(after: next)
            }
        }
        if model.passCursor != nil { action("Latest passes") { model.work { try await model.history(after: nil) } } }
    }
}

// A stop request is separate from a confirmed exit. A checkpoint can
// contain either the session's result or the host's recovery instructions.
extension MissionPass {
    var historyStatus: String {
        let status = state?.replacingOccurrences(of: "_", with: " ").capitalized
            ?? (launchClaimed ? "Launch claimed" : "Reserved for launch")
        return fuelStopRequested == true ? status + " · Fuel stop requested" : status
    }

    // A stop request can leave a hold above the original reservation.
    // The host does not send its size. Never present the reserve as that hold.
    var historyFuel: String {
        if let actual = measuredMicrofuel { return "Measured fuel  " + MissionFuel.format(actual) }
        let amount = MissionFuel.format(reservedMicrofuel)
        if fuelStopRequested == true { return "Initially reserved  " + amount + " Fuel" }
        return (estimatedSettlement ? "Estimated fuel  " : "Reserved fuel  ") + amount
    }

    var fuelStopReview: String? {
        guard fuelStopRequested == true else { return nil }
        if let checkpoint, checkpoint.result.contains(where: { !$0.isWhitespace }) { return nil }
        let missing = checkpoint == nil ? "No checkpoint yet." : "The checkpoint has no result."
        return missing + " Check the session and fuel balance before waking this Mission."
    }
}

// spec[impl mission.reader.latest]
// A correction can change this pass and the fuel ranking of its peers.
// Pass the current comparison into each row, and keep question reads local.
private struct MissionPassRow: View {
    let pass: MissionPass
    let project: MissionHistoryProject
    let model: MissionWorkspaceModel
    let comparison: (percentile: Double?, count: Int)

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VaporFuelGauge(percentile: comparison.percentile, description: fuelDescription(pass, comparison))
                .accessibilityIdentifier("vapor.mission.pass-fuel." + pass.id)
            VStack(alignment: .leading, spacing: 4) {
                Text(Date(timeIntervalSince1970: TimeInterval(pass.startedAtSecs)).formatted()).font(VaporFont.bold(13))
                Text(verbatim: pass.historyStatus)
                    .accessibilityIdentifier("vapor.mission.pass-state." + pass.id)
                if let time = pass.retryAtSecs, time > 0, pass.actualMicrofuel == nil {
                    Text("Next check  " + Date(timeIntervalSince1970: TimeInterval(time)).formatted())
                }
                if let review = pass.fuelStopReview {
                    Text(verbatim: review).fixedSize(horizontal: false, vertical: true)
                } else if let result = pass.checkpoint?.result, !result.isEmpty {
                    MissionResult(title: pass.fuelStopRequested == true ? "Checkpoint report" : "Pass result", text: result)
                        .id(Data(result.utf8))
                }
                if let eligible = pass.workClass { Text("Work class  " + eligible.rawValue) }
                if let checkpoint = pass.checkpoint {
                    Text("Next return  " + missionWakeLabel(checkpoint.nextWake))
                    if let id = checkpoint.nextWake.questionId, checkpoint.nextWake.kind == .question {
                        action("Read Forum question") { model.openPastQuestion(id, project: project.name) }
                        if let q = model.pastQuestion(id, project: project.name) {
                            VaporMarkdown(q.question)
                            if let answer = q.answer { VaporMarkdown(answer) }
                            else { Text("Waiting for an answer").foregroundStyle(VaporTheme.inkMuted) }
                        }
                    }
                }
                Text(verbatim: pass.historyFuel)
                    .accessibilityIdentifier("vapor.mission.pass-amount." + pass.id)
                if pass.fuelStopRequested == true, pass.estimatedSettlement, pass.actualMicrofuel == nil {
                    Text("The host may hold more until the price is final.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(pass.routes.enumerated()), id: \.offset) { _, route in
                    Text("Requested " + route.requestedModel + " · " + route.requestedEffort)
                    Text(route.observedModel.map { "Observed " + $0 } ?? "Model observation pending").foregroundStyle(VaporTheme.inkMuted)
                }
            }
        }.padding(.vertical, 4)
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

/// Only the original supplies links and attachments. A summary can disappear
/// during a refresh without closing the original someone is reading.
// spec[impl markdown.rich.shared] spec[impl markdown.link.target-shown]
// spec[impl summary.mission.replies]
package struct MissionResult: View {
    let title: String
    let text: String
    let summary: String?
    @State private var expanded = false

    package init(title: String, text: String, summary: String? = nil) {
        self.title = title
        self.text = text
        self.summary = summary
    }

    static func folds(_ text: String) -> Bool {
        if text.utf8.count > 1_024 { return true }
        return text.contains(where: \.isNewline) || text.prefix(180).endIndex < text.endIndex
    }

    package var body: some View {
        if summary != nil || Self.folds(text) {
            VaporDisclosure(title, detail: expanded ? nil : (summary ?? text),
                            role: summary == nil ? .excerpt : .summary, expanded: $expanded,
                            stacked: true, identifier: "vapor.mission.result") {
                VaporMarkdown(text)
                Button("Collapse result") { expanded = false }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            }
            .lineLimit(expanded ? nil : 3)
            .privacySensitive()
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).font(VaporFont.bold(13))
                VaporMarkdown(text)
            }
            .privacySensitive()
        }
        #if os(macOS)
        PanelFileChips(text)
        #endif
    }
}

// spec[impl mission.reader.latest]
@MainActor
struct MissionOverview {
    let state: String
    let schedule: String?

    init(_ mission: VaporMission, question: ForumQuestion? = nil) {
        let wake = mission.brief.wake
        let waiting = mission.status == .active && mission.activeRunId == nil && !mission.pendingWake
        let status = MissionWorkspaceModel.state(mission, question: question)
        guard mission.status != .ended else {
            state = status
            schedule = nil
            return
        }
        if waiting, let key = wake.signalKey {
            state = "Waiting for event " + key
            schedule = nil
            return
        }
        if waiting && (wake.kind == .at || wake.kind == .interval) {
            state = (wake.kind == .at ? "Scheduled for " : "") + missionWakeLabel(wake)
            schedule = nil
            return
        }
        state = status
        switch wake.kind {
        case .manual:
            schedule = waiting ? nil : "Manual"
        case .interval:
            // An old next-at value is not a promised run while paused, pending or busy.
            schedule = missionWakeLabel(MissionWake(.interval, everySecs: wake.everySecs))
        case .at:
            schedule = "Scheduled time  " + missionWakeLabel(wake)
        case .event:
            schedule = waiting ? nil : wake.signalKey.map { "Event " + $0 } ?? (wake.waitsForReply ? "Reply to a request" : "Event")
        case .question:
            schedule = waiting ? nil : "After a Forum answer"
        }
    }
}

private func missionWakeLabel(_ wake: MissionWake) -> String {
    func time(_ n: UInt64?) -> String {
        guard let n, n <= 253_402_300_799 else { return "Unknown time" }
        return Date(timeIntervalSince1970: TimeInterval(n)).formatted(date: .abbreviated, time: .shortened)
    }
    switch wake.kind {
    case .manual: return "When you wake it"
    case .at: return time(wake.atSecs)
    case .interval:
        guard let seconds = wake.everySecs, seconds > 0 else { return "Interval unavailable" }
        let units: [(UInt64, String)] = [(86400, "day"), (3600, "hour"), (60, "minute"), (1, "second")]
        let (unit, name) = units.first { seconds.isMultiple(of: $0.0) } ?? (1, "second")
        let count = seconds / unit
        let cadence = count == 1 ? "Every " + name : "Every \(count) \(name)s"
        return wake.nextAtSecs == nil ? cadence : cadence + " · next " + time(wake.nextAtSecs)
    case .event: return wake.waitsForReply ? "Reply to a request" : "Event " + (wake.key ?? "")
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
