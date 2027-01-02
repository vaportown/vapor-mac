// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import UIKit
#if DEBUG && targetEnvironment(simulator)
import LinkPresentation
#endif
import AVFoundation
import VaporML
import VaporMacCore
import VaporUI

struct IOSSessionsView: View {
    let store: IOSPoolStore
    @State private var colours: (mode: RelayConnectionMode, slots: [String: Int])?
    private struct ColourScope: Equatable {
        let mode: RelayConnectionMode
        let readable: Bool
        let sightings: [ProjectPalette.Sighting]
    }
    private var colourScope: ColourScope {
        let readable = store.isSignedIn && !store.state.subscriptionRequired
        return .init(mode: store.client.mode, readable: readable,
                     sightings: readable ? ProjectPalette.sightings(store.state.tasks).sorted { $0.project < $1.project } : [])
    }
    private func projectSlot(_ project: String) -> Int? {
        guard store.isSignedIn, !store.state.subscriptionRequired, colours?.mode == store.client.mode else { return nil }
        return colours?.slots[project]
    }

    private typealias SessionTarget = CompanionMissionGrid.SessionTarget
    @State private var rowMenu: SessionTarget?
    @State private var restoreMenu: CompanionArchivedSession?
    @State private var archiveAfterMenu: (TaskRecord, SessionTarget)?
    @State private var archive: CompanionArchiveController
    private var mission: UUID? { store.navigation.mission }
    @State private var gridMission: CompanionMissionGrid.Key?
    @State private var missionSeed: TaskRecord?
    @State private var missionPrompt: MissionPromptReview?
    @State private var missionAnswer: MissionAnswerReview?
    @State private var missionHasInput = false
    @State private var departure: MissionDeparture?
    @State private var openingInterview: UUID?
    @State private var interviewIssue: String?
    private enum ListChoice {
        case mission(CompanionMissionGrid.Key), allMissions, session(TaskRecord, SessionTarget, archive: Bool = false)
        case reader(CompanionSessionSelection.Reader), host(String?), newSession(focus: Bool)
    }
    private enum Destination { case back, open(CompanionNavigation.Destination), interview(TaskRecord, alsoOnMac: Bool), list(ListChoice) }
    private struct MissionDeparture {
        let visit: UUID
        let accountVisit: UUID
        let scope: ForumConnection
        let destination: Destination
    }
    private var missionScope: ForumConnection {
        ForumConnection(mode: store.client.mode, hostId: gridMission?.host ?? store.state.selectedHostId,
                        online: missionsOnline)
    }
    private var missionsOnline: Bool {
        guard let gridMission else { return store.macChoices.permitsMissions }
        return store.hasSessionList && store.isSignedIn && store.macChoices.permitsMissionSession(gridMission.host)
    }
    @State private var showNewTaskSheet = false
    @State private var openedMeeting: (visit: UUID, target: MeetingNote.Opening)?
    @State private var pendingShareScope: String?
    @Environment(\.scenePhase) private var scenePhase
    private var inspectedTask: TaskRecord? {
        guard store.sessionSelection.detail != nil else { return nil }
        return store.sessionSelection.inspected(in: visibleTasks)
    }

    @State private var query = ""
    @State private var status = IOSSessionStatus.all
    @State private var choosingStatus = false
    @State private var visibleSessions = SessionGrid.recentPage
    @State private var visibleArchives = SessionGrid.recentPage
    @State private var listRevision = 0
    @FocusState private var searching: Bool
    private typealias Cursor = CompanionMissionGrid.Cursor
    private struct RowMeasurement: Equatable {
        let frame: CGRect
        let requested: Bool
    }
    @State private var keyboardSelection: Cursor?
    @State private var preferredColumn: Int?
    @State private var requestPromptFocus = false
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.dynamicTypeSize) private var listTypeSize
    @Namespace private var waitingRows
    @State private var sessionListVisit: UUID?

    @State private var scrollController = VaporScrollController()
    @State private var revealKeyboardSelection = false
    @FocusState private var listFocused: Bool
    @FocusState private var detailHeaderFocused: Bool
    @State private var menus = VaporOverlayCoordinator()
    @Environment(\.vaporSessionSlotProjection) private var slots
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// On wide screens the selected tab appears beside the session list.
    let otherPane: (CompanionTab) -> AnyView

    init(store: IOSPoolStore, otherPane: @escaping (CompanionTab) -> AnyView = { _ in AnyView(EmptyView()) }) {
        self.store = store
        #if DEBUG && targetEnvironment(simulator)
        if store.isPreview {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("archive-journey", isDirectory: true)
            _archive = State(initialValue: CompanionArchiveController(storage: CompanionSessionArchive(directory: directory)))
        } else { _archive = State(initialValue: CompanionArchiveController()) }
        #else
        _archive = State(initialValue: CompanionArchiveController())
        #endif
        self.otherPane = otherPane
    }

    private var visibleTasks: [TaskRecord] {
        let marks = archive.entries(in: store)
        return store.state.filteredTasks.filter { marks[$0.hostIdentity]?.matches($0) != true }
    }

    private var filteredArchive: [CompanionArchivedSession] {
        archive.entries(in: store).values.filter { store.state.selectedHostId == nil || SessionIdentity.same($0.host, store.state.selectedHostId) }
            .sorted { $0.archivedAt == $1.archivedAt ? $0.id < $1.id : $0.archivedAt > $1.archivedAt }
    }

    @ViewBuilder
    private func sessionCells<Cells: View>(columns: Int, @ViewBuilder content: () -> Cells) -> some View {
        if columns > 1 {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: CGFloat(GridDensity.gap), alignment: .top), count: columns),
                      alignment: .leading, spacing: CGFloat(GridDensity.gap), content: content)
        } else { content() }
    }

    // spec[impl session.archive.list]
    private func archivedSessions(width: CGFloat) -> some View {
        let columns = visibleColumns(width: width)
        let entries = filteredArchive
        let records = CompanionArchivedSession.records(for: entries, among: store.state.filteredTasks)
        return VStack(spacing: 0) {
            IOSSheetHeader(title: "Archived sessions", cancelTitle: "Back", onCancel: { store.sessionSelection.reader = nil }) { EmptyView() }
            if entries.isEmpty {
                Text("No archived sessions.").font(IOSType.reading).padding()
            } else {
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        sessionCells(columns: columns) {
                            ForEach(entries.prefix(visibleArchives)) { entry in
                                Button { restoreMenu = entry } label: {
                                    Group {
                                        if let row = records[entry.id] {
                                            VaporTaskRowContent(task: row, clock: { [store] in store.nowSecs },
                                                                hostName: store.state.hostName(for: entry.host),
                                                                activityIsCurrent: store.sessionActivity.isCurrent(row),
                                                                showProject: true, projectSlot: projectSlot(row.project))
                                        } else {
                                            VStack(alignment: .leading, spacing: 2) {
                                                VaporMarkdownPreview(entry.title.isEmpty ? entry.taskId : entry.title,
                                                                     size: IOSHomeStyle.reading, role: .prose)
                                                    .fontWeight(.semibold)
                                                Text(store.state.hostName(for: entry.host) ?? entry.host).font(IOSType.meta)
                                            }
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .iosTouchTarget()
                                }.buttonStyle(.plain)
                                .markdownRowActions()
                                .vaporContextMenu(id: "archived." + entry.id, coordinator: menus, touchActions: { restoreMenu = entry }) {
                                    [VaporMenuItem(id: "session.unarchive", title: "Unarchive") { Task { await archive.restore(entry, in: store) } }]
                                }
                                .accessibilityIdentifier("vapor.sessions.archived." + entry.id)
                            }
                        }
                        if entries.count > visibleArchives {
                            VaporPageFooter("More archived sessions", limit: $visibleArchives, step: SessionGrid.recentPage)
                        }
                    }.padding(.horizontal, IOSMetric.gutter).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
        }
        .environment(\.vaporProjectLabels, VaporAppCoreBridge.shared.labels(for: Array(records.values), width: Float(width)))
    }

    private var pages: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let regular = VaporAppCoreBridge.shared.viewportClass(widthPoints: Double(width)) == .regular
            Group {
                if store.sessionSelection.reader == .archive {
                    archivedSessions(width: width)
                } else if mission != nil && gridMission == nil {
                    missionsPane
                } else if store.sessionSelection.reader == .history {
                    VaporSessionHistoryView(client: store.client, hosts: store.state.hosts, hostID: store.state.selectedHostId) { store.sessionSelection.reader = nil }
                        .id(SessionHistoryScope(client: store.client, hostID: store.state.selectedHostId, hosts: store.state.hosts))
                } else {
                    sessionLayout(width: width, wide: regular)
                }
            }
            .frame(width: width, height: geometry.size.height, alignment: .topLeading)
            .background(VaporTheme.panelBg)
        }
        .onChange(of: Data(query.utf8)) { resetList() }
        .onChange(of: status) { resetList() }
        .onChange(of: searching) { _, active in
            if active { choosingStatus = false }
        }
        .onChange(of: ForumConnection(mode: store.client.mode, hostId: store.state.selectedHostId)) {
            choosingStatus = false
            status = .all
            resetList()
            visibleArchives = SessionGrid.recentPage
        }
    }

    var body: some View {
        pages.environment(\.vaporBlobSource, store.isPreview ? nil : VaporBlobSource(client: store.client, hostId: store.state.selectedHostId))
        .environment(\.meetingNotes, deviceNotes)
        .overlay { VaporMenuOverlayHost(coordinator: menus) }
        .sheet(item: $rowMenu, onDismiss: performArchiveAfterMenu) { target in
            rowActionSheet(target)
                .presentationDetents(listTypeSize.isAccessibilitySize ? [.large] : [.height(240), .medium, .large])
                .presentationDragIndicator(.visible)
        }
        .onChange(of: unavailableRowMenu) { _, target in
            if let target, rowMenu == target { rowMenu = nil }
        }
        .onChange(of: store.selectedTab) { _, _ in
            choosingStatus = false
            rowMenu = nil
            requestPromptFocus = false
        }
        .onChange(of: store.accountVisit) { _, _ in
            choosingStatus = false
            status = .all
            resetCursor()
        }
        .onChange(of: mission) { _, visit in
            if visit == nil { clearMissionEditor() }
        }
        .coordinateSpace(name: "vaporPanel")
        .task(id: colourScope) {
            let scope = colourScope
            guard scope.readable else { colours = nil; return }
            let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
            let slots: [String: Int]
            if store.isPreview {
                var fixture: [String: ProjectColour] = [:]
                ProjectPalette.assign(&fixture, sightings: scope.sightings, nowMs: nowMs)
                slots = fixture.mapValues(\.slot)
            } else {
                guard let loaded = try? await CompanionProjectPalette.shared.slots(scope.sightings, nowMs: nowMs, mode: scope.mode) else { return }
                slots = loaded
            }
            guard !Task.isCancelled, colourScope == scope else { return }
            colours = (scope.mode, slots)
        }
        .task(id: IOSArchiveScope(mode: store.client.mode, readable: store.canReadArchive)) {
            restoreMenu = nil
            await archive.load(store)
            await archive.reconcile(in: store)
        }
        .onChange(of: store.state.tasks) { _, _ in Task { await archive.reconcile(in: store) } }
        .sheet(item: $restoreMenu) { entry in
            VStack(spacing: 0) {
                IOSSheetHeader(title: "Session actions", cancelTitle: "Close", onCancel: { restoreMenu = nil }) { EmptyView() }
                VaporSmoothScrollView {
                    if archive.entries(in: store)[entry.id] == entry {
                        IOSActionRow(title: "Unarchive") {
                            restoreMenu = nil
                            Task { await archive.restore(entry, in: store) }
                        }
                    }
                }
            }
            .presentationDetents(listTypeSize.isAccessibilitySize ? [.large] : [.height(180), .large])
            .presentationDragIndicator(.visible)
            .accessibilityAction(.escape) { restoreMenu = nil }
        }
        .sheet(item: Binding(get: { archive.stopOffer(in: store) }, set: { archive.stop = $0 })) { offer in
            VStack(spacing: 16) {
                IOSSheetHeader(title: "Stop before archiving", cancelTitle: "Cancel", onCancel: { archive.stop = nil }) { EmptyView() }
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Stop this session, then archive it after it stops.").font(IOSType.reading)
                            .fixedSize(horizontal: false, vertical: true)
                        VaporActionLabel(.stop, target: "session").button {
                            archive.stop = nil
                            Task { await archive.perform(offer.task, action: .stop, in: store, mode: offer.mode) }
                        }.buttonStyle(.ios(.destructive, fill: true))
                    }
                    .padding(.horizontal, IOSMetric.gutter)
                    .padding(.bottom, IOSMetric.gutter)
                }
            }
            .presentationDetents(listTypeSize.isAccessibilitySize ? [.large] : [.height(260), .large])
            .presentationDragIndicator(.visible)
            .accessibilityAction(.escape) { archive.stop = nil }
        }
        .alert("Session archive", isPresented: Binding(get: { archive.message != nil }, set: { if !$0 { archive.message = nil } })) {
            Button("OK") { archive.message = nil }
        } message: { Text(archive.message ?? "") }
        .onChange(of: visibleTasks.map(\.hostIdentity)) { _, _ in
            if store.sessionSelection.detail != nil, store.sessionSelection.inspected(in: visibleTasks) == nil {
                store.inspectedTaskIdentity = nil
            }
            openPushedTaskIfReady()
        }
        .onChange(of: store.sessionSelection.pending) { _, _ in openPushedTaskIfReady() }
        .task(id: store.currentDraft.shareDestination) { refreshSharedItems() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { refreshSharedItems() } }
        .onChange(of: showNewTaskSheet) { _, visible in if !visible { refreshSharedItems() } }
        .onAppear {
            openPushedTaskIfReady()
            #if DEBUG
            if store.isPreview, let scenario = IOSPreviewScenario.current, [.voiceComposer, .composerKeyboard, .transcriptDocument].contains(scenario) {
                showNewTaskSheet = true
            }
            #endif
        }
    }

    // MARK: - Session list and detail

    /// What the right side shows. With nothing open the session grid fills the width.
    private enum RegularPanel: Equatable {
        case pane(CompanionTab)
        case newSession
        case session(String)
        case mission(CompanionMissionGrid.Key)
        case none
    }

    private var regularPanel: RegularPanel {
        if mission != nil, let gridMission { return .mission(gridMission) }
        if store.selectedTab != .tasks { return .pane(store.selectedTab) }
        if showNewTaskSheet { return .newSession }
        if let task = inspectedTask { return .session(task.hostIdentity) }
        return .none
    }

    /// Leave the grid full width until a reader opens. The iPad supports
    /// two columns even below the first desktop sidebar breakpoint.
    private func listWidth(_ panel: RegularPanel, in width: CGFloat) -> CGFloat {
        guard panel != .none else { return width }
        return IOSHomeStyle.sidebar(width: width) ?? CGFloat(VaporSurfaceTokens.sidebarPoints)
    }

    // Keep the detail and its presentation at the same structural position
    // across rotation. Replacing the detail closes its one-use reader.
    // spec[impl ui.navigation.compact-detail] spec[impl summary.media.context]
    private func sessionLayout(width: CGFloat, wide: Bool) -> some View {
        let panel = regularPanel
        let alongside = IOSHomeStyle.reader(wide: wide) == .besideList
        return HStack(spacing: 0) {
            // Detach the list's accessibility tree while a compact detail is open.
            if alongside || panel == .none {
                let list = listWidth(panel, in: width)
                sessionList(width: list).frame(width: list)
            }
            if alongside && panel != .none { Rectangle().fill(VaporTheme.rule).frame(width: 1) }
            if panel != .none {
                Group {
                    switch panel {
                    case .none: EmptyView()
                    case .newSession: newSessionSheet(wide: wide)
                    case .mission(let key):
                        missionsPane.id(key)
                            .vaporBackSwipe(width: width) {
                                if !wide, gridMission == key { requestDeparture(.back) }
                            }
                    case .session:
                        if let task = inspectedTask {
                            detailPane(task, wide: wide)
                                .vaporBackSwipe(width: width) {
                                    if !wide, store.sessionSelection.detail?.matches(task) == true {
                                        closeDetail(returnToList: true)
                                    }
                                }
                        }
                    case .pane(let tab): otherPane(tab)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(wide && !reduceMotion ? .snappy(duration: 0.28) : nil, value: panel)
    }

    private func sessionReview(_ task: TaskRecord) -> PhoneMissionAccess.Schedule? {
        #if DEBUG && targetEnvironment(simulator)
        if store.isPreview && IOSPreview.sessionMission { return .rehearseSession(task) }
        #endif
        return scheduleAccess
    }

    private var scheduleAccess: PhoneMissionAccess.Schedule? {
        guard !store.isPreview, let token = store.cloudToken else { return nil }
        let visit = store.accountVisit
        @MainActor func current() -> Bool {
            store.accountVisit == visit && store.isSignedIn && !store.isPreview && store.hasSessionList &&
                !store.state.subscriptionRequired && !store.updateRequired && store.selectedTab == .tasks &&
                SessionIdentity.same(store.cloudToken, token)
        }
        return PhoneMissionAccess.Schedule(current: current, owner: {
            guard current() else { throw CancellationError() }
            let owner = try await store.client.fetchCurrentDeviceUserId(token: token)
            guard current() else { throw CancellationError() }
            return owner
        }, scan: { scanned, failed in
            AnyView(IOSTabScanner(scanned: scanned, unavailable: failed))
        })
    }

    private var missionsPane: some View {
        VStack(spacing: 0) {
            IOSHeader(title: missionAnswer == nil ? "Missions" : "Answer", leading: {
                IOSBackButton { requestDeparture(.back) }
                    .padding(.leading, -10)
            }, trailing: {
                if let name = store.state.hostName(for: missionAnswer?.host ?? gridMission?.host ?? store.state.selectedHostId) {
                    Text(name).font(IOSType.meta).foregroundStyle(VaporTheme.inkMuted).lineLimit(1)
                        .padding(.trailing, 10)
                }
            })
            VaporMissionWorkspace(client: store.client, hosts: store.macChoices.hosts, host: gridMission?.host ?? store.state.selectedHostId,
                                  projects: store.state.projects, online: missionsOnline, allowFieldReads: !store.isPreview,
                                  seed: missionSeed, prompt: store.currentDraft, promptReview: $missionPrompt,
                                  initialMission: gridMission?.mission, answerReview: missionAnswer,
                                  answerAuthorized: { [visit = store.accountVisit, editor = mission] in
                guard let host = missionAnswer?.host else { return false }
                return store.isSignedIn && !store.isPreview && store.hasSessionList
                    && visit == store.accountVisit && editor == mission
                    && store.macChoices.permitsMissionSession(host)
            }, changed: { store.missionGrid.refresh() }, close: { requestDeparture(.back) }) { task in
                requestDeparture(.interview(task, alsoOnMac: true))
            }
                .environment(\.phoneMissionPanels, missionsOnline || store.isPreview ? store.phonePanels : nil)
                .environment(\.phoneMissionAccess, PhoneMissionAccess(schedule: scheduleAccess, readHere: { task in
                    requestDeparture(.interview(task, alsoOnMac: false))
                }) { [visit = store.accountVisit, editor = mission, scope = missionScope] host in
                    editor != nil && editor == mission && visit == store.accountVisit && missionScope == scope &&
                        store.isSignedIn && !store.isPreview && store.hasSessionList && missionAnswer == nil &&
                        store.macChoices.permitsMissionSession(host) &&
                        (gridMission == nil || SessionIdentity.same(gridMission?.host, host))
                })
                .disabled(openingInterview != nil)
        }
        .accessibilityAction(.escape) { requestDeparture(.back) }
        .onPreferenceChange(VaporMissionHasInput.self) { missionHasInput = $0 }
        .onChange(of: missionsOnline) { _, _ in disarmMissionActions() }
        .onChange(of: store.navigation.requested, initial: true) { _, _ in
            guard store.navigation.requested != nil, let next = store.navigation.takeRequest() else { return }
            requestDeparture(.open(next))
        }
        .alert("Chat unavailable", isPresented: Binding(
            get: { interviewIssue != nil }, set: { if !$0 { interviewIssue = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: interviewIssue ?? "")
        }
        .alert("Discard unsaved edits?", isPresented: Binding(
            get: { departure != nil }, set: { if !$0 { departure = nil } }
        ), presenting: departure) { request in
            Button("Keep editing", role: .cancel) {}
            Button("Discard edits", role: .destructive) { leaveMission(request) }
        }
    }

    private func requestDeparture(_ destination: Destination) {
        guard let mission, departure == nil else { return }
        if case .interview(let task, _) = destination, !store.macChoices.permitsMissionSession(task.hostId) { return }
        let choice = MissionDeparture(visit: mission, accountVisit: store.accountVisit, scope: missionScope, destination: destination)
        if missionHasInput && openingInterview == nil { departure = choice }
        else { leaveMission(choice) }
    }

    private func disarmMissionActions() {
        guard mission != nil else { return }
        store.navigation.invalidateDecision()
        missionPrompt = nil
        departure = nil
        openingInterview = nil
        interviewIssue = nil
    }

    private func closeMission() {
        if gridMission != nil { store.missionGrid.refresh() }
        store.navigation.endMission()
        clearMissionEditor()
    }

    private func clearMissionEditor() {
        gridMission = nil
        missionSeed = nil
        missionAnswer = nil
        missionPrompt = nil
        missionHasInput = false
        openingInterview = nil
        interviewIssue = nil
        departure = nil
    }

    private func leaveMission(_ request: MissionDeparture) {
        guard mission == request.visit, missionScope == request.scope else { return }
        switch request.destination {
        case .back: closeMission()
        case .list(let target):
            guard store.accountVisit == request.accountVisit else { return }
            choose(target, approved: true)
        case .open(let destination):
            guard store.accountVisit == request.accountVisit else { return }
            closeMission()
            store.navigate(destination)
        case .interview(let task, let alsoOnMac):
            guard openingInterview == nil, store.accountVisit == request.accountVisit,
                  store.macChoices.permitsMissionSession(task.hostId) else { return }
            let attempt = UUID()
            openingInterview = attempt
            Task {
                defer { if openingInterview == attempt { openingInterview = nil } }
                @MainActor func current() -> Bool {
                    !Task.isCancelled && mission == request.visit && openingInterview == attempt
                        && missionScope == request.scope && store.isSignedIn && store.hasSessionList
                        && !store.updateRequired && !store.state.subscriptionRequired && scenePhase == .active
                        && store.accountVisit == request.accountVisit && store.macChoices.permitsMissionSession(task.hostId)
                }
                guard current() else { return }
                let client = store.client
                do {
                    let latest = try await CompanionMissionChat.open(task, alsoOnMac: alsoOnMac, authorized: current, read: {
                        try await client.fetchTasks()
                    }, focus: { row in
                        try await client.focusConfirmedTask(row)
                    })
                    guard current() else { return }
                    var check = CompanionSessionSelection()
                    check.openMissionChat(latest)
                    guard let row = check.inspected(in: visibleTasks) else {
                        interviewIssue = "This chat isn’t in the current Sessions list. Wait for the list to refresh, then check again."
                        return
                    }
                    closeMission()
                    open(row, fromMission: true)
                } catch CompanionMissionChat.Failure.unsupported {
                    if current() { interviewIssue = "This Mac couldn’t confirm the chat. Choose Open on iPhone or update Vapor on the Mac." }
                } catch CompanionMissionChat.Failure.changed {
                    if current() { interviewIssue = "The session changed. Check Sessions before opening this chat again." }
                } catch {
                    guard current(), !store.handleReadAccessError(error) else { return }
                    interviewIssue = "Couldn’t confirm the chat. Check the connection and try again."
                }
            }
        }
    }

    /// A wide list stays interactive next to the Mission. Resolve a destination
    /// again after a discard confirmation before leaving the current editor.
    private func choose(_ target: ListChoice, approved: Bool = false) {
        if case .mission(let key) = target, key == gridMission || !store.missionGrid.contains(key) { return }
        if case .host(let id) = target, SessionIdentity.same(id, store.state.selectedHostId) { return }
        if mission != nil && !approved {
            if case .session(let task, let session, _) = target, resolve(session)?.hasSameArchiveBinding(as: task) != true { return }
            requestDeparture(.list(target))
            return
        }
        func leave() { if mission != nil { closeMission() } }
        switch target {
        case .mission(let key):
            guard store.missionGrid.contains(key), store.macChoices.permitsMissionSession(key.host) else { return }
            leave()
            searching = false
            showNewTaskSheet = false
            store.focusSessions()
            store.inspectedTaskIdentity = nil
            gridMission = key
            select(.mission(key))
            store.beginMission()
        case .allMissions:
            leave()
            missionSeed = nil
            store.beginMission()
        case .session(let task, let target, let shouldArchive):
            let mode = store.client.mode
            guard let current = resolve(target),
                  current.hasSameArchiveBinding(as: task), !shouldArchive || store.canControlArchive else { return }
            leave()
            open(current)
            if shouldArchive { Task { await archive.perform(current, action: .archive, in: store, mode: mode) } }
        case .reader(let reader):
            leave()
            store.showReader(reader)
        case .host(let id):
            guard id == nil || store.macChoices.host(id) != nil else { return }
            leave()
            store.selectHost(id)
        case .newSession(let focus):
            leave()
            searching = false
            store.focusSessions()
            store.chapterAccess?.revoke()
            requestPromptFocus = focus
            showNewTaskSheet = true
        }
    }

    // spec[impl session.panel.open]
    private func detailPane(_ task: TaskRecord, wide: Bool) -> some View {
        let close = { closeDetail(returnToList: !wide) }
        let mode = store.client.mode
        let canRead = !store.isPreview && store.isSignedIn && store.macChoices.permitsMissionSession(task.hostId)
        let reader = canRead ? store.client : nil
        let browserPin = store.browserPin(for: task)
        var panel = reader
        #if DEBUG && targetEnvironment(simulator)
        if store.isPreview, IOSPreview.meetingStorage != nil || IOSPreview.forumImage || IOSPreview.sessionLibrary != nil {
            panel = store.client
        }
        #endif
        let subject = FieldSubject(task, mode: mode, hosts: store.state.hosts)
        return VaporFieldDetail(subject: subject, client: panel,
                                projects: store.state.projects) {
            GeometryReader { pane in
                IOSSessionDetail(store: store, task: task, client: reader, hostName: store.state.hostName(for: task.hostId),
                                   projectSlot: projectSlot(task.project),
                                   missionAccess: sessionReview(task),
                                   archiveBusy: archive.busy,
                                   readingVisible: { !showNewTaskSheet && mission == nil && store.sessionSelection.reader == nil },
                                   detailVisible: { !showNewTaskSheet && inspectedTask?.hasSameArchiveBinding(as: task) == true },
                                   onArchive: { Task { await archive.perform(task, action: .archive, in: store, mode: mode) } },
                                   onMission: { [visit = store.accountVisit] in
                    guard mission == nil, visit == store.accountVisit, let row = inspectedTask,
                          row.hasSameArchiveBinding(as: task), SessionIdentity.same(row.prompt, task.prompt),
                          SessionIdentity.same(row.project, task.project), SessionIdentity.same(row.cwd, task.cwd),
                          store.canDraftMission(from: row) else { return }
                    missionSeed = row
                    store.beginMission()
                },
                                   onAnswer: { [visit = store.accountVisit] review in
                    guard mission == nil, store.selectedTab == .tasks, store.isSignedIn, !store.isPreview,
                          visit == store.accountVisit, store.sessionActivity.isCurrent(task),
                          review.canOpen(inspectedTask, in: store.state, mode: store.client.mode) else { return }
                    missionAnswer = review
                    store.beginMission()
                })
                    .id(subject)
                    .environment(\.vaporProjectLabels, VaporAppCoreBridge.shared.labels(for: visibleTasks, width: Float(pane.size.width)))
            }
        }
        .phoneMusic { IOSMusicPanel(store: store, task: task, visit: store.accountVisit) }
        .phoneSessionTabs { [visit = store.accountVisit] current, destination in
            if let scope = SharedChapterScope(task) {
                IOSSessionTabs(store: store, task: task, scope: scope, subject: subject, visit: visit,
                               current: current, destination: destination)
                    .id(IOSPairedQuestion.Identity(task, visit: visit))
            }
        }
        .phoneForumImage { IOSForumImage(image: $0, open: $1) }
        .phoneBrowser(browserPin) {
            if #available(iOS 26, *), !store.isPreview, let browserPin, let host = store.macChoices.host(task.hostId) {
                IOSTabLauncher(store: store, host: host, task: task)
                    .id(browserPin)
            }
        }
        .recordHeader {
            IOSSheetHeader(title: "Session", cancelTitle: wide ? "Close" : "Back", onCancel: close) {
                #if DEBUG && targetEnvironment(simulator)
                IOSPreview.activityControl(in: store, for: task)
                #endif
            }
            .focusable(!wide)
            .focused($detailHeaderFocused)
            .onAppear { if !wide { detailHeaderFocused = true } }
            .onKeyPress(.escape, phases: .down) { key in
                guard detailHeaderFocused, key.modifiers.isEmpty else { return .ignored }
                close()
                return .handled
            }
            .accessibilityAction(.escape, close)
        }
        .environment(\.phoneSessionPanel, canRead || store.isPreview ? store.phonePanels.visit(task) : nil)
        #if DEBUG && targetEnvironment(simulator)
        .modifier(IOSPreview.SessionApps(library: store.isPreview ? IOSPreview.sessionLibrary : nil))
        #endif
        .id(IOSPairedQuestion.Identity(task, visit: store.accountVisit))
    }

    private func closeDetail(returnToList: Bool = false) {
        // Compact detail removed the list. Select its page before dismissing
        // the route, even if a push opened it before the list first appeared.
        if returnToList, let task = inspectedTask {
            select(.session(task.hostIdentity))
            revealKeyboardSelection = true
        }
        openedMeeting = nil
        store.inspectedTaskIdentity = nil
        listFocused = true
    }

    /// Opens a session in the panel, leaving any other pane.
    private func open(_ task: TaskRecord, fromMission: Bool = false) {
        openedMeeting = nil
        searching = false
        select(.session(task.hostIdentity))
        store.focusSessions()
        showNewTaskSheet = false
        if fromMission { store.sessionSelection.openMissionChat(task) }
        else { store.sessionSelection.open(task) }
        store.inspectedTaskIdentity = task.hostIdentity
    }

    private var meetingStorage: DeviceMeetingNotes? {
        guard store.isPreview else { return .shared }
        #if DEBUG && targetEnvironment(simulator)
        return IOSPreview.meetingStorage
        #else
        return nil
        #endif
    }

    private var deviceNotes: MeetingNoteSource? {
        guard store.isSignedIn, let storage = meetingStorage, !store.state.subscriptionRequired else { return nil }
        let visit = store.accountVisit
        let mode = store.client.mode
        let owner = store.currentDraft
        let selectedMac: @MainActor @Sendable () -> String? = {
            guard visit == store.accountVisit, store.isSignedIn, !store.state.subscriptionRequired,
                  mode == store.client.mode, store.currentDraft === owner else { return nil }
            return store.macChoices.meetingHost(for: owner.body)
        }
        let sessions: @MainActor @Sendable () -> [MeetingNoteSource.Destination] = {
            guard visit == store.accountVisit, store.isSignedIn, !store.state.subscriptionRequired,
                  mode == store.client.mode, store.currentDraft === owner else { return [] }
            let requested = selectedMac()
            return visibleTasks.compactMap { task in
                let scope = FieldSubject(task, mode: mode, hosts: store.state.hosts)
                guard store.macChoices.permitsMissionSession(task.hostId),
                      store.sessionActivity.isCurrent(task), scope.permits(mode, projects: store.state.projects),
                      !showNewTaskSheet || SessionIdentity.same(scope.host, requested) else { return nil }
                return MeetingNoteSource.Destination(task, scope: scope)
            }
        }
        var source = MeetingNoteSource(device: .ios, visit: visit, sessions: sessions, save: { note, selected in
            guard showNewTaskSheet, note.subject == selected.subject, sessions().contains(where: { $0.matches(selected) })
            else { throw CancellationError() }
            let target = try await storage.save(note, mode: mode)
            #if DEBUG && targetEnvironment(simulator)
            if store.isPreview { try await IOSPreview.interruptMeetingSave(storage, note: note, mode: mode) }
            #endif
            guard !Task.isCancelled, showNewTaskSheet, sessions().contains(where: { $0.matches(selected) }) else {
                throw MeetingNoteSource.Failure.savedWithoutTab
            }
            open(selected.task)
            openedMeeting = (visit, target)
        }, list: { subject in
            guard sessions().contains(where: { $0.subject == subject }) else { throw CancellationError() }
            let value = try await storage.list(subject, mode: mode)
            guard sessions().contains(where: { $0.subject == subject }) else { throw CancellationError() }
            return value
        }, read: { subject, id in
            guard sessions().contains(where: { $0.subject == subject }) else { throw CancellationError() }
            let value = try await storage.read(subject, id: id, mode: mode)
            guard sessions().contains(where: { $0.subject == subject }) else { throw CancellationError() }
            return value
        }, forget: { subject, id in
            guard sessions().contains(where: { $0.subject == subject }) else { throw CancellationError() }
            try await storage.forget(subject, id: id, mode: mode)
        })
        if let openedMeeting, openedMeeting.visit == visit { source.opening = openedMeeting.target }
        // Only the explicit All notes action reads a saved meeting without a live session.
        if let host = selectedMac() {
            source.includeDeviceLibrary(host: host, mode: mode, storage: storage) {
                showNewTaskSheet && SessionIdentity.same(selectedMac(), host)
            }
        }
        return source
    }

    @ViewBuilder private func newSessionSheet(wide: Bool) -> some View {
        let sheet = IOSNewTaskSheet(store: store, requestPromptFocus: $requestPromptFocus,
                        returnToList: wide ? { listFocused = true } : nil, projectSlot: projectSlot, reviewMission: { review in
            store.selectHost(review.host)
            missionSeed = nil
            missionPrompt = review
            store.beginMission()
        }, checkSessions: { host in
            query = ""
            status = .all
            store.inspectedTaskIdentity = nil
            store.selectHost(host)
            store.refreshAll()
        }) {
            showNewTaskSheet = false
            requestPromptFocus = false
            listFocused = true
        }
            .id(ObjectIdentifier(store.currentDraft))
        #if DEBUG && targetEnvironment(simulator)
        if store.isPreview, IOSPreviewScenario.current == .compactPrompt {
            sheet.frame(maxWidth: 320).dynamicTypeSize(.accessibility3)
        } else {
            sheet
        }
        #else
        sheet
        #endif
    }

    private func startNewSession() {
        choose(.newSession(focus: false))
    }

    private func refreshSharedItems() {
        pendingShareScope = nil
        guard let inbox = store.promptShareInbox, let scope = store.currentDraft.shareDestination else { return }
        if (try? inbox.next(for: scope)) != nil { pendingShareScope = scope }
    }

    private func resetList() {
        visibleSessions = SessionGrid.recentPage
        resetCursor()
        // A push can switch hosts and clear a filter in the same update as
        // opening detail. Restore only a target resolved in the new scope.
        if query.isEmpty, !searching, let task = inspectedTask,
           status.includes(store.sessionActivity.currentSection(task)) { select(.session(task.hostIdentity)) }
        scrollController = VaporScrollController()
        listRevision &+= 1
    }

    private func results(width: CGFloat) -> IOSSessionResults {
        let list = mixedList
        let groups = VaporAppCoreBridge.shared.sessionGroups(list.sessions, query: query, width: Float(width))
        return IOSSessionResults(source: list, groups: groups, activity: store.sessionActivity, status: status)
    }

    @ViewBuilder private func sessionSearch(_ result: IOSSessionResults, hasMissions: Bool, width: CGFloat) -> some View {
        HStack(spacing: 8) {
            VaporMobileSearch(prompt: hasMissions ? "Find sessions or Missions" : "Find sessions",
                              text: $query, focus: $searching, scope: "ios.sessions",
                              font: IOSType.body, caption: IOSType.meta) {
                focusResults(width: width)
            }
            // Give the keyboard's clear and submit controls the full line.
            if !searching {
                IOSSessionStatusControl(choice: status, presented: $choosingStatus)
                    .fixedSize(horizontal: !listTypeSize.isAccessibilitySize, vertical: true)
                    .frame(maxWidth: listTypeSize.isAccessibilitySize ? max(IOSMetric.touch, (width - IOSMetric.gutter * 2 - 8) * 0.45) : nil,
                           alignment: .trailing)
            }
        }
        .padding(.horizontal, IOSMetric.gutter)
        .padding(.vertical, 8)
        if status != .all && !choosingStatus {
            Button { status = .all } label: {
                HStack(spacing: 6) {
                    Text(status.label).font(IOSType.bodyBold).fixedSize(horizontal: false, vertical: true)
                    Text(result.counts[status, default: 0].formatted()).font(IOSType.meta)
                    VaporGlyphIcon(glyph: .close, size: 17).accessibilityHidden(true)
                }
                .foregroundStyle(VaporTheme.accent)
                .padding(.horizontal, 10)
                .iosTouchTarget(minHeight: VaporTheme.actionTouch)
                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: IOSMetric.controlRadius))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Clear session filter")
            .accessibilityValue(status.label)
            .accessibilityIdentifier("ios.sessions.filter.clear")
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, IOSMetric.gutter)
            .padding(.bottom, 4)
        }
    }

    private func rowStyle(for task: TaskRecord, section: IOSHomeStyle.Section?,
                          context: String?) -> VaporTaskRowContent.Layout {
        let excerpt = section != nil && (task.needsYou || !task.headline.isEmpty)
        let style = section.map {
            IOSHomeStyle.row(before: $0, section: $0, searching: !query.isEmpty, context: context != nil,
                             excerpt: excerpt, relaxed: listTypeSize.isAccessibilitySize)
        }
        return VaporTaskRowContent.Layout(
            context: context,
            emphasized: style?.emphasized == true,
            excerptLines: style?.thirdLine == true ? 3 : (style?.secondLine == true ? 2 : 1)
        )
    }

    // spec[impl session.grid.layout]
    @ViewBuilder private func sessionSections(_ sections: [CompanionSessionActivity.Section], columns: Int, limit: Int,
                                             context: [String: String]) -> some View {
        ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
            let remaining = limit - sections.prefix(index).reduce(0) { $0 + $1.rows.count }
            if remaining > 0 {
                let current = IOSSessionStatus.code(section.id)
                let previous = index == 0 ? nil : IOSSessionStatus.code(sections[index - 1].id)
                let split = current.map {
                    IOSHomeStyle.row(before: previous, section: $0, searching: !query.isEmpty,
                                     context: false, excerpt: false, relaxed: listTypeSize.isAccessibilitySize).beginsGroup
                }
                VaporSectionHeader(section.title)
                    .padding(.top, split == true ? IOSHomeStyle.compactGap : 0)
                sessionCells(columns: columns) {
                    ForEach(section.rows.prefix(remaining), id: \.hostIdentity) { task in
                        let style = rowStyle(for: task, section: current, context: context[task.hostIdentity])
                        taskRow(task, card: columns > 1, layout: style)
                    }
                }
            }
        }
        if sections.reduce(0, { $0 + $1.rows.count }) > limit {
            VaporPageFooter("More sessions", limit: $visibleSessions, step: SessionGrid.recentPage)
        }
    }

    private var mixedList: CompanionMissionGrid.Projection {
        store.missionGrid.list(tasks: visibleTasks, allTasks: store.state.tasks, query: query)
    }

    // spec[impl list.one] spec[impl mission.grid.section] spec[impl ui.stats.compact]
    @ViewBuilder private func missionSection(_ rows: [CompanionMissionGrid.Row], context: [String: String]) -> some View {
        let grid = store.missionGrid
        if !rows.isEmpty || (status == .all && (grid.failed || grid.hasMore)) {
            VaporSectionHeader("Missions")
            ForEach(rows) { row in
                let cursor = keyboardSelection == .mission(row.id)
                VStack(alignment: .leading, spacing: 4) {
                    let hasResult = row.mission.lastResult?.isEmpty == false || row.mission.lastSummary?.isEmpty == false
                    VaporMissionCell(row.mission, host: store.state.hostName(for: row.id.host), density: hasResult ? .standard : .compact,
                                     selected: cursor || gridMission == row.id, needsYou: row.manager?.needsYou == true) {
                        choose(.mission(row.id))
                    }
                    .background {
                        if cursor {
                            GeometryReader { bounds in
                                Color.clear.preference(key: SelectedSessionFrameKey.self, value: bounds.frame(in: .named("iosSessionsDocument")))
                            }
                        }
                    }
                    if let manager = row.manager {
                        let section = store.sessionActivity.currentSection(manager)
                        let style = rowStyle(for: manager, section: IOSSessionStatus.code(section), context: context[manager.hostIdentity])
                        taskRow(manager, owner: row.id, layout: style).padding(.leading, 16)
                    }
                }
            }
            if grid.failed && status == .all {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Some Missions are unavailable. Check the connection to your computer.")
                        .font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                    Button("Retry Missions") { grid.refresh() }.buttonStyle(.ios(.secondary)).disabled(grid.busy)
                }
            }
            if grid.hasMore && status == .all {
                Button("More Missions") { grid.refresh(more: true) }.buttonStyle(.ios(.secondary)).disabled(grid.busy)
            }
        }
    }

    private func sessionList(width: CGFloat) -> some View {
        let result = results(width: width)
        let list = result.list
        let tasks = list.sessions
        let grid = store.missionGrid
        let ticket = scenePhase == .active ? grid.request : nil
        let showsMissions = !list.rows.isEmpty || (status == .all && (grid.failed || grid.hasMore))
        let hasArchive = !filteredArchive.isEmpty
        let placeholder = status == .all && tasks.isEmpty && !showsMissions && query.isEmpty
            ? CompanionListPlaceholder(state: store.state, list: .sessions, hasArchive: hasArchive) : nil
        return VStack(spacing: 0) {
            IOSHeader("Sessions") {
                if hasArchive && placeholder != .archived {
                    IOSIconButton(glyph: .archive, label: "Archived sessions") { choose(.reader(.archive)) }
                }
                if placeholder != .unpaired && placeholder != .accessRequired {
                    connectionPill.padding(.trailing, 2)
                }
                IOSIconButton(glyph: .sparkle, label: "Missions") { choose(.allMissions) }
                IOSIconButton(glyph: .history, label: "Session history") { choose(.reader(.history)) }
                if placeholder != .emptySessions {
                    IOSIconButton(glyph: .add, label: "New session", tint: VaporTheme.accent) { startNewSession() }
                }
            }
            NearbySessionsButton(store: store)
            if choosingStatus || status != .all || !tasks.isEmpty || showsMissions || !query.isEmpty {
                sessionSearch(result, hasMissions: showsMissions, width: width)
            }
            if let pendingShareScope, pendingShareScope == store.currentDraft.shareDestination {
                Button("Review shared item", action: startNewSession).buttonStyle(.ios(.secondary))
            }
            VStack(spacing: 0) {
                if store.waitingForSessions {
                    Text("Waiting for a fresh session list.")
                        .font(IOSType.micro).foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, IOSMetric.gutter).padding(.bottom, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let confirmed = store.cachedSessionsAt {
                    Text("Last saved " + Date(timeIntervalSince1970: TimeInterval(confirmed)).formatted(date: .abbreviated, time: .shortened))
                        .font(IOSType.micro).foregroundStyle(VaporTheme.inkMuted)
                        .padding(.horizontal, IOSMetric.gutter).padding(.bottom, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if store.state.subscriptionRequired && placeholder == nil {
                    IOSAccessBanner()
                    .padding(.horizontal, IOSMetric.gutter)
                    .padding(.vertical, 8)
                }

                let choices = store.macChoices
                if store.state.hosts.count > 1 && !choices.hosts.isEmpty {
                    VaporHostFilterBar(
                        hosts: choices.hosts,
                        selectedHostId: store.state.selectedHostId,
                        showsAvailability: choices.isCurrent
                    ) { hostId in
                        choose(.host(hostId))
                    }
                    VaporHairline(subtle: true)
                }

                if choosingStatus {
                    IOSSessionStatusOptions(choice: $status, counts: result.counts) {
                        choosingStatus = false
                    }
                } else if let placeholder {
                    IOSListPlaceholder(store: store, state: placeholder, startSession: startNewSession,
                                       openArchive: { choose(.reader(.archive)) },
                                       refreshSessions: { await refreshSessions() })
                } else {
                    let groups = result.groups
                    let sections = result.sections
                    let columns = visibleColumns(width: width)
                    // A notification can open detail before this viewport exists.
                    // A working session can also move below the fold while read.
                    let required = pageLimit(for: keyboardSelection, sections: sections)
                    let page = Array(sections.lazy.flatMap(\.rows).prefix(required))
                    let context = list.rowContexts(visibleSessions: page)
                    let targets = store.sessionActivity.waitingTargets(
                        managers: list.rows.compactMap(\.manager), sessions: page, context: context
                    )
                    VaporSmoothScrollView(scrollToTopTrigger: listRevision, controller: scrollController,
                                          initialOffsetY: scrollController.verticalOffset) {
                        VStack(alignment: .leading, spacing: 8) {
                            missionSection(list.rows, context: context)
                            // Measure the selected page on the first layout after Back.
                            // Waiting for onChange can clamp the reveal to the previous page.
                            sessionSections(sections, columns: columns, limit: required, context: context)
                            if sections.isEmpty && !showsMissions {
                                Text(status == .all ? "No matches. Try a project name or a few words from a prompt."
                                     : "No sessions match this filter. Clear the filter to see other results.")
                                    .font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                            }
                        }.padding(.horizontal, IOSMetric.gutter).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                            // A Mission arriving after the sessions can leave the scroll host at
                            // its old height. Measure all rows before the host resizes so a title
                            // and activity card never spill out of a 44-point button.
                            .fixedSize(horizontal: false, vertical: true)
                            .environment(\.vaporProjectLabels, groups.projectLabels)
                            .accessibilityRotor("Needs you") {
                                ForEach(targets) { target in
                                    AccessibilityRotorEntry(Text(verbatim: target.label), id: target.id, in: waitingRows)
                                }
                            }
                            .coordinateSpace(name: "iosSessionsDocument")
                            .backgroundPreferenceValue(SelectedSessionFrameKey.self) { frame in
                                // A new request can reuse the same frame. The first
                                // frame can also change while UIKit fits the list.
                                let row = RowMeasurement(frame: frame, requested: revealKeyboardSelection)
                                Color.clear.allowsHitTesting(false).onChange(of: row, initial: true) { _, value in
                                    guard !value.frame.isEmpty else { return }
                                    scrollController.measureSelectedRow(value.frame, requested: value.requested)
                                    if value.requested { revealKeyboardSelection = false }
                                }
                            }
                    }
                    .refreshable { await refreshSessions() }
                    // The wide sidebar stays mounted when switching hosts.
                    // React to an unmet page even if both targets need page two.
                    .onChange(of: required > visibleSessions ? required : nil, initial: true) { _, limit in
                        guard let limit, limit > visibleSessions else { return }
                        revealKeyboardSelection = true
                        visibleSessions = limit
                    }
                }
            }
            .focusable(!choosingStatus)
            .focused($listFocused)
            .onChange(of: choosingStatus) { _, open in
                if !open && !searching && store.selectedTab == .tasks && !showNewTaskSheet {
                    listFocused = true
                }
            }
            .onAppear {
                // The iPad sidebar stays mounted beside Logins, Settings and Forum.
                if sessionListVisit == nil { sessionListVisit = UUID() }
                if !searching && store.selectedTab == .tasks && !showNewTaskSheet {
                    listFocused = true
                    revealKeyboardSelection = keyboardSelection != nil
                }
            }
            .onDisappear {
                choosingStatus = false
                sessionListVisit = nil
                store.endSessionRefresh()
            }
            .onChange(of: visibleColumns(width: width)) { _, _ in preferredColumn = nil }
            .onKeyPress { key in handleListKey(key, width: width) }
        }
        .background(VaporTheme.panelBg)
        .task(id: ticket) {
            guard let ticket else { return }
            await store.readMissionGrid(ticket)
            guard !store.isPreview else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard grid.request == ticket, scenePhase == .active else { return }
                if mission == nil { await store.readMissionGrid(ticket) }
            }
        }
    }

    /// Hardware navigation, paging, and drawing use one column count.
    private func visibleColumns(width: CGFloat) -> Int {
        listTypeSize.isAccessibilitySize ? 1 : Self.gridColumns(width: width)
    }

    /// Cards across the width once the list is wider than a phone, sized like the Mac grid's.
    static func gridColumns(width: CGFloat) -> Int {
        guard VaporAppCoreBridge.shared.viewportClass(widthPoints: Double(width)) == .regular else { return 1 }
        return GridDensity.standard.columns(width: Double(width - 2 * IOSMetric.gutter))
    }

    private func resetCursor() {
        keyboardSelection = nil
        preferredColumn = nil
        revealKeyboardSelection = false
        scrollController.cancelRowReveal()
    }

    private func select(_ id: Cursor?, column: Int? = nil) {
        preferredColumn = column
        if keyboardSelection != id {
            scrollController.cancelRowReveal()
            revealKeyboardSelection = id != nil
        }
        keyboardSelection = id
    }

    private func pageLimit(for cursor: Cursor?, sections: [CompanionSessionActivity.Section]) -> Int {
        guard case .session(let id) = cursor else { return visibleSessions }
        return SessionGrid.pageLimit(for: id, in: sections.flatMap(\.rows), shown: visibleSessions)
    }

    private func focusResults(width: CGFloat) {
        let result = results(width: width)
        let first = result.sections.lazy.compactMap { $0.rows.first }.first
        select(result.list.cursors.first ?? first.map { .session($0.hostIdentity) })
        searching = false
        listFocused = true
    }

    // spec[impl ui.focus.navigation]
    private func handleListKey(_ key: KeyPress, width: CGFloat) -> KeyPress.Result {
        guard !choosingStatus, rowMenu == nil, restoreMenu == nil else { return .ignored }
        if menus.isMenuOpen { return menus.handleHardwareKey(key.key, modifiers: key.modifiers) ? .handled : .ignored }
        // The search field owns editing, including text selection and marked text.
        guard listFocused, !searching else { return .ignored }
        if key.modifiers == .command, key.characters.lowercased() == "r" {
            Task { await refreshSessions() }
            return .handled
        }
        let code: UInt16
        switch key.key {
        case .leftArrow: code = MainWindowKeys.leftArrow
        case .rightArrow: code = MainWindowKeys.rightArrow
        case .upArrow: code = MainWindowKeys.upArrow
        case .downArrow: code = MainWindowKeys.downArrow
        case .return: code = MainWindowKeys.returnKey
        case .escape: code = MainWindowKeys.escapeKey
        default: code = 0
        }
        let result = results(width: width)
        let list = result.list
        let sections = result.sections
        let rows = list.rows.compactMap(\.manager) + sections.flatMap(\.rows)
        let first = list.cursors.first ?? rows.first.map { Cursor.session($0.hostIdentity) }
        let (selected, selectedMission, context) = list.keyboardSelection(keyboardSelection ?? first, in: rows)
        let target = selected.map { SessionTarget($0, mode: store.client.mode, owner: list.owner(of: $0)) }
        let columns = visibleColumns(width: width)
        func move(_ direction: SpatialNavigation.Direction) {
            // Each section begins on a new line, even after an incomplete row.
            let lines = list.cursors.map { [$0] } + sections.flatMap { section in
                SpatialNavigation.rows(section.rows.map { Cursor.session($0.hostIdentity) }, columns: columns)
            }
            let next = SpatialNavigation.move(rows: lines, current: keyboardSelection,
                                              direction: direction, preferredColumn: preferredColumn)
            let limit = pageLimit(for: next?.id, sections: sections)
            if limit != visibleSessions { visibleSessions = limit }
            select(next?.id, column: next?.preferredColumn)
        }
        let intent = MainWindowKeys.intent(keyCode: code, characters: key.characters,
            command: key.modifiers.contains(.command), shift: key.modifiers.contains(.shift),
            option: key.modifiers.contains(.option), control: key.modifiers.contains(.control),
            context: context)
        switch intent {
        case .moveSelection(let delta):
            move(delta < 0 ? .up : .down)
        case .moveSelectionAcross(let delta):
            guard columns > 1 else { return .ignored }
            move((delta < 0) != (layoutDirection == .rightToLeft) ? .left : .right)
        case .focusPanel, .openSelected:
            if intent == .focusPanel, let selectedMission { choose(.mission(selectedMission)) }
            else if let selected, let target { choose(.session(selected, target)) }
            else { return .ignored }
        case .openSessionMenu:
            guard let target, showRowMenu(target) else { return .ignored }
        case .focusFilter:
            guard status != .all || !rows.isEmpty || !list.rows.isEmpty || !query.isEmpty else { return .ignored }
            searching = true
        case .newSession:
            choose(.newSession(focus: true))
        case .showSessions: store.navigate(.tab(.tasks))
        case .showPool: store.navigate(.tab(.pool))
        case .showForum: store.navigate(.tab(.forum))
        case .showSettings, .showExtensions: store.navigate(.tab(.settings))
        case .escape where mission != nil: requestDeparture(.back)
        case .escape where !showNewTaskSheet && inspectedTask != nil: closeDetail()
        case .escape where !query.isEmpty: query = ""
        case .escape where status != .all: status = .all
        case .escape where keyboardSelection != nil: resetCursor()
        default: return .ignored
        }
        return .handled
    }

    private func openPushedTaskIfReady() {
        guard mission == nil, store.sessionSelection.pending != nil, store.selectedTab == .tasks,
              store.isSignedIn, !store.state.subscriptionRequired,
              let task = store.sessionSelection.requested(in: visibleTasks) else { return }
        query = ""
        status = .all
        open(task)
    }

    private func resolve(_ target: SessionTarget) -> TaskRecord? {
        guard let task = target.record(in: visibleTasks, mode: store.client.mode, list: mixedList),
              status.includes(store.sessionActivity.currentSection(task)) else { return nil }
        return task
    }

    private func perform(_ id: String, target: SessionTarget) {
        guard let task = resolve(target) else { return }
        switch id {
        case "session.open":
            choose(.session(task, target))
        case "session.copy_prompt" where !task.prompt.isEmpty: UIPasteboard.general.string = task.prompt
        default: break
        }
    }

    private func performArchiveAfterMenu() {
        guard let (task, target) = archiveAfterMenu else { return }
        archiveAfterMenu = nil
        guard store.selectedTab == .tasks, resolve(target)?.hasSameArchiveBinding(as: task) == true else { return }
        choose(.session(task, target, archive: true))
    }

    // A lens may replace the default menu entirely. For example, its only
    // command may need a prompt that disappeared in the latest snapshot.
    private var unavailableRowMenu: SessionTarget? {
        guard let rowMenu else { return nil }
        guard let task = resolve(rowMenu),
              !menuItems(task, target: rowMenu).isEmpty else { return rowMenu }
        return nil
    }

    private func menuNode(_ task: TaskRecord) -> VaporViewNode {
        #if DEBUG && targetEnvironment(simulator)
        if store.isPreview, IOSPreview.copyOnlyMenu {
            return .actionButton(id: "session.copy_prompt", label: "Copy prompt")
        }
        #endif
        return slots.node(.sessionRowContextMenu, task: task)
    }

    // A tap or Return can arrive during dismissal, after a live command was withdrawn.
    private func currentRow(for action: String, target: SessionTarget) -> TaskRecord? {
        // On iPad the session sidebar can also be visible beside another tab.
        guard rowMenu == target,
              let current = resolve(target),
              menuItems(current, target: target).contains(where: { $0.id == action }) else { return nil }
        return current
    }

    private func menuItems(_ task: TaskRecord, target: SessionTarget) -> [VaporMenuItem] {
        func choose(_ action: String) {
            guard currentRow(for: action, target: target) != nil else { return }
            rowMenu = nil
            perform(action, target: target)
        }
        var defaults = [VaporMenuItem(id: "session.open", title: "Open session") { choose("session.open") }]
        if !task.prompt.isEmpty {
            let copy = VaporActionLabel(.copy, target: "prompt")
            defaults.append(VaporMenuItem(id: "session.copy_prompt", title: copy.name) { choose("session.copy_prompt") })
        }
        if store.canControlArchive {
            let label = VaporActionLabel(.archive, target: "session")
            defaults.append(VaporMenuItem(id: "session.archive", title: label.name) {
                guard let current = currentRow(for: "session.archive", target: target),
                      current.hasSameArchiveBinding(as: task) else { return }
                archiveAfterMenu = (current, target)
                rowMenu = nil
            })
        }
        return VaporSessionMenu.items(node: menuNode(task), defaults: defaults,
                                      hasPrompt: !task.prompt.isEmpty, onAction: choose)
    }

    private func rowActionSheet(_ target: SessionTarget) -> some View {
        let items = resolve(target).map { menuItems($0, target: target) } ?? []
        func close() { if rowMenu == target { rowMenu = nil } }
        return VStack(spacing: 0) {
            IOSSheetHeader(title: "Session actions", cancelTitle: "Close", onCancel: close, minimumTouch: IOSMetric.sheetTouch) {
                #if DEBUG && targetEnvironment(simulator)
                IOSPreview.menuRefreshControl(in: store, target: target.session)
                #else
                EmptyView()
                #endif
            }
            IOSActionList(items: items, close: close)
        }
        .padding(.top, 10).background(VaporTheme.panelBg)
        // A stack identifier can replace the individual header controls' identifiers.
        .accessibilityElement(children: .contain)
    }

    @discardableResult
    private func showRowMenu(_ target: SessionTarget) -> Bool {
        guard let current = resolve(target),
              !menuItems(current, target: target).isEmpty else { return false }
        searching = false
        select(.session(current.hostIdentity))
        rowMenu = target
        return true
    }

    // spec[impl ui.focus.touch]
    private func taskRow(_ task: TaskRecord, card: Bool = false, owner: CompanionMissionGrid.Key? = nil,
                         layout: VaporTaskRowContent.Layout? = nil) -> some View {
        let open = store.sessionSelection.detail?.matches(task) == true && store.selectedTab == .tasks
        let cursor = keyboardSelection == .session(task.hostIdentity)
        let highlighted = cursor || (card && open)
        let target = SessionTarget(task, mode: store.client.mode, owner: owner)
        let actions = menuItems(task, target: target)
        let session = sessionButton(task, target: target, card: card, cursor: cursor, layout: layout)
        return HStack(alignment: .top, spacing: 0) {
            if actions.isEmpty {
                session
            } else {
                session
                    .vaporContextMenu(id: task.hostIdentity, coordinator: menus, touchActions: { showRowMenu(target) }) { actions }
                    .accessibilityAction(named: "Session actions") { showRowMenu(target) }
                IOSIconButton(glyph: .ellipsis, label: "Session actions", tint: VaporTheme.inkMuted) {
                    showRowMenu(target)
                }
                .accessibilityIdentifier("ios.sessions.actions." + task.hostIdentity)
                .accessibilityValue(Text(verbatim: [TaskPresentation.title(task), layout?.context]
                    .compactMap { $0 }.joined(separator: ", ")))
            }
        }
        .background {
            if card {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(highlighted ? VaporTheme.fieldBg : VaporTheme.fieldBg.opacity(0.45))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(open ? VaporTheme.accent.opacity(0.7) : VaporTheme.ruleSubtle, lineWidth: open ? 1 : 0.5))
            } else if cursor {
                VaporTheme.fieldBg
            }
        }
        .background {
            if cursor {
                GeometryReader { bounds in
                    Color.clear.preference(key: SelectedSessionFrameKey.self, value: bounds.frame(in: .named("iosSessionsDocument")))
                }
            }
        }
        .overlay {
            if cursor && listFocused {
                RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous)
                    .strokeBorder(VaporTheme.selectionRing, lineWidth: 1.5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private func sessionButton(_ task: TaskRecord, target: SessionTarget, card: Bool, cursor: Bool,
                               layout: VaporTaskRowContent.Layout?) -> some View {
        Button {
            guard rowMenu == nil else { return }
            choose(.session(task, target))
        } label: {
            VaporTaskRowContent(
                task: task,
                clock: { [store] in store.nowSecs },
                hostName: store.state.showsSessionHost ? store.state.hostName(for: task.hostId) : nil,
                activityIsCurrent: store.sessionActivity.isCurrent(task),
                layout: layout,
                showProject: true, projectSlot: projectSlot(task.project),
                onAction: { perform($0, target: target) }
            )
            .padding(.vertical, listTypeSize.isAccessibilitySize ? IOSHomeStyle.relaxedGap : IOSHomeStyle.compactGap)
            .padding(.leading, card ? 10 : 0)
            .padding(.trailing, card ? 4 : 0)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .iosTouchTarget(minHeight: card ? 88 : IOSMetric.touch)
        }
        .buttonStyle(.plain)
        .markdownRowActions()
        .accessibilityIdentifier("vapor.sessions.row." + task.hostIdentity)
        .accessibilityRotorEntry(id: task.hostIdentity, in: waitingRows)
        .accessibilityAddTraits(cursor ? .isSelected : [])
    }

    private func refreshSessions() async {
        guard let list = sessionListVisit, !Task.isCancelled, scenePhase == .active, store.isSignedIn,
              !store.isPreview else { return }
        let visit = store.accountVisit
        let result = await store.refreshSessionList()
        guard !Task.isCancelled, scenePhase == .active, store.accountVisit == visit,
              sessionListVisit == list else { return }
        switch result {
        case .updated: AccessibilityNotification.Announcement("Sessions updated.").post()
        case .timedOut: AccessibilityNotification.Announcement("Waiting for a fresh session list.").post()
        case .interrupted: break
        }
    }

    private var connectionPill: some View {
        let color: Color
        let label: String
        switch store.state.connection {
        case .connected(true) where !store.state.hasCurrentHosts || !store.hasSessionList:
            color = VaporTheme.warn
            label = "Syncing"
        case .connected(true) where store.state.uniqueHost(store.state.selectedHostId)?.online == false:
            color = VaporTheme.inactiveInk
            label = "Offline"
        case .connected(true):
            color = VaporTheme.ok
            label = "Live"
        case .connecting, .reconnecting, .connected(false):
            color = VaporTheme.warn
            label = "Syncing"
        case .disconnected:
            color = VaporTheme.err
            label = "Offline"
        }
        return HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            if label != "Live" {
                Text(label)
                    .font(IOSType.micro)
                    .foregroundStyle(VaporTheme.inkMuted)
                    .lineLimit(1)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Connection: \(label)")
        .accessibilityAction(named: "Refresh sessions") {
            Task { await refreshSessions() }
        }
    }
}

// MARK: - New Task Sheet

extension MobileRecording.Access {
    /// Keep the read and the gesture-only permission request beside the recording entry point.
    @MainActor static func current() -> Self {
        switch AVAudioApplication.shared.recordPermission {
        case .undetermined: .undetermined
        case .granted: .granted
        case .denied: .denied
        @unknown default: .unknown
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
// Give the real activity sheet a single URL. Its local preview is header
// metadata only, so the extension never has to interpret a preview item.
private struct SampleLinkSheet: UIViewControllerRepresentable {
    let id: UUID

    private final class Source: NSObject, UIActivityItemSource {
        let address: URL
        init(_ address: URL) { self.address = address }

        func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any {
            address as NSURL
        }

        func activityViewController(_ controller: UIActivityViewController,
                                    itemForActivityType type: UIActivity.ActivityType?) -> Any? {
            address as NSURL
        }

        func activityViewControllerLinkMetadata(_ controller: UIActivityViewController) -> LPLinkMetadata? {
            let metadata = LPLinkMetadata()
            metadata.originalURL = address
            metadata.url = address
            metadata.title = "Sample link"
            return metadata
        }
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let address = URL(string: "https://example.test/" + id.uuidString + ".")!
        return UIActivityViewController(activityItems: [Source(address)], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif

private struct IOSNewTaskSheet: View {
    #if DEBUG && targetEnvironment(simulator)
    @State private var sharingLink = false
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var promptSize: CGFloat = IOSHomeStyle.reading
    let store: IOSPoolStore
    @Binding var requestPromptFocus: Bool
    let returnToList: (() -> Void)?
    @FocusState private var headerFocused: Bool
    let projectSlot: (String) -> Int?
    let reviewMission: (MissionPromptReview) -> Void
    let checkSessions: (String?) -> Void
    let onClose: () -> Void
    private var prompt: String {
        get { store.currentDraft.body.text }
        nonmutating set { store.currentDraft.edit(text: newValue) }
    }
    @State private var dictation = RealtimeDictationEngine()
    // Only the visible section may handle Escape or ask to scroll.
    private enum WritingMode { case regular, history, expanded }
    @State private var writingMode: WritingMode = .regular
    private var expanded: Bool { writingMode == .expanded }
    private var showsHistory: Bool { writingMode == .history }
    @State private var selection = IOSPromptEditor.Selection()
    @State private var recordingDraft: CurrentPromptDraft?
    @State private var meetingCapture: MeetingRecording?
    @State private var speechStatus = ""
    @State private var installingSpeech = false
    @State private var recording = MobileRecording()
    @State private var finishingTake: UUID?
    private var microphoneAccess: MobileRecording.Access { store.microphone.access }
    private var askingForAccess: Bool { store.microphone.requesting }
    private var showsMeetingControls: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if store.isPreview { return IOSPreview.microphoneRecovery }
        #endif
        return !store.isPreview
    }
    private var voiceBusy: Bool { recording.id != nil || finishingTake != nil || askingForAccess }
    private var voicePhase: MobileRecording.Phase {
        recording.phase(capturing: dictation.isCapturingAudio, finishing: finishingTake != nil)
    }
    private var livePrompt: Bool { voicePhase == .listening && meetingCapture == nil }
    @State private var sheetActive = true
    @State private var modelAvailable = NativeSpeechBackend.isAvailable()
    private var selectedHostId: String? { store.currentDraft.body.destination?.host }
    private var selectedProject: String? { store.currentDraft.body.destination?.project }
    @State private var sending = false
    @State private var dispatchError: String?
    @State private var returnToTop = 0
    @State private var historyScroll = VaporScrollController()
    @State private var historyFrames = VaporHistoryFrame.defaultValue
    @State private var showsAttachments = false
    @State private var attachmentVisit = UUID()
    @State private var attachmentLoading = false
    @State private var phoneContext: String?
    @State private var pendingReview: Review?
    @State private var pendingRepeat: Review?

    // Switching away and back must not revive a picker or a review. Typing in
    // the same document, however, should not interrupt an attachment import.
    private struct AttachmentScope: Hashable {
        let visit: UUID
        let document: UUID
        let selection: String?
        let host: String?
    }

    private var attachmentScope: AttachmentScope {
        AttachmentScope(visit: attachmentVisit, document: store.currentDraft.editorState.documentID,
                        selection: selectedHostId.map(SessionIdentity.component),
                        host: store.macChoices.host(destination)?.identityKey)
    }

    private struct Review: Identifiable {
        let id = UUID()
        let owner: CurrentPromptDraft
        let scope: AttachmentScope
        let target: CompanionSendTarget
        let revision: UInt64
        let host: String?
        let hostName: String
        let project: String?
        let route: SessionModelPreference
        let context: String?
        let capture: ReviewedCapture?
        let isRepeat: Bool

        var disclosure: String {
            var message = "Cloud Relay sends your prompt to \(hostName) (\(host ?? "")). "
            if capture != nil {
                message += "The host saves the attachment in Vapor files even if launch fails. Other sessions on that host can read it. "
            }
            message += "The session may share this content with Anthropic, OpenAI, or Google when it starts or switches providers. History and trails may keep copies. Removing it cannot recall sent copies."
            return message
        }
    }
    @State private var menus = VaporOverlayCoordinator()

    private var availableProjects: [ProjectInfo] {
        guard let selectedHostId else { return store.state.projects }
        return store.state.projects.filter { SessionIdentity.same($0.hostId, selectedHostId) }
    }

    var body: some View {
        composer
            .preference(key: IOSExpandedWriting.self, value: expanded && returnToList == nil)
            .overlay { VaporMenuOverlayHost(coordinator: menus) }
            .coordinateSpace(name: "vaporPanel")
            .alert("Send this prompt again?", isPresented: Binding(
                get: { pendingRepeat != nil }, set: { if !$0 { pendingRepeat = nil } }
            ), presenting: pendingRepeat) { review in
                Button("Check Sessions") {
                    guard stillCurrent(review) else { return }
                    inspectLaunch()
                }
                Button("Send again", role: .destructive) { reviewAndSend(review) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The original session may already be running. Sending again can start a second session.")
            }
            .alert(item: $pendingReview) { review in
                Alert(title: Text("Share with this session?"), message: Text(verbatim: review.disclosure),
                      primaryButton: .default(Text("Share and send")) { send(review) },
                      secondaryButton: .cancel())
            }
    }

    private var sendFailure: String? {
        dispatchError ?? (!sending && store.launchUnconfirmed ? IOSPoolStore.unconfirmedMessage : nil)
    }

    private var composer: some View {
        VStack(spacing: 0) {
            header
            promptDocument
                .onChange(of: microphoneAccess) { _, access in
                    if recording.shouldInterrupt(for: access) { stopMicrophone(interrupted: true) }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        pendingReview = nil
                        pendingRepeat = nil
                        phoneContext = nil
                        if !recording.mayContinueInBackground { stopMicrophone() }
                        meetingCapture?.draft.flush()
                        store.currentDraft.flush()
                    }
                }
                .onChange(of: ObjectIdentifier(store.currentDraft)) { _, _ in
                    clearPhoneContext()
                    speechStatus = ""
                    stopMicrophone()
                }
                .onChange(of: store.isSignedIn) { _, signedIn in
                    if !signedIn { stopMicrophone() }
                }
                .onDisappear {
                    sheetActive = false
                    stopMicrophone()
                    store.currentDraft.flush()
                }
                .onAppear(perform: openDocument)
                #if DEBUG
                .task { await preparePreview() }
                #endif
        }
    }

    private func openDocument() {
        sheetActive = true
        store.microphone.refresh()
        guard !initializedHost else { return }
        let hosts = store.state.hosts
        let sole = hosts.count == 1 ? hosts.first?.hostId : nil
        store.currentDraft.prepareDestination(host: store.state.selectedHostId ?? sole)
        initializedHost = true
    }

    private var canInspectLaunch: Bool {
        sheetActive && scenePhase == .active && store.launchUnconfirmed &&
            !sending && !voiceBusy && !attachmentLoading && !menus.isMenuOpen && !store.currentDraft.hasMarkedText
    }

    private func inspectLaunch() {
        guard canInspectLaunch else { return }
        guard store.currentDraft.flush() else {
            showDispatchError("Draft recovery is unavailable on this device. Copy your prompt before leaving.")
            return
        }
        sheetActive = false
        endAttachmentVisit()
        // Auto may have picked a different Mac, even one currently offline.
        checkSessions(selectedHostId)
        onClose()
    }

    private func closeComposer() {
        sheetActive = false
        endAttachmentVisit()
        onClose()
    }

    private func dismissOverlay() -> Bool {
        guard menus.isMenuOpen else { return false }
        menus.dismiss()
        return true
    }

    private func didLeaveEditor() {
        guard sheetActive else { return }
        store.currentDraft.flush()
        // On iPad an expanded editor still owns Back after the
        // keyboard leaves. Give the list focus only in the regular view.
        if let returnToList, !expanded { returnToList() }
        else { headerFocused = true }
    }

    private var header: some View {
        IOSSheetHeader(title: "New session", cancelTitle: expanded ? "Back" : "Cancel",
                       onCancel: expanded ? leaveExpanded : closeComposer,
                       destination: expanded && typeSize.isAccessibilitySize ? computerName : nil) {
            let offer = sendOffer
            let send = offer.label
            let primary = VaporAction.primary([(send.action, send.isEnabled)])
            send.button { dispatch(offer) }
                .id(offer.key)
                .accessibilityIdentifier("ios.prompt.send")
                .accessibilityValue(Text(verbatim: offer.destinationLabel))
                .buttonStyle(.ios(primary == send.action ? .primary : .secondary))
        }
        .focusable()
        .focused($headerFocused)
        .onKeyPress(keys: [.escape, .return], phases: .down) { key in
            guard headerFocused, sheetActive, key.modifiers.isEmpty, !menus.isMenuOpen,
                  pendingReview == nil, pendingRepeat == nil, !store.currentDraft.hasMarkedText else { return .ignored }
            if key.key == .return {
                requestPromptFocus = true
                returnToTop += 1
            } else {
                guard !voiceBusy, !attachmentLoading, !sending else { return .ignored }
                if showsAttachments { endAttachmentVisit() }
                else if showsHistory { writingMode = .regular }
                else if expanded { leaveExpanded() }
                else { closeComposer() }
            }
            return .handled
        }
    }

    // A delayed Back from the larger editor cannot dismiss the composer.
    private func leaveExpanded() {
        guard sheetActive, expanded else { return }
        if showsAttachments { endAttachmentVisit() }
        else { setExpanded(false) }
    }

    private func setExpanded(_ expand: Bool) {
        writingMode = expand ? .expanded : .regular
        returnToTop += 1
    }

    private var promptDocument: some View {
        GeometryReader { geometry in
            VaporSmoothScrollView(
                scrollToTopTrigger: returnToTop,
                controller: historyScroll,
                onEmptyClick: expanded ? { focusPromptIfEditable(allowWhileAttachmentsOpen: false) } : nil
            ) {
                documentContent(height: geometry.size.height)
                    .padding(.horizontal, IOSMetric.gutter)
                    .padding(.bottom, IOSMetric.gutter)
                    .padding(.top, tightEditor(in: geometry.size.height) ? IOSHomeStyle.compactGap : IOSMetric.gutter)
                    .coordinateSpace(name: "iosPromptDocument")
                    .onPreferenceChange(VaporHistoryFrame.self) { historyFrames = $0 }
            }
            .onChange(of: Set(historyFrames.keys)) { old, current in
                if let opened = current.subtracting(old).first { revealHistory(opened, in: geometry.size.height) }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                revealHistory(.search, in: geometry.size.height)
            }
        }
        .background(VaporTheme.panelBg)
        .onChange(of: store.macChoices.hosts.map(\.identityKey)) { _, _ in menus.dismiss() }
        .onChange(of: store.macChoices.isCurrent) { _, _ in menus.dismiss() }
        .onChange(of: store.currentDraft.revision) { dispatchError = nil }
        .onChange(of: store.modelPreference) { dispatchError = nil }
        .onChange(of: phoneContext) { dispatchError = nil }
        .onChange(of: store.currentDraft.editorState.documentID) { _, _ in
            clearPhoneContext()
            if showsHistory || expanded { setExpanded(false) }
        }
        .onChange(of: attachmentScope.host) { _, _ in clearPhoneContext() }
        .onChange(of: selectedHostId.map(SessionIdentity.component)) { _, _ in
            menus.dismiss()
        }
    }

    private func documentContent(height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let message = sendFailure {
                Text(verbatim: message).font(IOSType.reading).foregroundStyle(VaporTheme.err)
                    .fixedSize(horizontal: false, vertical: true)
            }
            sharedContent
            editor(height: height)
            if store.currentDraft.storageUnavailable { Text("Draft recovery is unavailable on this device. Copy your prompt before leaving.").font(IOSType.caption) }
            if store.state.subscriptionRequired {
                IOSAccessRecovery(store: store, offersSettings: false)
            } else if !hasOnlineDestination {
                Text(verbatim: destinationHelp)
                    .font(IOSType.caption)
                    .foregroundStyle(VaporTheme.inkMuted)
            }
            if !expanded {
                target
                missionAction
                recentPrompts
            }
        }
    }

    @ViewBuilder private var sharedContent: some View {
        #if DEBUG && targetEnvironment(simulator)
        if store.isPreview, IOSPreviewScenario.sharePhase == .source, let id = IOSPreviewScenario.shareTestID {
            Button("Share sample link") { sharingLink = true }
                .buttonStyle(IOSButtonStyle(variant: .ghost, minimumTouch: IOSMetric.sheetTouch))
                .accessibilityIdentifier("vapor.fixture.share-link")
                .sheet(isPresented: $sharingLink) { SampleLinkSheet(id: id) }
            ShareLink("Share sample text", item: "A note from the share sheet.")
                .buttonStyle(IOSButtonStyle(variant: .ghost, minimumTouch: IOSMetric.sheetTouch))
                .accessibilityIdentifier("vapor.fixture.share-text")
        }
        #endif
        if let inbox = store.promptShareInbox {
            IOSSharedPromptReview(store: store, draft: store.currentDraft, inbox: inbox)
                .id(ObjectIdentifier(store.currentDraft))
        }
        VaporSessionSlot(.composerChips, task: nil)
        VaporSessionSlot(.composerTools, task: nil)
        VaporSessionSlot(.composerTextTransforms, onAction: { action in
            if let transform = ComposerTextTransform(rawValue: action) {
                let replacement = transform.apply(to: prompt)
                if !replacement.utf8.elementsEqual(prompt.utf8) { store.currentDraft.checkpointBeforeReplacement(); prompt = replacement }
            }
        })
    }

    // Let a short keyboard viewport keep its spacing as the editor
    // expands. The same UITextView keeps the selection and native undo.
    private func tightEditor(in height: CGFloat) -> Bool {
        typeSize.isAccessibilitySize && height < 400
    }

    private func promptHeight(in height: CGFloat) -> CGFloat {
        if expanded { return max(IOSHomeStyle.expandedPrompt, height - (store.currentDraft.transcripts.isEmpty ? 224 : 336)) }
        guard sendFailure != nil, !livePrompt else { return 100 }
        // Reserve room for the two-line warning, toolbar, Record row and
        // microphone disclosure. Keep a scrollable two-line editor on short screens.
        return min(100, max(64, height - 240))
    }

    private func editor(height: CGFloat) -> some View {
        let font = VaporAppearanceModel.shared.readingFontName.flatMap { UIFont(name: $0, size: promptSize) }
            ?? .systemFont(ofSize: promptSize)
        let liveInset: CGFloat = livePrompt ? (expanded ? 74 : 42) : 0
        // UITextView has eight points of padding above and below its text.
        let lines = ceil(font.lineHeight * (sendFailure == nil ? 3 : 2)) + 16
        let baseline = typeSize.isAccessibilitySize ? IOSHomeStyle.relaxedPromptLine : IOSHomeStyle.promptLine
        let extraLine = expanded && typeSize.isAccessibilitySize ? ceil(font.lineHeight) : 0
        let minimum = max(baseline, lines) + liveInset + extraLine
        let tight = tightEditor(in: height)
        let gap: CGFloat = tight ? IOSHomeStyle.compactGap : 10
        return VaporFormGroup(verticalInset: tight ? IOSHomeStyle.compactGap : 12, spacing: gap) {
            VStack(alignment: .leading, spacing: gap) {
                editorToolbar
                IOSPromptEditor(selection: selection, font: font, draft: store.currentDraft,
                                requestFocus: $requestPromptFocus, dismissOverlay: dismissOverlay,
                                didLeaveEditor: didLeaveEditor,
                                beforeReplacingDraft: store.currentDraft.checkpointBeforeReplacement, offer: sendOffer,
                                voiceAvailable: modelAvailable && (recording.mode == .hold || (!voiceBusy && microphoneAccess.mayStart)),
                                onVoice: holdMicrophone, onDispatch: dispatch)
                    .id(ObjectIdentifier(store.currentDraft))
                    .padding(.bottom, liveInset)
                    .frame(height: max(minimum, promptHeight(in: height)))
                    .overlay(alignment: .topLeading) {
                        if prompt.isEmpty, !voiceBusy {
                            Text(TranscriptActions.recordingHint)
                                .font(IOSType.reading)
                                .lineSpacing(3)
                                .foregroundStyle(VaporTheme.inkMuted)
                                .padding(.horizontal, 6).padding(.top, 8)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay(alignment: .bottomLeading) {
                        if livePrompt {
                            Text(verbatim: dictation.uncommittedPreview.isEmpty ? "Listening…" :
                                String(dictation.uncommittedPreview.suffix(expanded ? 200 : 90)))
                                .font(IOSType.body).foregroundStyle(VaporTheme.inkMuted)
                                .lineLimit(expanded ? 4 : 2).truncationMode(.head)
                                .padding(.horizontal, 5)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                                .accessibilityIdentifier("vapor.prompt.live")
                        }
                    }
            }
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { focusPromptIfEditable() }
                    .accessibilityHidden(true)
            }
            voiceControls
            if showsMeetingControls {
                MeetingControls(meeting: store.currentDraft.meeting, busy: voiceBusy,
                                recording: meetingCapture != nil && (voicePhase == .preparing || voicePhase == .listening),
                                finishing: meetingCapture != nil && voicePhase == .finishing,
                                canRecord: modelAvailable && microphoneAccess.mayStart,
                                start: { startMicrophone(.handsFree, meeting: store.currentDraft.meeting) },
                                stop: { stopMicrophone() })
            }
            #if DEBUG && targetEnvironment(simulator)
            IOSPreview.microphoneControl(in: store)
            if store.isPreview, IOSPreview.meetingStorage != nil {
                IOSPreview.meetingControls(store.currentDraft.meeting)
            }
            #endif
            if !store.currentDraft.meeting.hasWords && meetingCapture == nil {
                TranscriptActions(draft: store.currentDraft, recording: recording.id ?? finishingTake)
            }
            attachmentOptions
        }
    }

    private func focusPromptIfEditable(allowWhileAttachmentsOpen: Bool = true) {
        guard !voiceBusy, !sending, !attachmentLoading,
              pendingReview == nil, pendingRepeat == nil,
              !menus.isMenuOpen,
              allowWhileAttachmentsOpen || !showsAttachments else { return }
        requestPromptFocus = true
    }

    private var editorToolbar: some View {
        HStack(spacing: 4) {
            IOSIconButton(glyph: showsAttachments ? .close : .add,
                          label: showsAttachments ? "Close attachment options" : "Add attachment") {
                if showsAttachments { endAttachmentVisit() }
                else { showsAttachments = true }
            }
            .accessibilityIdentifier("ios.prompt.attach")
            .accessibilityHint(showsAttachments ? "Keeps the items you added." : "Choose a photo, file, or phone context to review.")
            .disabled(sending || attachmentLoading || (!showsAttachments && phoneContext != nil && store.currentDraft.body.capture != nil))
            if store.launchUnconfirmed && !sending {
                ViewThatFits(in: .horizontal) {
                    Button("Check Sessions", action: inspectLaunch)
                        .buttonStyle(.ios(.secondary))
                        .fixedSize(horizontal: true, vertical: false)
                    IOSIconButton(glyph: VaporSurfaceTab.sessions.glyph, label: "Check Sessions", action: inspectLaunch)
                }
                .disabled(!canInspectLaunch)
                .accessibilityIdentifier("ios.prompt.checkSessions")
                .accessibilityHint("Keeps the draft and opens Sessions without sending another copy.")
            }
            if !typeSize.isAccessibilitySize && !store.launchUnconfirmed {
                Text(verbatim: computerName)
                    .font(IOSType.caption)
                    .foregroundStyle(VaporTheme.inkMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(-1)
                    .accessibilityHidden(true)
                    .privacySensitive()
            } else {
                Spacer(minLength: 0)
            }
            IOSMediaPreviewButton()
                .disabled(voiceBusy)
            Button(expanded ? "Collapse" : "Expand") {
                setExpanded(!expanded)
            }
            .buttonStyle(.ios(.secondary))
            .accessibilityLabel(expanded ? "Collapse prompt" : "Expand prompt")
            .accessibilityHint(expanded ? "Shows the destination and recent prompts." : "Gives this draft more room.")
            .accessibilityIdentifier("vapor.prompt.expand")
        }
    }

    private var target: some View {
        VaporFormGroup("Target") {
            macChooser
            chooser("Project", value: selectedProject ?? "Auto", search: VaporMenuSearch(
                placeholder: "Find a project", emptyText: "No matching projects", items: projectItems
            )) { projectItems("") }
            .disabled(store.currentDraft.body.destination == nil)
            modelChooser
        }
    }

    @ViewBuilder private var macChooser: some View {
        let choices = store.macChoices
        if !choices.hosts.isEmpty {
            let scope = attachmentScope
            let chosen = store.currentDraft.body.destination != nil
            let name = choices.host(selectedHostId)?.name ?? (selectedHostId == nil ? "Auto" : "Unavailable")
            chooser("Computer", value: chosen ? name : "Choose a computer", accessibilityId: "ios.target.mac") {
                [VaporMenuItem(id: "auto", title: "Auto", isSelected: chosen && selectedHostId == nil,
                               accessibilityId: "ios.target.auto") {
                    if sheetActive && scope == attachmentScope { selectDestination(nil) }
                }] +
                choices.hosts.map { host in
                    VaporMenuItem(id: "host:" + host.identityKey, title: host.name,
                                  detail: choices.isCurrent ? (host.online ? nil : "Offline") : "Saved",
                                  isSelected: SessionIdentity.same(selectedHostId, host.hostId),
                                  accessibilityId: "ios.target.host." + host.identityKey) {
                        guard sheetActive, scope == attachmentScope,
                              store.macChoices.host(host.hostId) != nil else { return }
                        selectDestination(host.hostId)
                    }
                }
            }
        }
    }

    private func openModelPicker() {
        guard sheetActive, !menus.isMenuOpen, pendingReview == nil, pendingRepeat == nil,
              !store.currentDraft.hasMarkedText else { return }
        let destination = store.client
        let host = self.destination
        menus.showModelPicker(preference: Binding(get: { store.modelPreference }, set: { store.modelPreference = $0 })) {
            guard !store.isPreview, let host, store.macChoices.permits(host) else { return nil }
            do {
                let meta = try await destination.fetchFeatures(hostId: host)
                guard SessionIdentity.same(host, self.destination), store.macChoices.permits(host),
                      destination.mode == store.client.mode else { return nil }
                return meta?.features.contains("dispatch-model-selection") == true
            } catch { return nil }
        }
    }

    private var modelChooser: some View {
        Button(action: openModelPicker) {
            chooserLabel("Model", value: store.modelPreference.label) {
                if let provider = store.modelPreference.choice.provider {
                    VaporProviderIcon(provider: provider, size: 16, tint: VaporTheme.providerColor(provider))
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.plain)
        .vaporMenuKeys(menus, open: openModelPicker)
        .keyboardShortcut("/", modifiers: .command)
        .accessibilityLabel("Model")
        .accessibilityValue(Text(verbatim: store.modelPreference.label))
        .accessibilityIdentifier("vapor.dispatch.model")
    }

    #if DEBUG
    private func preparePreview() async {
        #if targetEnvironment(simulator)
        if store.isPreview, IOSPreview.microphoneRecovery { modelAvailable = false }
        #endif
        if store.isPreview, IOSPreviewScenario.current == .composerKeyboard {
            for _ in 0..<30 {
                if IOSPreview.keyboardVisible { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            IOSPreview.writeCheckpoint(store, voiceComposerReady: modelAvailable && !canDispatch)
        } else if store.isPreview, IOSPreviewScenario.current == .voiceComposer {
            let ready = modelAvailable && prompt.isEmpty && !voiceBusy && !dictation.isRecording
            IOSPreview.writeCheckpoint(store, voiceComposerReady: ready)
        } else if store.isPreview, IOSPreviewScenario.current == .transcriptDocument {
            writingMode = .expanded
            await IOSPreview.prepareDocument(in: store.currentDraft)
            let segments = store.currentDraft.transcripts
            let summarized = segments.count == 2 && segments.last?.action == .summarize
            let ready = expanded && canDispatch && !dictation.isRecording && summarized && prompt.hasSuffix("Use two bullet points.")
            IOSPreview.writeCheckpoint(store, voiceComposerReady: ready)
        }
    }
    #endif

    // spec[impl list.create-target]
    private var eligibleMission: MissionPromptReview? {
        guard sheetActive, scenePhase == .active, store.isSignedIn, !store.state.subscriptionRequired, !store.updateRequired,
              !sending, !store.isBusy, !store.launchUnconfirmed, pendingReview == nil, pendingRepeat == nil,
              !needsReview, !voiceBusy, !attachmentLoading, !showsAttachments,
              let host = selectedHostId, store.macChoices.permits(host) else { return nil }
        return MissionPromptReview(store.currentDraft, projects: availableProjects)
    }

    @ViewBuilder private var missionAction: some View {
        if let review = eligibleMission {
            let visit = store.accountVisit
            VaporSubmittedPrompt.draftBrief(hasPrompt: true) {
                guard !menus.isMenuOpen, visit == store.accountVisit, review == eligibleMission else { return }
                sheetActive = false
                endAttachmentVisit()
                reviewMission(review)
            }
            .buttonStyle(.ios(.secondary, fill: true))
        }
    }

    private func selectDestination(_ host: String?) {
        guard store.currentDraft.body.destination == nil || !SessionIdentity.same(host, selectedHostId) else { return }
        clearPhoneContext()
        store.currentDraft.setDestination(host: host, project: selectedProject)
    }

    private func endAttachmentVisit() {
        attachmentVisit = UUID()
        showsAttachments = false
        attachmentLoading = false
        pendingReview = nil
        pendingRepeat = nil
    }

    private func clearPhoneContext() {
        dispatchError = nil
        endAttachmentVisit()
        phoneContext = nil
    }

    @ViewBuilder private var attachmentOptions: some View {
        let owner = store.currentDraft
        let scope = attachmentScope
        let current = { owner === store.currentDraft && scope == attachmentScope }
        if showsAttachments || owner.body.capture != nil {
            IOSCapture(draft: owner, loading: Binding(get: { attachmentLoading }, set: {
                if current() { attachmentLoading = $0 }
            }), stillCurrent: { current() && !store.isPreview && !sending })
                .id(scope)
                .disabled(sending || store.isPreview)
        }
        if let phoneContext {
            Text(verbatim: phoneContext).font(IOSType.body).privacySensitive()
            Button("Remove phone context") { self.phoneContext = nil }
                .buttonStyle(.ios(.secondary))
                .disabled(sending)
        } else if showsAttachments {
            IOSPhoneContext(isPreview: store.isPreview, hasDestination: scope.host != nil, stillCurrent: current) { value in
                guard current(), !sending else { return }
                phoneContext = value
                endAttachmentVisit()
            }
            .id(scope)
            .disabled(sending || attachmentLoading)
        }
        if needsReview && destination == nil {
            Text("Choose a computer for this session.").font(IOSType.caption)
        }
    }

    // Keep the search field in view on a short screen. Scrolling through results
    // or receiving a new page does not ask for another reveal.
    private func revealHistory(_ control: VaporHistoryFrame.Control, in height: CGFloat) {
        guard sheetActive, showsHistory, height > 0, let frame = historyFrames[control], !frame.isEmpty else { return }
        let top = frame.minY - IOSMetric.gutter
        historyScroll.reveal(top: top, bottom: min(top + height, frame.maxY + IOSMetric.gutter))
    }

    // spec[impl compose.draft.recover]
    @ViewBuilder private var recentPrompts: some View {
        Button {
            writingMode = showsHistory ? .regular : .history
        } label: {
            HStack {
                Text("Recent prompts").font(IOSType.body)
                Spacer()
                VaporGlyphIcon(glyph: showsHistory ? .chevronDown : .chevronRight, size: IOSMetric.iconSize(.chevronDown))
                    .accessibilityHidden(true)
            }
            .frame(minHeight: IOSMetric.touch)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("ios.prompt.history")
        .accessibilityValue(showsHistory ? "Expanded" : "Collapsed")
        .accessibilityHint("Review saved drafts and past prompts without sending.")
        if showsHistory {
            let owner = store.currentDraft
            let scope = attachmentScope
            VaporDraftHistory(draft: owner, canEdit: {
                sheetActive && showsHistory && !sending && !attachmentLoading && !voiceBusy
                    && owner === store.currentDraft && scope == attachmentScope
            })
            let canBrowse = store.isSignedIn && !store.state.subscriptionRequired
            if canBrowse, let origin = store.macChoices.host(destination)?.hostId {
                let records = store.state.tasks.filter { SessionIdentity.same($0.hostId, origin) }
                VaporComposerHistory(records: records, menus: menus, slot: projectSlot, showsHeading: false)
                    .id(SessionHistoryScope(client: store.client, hostID: origin, hosts: store.state.hosts))
            } else if canBrowse, !store.macChoices.hosts.isEmpty {
                Text("Choose a computer to see its past prompts.").font(IOSType.caption)
            } else if !owner.hasClearedDraft && !owner.canRestoreSubmitted {
                Text("No saved drafts on this device.").font(IOSType.caption)
            }
        }
    }

    private func projectItems(_ query: String) -> [VaporMenuItem] {
        let tasks = store.state.tasks.filter { selectedHostId == nil || SessionIdentity.same($0.hostId, selectedHostId) }
        let rows = ProjectCatalog.choices(projects: availableProjects, recentProjectNames: ProjectCatalog.recentProjectNames(tasks: tasks),
                                          selected: selectedProject, query: query)
        let scope = attachmentScope
        var items = rows.map { row in
            VaporMenuItem(id: "project:" + SessionIdentity.component(row.id), title: row.name,
                          detail: row.detail, isSelected: SessionIdentity.same(row.name, selectedProject)) {
                guard sheetActive, scope == attachmentScope, store.currentDraft.body.destination != nil,
                      availableProjects.contains(where: { SessionIdentity.same($0.name, row.name) }) else { return }
                store.currentDraft.setDestination(host: selectedHostId, project: row.name)
            }
        }
        if query.isEmpty {
            items.insert(VaporMenuItem(id: "auto", title: "Auto", isSelected: selectedProject == nil) {
                guard sheetActive, scope == attachmentScope, store.currentDraft.body.destination != nil else { return }
                store.currentDraft.setDestination(host: selectedHostId, project: nil)
            }, at: 0)
        }
        return items
    }

    private func chooser(_ title: String, value: String, accessibilityId: String? = nil, search: VaporMenuSearch? = nil,
                         items: @escaping () -> [VaporMenuItem]) -> some View {
        VaporMenuTrigger(id: title, coordinator: menus, accessibilityId: accessibilityId, search: search, items: items) { _, _ in
            chooserLabel(title, value: value) { EmptyView() }
        }
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: value))
    }

    private func chooserLabel<Icon: View>(_ title: String, value: String, @ViewBuilder icon: () -> Icon) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: title).fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            icon()
            Text(verbatim: value)
                .foregroundStyle(VaporTheme.inkMuted)
                .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.trailing)
            VaporGlyphIcon(glyph: .chevronDown, size: IOSMetric.iconSize(.chevronDown))
                .fixedSize().accessibilityHidden(true)
        }
        .font(IOSType.body)
        .iosTouchTarget()
    }

    private func installSpeech() async {
        guard !installingSpeech, microphoneAccess.mayStart else { return }
        if store.isPreview {
            #if DEBUG && targetEnvironment(simulator)
            if IOSPreview.microphoneRecovery { modelAvailable = true }
            #endif
            return
        }
        installingSpeech = true
        defer { installingSpeech = false }
        speechStatus = "Downloading speech model…"
        do {
            try await ModelArtifactStore.shared.installDictationModel()
            modelAvailable = true
            speechStatus = "Speech model downloaded."
        } catch { speechStatus = error.companionDescription }
    }

    @State private var initializedHost = false

    private var needsReview: Bool { phoneContext != nil || store.currentDraft.body.capture != nil }
    private var destination: String? {
        selectedHostId ?? (store.state.hosts.count == 1 ? store.state.hosts.first?.hostId : nil)
    }
    private var projectAvailable: Bool { sendTarget.projectAvailable }
    private var modelDestinationHelp: String? {
        destination == nil ? store.modelPreference.relayHostRequirement : nil
    }
    private var hasOnlineDestination: Bool {
        store.currentDraft.body.destination != nil && projectAvailable && modelDestinationHelp == nil &&
            CompanionListPlaceholder.hasOnlineMac(state: store.state, selectedHostId: destination)
    }
    private var destinationHelp: String {
        if store.state.subscriptionRequired { return "Restore access before sending." }
        let choices = store.macChoices
        guard choices.isCurrent else { return "Wait for Vapor to reconnect to your computer." }
        if store.currentDraft.body.destination == nil, !choices.hosts.isEmpty {
            return "Choose a computer or Auto for this draft."
        }
        if choices.hasAmbiguity && choices.hosts.isEmpty { return "Refresh Computers in Settings before sending." }
        if choices.permits(destination) {
            if !projectAvailable { return "Choose an available project or Auto before sending." }
            if let modelDestinationHelp { return modelDestinationHelp }
        }
        return choices.hosts.contains(where: \.online)
            ? "Choose an online computer before sending." : "Start Vapor on your computer before sending."
    }
    private var sendDisabledReason: String? {
        guard hasOnlineDestination else { return destinationHelp }
        if sending || store.isBusy { return "Wait for the current request to finish." }
        if attachmentLoading { return "Wait for the attachment to load." }
        if menus.isMenuOpen { return "Close the menu before sending." }
        if voiceBusy || store.currentDraft.hasUnfinishedSpeech { return "Finish dictation to send this prompt." }
        if store.currentDraft.hasMarkedText { return "Finish editing the current word." }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Write a prompt." }
        if needsReview, destination == nil { return "Choose a computer to review what you’ll share." }
        return nil
    }
    private var canDispatch: Bool { sendDisabledReason == nil }
    private var computerName: String {
        guard store.currentDraft.body.destination != nil else { return "Choose a computer" }
        guard let destination else { return "Auto" }
        return store.macChoices.host(destination)?.name ?? "Unavailable"
    }
    private var destinationLabel: String {
        "Computer \(computerName), project \(selectedProject ?? "Auto"), model \(store.modelPreference.label)"
    }
    private var sendTarget: CompanionSendTarget {
        CompanionSendTarget(account: store.accountVisit, visit: attachmentVisit, host: destination,
                            project: selectedProject, model: store.modelPreference,
                            hosts: store.macChoices.hosts, projects: store.state.projects,
                            hasContext: phoneContext != nil)
    }
    private var sendOffer: IOSPromptOffer {
        IOSPromptOffer(draft: store.currentDraft, sharing: needsReview, target: sendTarget,
                       destinationLabel: destinationLabel, sending: sending, disabledReason: sendDisabledReason)
    }

    private func dispatch(_ offer: IOSPromptOffer) {
        guard offer.accepts(store.currentDraft, sharing: needsReview, target: sendTarget),
              canDispatch, pendingRepeat == nil, pendingReview == nil else { return }
        let review = Review(owner: store.currentDraft, scope: attachmentScope,
                            target: offer.key.target, revision: store.currentDraft.revision,
                            host: destination, hostName: computerName,
                            project: selectedProject, route: store.modelPreference,
                            context: phoneContext, capture: store.currentDraft.body.capture, isRepeat: store.launchUnconfirmed)
        if review.isRepeat { pendingRepeat = review }
        else { reviewAndSend(review) }
    }

    private func reviewAndSend(_ review: Review) {
        guard canDispatch, stillCurrent(review) else { return }
        if needsReview {
            pendingReview = review
        } else {
            send(review)
        }
    }

    private func stillCurrent(_ review: Review) -> Bool {
        sheetActive && scenePhase == .active && store.currentDraft === review.owner
            && review.scope == attachmentScope && review.target == sendTarget
            && review.owner.revision == review.revision && SessionIdentity.same(review.host, destination)
            && projectAvailable && SessionIdentity.same(review.project, selectedProject) && review.route == store.modelPreference
            && SessionIdentity.same(review.context, phoneContext)
    }

    // spec[impl writing.send.draft-only]
    private func showDispatchError(_ message: String) {
        dispatchError = message
        returnToTop += 1
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    private func send(_ review: Review) {
        guard canDispatch, stillCurrent(review) else {
            showDispatchError("The draft or destination changed. Review the session and send again.")
            return
        }
        sending = true
        dispatchError = nil
        let draft = prompt
        Task {
            defer { sending = false }
            if await store.dispatchTask(prompt: draft, project: review.project, hostId: review.host, route: review.route,
                                        capture: review.capture, context: review.context, owner: review.owner, revision: review.revision,
                                        confirmedRepeat: review.isRepeat, stillCurrent: { stillCurrent(review) }) {
                let close = stillCurrent(review)
                guard store.currentDraft === review.owner, !review.owner.hasMarkedText,
                      review.owner.consume(revision: review.revision) else { return }
                if close {
                    clearPhoneContext()
                    onClose()
                }
            } else if stillCurrent(review) {
                showDispatchError(store.errorMessage ?? "Check the session list before sending this prompt again.")
            }
        }
    }

    // spec[impl ui.settings.current] spec[impl ui.settings.confirm]
    @ViewBuilder
    private var voiceControls: some View {
        if voicePhase == .finishing {
            if meetingCapture == nil {
                Text("Finishing dictation…").font(IOSType.meta)
                    .accessibilityIdentifier("vapor.prompt.finishing")
            }
        } else if voicePhase == .idle && askingForAccess {
            Text("Checking microphone access…").font(IOSType.meta)
        } else if voicePhase == .idle && !microphoneAccess.mayStart {
            Text(microphoneAccess.hint).font(IOSType.caption).foregroundStyle(VaporTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("vapor.prompt.microphone.access")
            Button("Open Settings") {
                guard !store.isPreview, let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            }
            .buttonStyle(.ios(.secondary))
            .disabled(store.isPreview)
            .accessibilityIdentifier("vapor.prompt.microphone.settings")
        } else if modelAvailable {
            recordingControls
        } else {
            Button("Download speech model (632 MB)") { Task { await installSpeech() } }
                .buttonStyle(.ios(.secondary, fill: true))
                .disabled(installingSpeech)
                .accessibilityIdentifier("vapor.prompt.model.download")
        }
        if !speechStatus.isEmpty { Text(speechStatus).font(IOSType.caption).foregroundStyle(VaporTheme.ink) }
        if store.currentDraft.hasFailedSpeechSave {
            Button("Retry saving draft") {
                if store.currentDraft.flush() { VaporHaptics.completed() }
                else { VaporHaptics.failed() }
            }.buttonStyle(.ios(.secondary))
        }
        ForEach(store.speechRecoveries) { take in
            if let url = take.recording, take.engine.lastError != nil || !store.currentDraft.hasUndeliveredSpeech {
                ShareLink(item: url) {
                    Label("Save recording from \(take.date.formatted(date: .omitted, time: .shortened))…",
                          systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.ios(.secondary))
                .accessibilityHint("Choose where to save the audio from this recording.")
            }
        }
    }

    @ViewBuilder
    private var recordingControls: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        layout {
            if recording.mode != .handsFree {
                let title = recording.mode == .hold
                    ? (voicePhase == .preparing ? "Preparing…" : "Release to insert")
                    : "Hold to dictate"
                // Keep the gesture on one control as the text changes. Give
                // the full instruction room before the decorative microphone.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        VaporGlyphIcon(glyph: .mic, size: IOSMetric.iconSize(.mic)).accessibilityHidden(true)
                        Text(title)
                    }
                    .fixedSize()
                    Text(title)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(IOSType.meta)
                .foregroundStyle(VaporTheme.ink)
                .frame(maxWidth: .infinity, minHeight: IOSMetric.touch)
                .background(VaporTheme.calloutBg, in: RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous))
                .contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: .infinity, maximumDistance: 40, perform: {}, onPressingChanged: holdMicrophone)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(voicePhase == .preparing ? "Cancel dictation" :
                                    (recording.mode == .hold ? "Stop dictation" : "Hold to dictate"))
                .accessibilityHint(voicePhase == .preparing ? "Waiting for microphone access." :
                                   (recording.mode == .hold ? "Inserts the words in the draft." : "Double-tap to start and again to stop."))
                .accessibilityIdentifier("vapor.prompt.hold")
                .accessibilityAction { holdMicrophone(recording.mode != .hold) }
            }
            if voicePhase == .listening, let start = recording.startedAt {
                VaporVoiceWaveform(levels: dictation.waveformLevels)
                    .accessibilityHidden(true)
                TimelineView(.periodic(from: start, by: 1)) { tick in
                    let elapsed = tick.date.timeIntervalSince(start)
                    Text(SpeechControlWords.clock(elapsed))
                        .font(IOSType.meta).monospacedDigit()
                        .accessibilityLabel("Recording")
                        .accessibilityValue(SpeechControlWords.spokenDuration(elapsed))
                }
            }
            if recording.mode == .handsFree, meetingCapture == nil {
                Spacer(minLength: 0)
                Button(recording.startedAt == nil ? "Cancel" : "Stop") { stopMicrophone() }
                    .buttonStyle(.ios(.destructive))
                    .accessibilityIdentifier("vapor.prompt.stop")
            } else if recording.mode == nil {
                Button { startMicrophone(.handsFree) } label: {
                    HStack(spacing: 7) {
                        Circle().fill(VaporTheme.accent).frame(width: 10, height: 10)
                        Text("Record")
                    }
                }
                .buttonStyle(.ios(.secondary))
                // spec[impl app.notes.transcribe]
                .accessibilityHint("Keeps recording when you lock the screen or switch apps. Tap Stop to finish.")
                .accessibilityIdentifier("vapor.prompt.record")
            }
        }
        if voicePhase == .listening && dictation.lowInputLevel {
            Text(TranscriptActions.lowInputHint)
                .font(VaporFont.reading(11.5)).foregroundStyle(VaporTheme.ink)
        } else if recording.mode != .hold && (meetingCapture == nil || voicePhase == .listening) {
            Text(recording.mode == .handsFree
                 ? (recording.startedAt == nil ? "Waiting for microphone access…" : "Recording continues in other apps until you tap Stop.")
                 : microphoneAccess.hint)
                .font(VaporFont.reading(11.5)).foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func holdMicrophone(_ pressed: Bool) {
        if pressed { startMicrophone(.hold) }
        else if recording.mode == .hold { stopMicrophone() }
    }

    private func startMicrophone(_ mode: MobileRecording.Mode, meeting: MeetingRecording? = nil) {
        guard !store.isPreview, sheetActive, modelAvailable, !voiceBusy, !sending, !menus.isMenuOpen else { return }
        store.microphone.refresh()
        guard microphoneAccess.mayStart,
              let request = recording.request(mode, foreground: scenePhase == .active) else { return }
        speechStatus = ""
        meetingCapture = meeting
        let owner = store.currentDraft
        Task {
            guard recording.id == request else { return }
            guard sheetActive, owner === store.currentDraft, scenePhase == .active else {
                recording.end()
                meetingCapture = nil
                return
            }
            // spec[impl ui.settings.confirm]
            let allowed = await store.microphone.requestOnGesture { await AVAudioApplication.requestRecordPermission() }
            guard recording.id == request else { return }
            guard sheetActive, owner === store.currentDraft,
                  recording.canOpen(request, foreground: UIApplication.shared.applicationState == .active,
                                    granted: allowed, access: microphoneAccess) else {
                recording.end()
                meetingCapture = nil
                if sheetActive, owner === store.currentDraft, microphoneAccess.mayStart {
                    speechStatus = "Start recording again when Vapor is open."
                }
                VaporHaptics.failed()
                return
            }
            var progress = ConfirmedSpeechDraft(id: request)
            dictation = RealtimeDictationEngine(backend: NativeSpeechBackend.current())
            dictation.onTranscriptUpdate = { committed, _ in
                if let meeting { meeting.receive(committed) }
                else { owner.appendSpeech(progress.takeNewWords(from: committed), id: request) }
            }
            dictation.onCaptureLost = {
                guard recording.id == request else { return }
                stopMicrophone(interrupted: true)
            }
            do {
                try dictation.startMicrophoneCapture()
                let began = Date()
                recordingDraft = owner
                if let meeting { meeting.begin(began) }
                else { owner.beginSpeech(request, at: selection.range) }
                VaporHaptics.isRecording = true
                recording.started(at: began)
            } catch {
                dictation.onCaptureLost = nil
                dictation.onTranscriptUpdate = nil
                recording.end()
                meetingCapture = nil
                store.microphone.refresh()
                if microphoneAccess.mayStart { speechStatus = error.companionDescription }
                VaporHaptics.failed()
            }
        }
    }

    private func stopMicrophone(interrupted: Bool = false) {
        guard let id = recording.id else { return }
        let ended = Date()
        let meeting = meetingCapture
        if meeting == nil, let start = recording.startedAt {
            recordingDraft?.recordTiming(MeetingNote.Timing(start: start, end: ended), for: id)
        }
        recording.end()
        guard dictation.isRecording else { meetingCapture = nil; return }
        let finishing = dictation
        let owner = recordingDraft
        recordingDraft = nil
        finishing.onCaptureLost = nil
        if let meeting {
            // Recognition of the last segment can finish after the mic stopped.
            finishing.onTranscriptUpdate = { words, _ in meeting.receive(words, at: ended) }
        }
        finishing.stopCapture()
        VaporHaptics.isRecording = false
        finishingTake = id
        Task {
            await IOSSpeechFinalization.run(finishing) {
                if let meeting {
                    meeting.receive(finishing.committedText, at: ended)
                    return meeting.finish(ended, interrupted: interrupted || finishing.lastError != nil)
                }
                guard let owner else { return false }
                let delivery = finishing.pendingDeliveryID
                return owner.endSpeech(id) { [weak pool = store] in
                    if let delivery, finishing.acknowledgeDelivery(delivery) {
                        pool?.speechRecoveries.removeAll { $0.id == id }
                    }
                }
            }
            finishing.onTranscriptUpdate = nil
            if let meeting, meeting.active { meeting.finish(ended, interrupted: true) }
            meetingCapture = nil
            finishingTake = nil
            guard owner === store.currentDraft else { return }
            let recovery = IOSSpeechRecovery(id: id, engine: finishing)
            if recovery.recording != nil { store.speechRecoveries.append(recovery) }
            guard sheetActive, dictation === finishing else { return }
            if let error = finishing.lastError {
                speechStatus = error
                VaporHaptics.failed()
            } else if finishing.pendingDeliveryID != nil {
                // Marked text can also delay a save. Don't signal success before it commits.
                if store.currentDraft.storageUnavailable { VaporHaptics.failed() }
            } else if interrupted {
                speechStatus = meeting?.interrupted == true ? "" :
                    "Recording stopped after an audio interruption. Review the words captured so far."
                VaporHaptics.failed()
            } else if finishing.committedText.isEmpty {
                speechStatus = "No speech detected. Try recording again."
                VaporHaptics.failed()
            } else {
                speechStatus = ""
                VaporHaptics.completed()
            }
        }
    }
}

// MARK: - Session detail

private extension IOSPoolStore {
    func canDraftMission(from task: TaskRecord) -> Bool {
        guard isSignedIn, !state.subscriptionRequired, selectedTab == .tasks, sessionActivity.isCurrent(task),
              macChoices.permitsMissionSession(task.hostId) else { return false }
        // A Mission pass belongs to its brief already. A stale facet cannot suppress a different row.
        guard task.origin == nil || task.origin == .dispatch, MissionWire.accepts(id: task.id),
              let facet = task.facets["vapor.mission"], let id = facet["mission_id"]?.stringValue,
              MissionWire.accepts(id: id) else { return true }
        return !SessionIdentity.same(facet["run_id"]?.stringValue, task.id)
    }
}

private struct IOSSessionDetail: View {
    let store: IOSPoolStore
    let task: TaskRecord
    let client: VaporClient?
    let hostName: String?
    var projectSlot: Int?
    let missionAccess: PhoneMissionAccess.Schedule?
    let archiveBusy: Bool
    let readingVisible: @MainActor () -> Bool
    let detailVisible: @MainActor () -> Bool
    let onArchive: () -> Void
    let onMission: () -> Void
    let onAnswer: @MainActor (MissionAnswerReview) -> Void

    @State private var copiedSession: String?
    @State private var revealRequest = 0
    @State private var historyShowsHeadline = false
    @State private var highlightingSummary = false
    @State private var input: IOSPairedInput.Invitation?
    @State private var conversationVisible = false
    @State private var conversationScroll = VaporScrollController()
    @State private var reading = NearbyReading.Reader()
    @State private var files = NearbyFilePreview.Reader()
    @Environment(\.conversationShowsBrowser) private var showingBrowser
    @Environment(\.vaporSessionMotionVisible) private var parentVisible
    @Environment(\.scenePhase) private var scene
    @State private var tools = PublicSessionActivity()

    private var mac: String {
        guard let hostName, !hostName.isEmpty, hostName != task.hostId else { return "your computer" }
        return hostName
    }

    private func rex(_ path: String) -> some View {
        let info = "\(mac) / \(path)"
        let copied = SessionIdentity.same(copiedSession, info)
        return IOSActionRow(title: "Rex · " + path, detail: copied ? "Copied" : "Copy") { [visit = store.accountVisit] in
            guard visit == store.accountVisit, store.isSignedIn, !store.state.subscriptionRequired,
                  store.selectedTab == .tasks, store.sessionActivity.isCurrent(task),
                  let row = store.sessionSelection.inspected(in: store.state.filteredTasks),
                  row.hasSameArchiveBinding(as: task), SessionIdentity.same(hostName, store.state.hostName(for: row.hostId)) else { return }
            UIPasteboard.general.string = info
            copiedSession = info
        }
        .accessibilityLabel(copied ? "Copied" : "Copy session info")
        .accessibilityValue(Text(verbatim: info))
    }

    // spec[impl session.timeline.composer]
    var body: some View {
        let subject = FieldSubject(task, mode: store.client.mode, hosts: store.state.hosts)
        let current: @MainActor @Sendable () -> Bool = { [weak store, task, visit = store.accountVisit] in
            guard let store, store.accountVisit == visit, store.isSignedIn, !store.state.subscriptionRequired,
                  !store.updateRequired, store.selectedTab == .tasks, store.sessionActivity.isCurrent(task),
                  store.macChoices.permitsMissionSession(task.hostId),
                  let row = store.sessionSelection.inspected(in: store.state.filteredTasks),
                  PairedQuestionSession(row) == PairedQuestionSession(task) else { return false }
            return FieldSubject(row, mode: store.client.mode, hosts: store.state.hosts) == subject
        }
        IOSReadingTab(reader: reading, files: files, subject: subject, current: current, input: $input,
                      conversationVisible: $conversationVisible) {
            // Apply the reader's flexible frame once. Otherwise the scan button
            // and the conversation each take half the remaining height.
            VStack(spacing: 0) {
                conversation {
                    guard current(), let row = store.sessionSelection.inspected(in: store.state.filteredTasks) else { return false }
                    return row.facets["vapor.mission"] == nil && row.state.isActive && row.state != .launching &&
                        SessionIdentity.same(row.cwd, task.cwd) && SessionIdentity.same(row.project, task.project)
                }
                if let input, store.sessionActivity.isCurrent(task) {
                    // spec[impl session.live.phone]
                    IOSPairedInput.Inline(store: store, invitation: input, reading: reading) {
                        current() && self.input?.id == input.id && input.current()
                    }.id(input.id)
                }
            }
            .environment(\.vaporSessionMotionVisible, parentVisible && conversationVisible && !showingBrowser && readingVisible()
                         && detailVisible() && store.selectedTab == .tasks && !store.updateRequired && !store.state.subscriptionRequired)
        }
        .onChange(of: input?.id) { _, id in
            if reading.pendingEdit?.invitation != id { reading.discardEdit() }
        }
    }

    private func promptSlot(_ slot: VaporSlotId) -> some View {
        VaporSessionSlot(slot, task: task, currentSession: { [weak store, task, detailVisible, visit = store.accountVisit] in
            guard let store, store.accountVisit == visit, store.isSignedIn, !store.updateRequired,
                  store.selectedTab == .tasks, store.navigation.mission == nil,
                  conversationVisible, detailVisible(), store.sessionActivity.isCurrent(task) else { return nil }
            return (store.state, store.sessionSelection)
        }, copyPrompt: { UIPasteboard.general.string = $0 })
    }

    private func conversation(selected: @escaping @MainActor @Sendable () -> Bool) -> some View {
        let display = SessionDisplay(task)
        let current = store.sessionActivity.isCurrent(task)
        let activity = IOSSessionActivity(task, display: display, current: current, mac: mac,
                                          historyShowsHeadline: historyShowsHeadline)
        let hasPrompt = SessionFacts.hasPrompt(task)
        let promptIsTitle = hasPrompt && SessionFacts.distinctPrompt(task, title: display.title) == nil
        let requestFirst = activity.needsYou || !current
        let sample = PublicSessionActivity.Sample(task, current: current && scene == .active)
        // spec[impl session.live.phone] spec[impl session.live.freshness]
        let live = current && client != nil && !highlightingSummary && display.activity == task.headline
        let card = IOSSessionActivityCard(store: store, activity: activity,
                                          sweep: ActivitySweep(task: task, active: live, controller: conversationScroll),
                                          recent: tools.recentTools(for: sample),
                                          switches: scene == .active ? store.sessionActivity.switches(for: task) : [])
        let prompt = VaporSubmittedPrompt(task.prompt, isTitle: promptIsTitle) { UIPasteboard.general.string = $0 }
        return VaporSmoothScrollView(scrollToTopTrigger: revealRequest, controller: conversationScroll) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    if current {
                        VaporSessionSlot(.sessionDetailHeaderVisual, task: task) {
                            VaporProviderBadge(provider: task.provider)
                        }
                    } else {
                        VaporProviderBadge(provider: task.provider)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        if !promptIsTitle {
                            IOSSessionTitle(source: display.titleSource,
                                            request: activity.needsYou ? task.attention : nil)
                        }
                        HStack(spacing: 6) {
                            if !task.project.isEmpty { VaporProjectChip(name: task.project, slot: projectSlot) }
                            if let state = activity.stateLabel {
                                VaporMonoChip(text: state)
                                    .accessibilityIdentifier("ios.session.state")
                            }
                            if let hostName, hostName != task.hostId {
                                VaporHostBadge(name: hostName)
                            }
                        }
                    }
                }
                // A submitted prompt can fill several screens. Keep the verified question by the header.
                .sessionForumQuestion(task: task, client: current ? client : nil, onAnswer: onAnswer)
                .id(store.accountVisit)
                if current && task.state.isActive {
                    // spec[impl session.live.phone]
                    IOSPairedQuestion(store: store, task: task, visit: store.accountVisit)
                        .id(IOSPairedQuestion.Identity(task, visit: store.accountVisit))
                }
                // Move a request above the title without remounting the prompt reader.
                VStack(alignment: .leading, spacing: 8) {
                    if requestFirst {
                        card
                        if let path = activity.rexPath { rex(path) }
                    }
                    if promptIsTitle { prompt }
                    if !requestFirst { card }
                }
                if current, !store.isPreview, let scope = SharedChapterScope(task) {
                    IOSChapterHistory(store: store, task: task, scope: scope, visit: store.accountVisit,
                                      input: $input, reading: reading, files: files, detailVisible: readingVisible)
                        .id(scope).id(store.accountVisit)
                }
                #if DEBUG && targetEnvironment(simulator)
                if current, store.isPreview { IOSPreview.summaryHistory(for: task, store: store, input: $input, reading: reading, files: files) }
                #endif
                if current { VaporSessionSlot(.sessionDetailAttentionCard, task: task) }
                if #available(iOS 26, *), !showingBrowser, !store.isPreview,
                   let pin = store.browserPin(for: task), let host = store.macChoices.host(task.hostId) {
                    IOSTabLauncher(store: store, host: host, task: task)
                        .id(pin)
                }
                promptSlot(.sessionDetailBodyCards)

                if hasPrompt && !promptIsTitle { prompt }
                if !activity.needsYou, let path = activity.rexPath { rex(path) }
                if let location = activity.location {
                    Text(verbatim: location)
                        .fixedSize(horizontal: false, vertical: true)
                        .font(IOSType.meta)
                        .foregroundStyle(VaporTheme.inkMuted)
                        .padding(.horizontal, 4)
                }

                promptSlot(.sessionDetailFooter)
                if let missionAccess, current, !showingBrowser {
                    PhoneSessionMission(task: task, access: missionAccess, current: selected)
                        .buttonStyle(.ios(.secondary))
                        .id(PairedQuestionSession(task))
                }
                // spec[impl ui.action.primary]
                HStack(spacing: 8) {
                    if store.canDraftMission(from: task) {
                        VaporSubmittedPrompt.draftBrief(hasPrompt: hasPrompt, action: onMission)
                    }
                    if current && store.canControlArchive {
                        VaporActionLabel(.archive, target: "session").button(perform: onArchive)
                            .disabled(archiveBusy)
                    }
                }
                .buttonStyle(.ios(.ghost))
            }
            .padding(IOSMetric.gutter)
            .onPreferenceChange(IOSHistoryShowsHeadline.self) { historyShowsHeadline = $0 }
            .onPreferenceChange(SummaryHighlightActive.self) { highlightingSummary = $0 }
        }
        .background(VaporTheme.panelBg)
        .onChange(of: sample, initial: true) { _, next in tools.observe(next) }
        .onChange(of: activity.needsYou ? task.attention : nil) { _, request in
            if request != nil { revealRequest &+= 1 }
        }
    }
}

/// Leave room for the request by default. Use a separate disclosure so
/// opening a link and selecting words never toggle the heading.
// spec[impl markdown.rich.shared] spec[impl session.live.phone]
private struct IOSSessionTitle: View {
    let source: String
    let request: TaskAttention?
    @State private var expanded = false
    @State private var clipped = false

    var body: some View {
        let title = VaporMarkdownPreview(source, size: IOSHomeStyle.reading, role: .prose, selectable: true)
            .fontWeight(.semibold)
            .foregroundStyle(VaporTheme.ink)
        HStack(alignment: .top, spacing: 4) {
            title
                .lineLimit(request != nil && !expanded ? 2 : nil)
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
            if request != nil && (clipped || expanded) {
                IOSIconButton(glyph: expanded ? .chevronDown : .chevronRight,
                              label: expanded ? "Collapse title" : "Show full title") { expanded.toggle() }
                    .accessibilityIdentifier("ios.session.title.disclosure")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if request != nil && !expanded {
                // Measure both heights before the button takes any space. A wider
                // window or shorter title can remove the disclosure again.
                title.lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .background {
                        GeometryReader { visible in
                            let height = visible.size.height
                            title.lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                                .onGeometryChange(for: Bool.self) { $0.size.height > height + 0.5 } action: { clipped = $0 }
                        }
                    }
                    .hidden().allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .onChange(of: request) { _, _ in expanded = false }
        .onChange(of: source) { _, _ in expanded = false }
    }
}

/// Give each request and activity update its own heading and message.
private struct IOSSessionActivityCard: View {
    let store: IOSPoolStore
    let activity: IOSSessionActivity
    let sweep: ActivitySweep
    let recent: [String]
    let switches: [CompanionSessionActivity.Switch]

    var body: some View {
        IOSGroup {
            HStack(spacing: 6) {
                Text(verbatim: activity.heading)
                    .font(IOSType.headline)
                    .foregroundStyle(activity.needsYou ? VaporTheme.warn : VaporTheme.ink)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("ios.activity.heading")
                Spacer(minLength: 0)
                if let updated = activity.updatedAtSecs, updated <= store.nowSecs {
                    let age = VaporTheme.relativeTime(since: updated, nowSecs: store.nowSecs)
                    Text(verbatim: age == "now" ? "Updated now" : "Updated \(age) ago")
                        .font(IOSType.meta).monospacedDigit()
                        .foregroundStyle(VaporTheme.inkMuted)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 8)
            VStack(alignment: .leading, spacing: 8) {
                // spec[impl markdown.rich.shared]
                // A permission describes the exact action the person must review.
                if activity.isQuestion {
                    VaporMarkdown(activity.message)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("ios.activity.question")
                } else {
                    Text(verbatim: activity.message)
                        .font(IOSType.body)
                        .foregroundStyle(VaporTheme.ink)
                        .modifier(SessionSwitchTransition(switching: activity.isSwitching))
                        .modifier(sweep)
                        .accessibilityIdentifier("ios.activity.message")
                }
                if let guidance = activity.guidance {
                    Text(verbatim: guidance)
                        .font(IOSType.caption)
                        .foregroundStyle(VaporTheme.inkMuted)
                        .accessibilityIdentifier("ios.activity.guidance")
                }
                // spec[impl session.activity.thinking-first]
                // The host supplies a public label, never the model's reasoning.
                if !recent.isEmpty {
                    Text(verbatim: "Recent tools · " + recent.joined(separator: " · "))
                        .font(IOSType.caption)
                        .foregroundStyle(VaporTheme.inkMuted)
                        .accessibilityIdentifier("ios.activity.recent")
                }
                ForEach(switches) { change in
                    Text(verbatim: change.label)
                        .font(IOSType.caption)
                        .foregroundStyle(VaporTheme.inkMuted)
                        .accessibilityIdentifier("ios.activity.switch")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
    }
}
