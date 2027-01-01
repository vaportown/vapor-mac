// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import AVFoundation
import AppKit
import SystemConfiguration
import Foundation
import Observation
import VaporMacCore
import VaporML
import VaporUI

private extension VaporClient {
    #if compiler(>=6.2)
    @concurrent
    #endif
    func fetchSessionList() async throws -> PreparedSessionList {
        let tasks = try await fetchTasks()
        try Task.checkCancellation()
        return PreparedSessionList(tasks, collectingPermissionWaits: false)
    }
}

enum VaporNoticeTone: String, Equatable {
    case info
    case error
    case success
    case warning
}

struct VaporNoticeAction: Identifiable {
    let id: String
    let label: String
    let perform: @MainActor () -> Void

    init(id: String? = nil, label: String, perform: @escaping @MainActor () -> Void) {
        self.id = id ?? label
        self.label = label
        self.perform = perform
    }
}

/// A composer on screen, as the speech control sees it.
struct SpeechComposerPresence {
    let token: UUID
    let window: @MainActor () -> SpeechOwnerWindow
}

/// Spoken text for the composer that holds the recording's anchor.
struct SpeechInsertionRequest: Equatable {
    let id = UUID()
    let composer: UUID?
    let text: String
    /// False after a pause by typing: the caret stays where the keystroke put it.
    let movesCaret: Bool
}

struct VaporNotice {
    let tone: VaporNoticeTone
    let message: String
    var primaryAction: VaporNoticeAction? = nil
    var secondaryAction: VaporNoticeAction? = nil
}

@MainActor
@Observable
final class PoolStore {
    struct LocalResetActions {
        let configure: () -> Bool
        let restart: () async -> Int32
        let signIn: (String) -> Void
    }
    static let resetSignInMessage = "Sign in to Claude in Vapor Browser, then retry."
    private static let daemonURLKey = "vapor.daemonURL"
    private static let useCloudRelayKey = "vapor.useCloudRelay"
    private static let cloudRelayURLKey = "vapor.cloudRelayURL"
    #if DEBUG
    private static let allowsCustomRelay = true
    #else
    private static let allowsCustomRelay = false
    #endif

    let summaries: SessionSummaryCache
    let nearbyReading = NearbyReading.Publisher()
    let nearbyFiles = NearbyFilePreview.Publisher()
    let openCodeHandoff = OpenCodeHandoff()
    @ObservationIgnored weak var chapterAccess: SharedChapterAccess?
    let sessionRequests = SessionRequestList()
    let notificationChanges = NotificationChanges()
    let sessionInputs: SessionInputs
    let sessionBrowser = SessionBrowserStore()

    // Keep the last layout with its sessions, including while the window is hidden.
    @ObservationIgnored var sessionArrangement: MainWindowModel.GridArrangement?
    @ObservationIgnored var menuSections: MenuSessionsView.CachedSections?
    @ObservationIgnored var menuPositions = MenuSessionsView.Positions()
    @ObservationIgnored private weak var scrollingMenu: SessionScrollActivity?
    @ObservationIgnored private var deferredMenuRows: Set<String> = []

    func beginMenuScroll(_ activity: SessionScrollActivity) {
        scrollingMenu = activity
    }

    func endMenuScroll(_ activity: SessionScrollActivity) {
        guard scrollingMenu === activity else { return }
        scrollingMenu = nil
        let changed = deferredMenuRows
        deferredMenuRows.removeAll()
        for id in changed { withMutation(keyPath: \.[menuRow: id]) {} }
    }

    // Observe the document once, and activity at the affected menu row.
    // Reading state here would subscribe the entire panel to each edit.
    var menuPresentation: PoolState {
        access(keyPath: \.menuPresentation)
        return _state
    }

    private subscript(menuRow id: String) -> TaskRecord? {
        access(keyPath: \.[menuRow: id])
        return menuSections?.row(id)
    }

    func menuRow(_ initial: TaskRecord) -> TaskRecord {
        // After a full refresh an unchanged input may have lost a previous
        // row override. Observe that boundary even if this view survived it.
        _ = menuPresentation
        return self[menuRow: initial.hostIdentity] ?? initial
    }

    private func refreshMenu() {
        if let cached = menuSections {
            if cached.matches(state) { return }
            if pendingDispatches.isIdle, cached.marksRevision == marks.revision,
               !state.subscriptionRequired, SessionIdentity.same(state.selectedHostId, cached.host),
               let changes = cached.replacements(in: state) {
                // Advance the canonical records immediately. Coalesce only
                // row repaints, never a new request, removal or host change.
                menuSections?.replace(changes, revision: state.sessionListRevision)
                for task in changes {
                    let id = task.hostIdentity
                    if scrollingMenu != nil {
                        deferredMenuRows.insert(id)
                    } else {
                        withMutation(keyPath: \.[menuRow: id]) {}
                    }
                }
                return
            }
        }
        if state.subscriptionRequired || state.tasks.isEmpty { menuPositions = .init() }
        deferredMenuRows.removeAll()
        withMutation(keyPath: \.menuPresentation) { menuSections = nil }
    }

    private func refreshSessionArrangement() {
        guard let arrangement = sessionArrangement else { return }
        let inputs = arrangement.inputs
        guard !state.subscriptionRequired, inputs.host == state.selectedHostId.map({ Data($0.utf8) }) else {
            sessionArrangement = nil
            return
        }
        guard inputs.revision != state.sessionListRevision else { return }
        guard inputs.marksRevision == marks.revision, !inputs.archived || inputs.titleRevision == nil else {
            sessionArrangement = nil
            return
        }
        let current = MainWindowModel.GridInputs(revision: state.sessionListRevision, order: inputs.order, host: inputs.host,
                                                marksRevision: inputs.marksRevision, archived: inputs.archived,
                                                query: inputs.query, titleRevision: inputs.titleRevision)
        if let changed = state.changedSession(since: inputs.revision),
           let old = arrangement.replaceOpenSession(changed, inputs: current) {
            gridInputs?.advance(from: inputs.revision, to: current.revision, replacing: old, with: changed)
            return
        }
        let refreshed = inputs.titleRevision == nil
            ? arrangement.refreshingActivity(state.filteredTasks, lookup: marks.lookup)
            : arrangement.refreshingSearch(state.filteredTasks, lookup: marks.lookup, summaries: summaries)
        guard let refreshed else {
            sessionArrangement = nil
            return
        }
        arrangement.refresh(inputs: current, layout: refreshed)
    }

    // Rows have their own observers. Keep the window and the grid document
    // subscribed to layout, project names and host changes.
    @ObservationIgnored private var gridInputs: GridInputs?

    // A session edit can leave the login rows, host labels, and model choices
    // untouched. Observe those inputs separately from the grid arrangement.
    @ObservationIgnored private var accountInputs: AccountInputs?

    // The Mission and Field readers use the project list independently of
    // session traffic. Holding its buffer also catches a path change between
    // two spellings which compare equal as Swift strings.
    @ObservationIgnored private var projectInputs: [ProjectInfo]?

    var workspaceProjects: [ProjectInfo] {
        access(keyPath: \.workspaceProjects)
        if projectInputs == nil { projectInputs = _state.projects }
        return _state.projects
    }

    nonisolated private static func sharesStorage<T>(_ left: [T], _ right: [T]) -> Bool {
        left.withUnsafeBufferPointer { a in
            right.withUnsafeBufferPointer { b in a.count == b.count && a.baseAddress == b.baseAddress }
        }
    }

    var accountPresentation: PoolState {
        access(keyPath: \.accountPresentation)
        if accountInputs == nil { accountInputs = AccountInputs(_state) }
        return _state
    }

    private struct AccountInputs {
        let accounts: [AccountRecord]
        let leases: [Lease]
        let hosts: [HostSummary]
        let connection: ConnectionState
        let selected: String?
        let subscription: Bool
        let initial: Bool
        let current: Bool

        init(_ state: PoolState) {
            accounts = state.accounts
            leases = state.leases
            hosts = state.hosts
            connection = state.connection
            selected = state.selectedHostId
            subscription = state.subscriptionRequired
            initial = state.hasInitialSnapshot
            current = state.hasCurrentHosts
        }

        func matches(_ state: PoolState) -> Bool {
            PoolStore.sharesStorage(accounts, state.accounts) && PoolStore.sharesStorage(leases, state.leases)
                && PoolStore.sharesStorage(hosts, state.hosts)
                && connection == state.connection && subscription == state.subscriptionRequired
                && initial == state.hasInitialSnapshot && current == state.hasCurrentHosts
                && SessionIdentity.same(selected, state.selectedHostId)
        }
    }

    private struct GridInputs {
        let pool: AccountInputs
        let projects: Set<Data>
        private let claims: Set<MissionClaim>
        private var revision: SessionListRevision

        // spec[impl mission.grid.section]
        // A change of owner can move a live session onto or off a Mission
        // without changing its position in the underlying session list.
        private struct MissionClaim: Hashable {
            let session: String
            let terminal: Bool
            let mission: Data?
            let run: Data?

            init?(_ task: TaskRecord) {
                guard task.state.isActive else { return nil }
                let claim = task.facets["vapor.mission"]
                guard task.isTerminalSession || claim != nil else { return nil }
                session = task.hostIdentity
                terminal = task.isTerminalSession
                mission = claim?["mission_id"]?.stringValue.map { Data($0.utf8) }
                run = claim?["run_id"]?.stringValue.map { Data($0.utf8) }
            }
        }

        init(_ state: PoolState) {
            pool = AccountInputs(state)
            projects = Set(state.tasks.map { Data($0.project.utf8) })
            claims = Set(state.tasks.compactMap(MissionClaim.init))
            revision = state.sessionListRevision
        }

        // spec[impl session.grid.scale] spec[impl mission.grid.section]
        // replaceOpenSession checked the project spelling and the row's identity.
        // Reuse the two sets only when this edit also keeps the same owner.
        mutating func advance(from base: SessionListRevision, to next: SessionListRevision,
                              replacing old: TaskRecord, with task: TaskRecord) {
            guard revision == base, MissionClaim(old) == MissionClaim(task) else { return }
            revision = next
        }

        @MainActor mutating func matches(_ state: PoolState) -> Bool {
            guard pool.matches(state) else { return false }
            if revision == state.sessionListRevision { return true }
            #if DEBUG
            SessionGridMeasurement.active?.membershipScans += 1
            #endif
            guard projects == Set(state.tasks.map { Data($0.project.utf8) }),
                  claims == Set(state.tasks.compactMap(MissionClaim.init)) else { return false }
            revision = state.sessionListRevision
            return true
        }
    }

    // The title strip and the reader use the latest row, even when the
    // grid has deferred painting an activity change. Keep just one comparison
    // record. If windows read different rows, wake both on the next update.
    @ObservationIgnored private var panelRead: PanelRead?
    private enum PanelRead {
        case one(TaskRecord, SessionListRevision)
        case several
    }

    func panelTask(_ id: String) -> TaskRecord? {
        let current = gridPresentation
        guard let row = current.filteredTasks.first(where: { $0.hostIdentity == id }) else {
            // A missing session can reappear while its panel is settling.
            access(keyPath: \.state)
            return nil
        }
        access(keyPath: \.panelRead)
        switch panelRead {
        case nil: panelRead = .one(row, current.sessionListRevision)
        case .one(let other, _) where other.hostIdentity == id: break
        default: panelRead = .several
        }
        return row
    }

    private func refreshPanelRead() {
        guard let panelRead else { return }
        if case let .one(old, revision) = panelRead {
            guard revision != state.sessionListRevision else { return }
            let id = old.hostIdentity
            let unchanged: Bool
            if let edit = state.changedSession(since: revision) {
                unchanged = edit.hostIdentity != id
            } else {
                unchanged = state.filteredTasks.first { $0.hostIdentity == id }?.sameSurfaceRecord(as: old) == true
            }
            if unchanged {
                self.panelRead = .one(old, state.sessionListRevision)
                return
            }
        }
        withMutation(keyPath: \.panelRead) { self.panelRead = nil }
    }

    var gridPresentation: PoolState {
        access(keyPath: \.gridPresentation)
        if gridInputs == nil && _state.tasks.count <= SessionGridLayout.retainedRowLimit { gridInputs = GridInputs(_state) }
        return _state
    }

    private func updateGridInputs(previous: MainWindowModel.GridArrangement?) {
        // spec[impl session.grid.scale]
        // A retained arrangement already verified the order of each section.
        // Only the changed cells need a redraw.
        // Advance the hidden rows even when a prior change already
        // invalidated the document and the view hasn't read it again.
        if let previous, previous === sessionArrangement,
           previous.updateHiddenRows(state.tasks), gridInputs?.matches(state) == true {
            refreshPanelRead()
            return
        }
        // Every panel also observes its host, membership and access here.
        panelRead = nil
        withMutation(keyPath: \.gridPresentation) { gridInputs = nil }
    }

    var state = PoolState() {
        didSet {
            refreshMenu()
            if state.tasks.isEmpty || state.subscriptionRequired { VaporAppCoreBridge.shared.discardSessionProjections() }
            if state.subscriptionRequired, wakeHosts != nil { invalidateConnection() }
            invalidateForumIfNeeded()
            // Marks made on this Mac record its host, so they never match another Mac's
            // session with the same id. Only the local daemon says which host is this Mac.
            if connectionMode.isLocalLoopback, state.hosts.count == 1,
               !SessionIdentity.same(marks.localHostId, state.hosts[0].hostId) {
                marks.localHostId = state.hosts[0].hostId
            }
            if let accountInputs, !accountInputs.matches(state) {
                withMutation(keyPath: \.accountPresentation) { self.accountInputs = nil }
            }
            if let projectInputs, !Self.sharesStorage(projectInputs, state.projects) {
                withMutation(keyPath: \.workspaceProjects) { self.projectInputs = nil }
            }
            let previous = sessionArrangement
            refreshSessionArrangement()
            updateGridInputs(previous: previous)
            // A dispatched session can arrive by event or refresh before its HTTP reply:
            // link it to its queued row right away so the two never show side by side.
            // Free once dispatched sessions are done, and never reads `oldValue`, which
            // would copy the state on every change.
            reconcileDispatches()
            refreshSessionApprovalHost()
            reconcileCompletionAlerts()
            summaries.update(store: self)
        }
    }
    /// The session list was loaded on the connection in use. Until then nothing is known
    /// about which sessions exist: a prompt records no listed sessions, no session is
    /// taken for an unanswered prompt, and no row says that no session opened.
    private(set) var selectionNeedsSessionList = false {
        didSet { if selectionNeedsSessionList != oldValue { refreshSessionApprovalHost() } }
    }
    // A host can disappear and return between two renders. Retire the old control
    // without invalidating a pending read for every unrelated session event.
    // spec[impl approval-request.policy.scoped]
    @ObservationIgnored private var sessionApprovalHost: String?
    private(set) var sessionApprovalRevision: UInt64 = 0
    private(set) var sessionMissionHost: String?
    private(set) var sessionMissionRevision: UInt64 = 0
    private(set) var supportsSessionInput = false
    // Observed by the composer. Session headlines must not invalidate it.
    private(set) var confirmedNotesHost: String?
    private(set) var confirmedNoteLibrary: MeetingNoteLibrary.Connection?

    /// Only the named, online Mac on the default connection can confirm a local policy.
    var confirmedApprovalHost: String? {
        let state = accountPresentation
        guard allowConnections, sessionsCurrent, !selectionNeedsSessionList, state.hasCurrentHosts,
              connectionMode == .local(.defaultLocal), let host = daemonFeatures?.host,
              !host.isEmpty, host.utf8.prefix(257).count <= 256, state.hosts.count == 1,
              state.hosts[0].online, state.hosts[0].hostId.utf8.elementsEqual(host.utf8),
              state.selectedHostId.map({ $0.utf8.elementsEqual(host.utf8) }) ?? true else { return nil }
        return host
    }

    private func refreshSessionApprovalHost() {
        notificationChanges.checkAccess()
        if let chapterAccess {
            if confirmedApprovalHost == nil || daemonFeatures?.features.contains("history-chapters-v1") != true {
                chapterAccess.revoke()
            } else {
                chapterAccess.observe(state)
            }
        }
        let notesHost = !state.subscriptionRequired && daemonFeatures?.features.contains("notes-v1") == true
            && daemonFeatures?.features.contains("conversation-panel-v1") == true ? confirmedApprovalHost : nil
        if !SessionIdentity.same(confirmedNotesHost, notesHost) { confirmedNotesHost = notesHost }
        let library = notesHost.flatMap { host in
            daemonFeatures?.features.contains("notes-library-v1") == true
                ? MeetingNoteLibrary.Connection(host: host, generation: connectionGeneration) : nil
        }
        if confirmedNoteLibrary != library { confirmedNoteLibrary = library }
        // A withdrawn and restored feature can coalesce into one window update.
        // Its invalidation must not disrupt ordinary replies or approval controls.
        let keepHost = !state.subscriptionRequired && daemonFeatures?.features.contains(SessionMissionTarget.feature) == true
            ? confirmedApprovalHost : nil
        if !SessionIdentity.same(sessionMissionHost, keepHost) {
            sessionMissionHost = keepHost
            sessionMissionRevision &+= 1
        }
        let supported = daemonFeatures?.features.contains(SessionApprovalMount.feature) == true
        let host = supported ? confirmedApprovalHost : nil
        let input = host != nil && !state.subscriptionRequired
            && daemonFeatures?.features.contains(SessionInput.feature) == true
        if !SessionIdentity.same(host, sessionApprovalHost) || supportsSessionInput != input {
            sessionApprovalHost = host
            supportsSessionInput = input
            sessionApprovalRevision &+= 1
            sessionInputs.invalidate()
        }
        if input || state.subscriptionRequired { sessionInputs.retainActive(in: state) }
    }

    var sessionsLoaded = false {
        didSet {
            guard sessionsLoaded != oldValue else { return }
            if !sessionsLoaded {
                focusRequests &+= 1
                retainedNeedsYou = nil
            }
            reconcileDispatches()
            refreshSessionApprovalHost()
            reconcileCompletionAlerts()
            summaries.update(store: self)
        }
    }
    /// Prompts sent but not yet answered, listed as "Queued" the moment they are sent.
    var pendingDispatches = PendingDispatchLedger() {
        didSet {
            // A settled prompt can leave a new row key even with an empty queue.
            menuSections = nil
            keepUnsettledDispatches()
        }
    }
    /// Keeps prompts with no session yet across a relaunch.
    @ObservationIgnored private let dispatchFile: PendingDispatchStore
    @ObservationIgnored private let runModelCLI: ForumSessionTarget.CLIRunner
    @ObservationIgnored private var keptDispatches: [PendingDispatch] = []
    var workspacePageHandoff: WorkspacePageHandoff?
    private(set) var currentDraft = CurrentPromptDraft()
    @ObservationIgnored private let draftScopes = ActiveDraftScopes()
    @ObservationIgnored private let currentDraftURL: URL?
    @ObservationIgnored private var currentDraftMode: RelayConnectionMode?
    // A different endpoint can save a new draft to the same local file, even if
    // an editor keeps the original draft alive until its connection returns.
    @ObservationIgnored private var draftScopeRevision: UInt64 = 0
    var dispatchPrompt: String {
        get { currentDraft.body.text }
        set { currentDraft.edit(text: newValue) }
    }
    /// Files, images and long pasted text attached to the prompt being written.
    var composerAttachments: [ComposerAttachment] {
        get { currentDraft.body.attachments }
        set { currentDraft.edit(attachments: newValue) }
    }

    /// One drop can deliver several files while the person keeps typing. A send,
    /// recovery, or change of destination ends that document's claim to them.
    struct AttachmentTarget: Equatable {
        let scope: UInt64
        let document: UUID
        let host: Data?
    }

    /// The values a session update can change in the prompt. A drop, file
    /// chooser, or send checks the live destination before acting.
    struct PromptRoute: Equatable {
        let connected: Bool
        let reachable: Bool
        let model: SendModel
        let scope: UInt64
        let host: Data?
    }

    var promptRoute: PromptRoute {
        let host = dispatchHost
        return PromptRoute(connected: isConnected, reachable: !connectionMode.isCloudRelay || canRouteToMac(host),
                           model: sendModel, scope: draftScopeRevision, host: host.map { Data($0.utf8) })
    }

    var attachmentTarget: AttachmentTarget { attachmentTarget(for: promptRoute) }

    func attachmentTarget(for route: PromptRoute) -> AttachmentTarget {
        AttachmentTarget(scope: route.scope, document: currentDraft.editorState.documentID, host: route.host)
    }

    static let remoteAttachmentNotice = "Attachments need a daemon on this Mac. Connect to this Mac or remove the files."

    // A current empty list means no Macs are online. A list saved before
    // reconnecting cannot rule out automatic placement by the relay.
    private var allMacsOffline: Bool {
        let state = accountPresentation
        return state.hasCurrentHosts && !state.hosts.contains(where: \.online)
    }
    private static let offlineNotice = "Open Vapor on a Mac before sending."

    private func canRouteToMac(_ target: String?) -> Bool {
        guard let target else { return !allMacsOffline }
        return accountPresentation.uniqueHost(target)?.online == true
    }

    var destinationProblem: String? { destinationProblem(for: promptRoute) }

    func relayDestinationProblem(for route: PromptRoute) -> String? {
        if !route.reachable {
            return route.host == nil || allMacsOffline ? Self.offlineNotice
                : "Wait for the selected Mac to reconnect or choose another Mac."
        }
        // File prompts discover this Mac before negotiating the model.
        guard route.connected, route.host == nil, route.model.route?.relayHostRequirement != nil,
              connectionMode.isCloudRelay, composerAttachments.isEmpty else { return nil }
        return accountPresentation.currentMacChoices.contains(where: \.online)
            ? "Choose a Mac in the menu bar or use Auto with Ultra off."
            : "Use Auto with Ultra off or reconnect a Mac."
    }

    func destinationProblem(for route: PromptRoute) -> String? {
        if let issue = relayDestinationProblem(for: route) { return issue }
        guard !composerAttachments.isEmpty else { return nil }
        switch connectionMode {
        case .local(let host): return host.isLocalLoopback ? nil : Self.remoteAttachmentNotice
        case .cloudRelay: return endpoint.isLocalLoopback ? nil : Self.remoteAttachmentNotice
        }
    }

    /// A relay can only forward file paths back to the Mac that owns them.
    private func localAttachmentHost() async -> String? {
        let local = endpoint
        guard local.isLocalLoopback else { return nil }
        let reader = VaporClient(mode: .local(local), session: session, useNativeTransport: useNativeTransport)
        guard let hosts = try? await reader.fetchHosts(), hosts.count == 1,
              let host = hosts.first, host.online, !host.hostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              state.uniqueHost(host.hostId)?.online == true else { return nil }
        return host.hostId
    }

    /// Bumped to ask the prompt field to take keyboard focus.
    var promptFocusRequest = 0
    @ObservationIgnored private var handledPromptFocus = 0

    /// Home and the main window share one draft. A remount, including a return
    /// from compact detail, must not replay another editor's request.
    func takePromptFocus(_ request: Int, menu: Bool) -> Bool {
        guard request == promptFocusRequest, request != handledPromptFocus, menu == isPopoverOpen else { return false }
        handledPromptFocus = request
        return true
    }

    func cancelPromptFocus() { handledPromptFocus = promptFocusRequest }

    /// A system file chooser is open: the panel must stay up while the person uses it.
    var attachmentChooser: NSOpenPanel?
    var isChoosingFiles: Bool { attachmentChooser != nil || localChat.chooser != nil }
    @ObservationIgnored private var providerChoiceRevision: UInt64 = 0
    /// A targeted action such as “New session with this account” retains its provider.
    var selectedProvider: ProviderKind? {
        // Choosing the same provider again can start a different draft.
        didSet { providerChoiceRevision &+= 1 }
    }
    @ObservationIgnored private let modelDefaults: UserDefaults?
    @ObservationIgnored let identityDefaults: UserDefaults
    var modelPreference: SessionModelPreference {
        didSet {
            selectedProvider = nil
            if let modelDefaults { modelPreference.save(in: modelDefaults) }
        }
    }
    var shouldFocusPrompt = false
    var isInlineAddExpanded = false
    var harnessLogin: HarnessLoginState = .idle
    @ObservationIgnored var harnessLoginConfiguration: HarnessLoginRunner.Configuration = .live
    @ObservationIgnored private var harnessLoginRunner: HarnessLoginRunner?
    @ObservationIgnored private var harnessLoginOperation: UUID?
    @ObservationIgnored private var harnessLoginFinalizeTask: Task<Void, Never>?
    @ObservationIgnored private var harnessLoginHomeDirectory: String = NSHomeDirectory()
    /// Recent needs the local day boundary. Only the clocks on individual
    /// rows need to observe every tick.
    private(set) var startOfTodaySecs = PoolStore.startOfDay(Date())
    var nowSecs: UInt64 = UInt64(Date().timeIntervalSince1970) {
        didSet {
            let day = Self.startOfDay(Date(timeIntervalSince1970: TimeInterval(nowSecs)))
            if day != startOfTodaySecs { startOfTodaySecs = day }
        }
    }

    private static func startOfDay(_ date: Date) -> UInt64 {
        UInt64(max(0, Calendar.current.startOfDay(for: date).timeIntervalSince1970))
    }

    @ObservationIgnored private let notificationDelivery: any SessionNotificationDelivering
    @ObservationIgnored private var reminders = NeedsYouReminders()
    @ObservationIgnored private var reminderTask: Task<Void, Never>?
    /// A full listing establishes which older notifications this connection can reconcile.
    @ObservationIgnored private var retainedNeedsYou: NeedsYouNotificationSnapshot?
    @ObservationIgnored private var readingNotificationInventory = false
    var isBusy = false
    var isSyncingUsage = false
    var errorMessage: String? {
        didSet {
            if let errorMessage, !errorMessage.isEmpty {
                if notice?.message != errorMessage {
                    notice = VaporNotice(tone: .error, message: errorMessage)
                }
            } else if notice?.tone == .error {
                notice = nil
            }
        }
    }
    var notice: VaporNotice?
    var accountInventory: ImportAccountsResponse?
    var accountDiscoveryRevision = 0
    var accountSyncOperation: UUID?
    var verifyingAccount: String?
    private var verificationOperation: UUID?
    private var autoDiscoveryAttempted = false
    private let discoveryDefaultsKey = "vapor.localAccountDiscovery.v1"
    private var previousPoolMode: RelayConnectionMode?
    var localDaemonPath: String?
    var localBrowserPath: String?
    var localClaudeResetPath: String?
    var daemonVersion: String? {
        didSet { if daemonVersion != oldValue { refreshDaemonFeatures() } }
    }
    /// The local daemon's `/v2/meta` features, nil for a daemon too old to serve it.
    let promptHistoryImport = PromptHistoryImport()
    var daemonFeatures: DaemonFeatures? {
        didSet {
            refreshSessionApprovalHost()
            reconcileCompletionAlerts()
            summaries.update(store: self)
        }
    }
    private(set) var daemonFeaturesTask: Task<Void, Never>?
    @ObservationIgnored private var featureHost: String?
    private enum FeatureRead { case idle, reading, missed }
    @ObservationIgnored private var featureRead = FeatureRead.idle
    var browserStatus: BrowserStatus = .notInstalled
    var isOpeningBrowser = false
    /// Where Rex is installed on this Mac, refreshed when the panel opens and after an install.
    var rexAppURL: URL?
    /// Finds Rex on this Mac. Tests and mock daemons replace it.
    let locateRex: () -> URL?
    /// Brings Rex forward. Tests replace it.
    @ObservationIgnored private let rexPresenter: RexPresenter
    @ObservationIgnored var featureReporter: @MainActor () -> @MainActor (TelemetryFeature) -> Void = {
        TelemetryController.shared.featureReporter()
    }
    @ObservationIgnored private var dictationReporter: (@MainActor (TelemetryFeature) -> Void)?
    /// Counts the requests to open a session in Rex. Only the latest one's answer acts.
    @ObservationIgnored private var focusRequests = 0
    var rexInstallPhase: RexInstallPhase = .idle
    var isSetupHidden: Bool {
        didSet { if allowConnections { UserDefaults.standard.set(isSetupHidden, forKey: Self.setupHiddenKey) } }
    }
    static let setupHiddenKey = "vapor.setup.hidden"

    // MARK: - Vapor Cloud Relay (`vapor.town`) State
    var useCloudRelay: Bool {
        didSet {
            if oldValue != useCloudRelay { invalidateConnection() }
            if !hasDaemonURLEnvOverride {
                UserDefaults.standard.set(useCloudRelay, forKey: Self.useCloudRelayKey)
            }
            refreshSessionApprovalHost()
            refreshDraftScope()
        }
    }
    var cloudRelayURLString: String {
        didSet {
            if oldValue != cloudRelayURLString { invalidateConnection() }
            UserDefaults.standard.set(cloudRelayURLString, forKey: Self.cloudRelayURLKey)
            refreshDraftScope()
        }
    }
    private var spacesVisit = UUID()
    var spacesAccount: SpacesAccount? {
        guard allowConnections, !hasDaemonURLEnvOverride, isSignedInToCloud else { return nil }
        return SpacesAccount(visit: spacesVisit) { [weak self, spacesVisit] in
            guard let self, self.spacesVisit == spacesVisit else { return nil }
            return self.cloudToken
        }
    }

    var cloudToken: String? {
        didSet {
            if !SessionIdentity.same(oldValue, cloudToken) {
                spacesVisit = UUID()
                invalidateConnection()
            }
            refreshSessionApprovalHost()
            refreshDraftScope()
        }
    }
    var cloudBilling: CloudBillingStatus?
    @ObservationIgnored private var awaitingPortalReturn = false
    var cloudAuthSession: DeviceAuthStartResponse?
    var isSigningInToCloud = false
    var isLinkingCloudHost = false
    var cloudHostLinkError: String?
    private var pendingCloudHostId: String?

    var isSignedInToCloud: Bool {
        guard let cloudToken else { return false }
        return !cloudToken.isEmpty
    }

    /// Only the send that started during this visit can return the menu to Sessions.
    @ObservationIgnored private var menuHistoryVisit: UInt64 = 0
    var browsingPromptHistory = false {
        didSet { if !browsingPromptHistory { menuHistoryVisit &+= 1 } }
    }

    func browsePromptHistory() {
        menuHistoryVisit &+= 1
        browsingPromptHistory = true
    }

    // AppKit can keep the hidden view tree mounted. A close and reopen may
    // coalesce into one SwiftUI update, so remember the end of each visit.
    private(set) var menuToolVisit: UInt64 = 0
    private(set) var windowToolVisit: UInt64 = 0

    var isPopoverOpen = false {
        didSet {
            if !isPopoverOpen {
                if oldValue { menuToolVisit &+= 1 }
                browsingPromptHistory = false
                sessionInputs.expanded = nil
            }
            NotificationManager.shared.isPopoverOpen = isPopoverOpen
            surfaceVisibilityChanged(opened: isPopoverOpen)
        }
    }

    var isOnboardingOpen = false

    /// The main window is on screen. Like the open panel it keeps the clock and the lists
    /// fresh, but it does not silence notifications: the window may be behind other apps.
    var isMainWindowOpen = false {
        didSet {
            guard isMainWindowOpen != oldValue else { return }
            if !isMainWindowOpen {
                windowToolVisit &+= 1
                chapterAccess?.revoke()
            }
            surfaceVisibilityChanged(opened: isMainWindowOpen)
        }
    }

    /// A send can finish between a picker change and the next frame. The window
    /// follows only the queued row on its original connection and Mac.
    struct DispatchSelection: Equatable {
        let connection: String
        let row: String
        let session: String
    }
    private(set) var lastDispatch: DispatchSelection?

    /// Extensions the daemon has loaded, for Settings. `nil` until first asked for.
    var plugins: [PluginInfo]?
    var pluginsError: String?
    var isLoadingPlugins = false

    // MARK: - `@vapor/forum` Workspace & Hold-to-Speak Live Dictation State
    // Leaving the page keeps replies in memory only for this Forum connection.
    private(set) var forumDrafts = ForumDrafts()
    var forumSnapshot = ForumSnapshot()
    var forumStarts: [String: ForumStart] = [:]
    var selectedForumThreadId: String?
    var forumFilter = ""
    private enum DictationPermission: Equatable {
        case checking(UUID)
        case asking(UUID)

        var awaitingAlert: Bool {
            if case .asking = self { return true }
            return false
        }
    }
    @ObservationIgnored private var dictationPending: DictationPermission?
    private var installingSpeech = false
    /// The speech control's state, shared by every composer over the one draft.
    private(set) var speech = SpeechControl()
    /// Spoken text waiting for the composer that started the recording to insert it.
    private(set) var speechInsertion: SpeechInsertionRequest?
    /// The newest words while listening, shown as a caption under the prompt.
    var dictationPreviewText = ""
    var dictationLevelLow: Bool { speechCapture?.lowInputLevel == true }
    var dictationLevels: [Float] { speechCapture?.levels ?? [] }
    /// True while the control listens or the audio input is held. The menu bar mark follows it.
    private(set) var isMicrophoneOpen = false
    @ObservationIgnored var onMicrophoneOpenChange: ((Bool) -> Void)?
    /// Whether dictation holds an update's relaunch changed (see `dictationHoldsRelaunch`).
    @ObservationIgnored var onDictationHoldChange: ((Bool) -> Void)?
    @ObservationIgnored private var reportedDictationHold = false
    /// Sends asked for by speech that have not finished yet.
    @ObservationIgnored private var speechSendsInFlight = 0
    /// Where the draft is kept across an update's relaunch; nil keeps nothing.
    @ObservationIgnored private let relaunchDraftURL: URL?
    /// This build (`CFBundleVersion`): a kept draft comes back only from another.
    @ObservationIgnored private let appBuild: String
    /// The composer that holds the recording's anchor.
    @ObservationIgnored private(set) var speechComposerID: UUID?
    /// Composers on screen, each with a check that its window is the key window.
    @ObservationIgnored private var speechComposers: [UUID: SpeechComposerPresence] = [:]
    /// The composer a press came from while another one was listening: listening pauses
    /// there first, then resumes here.
    @ObservationIgnored private var speechResumeIn: UUID?
    @ObservationIgnored private var speechFinishing: Task<Void, Never>?
    /// Keep the original destination through recognition, editor insertion, and the queued send.
    private struct SpeechDestination: Equatable {
        let mode: RelayConnectionMode
        let host: String?
        let draft: ObjectIdentifier

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.mode == rhs.mode && SessionIdentity.same(lhs.host, rhs.host) && lhs.draft == rhs.draft
        }
    }
    private var dispatchHost: String? {
        // The destination depends on the Mac list and filter. Recomputing
        // it on progress updates lays out the entire prompt editor.
        let state = accountPresentation
        return state.selectedHostId ?? (state.hosts.count == 1 ? state.hosts[0].hostId : nil)
    }
    private var speechDestination: SpeechDestination {
        SpeechDestination(mode: connectionMode, host: dispatchHost, draft: ObjectIdentifier(currentDraft))
    }
    /// Pin the effective choice at Send, even if recognition is still finishing.
    /// Changing the model while recording is allowed until that point.
    struct SendModel: Equatable {
        let provider: ProviderKind?
        let route: SessionModelPreference?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.provider == rhs.provider && SessionIdentity.same(lhs.provider?.rawValue, rhs.provider?.rawValue)
                && lhs.route == rhs.route
        }
    }
    private var sendModel: SendModel {
        SendModel(provider: selectedProvider, route: selectedProvider == nil ? modelPreference : nil)
    }
    private struct SendTarget {
        let destination: SpeechDestination
        let model: SendModel
    }
    private var sendTarget: SendTarget {
        SendTarget(destination: speechDestination, model: sendModel)
    }
    private struct SpeechSave {
        let target: SpeechDestination
        let acknowledge: (@MainActor () -> Void)?
    }
    @ObservationIgnored private var pendingSpeechSaves: [SpeechSave] = []
    @ObservationIgnored private var pendingSpeechSend: (target: SendTarget, revision: UInt64)?
    @ObservationIgnored private var speechCapture: SpeechCapture?
    @ObservationIgnored private var speechCaptureID: UUID?
    @ObservationIgnored private var speechCaptureOwner: CurrentPromptDraft?
    @ObservationIgnored private var speechCaptureTarget: SpeechDestination?
    @ObservationIgnored private var heldSpeech = ConfirmedSpeechDraft()
    @ObservationIgnored private var captureBegan: Date?
    @ObservationIgnored private var capturedTime: MeetingNote.Timing?
    private(set) var meetingCapture: MeetingRecording?

    /// The input can close before the recognizer returns the last words.
    var finishingMeeting: Bool {
        meetingCapture != nil && speech.phase == .processing && !isMicrophoneOpen
    }

    func recordMeeting(from composer: UUID) {
        guard meetingCapture == nil, !speech.isRecordingOpen, speechInsertion == nil,
              !currentDraft.hasUnfinishedSpeech, !currentDraft.meeting.draft.storageUnavailable,
              speechComposers[composer] != nil else { return }
        meetingCapture = currentDraft.meeting
        toggleSpeech(from: composer)
    }
    @ObservationIgnored private var recordingActivity: (any NSObjectProtocol)?
    var activeTranscript: UUID? {
        speech.isHold && (speech.isMicrophoneOpen || speech.phase == .processing) ? heldSpeech.id : nil
    }
    /// Insertions a composer has put in the text and not yet reported, so a removal or a
    /// new transcript in between never puts the same words in twice.
    @ObservationIgnored private var appliedSpeechInsertions: Set<UUID> = []
    /// Shown in the control after a microphone grant whose start was refused because the
    /// prompt's window had lost the keyboard. Cleared on the next start.
    private(set) var speechHint: String?
    @ObservationIgnored private var speechAccessRead: UUID?
    @ObservationIgnored private var speechAccessFailure: String?
    /// The microphone, model, and permission. Tests replace them.
    @ObservationIgnored var speechServices = SpeechServices.live
    /// The connection to the speech service. While the switch is off (every shipped build) it
    /// connects to nothing and push-to-talk captures in the app, as before.
    @ObservationIgnored lazy var speechServiceLink = SpeechServiceLink.live()
    /// The start sound that is playing; its finish, or the fallback, opens the input once.
    @ObservationIgnored private var speechCue: UUID?
    /// A start waiting for its key window to come on screen.
    @ObservationIgnored private var speechOwnerWait: UUID?
    @ObservationIgnored private var speechCuePlayed = false

    private func surfaceVisibilityChanged(opened: Bool) {
        summaries.update(store: self, force: opened)
        // A replay may show a connected snapshot. Its clock and sessions
        // belong to the fixture even when the window becomes visible.
        guard allowConnections else { return }
        if opened {
            // The person is looking at Vapor: the sessions that need them are on screen and
            // in the badge, so stop reminding about the ones already notified.
            reminders.markSeen()
            nowSecs = UInt64(Date().timeIntervalSince1970)
            lapseSlowDaemonNote(nowSecs: nowSecs)
            startTickTimer()
            if case .connected = state.connection {
                refreshTasksAndProjects()
                maybeAutoSyncUsage(maxAgeSecs: 45)
            }
            recheckVisibleBrowser()
            if featureRead != .reading { refreshDaemonFeatures() }
        } else if !isPopoverOpen && !isMainWindowOpen {
            stopTickTimer()
        }
    }

    var daemonURLString: String {
        didSet {
            if oldValue != daemonURLString { invalidateConnection() }
            refreshDraftScope()
            if !hasDaemonURLEnvOverride {
                UserDefaults.standard.set(daemonURLString, forKey: Self.daemonURLKey)
            }
            refreshSessionApprovalHost()
        }
    }

    /// Needs-you notifications: on unless the person turned them off in Settings.
    var notificationsEnabled: Bool {
        didSet {
            if notificationsEnabled && !oldValue { completionMonitor.unmutedAt = completionMonitor.now() }
            NotificationPreference.save(notificationsEnabled, to: notificationDefaults)
        }
    }
    private let notificationDefaults: UserDefaults

    let recorder: FlightRecorder
    let browserBaseURL: URL
    let hasDaemonURLEnvOverride: Bool
    private let stateFileURL: URL

    var onBadgeChange: (@MainActor (PoolBadgeState) -> Void)?
    /// Opens the main window, optionally on a pane or on one session. Set by the app.
    @ObservationIgnored var onOpenMainWindow: (@MainActor (MainPane?, String?) -> Void)?
    /// Commands that may require a confirmation in the main window.
    @ObservationIgnored var onNavigate: (@MainActor (MainWindowModel.Navigation.Destination) -> Void)?
    /// Opens the welcome window, from Settings.
    @ObservationIgnored var onShowOnboarding: (@MainActor () -> Void)?
    @ObservationIgnored var onOpenLocalWindow: (@MainActor () -> Void)?
    let localChat: OnDeviceChat

    func openMainWindow(pane: MainPane? = nil, selecting taskId: String? = nil) {
        onOpenMainWindow?(pane, taskId)
    }

    @ObservationIgnored let completionAlerts: SessionCompletionAlerts
    @ObservationIgnored let completionMonitor = CompletionMonitor()
    func postCompletion(_ intent: NotificationIntent) { notificationDelivery.post(intent) }

    /// Pins, order, archive state, and project colours stay on this Mac.
    @ObservationIgnored let marks: SessionMarksStore

    private let session: URLSession
    private let openVerificationURL: (URL) -> Void
    let allowConnections: Bool
    private let storeCloudToken: (String) throws -> Void
    private let clearCloudToken: () -> Void
    private let linkCloudHost: (String, DaemonEndpoint) async throws -> Void
    private let unlinkCloudHost: (String, DaemonEndpoint) async throws -> Void
    private let findBrowserExecutable: () -> String?
    private let startBrowserService: (String) async throws -> Void
    private let installBrowser: () throws -> Void
    /// A fixed connection for a test, which can change it to stand for the person switching.
    @ObservationIgnored var archivingSessions = Set<String>()
    @ObservationIgnored var connectionModeOverride: RelayConnectionMode? {
        didSet {
            if oldValue != connectionModeOverride {
                focusRequests &+= 1
                invalidateConnection()
            }
            refreshSessionApprovalHost()
            refreshDraftScope()
        }
    }
    private let localResetActions: LocalResetActions?
    private let keychain = KeychainTokenStore()
    private var wsLoopTask: Task<Void, Never>?
    private let useNativeTransport: Bool
    private var activeConnection: SurfaceConnection?
    private var feed = SurfaceFeed()
    private var wakeObserver: NSObjectProtocol?
    private var tickTask: Task<Void, Never>?
    private(set) var refreshTasksTask: Task<Void, Never>?
    @ObservationIgnored private var refreshBrowserTask: Task<Void, Never>?
    @ObservationIgnored private var browserReadInProgress = false
    @ObservationIgnored private var browserCheckAt: ContinuousClock.Instant?
    @ObservationIgnored private var browserSettingsOpen = false
    private var cloudAuthPollTask: Task<Void, Never>?
    private var cloudHostLinkTask: Task<Void, Error>?
    private var cloudHostLinkOperation: UUID?
    private var cloudAuthGeneration = UUID()
    private var cloudCleanupTask: Task<Void, Never>?
    private var cloudExpiryCheck: Task<Void, Never>?
    @ObservationIgnored private var relayDenials: UInt64 = 0
    private var cloudExpiryOperation: UUID?
    private var lastExpiryCatchUp: Date?
    /// The shown error, when it came from the daemon being unreachable.
    private var connectionErrorMessage: String?
    var cloudExpiryConfirmDelay: Duration = .seconds(3)
    private var syncUsageTask: Task<Void, Never>?
    var lastUsageSyncAttemptSecs: UInt64 = 0
    /// Automatic usage syncs that failed in a row. Each one widens the gap to the next.
    @ObservationIgnored private(set) var autoSyncFailures = 0
    /// Daemon requests (dispatch, usage sync) that timed out in a row. Reads can keep
    /// working meanwhile, so this never marks the connection as down.
    var daemonTimeouts = 0
    /// When the last of them happened, so the slow note lapses if nothing asks again.
    @ObservationIgnored private var lastDaemonTimeoutSecs: UInt64 = 0
    var trailRunways = TrailRunways()
    /// Claude account id to the email its local profile is signed in as.
    var claudeEmails: [String: String] = [:]
    private var trailRead: UUID?
    private var usageSyncOperation: UUID?
    private var browserRefreshGeneration: UInt64 = 0
    private var taskMutationGeneration: UInt64 = 0
    private var lastReportedBadge: PoolBadgeState = .offline
    private var inFlightCount = 0

    var endpoint: DaemonEndpoint {
        let address = daemonURLString
        let local = DaemonEndpoint.defaultLocal
        return address == local.rawString ? local : DaemonEndpoint.parse(address) ?? local
    }

    var connectionMode: RelayConnectionMode {
        if let connectionModeOverride { return connectionModeOverride }
        if useCloudRelay, !hasDaemonURLEnvOverride, let token = cloudToken, !token.isEmpty {
            let baseURL = RelayConnectionMode.trustedRelayURL(stored: cloudRelayURLString, allowCustom: Self.allowsCustomRelay)
            return .cloudRelay(baseURL: baseURL, token: token)
        }
        return .local(endpoint)
    }

    /// The bundled installer and service commands target only this endpoint.
    var usesManagedHostEndpoint: Bool { connectionMode == .local(.defaultLocal) }

    var client: VaporClient {
        VaporClient(mode: connectionMode, session: session, useNativeTransport: useNativeTransport).connected(to: activeConnection)
    }

    init(session: URLSession? = nil, environment: [String: String]? = nil, openVerificationURL: ((URL) -> Void)? = nil,
         allowConnections: Bool = true, loadCloudToken: () -> String? = { KeychainTokenStore().load() },
         storeCloudToken: ((String) throws -> Void)? = nil,
         linkCloudHost: ((String, DaemonEndpoint) async throws -> Void)? = nil,
         clearCloudToken: (() -> Void)? = nil, unlinkCloudHost: ((String, DaemonEndpoint) async throws -> Void)? = nil,
         findBrowserExecutable: (() -> String?)? = nil, startBrowserService: ((String) async throws -> Void)? = nil,
         installBrowser: (() throws -> Void)? = nil, connectionModeOverride: RelayConnectionMode? = nil,
         localResetActions: LocalResetActions? = nil, locateRex: (() -> URL?)? = nil, marksURL: URL? = nil,
         pendingDispatchesURL: URL? = nil, pendingWriteTarget: DispatchQueue? = nil,
         relaunchDraftURL: URL? = nil, currentDraftURL: URL? = nil,
         appBuild: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
         launchedAt: Date = Date(), notificationDefaults: UserDefaults = .standard,
         notificationDelivery: any SessionNotificationDelivering = NotificationManager.shared,
         modelDefaults: UserDefaults? = nil, identityDefaults: UserDefaults = .standard,
         rexPresenter: RexPresenter = .live,
         sessionInputs: SessionInputs? = nil,
         localChat: OnDeviceChat = OnDeviceChat(),
         summaryRead: @escaping SessionSummaryCache.Read = SessionSummaryCache.readBatch,
         runModelCLI: @escaping ForumSessionTarget.CLIRunner = CloudHostLinker.runModelCLI) {
        self.localChat = localChat
        self.summaries = SessionSummaryCache(read: summaryRead)
        self.sessionInputs = sessionInputs ?? SessionInputs(
            file: marksURL?.deletingLastPathComponent().appendingPathComponent("session-replies.json"))
        self.runModelCLI = runModelCLI
        self.notificationDelivery = notificationDelivery
        self.modelDefaults = modelDefaults
        self.identityDefaults = identityDefaults
        self.modelPreference = modelDefaults.map(SessionModelPreference.init(defaults:)) ?? .init()
        let env = environment ?? ProcessInfo.processInfo.environment
        let defaults = UserDefaults.standard
        let homeDir = NSHomeDirectory()

        if let envDaemonURL = env["VAPOR_DAEMON_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envDaemonURL.isEmpty {
            self.daemonURLString = envDaemonURL
            self.hasDaemonURLEnvOverride = true
            self.useCloudRelay = false
        } else {
            self.daemonURLString = defaults.string(forKey: Self.daemonURLKey)
                ?? DaemonEndpoint.defaultLocal.rawString
            self.hasDaemonURLEnvOverride = false
            self.useCloudRelay = defaults.bool(forKey: Self.useCloudRelayKey)
        }

        self.cloudRelayURLString = defaults.string(forKey: Self.cloudRelayURLKey)
            ?? RelayConnectionMode.defaultCloudRelayURL.absoluteString
        self.cloudToken = allowConnections && !self.hasDaemonURLEnvOverride ? loadCloudToken() : nil

        if let envBrowserURL = env["VAPOR_BROWSER_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envBrowserURL.isEmpty,
           let parsedBrowserURL = URL(string: envBrowserURL) {
            self.browserBaseURL = parsedBrowserURL
        } else {
            self.browserBaseURL = LocalBrowserDiscovery.defaultBaseURL
        }

        let logURL: URL
        if let envLogPath = env["VAPOR_MAC_LOG_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envLogPath.isEmpty {
            logURL = URL(fileURLWithPath: envLogPath)
        } else {
            logURL = FlightRecorder.defaultLogFileURL(homeDirectory: homeDir)
        }
        self.recorder = FlightRecorder(logFileURL: logURL)
        // The marks file is given by the one caller that runs the real app; every other
        // store (renders, journeys, tests) keeps its marks in memory.
        self.marks = SessionMarksStore(url: marksURL, recorder: self.recorder)
        self.completionAlerts = SessionCompletionAlerts(file: marksURL?.deletingLastPathComponent().appendingPathComponent("session-completions.json"))
        // Like the marks, only the app as a person runs it is given a file for its unsettled prompts.
        self.dispatchFile = PendingDispatchStore(url: pendingDispatchesURL, recorder: self.recorder, target: pendingWriteTarget)
        self.currentDraftURL = currentDraftURL
        self.relaunchDraftURL = relaunchDraftURL
        self.appBuild = appBuild

        if let envStatePath = env["VAPOR_MAC_STATE_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envStatePath.isEmpty {
            self.stateFileURL = URL(fileURLWithPath: envStatePath)
        } else {
            self.stateFileURL = FlightRecorder.defaultStateFileURL(homeDirectory: homeDir)
        }

        self.notificationDefaults = notificationDefaults
        self.notificationsEnabled = NotificationPreference.load(from: notificationDefaults)
        self.session = session ?? URLSession(configuration: VaporClient.makeRelaySessionConfiguration())
        self.useNativeTransport = session == nil && allowConnections
        self.openVerificationURL = openVerificationURL ?? { NSWorkspace.shared.open($0) }
        self.allowConnections = allowConnections
        self.isSetupHidden = allowConnections && UserDefaults.standard.bool(forKey: Self.setupHiddenKey)
        self.storeCloudToken = storeCloudToken ?? { try KeychainTokenStore().save(token: $0) }
        self.clearCloudToken = clearCloudToken ?? { KeychainTokenStore().delete() }
        self.linkCloudHost = linkCloudHost ?? { try await CloudHostLinker.link(token: $0, endpoint: $1) }
        self.unlinkCloudHost = unlinkCloudHost ?? { try await CloudHostLinker.unlink(token: $0, endpoint: $1) }
        self.connectionModeOverride = connectionModeOverride
        self.localResetActions = localResetActions
        self.findBrowserExecutable = findBrowserExecutable ?? {
            LocalBrowserDiscovery.findExecutable(homeDir: homeDir, bundlePath: Bundle.main.bundlePath)
        }
        let browserURL = self.browserBaseURL
        self.startBrowserService = startBrowserService ?? { path in
            guard browserURL == LocalBrowserDiscovery.defaultBaseURL else {
                throw BrowserActionError.message("Start the configured VaporBrowser instance at \(browserURL.absoluteString), then try Open VaporBrowser again.")
            }
            do {
                _ = try await CloudHostLinker.run(executable: path,
                    arguments: ["service", "install"], endpoint: .defaultLocal)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw BrowserActionError.message("Could not start VaporBrowser. Try ‘vapor-browser service install’ in Terminal.")
            }
        }
        self.locateRex = locateRex ?? { RexInstaller.installedURL() }
        self.rexAppURL = self.locateRex()
        self.rexPresenter = rexPresenter
        self.installBrowser = installBrowser ?? {
            guard browserURL == LocalBrowserDiscovery.defaultBaseURL else {
                throw BrowserActionError.message("Start the configured VaporBrowser instance at \(browserURL.absoluteString), then try Open VaporBrowser again.")
            }
            try TerminalLauncher.launchScript(LocalBrowserDiscovery.installScript(), prefix: "vapor-browser-install")
        }
        self.localDaemonPath = LocalDaemonDiscovery.findExecutable(homeDirectory: homeDir)
        self.localBrowserPath = self.findBrowserExecutable()
        self.localClaudeResetPath = LocalPluginDiscovery.findClaudeResetExecutable(
            homeDir: homeDir,
            bundlePath: Bundle.main.bundlePath
        )

        self.recorder.record(
            level: .info,
            event: "app_initialized",
            detail: "daemon=\(self.daemonURLString) browser=\(self.browserBaseURL.absoluteString)"
        )
        if !dispatchFile.restored.isEmpty {
            var ledger = PendingDispatchLedger()
            ledger.restore(dispatchFile.restored, interruptedMessage: PendingDispatchFile.interruptedMessage)
            // A row sent on a connection that is not in use is never listed, so nothing
            // could clear it: it goes after a week.
            ledger.dropStale(nowSecs: UInt64(Date().timeIntervalSince1970), connection: connectionMode.connectionKey)
            keptDispatches = dispatchFile.restored
            pendingDispatches = ledger
            recorder.record(level: .info, event: "dispatch_rows_restored", detail: "rows=\(ledger.pending.count)")
        }
        sessionBrowser.pool = self
        refreshDraftScope()
        if let relaunchDraftURL, !connectionMode.isCloudRelay {
            switch RelaunchDraft.take(from: relaunchDraftURL, build: appBuild, now: launchedAt, currentText: currentDraft.hadSavedState ? currentDraft.body.text : nil) {
            case .missing: break
            case .restored(let draft, let buildChanged):
                dispatchPrompt = draft
                recorder.record(level: .info, event: "relaunch_draft_restored",
                                detail: "chars=\(draft.count) build_changed=\(buildChanged)")
            case .refused: recorder.record(level: .warn, event: "relaunch_draft_refused", detail: "removed")
            case .discarded: recorder.record(level: .info, event: "relaunch_draft_discarded", detail: "removed")
            }
        }
    }

    /// Keeps the draft, with any dictated words the composer has not taken yet, for the
    /// relaunch an update is about to make. The unsettled prompts are already on disk;
    /// this waits for their last write too.
    func keepDraftForRelaunch(now: Date = Date()) {
        var draft = dispatchPrompt
        if let pending = speechInsertion, !appliedSpeechInsertions.contains(pending.id) {
            draft = SpeechInsertion.appended(pending.text, to: draft)
        }
        if connectionMode.isCloudRelay {
            currentDraft.edit(text: draft)
            flushPendingDispatches()
            return
        }
        flushPendingDispatches()
        guard let relaunchDraftURL else { return }
        do {
            try RelaunchDraft.save(draft, build: appBuild, now: now, to: relaunchDraftURL, sourceText: dispatchPrompt)
        } catch {
            recorder.record(level: .error, event: "relaunch_draft_write_failed", detail: error.localizedDescription)
        }
    }

    private func refreshDraftScope() {
        menuHistoryVisit &+= 1
        summaries.update(store: self)
        reconcileCompletionAlerts()
        invalidateForumIfNeeded(checkMode: true)
        let mode = connectionMode
        guard currentDraftMode != mode else { return }
        if meetingCapture != nil { closeMicrophone(.ownerGone) }
        currentDraftMode = mode
        draftScopeRevision &+= 1
        guard let currentDraftURL else { return }
        speechResumeIn = nil
        speech.sendHandled()
        settleAppliedInsertion()
        if let request = speechInsertion { insertWithoutComposer(request) }
        currentDraft.flush()
        // Direct endpoints share the local draft file. Keep one live editor for it
        // so an old writer cannot replace a newer draft. Pairings have separate files.
        let scope: RelayConnectionMode = mode.isCloudRelay ? mode : .local(.defaultLocal)
        currentDraft = draftScopes.draft(for: scope) {
            mode.isCloudRelay ? CurrentPromptDraft(paired: mode, root: currentDraftURL.deletingLastPathComponent())
                : CurrentPromptDraft(file: currentDraftURL)
        }
    }

    /// Writes the prompts that have no session yet whenever that set changes.
    private func keepUnsettledDispatches() {
        let rows = pendingDispatches.unsettled
        guard rows != keptDispatches else { return }
        keptDispatches = rows
        dispatchFile.save(rows)
    }

    /// Waits for the last write of the unsettled prompts, before the app quits.
    func flushPendingDispatches() {
        currentDraft.flush()
        dispatchFile.flush()
    }

    /// The connection in use, the Macs it reaches, and whether its session list is
    /// current: a queued prompt is matched to a session and retried only on the
    /// connection it was sent on.
    var dispatchScope: PendingDispatchLedger.Scope {
        PendingDispatchLedger.Scope(connection: connectionMode.connectionKey, hostCount: state.hosts.count,
                                    sessionsCurrent: sessionsCurrent)
    }

    /// The session list is loaded on this connection and kept up to date by it.
    var sessionsCurrent: Bool { isConnected && sessionsLoaded }

    /// Brings the queued prompts up to date with the listed sessions. Free while there
    /// is nothing on this connection to match.
    private func reconcileDispatches() {
        guard !pendingDispatches.isIdle(on: connectionMode.connectionKey) else { return }
        var ledger = pendingDispatches
        ledger.reconcile(tasks: state.tasks, scope: dispatchScope)
        if ledger != pendingDispatches { pendingDispatches = ledger }
    }

    /// The listed sessions that could be confused with a prompt sent at this moment: the
    /// ones with the same text. Nil while the list is not current, which is not evidence.
    private func listedSessions(withPrompt prompt: String) -> Set<String>? {
        guard sessionsCurrent else { return nil }
        return Set(state.tasks.lazy
            .filter { PendingDispatchLedger.samePrompt($0.prompt, prompt) }
            .map(\.hostIdentity))
    }

    /// The queued and failed prompts to draw: the ones sent on this connection, for the
    /// Mac picker's choice.
    var visiblePendingDispatches: [PendingDispatch] {
        pendingDispatches.visible(selectedHostId: gridPresentation.selectedHostId, connection: connectionMode.connectionKey)
    }

    /// The daemon did not answer a request that asks it for work.
    private func noteDaemonTimeout() {
        daemonTimeouts += 1
        lastDaemonTimeoutSecs = UInt64(Date().timeIntervalSince1970)
    }

    /// The daemon answered such a request, so it is not slow.
    private func noteDaemonAnswered() {
        if daemonTimeouts != 0 { daemonTimeouts = 0 }
    }

    /// Dispatch and usage sync are the only requests that count timeouts, and neither may
    /// run for a while (usage arrives on the stream too). The note about a slow daemon
    /// therefore lapses on its own, `slowNoteSecs` after the last timeout.
    func lapseSlowDaemonNote(nowSecs: UInt64) {
        // A count a fixture set has no time and stays.
        guard daemonTimeouts != 0, lastDaemonTimeoutSecs != 0,
              nowSecs >= lastDaemonTimeoutSecs + UsageFreshnessFormatter.slowNoteSecs else { return }
        daemonTimeouts = 0
    }

    /// A request that went unanswered for long enough to call the daemon slow. A dropped
    /// connection is not one: nothing says the daemon was slow.
    static func isDaemonTimeout(_ error: Error) -> Bool {
        switch error {
        case VaporClientError.requestTimedOut: return true
        case let error as VaporClientError: return error.isGatewayTimeout
        case let error as URLError: return error.code == .timedOut
        default: return false
        }
    }

    func setPopoverOpen(_ open: Bool) {
        isPopoverOpen = open
    }

    func makeDiagnosticsSnapshot() -> DiagnosticsSnapshot {
        let connectionSummary: String
        switch state.connection {
        case .disconnected:
            connectionSummary = "disconnected"
        case .connecting:
            connectionSummary = "connecting"
        case .connected(let hasInitialSnapshot):
            connectionSummary = hasInitialSnapshot ? "connected" : "connected_awaiting_snapshot"
        case .reconnecting(let attempt, _):
            connectionSummary = "reconnecting(attempt: \(attempt))"
        }

        let browserSummary: String
        switch browserStatus {
        case .notInstalled:
            browserSummary = "not_installed"
        case .stopped(let path):
            browserSummary = "stopped (\(path))"
        case .running(let version, let tabs, let profiles):
            browserSummary = "running v\(version) (\(tabs.count) tabs, \(profiles.count) profiles)"
        }

        let homeDir = NSHomeDirectory()
        let bundlePath = Bundle.main.bundlePath
        let claudeResetHealth = LocalPluginDiscovery.inspectManifest(
            atPath: LocalPluginDiscovery.claudeResetManifestPath(homeDir: homeDir)
        )
        let browserManifestHealth = LocalPluginDiscovery.inspectManifest(
            atPath: LocalPluginDiscovery.browserManifestPath(homeDir: homeDir)
        )
        let noticeActions = [notice?.primaryAction?.label, notice?.secondaryAction?.label].compactMap { $0 }

        return DiagnosticsSnapshot(
            capturedAtSecs: UInt64(Date().timeIntervalSince1970),
            daemonURL: connectionMode.displayURLString,
            browserURL: browserBaseURL.absoluteString,
            connectionState: connectionSummary,
            accountCount: state.accounts.count,
            readyAccountCount: state.accounts.filter { $0.readiness.isReady }.count,
            activeTaskCount: state.tasks.filter { $0.state.isActive }.count,
            totalTaskCount: state.tasks.count,
            browserSummary: browserSummary,
            errorMessage: errorMessage ?? notice?.message,
            daemonVersion: daemonVersion,
            bundlePath: bundlePath,
            isTranslocatedOrDMG: LocalDaemonDiscovery.isTranslocatedOrDMG(bundlePath: bundlePath),
            currentPage: "pool",
            isPopoverOpen: isPopoverOpen,
            isBusy: isBusy,
            localDaemonPath: localDaemonPath,
            localBrowserPath: localBrowserPath,
            localClaudeResetPath: localClaudeResetPath,
            claudeResetManifestStatus: claudeResetHealth.summaryLabel,
            browserManifestStatus: browserManifestHealth.summaryLabel,
            activeNoticeTone: notice?.tone.rawValue,
            activeNoticeActions: noticeActions.isEmpty ? nil : noticeActions,
            recentEvents: recorder.recent(limit: FlightRecorder.defaultMaxEvents)
        )
    }

    @discardableResult
    func writeDiagnosticsSnapshot(to targetURL: URL? = nil) -> URL? {
        let destination = targetURL ?? stateFileURL
        let snapshot = makeDiagnosticsSnapshot()
        do {
            let data = try snapshot.prettyJSONData()
            let fm = FileManager.default
            let dir = destination.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try data.write(to: destination, options: .atomic)
            recorder.record(level: .info, event: "diagnostics_snapshot_written", detail: destination.path)
            return destination
        } catch {
            recorder.record(level: .error, event: "diagnostics_snapshot_failed", detail: error.localizedDescription)
            return nil
        }
    }

    func start() {
        guard wsLoopTask == nil else { return }
        previousPoolMode = connectionMode
        guard allowConnections else { return }
        if connectionMode.isLocalLoopback {
            ensureBuiltInPluginsConfigured()
        }
        do { try VaporMLServer.shared.startUnixSocket() }
        catch { recorder.record(level: .warn, event: "ml_socket_unavailable", detail: error.localizedDescription) }
        if isSignedInToCloud {
            Task { [weak self] in await self?.refreshCloudBilling() }
        }
        if useNativeTransport {
            startSurfaceConnection()
        } else {
            refreshTasksAndProjects()
        }
        if wakeObserver == nil {
            // After sleep the socket can look open while the peer is gone; reconnect now.
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.retryTransport(preservingNotice: true)
                }
            }
        }
    }

    /// Notes why the panel opened or closed, so a panel that closes when it should not
    /// can be explained from Copy Diagnostics.
    func recordPanelEvent(_ event: String, detail: String) {
        recorder.record(level: .info, event: event, detail: detail)
    }

    func showNotice(_ newNotice: VaporNotice) {
        notice = newNotice
        if newNotice.tone == .error {
            errorMessage = newNotice.message
        } else {
            errorMessage = nil
        }
    }

    func dismissNotice() {
        notice = nil
        errorMessage = nil
    }

    /// An empty project list can be an answer or a read that hasn't finished.
    private(set) var projectsCurrent = false

    /// Wake replaces the socket, even when the person is editing on the same Mac.
    /// Keep host names for the interrupted editor only. Actions use the new feed.
    private(set) var wakeHosts: [HostSummary]?
    private(set) var workspaceGeneration: UInt64 = 0

    private func invalidateConnection(keepingPageOn hostID: String? = nil) {
        sessionBrowser.invalidate()
        if let page = workspacePageHandoff, hostID == nil || !SessionIdentity.same(page.link.hostID, hostID) {
            workspacePageHandoff = nil
        }
        connectionGeneration &+= 1
        workspaceGeneration &+= 1
        wakeHosts = nil
        workspaceRefresh = nil
    }

    func retryTransport(preservingNotice: Bool = false) {
        guard !state.subscriptionRequired else { return }
        reconnect(preservingNotice: preservingNotice, keepingWorkspace: previousPoolMode == connectionMode)
    }

    func reconnect(preservingNotice: Bool = false) {
        reconnect(preservingNotice: preservingNotice, keepingWorkspace: false)
    }

    private func reconnect(preservingNotice: Bool, keepingWorkspace: Bool) {
        focusRequests &+= 1
        if keepingWorkspace {
            connectionGeneration &+= 1
            wakeHosts = missionHosts
        } else {
            invalidateConnection()
        }
        if previousPoolMode == connectionMode, !state.subscriptionRequired {
            forumReconnectGeneration = connectionGeneration
            let editor = currentForumConnection
            if editor.hostId != nil { retireForum(keeping: editor) }
        }
        if !preservingNotice {
            dismissNotice()
        }
        refreshLocalDaemonPath()
        wsLoopTask?.cancel()
        activeConnection?.stop()
        wsLoopTask = nil
        activeConnection = nil
        feed = SurfaceFeed()
        workspaceRefresh = nil
        refreshTasksTask?.cancel()
        refreshTasksTask = nil
        syncUsageTask?.cancel()
        syncUsageTask = nil
        usageSyncOperation = nil
        autoSyncFailures = 0
        daemonTimeouts = 0
        trailRead = nil
        trailRunways = TrailRunways()
        accountInventory = nil
        accountSyncOperation = nil
        verifyingAccount = nil
        verificationOperation = nil
        if let previousPoolMode, previousPoolMode != connectionMode {
            state.accounts = []
            state.leases = []
            daemonVersion = nil
        }
        isSyncingUsage = false
        taskMutationGeneration &+= 1
        sessionsLoaded = false
        projectsCurrent = false
        PoolReducer.markDisconnected(state: &state)
        state.tasks = []
        state.projects = []
        state.hosts = []
        plugins = nil
        pluginsError = nil
        PoolReducer.clearSubscriptionRequired(state: &state)
        notifyBadgeIfNeeded()
        start()
    }

    func canSelectHost(_ id: String?) -> Bool {
        guard let id else { return true }
        return state.uniqueHost(id) != nil
    }

    func selectHost(_ hostId: String?) {
        if !SessionIdentity.same(state.selectedHostId, hostId) {
            invalidateConnection(keepingPageOn: hostId)
            focusRequests &+= 1
            menuHistoryVisit &+= 1
            draftScopeRevision &+= 1
        }
        PoolReducer.selectHost(state: &state, hostId: hostId)
    }

    func setUseCloudRelay(_ enabled: Bool) {
        guard useCloudRelay != enabled else { return }
        useCloudRelay = enabled
        reconnect()
    }

    // MARK: - Vapor Cloud Auth & Billing (`vapor.town`)

    func startCloudSignIn() async {
        cancelCloudSignIn()
        let generation = cloudAuthGeneration
        isSigningInToCloud = true
        errorMessage = nil
        cloudHostLinkError = nil
        await cloudCleanupTask?.value
        guard cloudAuthGeneration == generation, !Task.isCancelled else { return }

        do {
            let localClient = VaporClient(mode: .local(endpoint), session: session, useNativeTransport: useNativeTransport)
            let hostId = endpoint.isLocalLoopback ? (try? await localClient.fetchHosts().first?.hostId) : nil
            guard cloudAuthGeneration == generation, !Task.isCancelled else { return }
            if endpoint.isLocalLoopback && hostId == nil {
                throw VaporClientError.httpError(statusCode: 0, message: "Update and start the Vapor daemon before connecting this Mac.")
            }
            pendingCloudHostId = hostId
            let startResp = try await client.startDeviceAuth(
                deviceName: Self.computerName(), kind: "mac", hostId: hostId
            )
            guard !Task.isCancelled, cloudAuthGeneration == generation else { return }
            cloudAuthSession = startResp
            recorder.record(level: .info, event: "cloud_auth_started")
            if let url = startResp.preferredVerificationURL {
                openVerificationURL(url)
            }
            let pollInterval = max(2, startResp.interval)
            let deadline = Date(timeIntervalSince1970: Double(startResp.expiresAtMs) / 1_000)
            cloudAuthPollTask = Task { [weak self] in
                await self?.pollCloudAuthLoop(
                    deviceCode: startResp.deviceCode,
                    intervalSecs: pollInterval,
                    deadline: deadline,
                    generation: generation
                )
            }
        } catch {
            guard cloudAuthGeneration == generation, !Task.isCancelled else { return }
            isSigningInToCloud = false
            cloudAuthSession = nil
            errorMessage = error.localizedDescription
            recorder.record(level: .error, event: "cloud_auth_start_failed", detail: error.localizedDescription)
        }
    }

    func cancelCloudSignIn() {
        let previousPoll = cloudAuthPollTask
        let previousLink = cloudHostLinkTask
        cloudAuthGeneration = UUID()
        previousPoll?.cancel()
        previousLink?.cancel()
        cloudAuthPollTask = nil
        cloudHostLinkTask = nil
        cloudHostLinkOperation = nil
        isLinkingCloudHost = false
        isSigningInToCloud = false
        cloudAuthSession = nil
        pendingCloudHostId = nil
        if previousPoll != nil || previousLink != nil {
            let previousCleanup = cloudCleanupTask
            cloudCleanupTask = Task {
                await previousCleanup?.value
                _ = await previousLink?.result
                await previousPoll?.value
            }
        }
    }

    func openAccountPortal(open: (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        let portal = CloudBillingStatus.portalURL
        guard open(portal) else {
            showNotice(VaporNotice(tone: .warning, message: "The browser could not open. Visit \(portal.absoluteString) to manage your devices."))
            return
        }
        awaitingPortalReturn = isSignedInToCloud
    }

    // spec[impl identity.hosted.free]
    func refreshAfterPortal() async {
        guard awaitingPortalReturn else { return }
        awaitingPortalReturn = false
        guard isSignedInToCloud else { return }
        if connectionMode.isCloudRelay && state.subscriptionRequired {
            await retryCloudConnection()
        } else {
            await refreshCloudBilling()
        }
    }

    func refreshCloudBilling() async {
        guard let token = cloudToken, !token.isEmpty else {
            cloudBilling = nil
            return
        }
        do {
            let billing = try await client.fetchBillingStatus(token: token)
            guard cloudToken == token, !Task.isCancelled else { return }
            cloudBilling = billing
            TelemetryController.shared.learnUserId(client: client, token: token)
            if !billing.hasRelayAccess && connectionMode.isCloudRelay {
                _ = handleReadDenial(.subscriptionRequired)
            } else {
                PoolReducer.clearSubscriptionRequired(state: &state)
            }
        } catch VaporClientError.subscriptionRequired {
            guard cloudToken == token, !Task.isCancelled else { return }
            cloudBilling = nil
            if connectionMode.isCloudRelay { _ = handleReadDenial(.subscriptionRequired) }
        } catch VaporClientError.unauthorized {
            if cloudToken == token { handleCloudUnauthorized() }
        } catch {
            recorder.record(level: .warn, event: "cloud_billing_failed", detail: error.localizedDescription)
        }
    }

    func retryCloudConnection() async {
        let mode = connectionMode
        guard mode.isCloudRelay else { retryTransport(); return }
        let generation = connectionGeneration
        await refreshCloudBilling()
        guard generation == connectionGeneration, connectionMode == mode, isSignedInToCloud, !state.subscriptionRequired else { return }
        retryTransport()
    }

    /// A 401 from vapor.town. One can be a deploy or edge glitch, so confirm it once before
    /// acting. An expired session signs this app out but leaves the local daemon's relay
    /// link and running sessions alone: only an explicit sign-out unlinks and restarts it.
    func handleCloudUnauthorized() {
        guard let token = cloudToken, cloudExpiryCheck == nil else { return }
        let checkClient = client
        let delay = cloudExpiryConfirmDelay
        let operation = UUID()
        cloudExpiryOperation = operation
        cloudExpiryCheck = Task { [weak self] in
            try? await Task.sleep(for: delay)
            var expired = false
            var stillValid = false
            if !Task.isCancelled {
                do { _ = try await checkClient.fetchBillingStatus(token: token); stillValid = true }
                catch VaporClientError.unauthorized { expired = true }
                catch {}
            }
            // A sign-out or a newer check may have replaced this one; leave theirs alone.
            guard let self, self.cloudExpiryOperation == operation else { return }
            self.cloudExpiryCheck = nil
            self.cloudExpiryOperation = nil
            guard !Task.isCancelled, self.cloudToken == token else { return }
            if expired {
                self.expireCloudSession()
            } else if stillValid {
                // The refresh that saw the 401 applied nothing; catch up now, but at most
                // once a minute so a relay that keeps refusing data can't start a loop.
                let now = Date()
                if self.lastExpiryCatchUp.map({ now.timeIntervalSince($0) > 60 }) ?? true {
                    self.lastExpiryCatchUp = now
                    if self.wsLoopTask == nil && self.useNativeTransport {
                        self.start()
                    } else {
                        self.refreshTasksAndProjects()
                    }
                }
            }
        }
    }

    private func expireCloudSession() {
        cloudHostLinkError = nil
        clearCloudToken()
        cloudToken = nil
        cloudBilling = nil
        useCloudRelay = false
        sessionsLoaded = false
        state = PoolState()
        removeRelayDispatches()
        PoolReducer.clearSubscriptionRequired(state: &state)
        recorder.record(level: .warn, event: "cloud_session_expired")
        TelemetryController.shared.signedOut()
        reconnect()
        showNotice(VaporNotice(tone: .error, message: "Your vapor.town sign-in expired. Sign in again in Settings to reconnect this Mac."))
    }

    /// The sign-in the relay's prompts were sent under is gone, so they cannot be retried
    /// or matched. Prompts sent to a local daemon stay.
    private func removeRelayDispatches() {
        pendingDispatches.removeAll { $0.connection?.hasPrefix(RelayConnectionMode.relayKeyPrefix) != false }
        // The copy of an unreadable file can hold the relay's prompts too.
        dispatchFile.removeAside()
    }

    func signOutOfCloud() {
        cloudExpiryCheck?.cancel()
        cloudExpiryCheck = nil
        cloudExpiryOperation = nil
        cancelCloudSignIn()
        let generation = cloudAuthGeneration
        cloudHostLinkError = nil
        if let token = cloudToken {
            let previousClient = client
            let localEndpoint = endpoint
            let unlink = unlinkCloudHost
            let previousCleanup = cloudCleanupTask
            cloudCleanupTask = Task { [weak self] in
                // Cancellation must finish before unlink: an exiting link
                // subprocess may still be completing its atomic config write.
                await previousCleanup?.value
                do { try await previousClient.revokeCurrentDevice(token: token) }
                catch {
                    if self?.cloudAuthGeneration == generation {
                        self?.errorMessage = "Cloud sign-out could not reach vapor.town. Revoke this device in your vapor.town account when you reconnect."
                    }
                }
                do { try await unlink(token, localEndpoint) }
                catch {
                    if self?.cloudAuthGeneration == generation { self?.errorMessage = error.localizedDescription }
                }
            }
        }
        clearCloudToken()
        cloudToken = nil
        cloudBilling = nil
        useCloudRelay = false
        sessionsLoaded = false
        state = PoolState()
        removeRelayDispatches()
        PoolReducer.clearSubscriptionRequired(state: &state)
        recorder.record(level: .info, event: "cloud_signed_out")
        TelemetryController.shared.signedOut()
        reconnect()
    }

    private func pollCloudAuthLoop(deviceCode: String, intervalSecs: Int, deadline: Date, generation: UUID) async {
        var currentInterval = intervalSecs
        while !Task.isCancelled && cloudAuthGeneration == generation && Date() < deadline {
            try? await Task.sleep(for: .seconds(currentInterval))
            if Task.isCancelled { return }
            do {
                let poll = try await client.pollDeviceAuth(deviceCode: deviceCode)
                guard !Task.isCancelled, cloudAuthGeneration == generation else { return }
                switch poll.status {
                case "approved", "complete", "authorized":
                    if let token = poll.accessToken, !token.isEmpty {
                        try storeCloudToken(token)
                        cloudToken = token
                        isSigningInToCloud = false
                        cloudAuthSession = nil
                        useCloudRelay = true
                        recorder.record(level: .info, event: "cloud_auth_approved")
                        if let userId = poll.userId { TelemetryController.shared.signedIn(userId: userId, freshSignIn: true) }
                        if pendingCloudHostId != nil {
                            do { try await performCloudHostLink(token: token, generation: generation) }
                            catch {
                                if cloudAuthGeneration == generation, !Task.isCancelled { cloudHostLinkError = error.localizedDescription }
                            }
                            guard cloudAuthGeneration == generation, cloudToken == token, !Task.isCancelled else { return }
                        }
                        pendingCloudHostId = nil
                        await refreshCloudBilling()
                        guard cloudAuthGeneration == generation, cloudToken == token, !Task.isCancelled else { return }
                        reconnect()
                        return
                    }
                case "slow_down":
                    currentInterval = min(30, currentInterval + 5)
                case "expired", "denied":
                    isSigningInToCloud = false
                    cloudAuthSession = nil
                    errorMessage = poll.error ?? "Cloud sign-in \(poll.status)."
                    return
                default:
                    continue
                }
            } catch {
                guard !Task.isCancelled, cloudAuthGeneration == generation else { return }
                if case VaporClientError.httpError(let statusCode, _) = error,
                   statusCode == 404 || statusCode == 410 {
                    isSigningInToCloud = false
                    cloudAuthSession = nil
                    errorMessage = error.localizedDescription
                    return
                }
                recorder.record(level: .warn, event: "cloud_auth_poll_error", detail: error.localizedDescription)
            }
        }
        if !Task.isCancelled, cloudAuthGeneration == generation {
            isSigningInToCloud = false
            cloudAuthSession = nil
            errorMessage = "Cloud sign-in timed out. Please try again."
        }
    }

    func retryCloudHostLink() async {
        guard let token = cloudToken, !isLinkingCloudHost, !isSigningInToCloud else { return }
        let generation = cloudAuthGeneration
        do { try await performCloudHostLink(token: token, generation: generation) }
        catch {
            if cloudAuthGeneration == generation, cloudToken == token, !Task.isCancelled {
                cloudHostLinkError = error.localizedDescription
            }
        }
        guard cloudAuthGeneration == generation, cloudToken == token, !Task.isCancelled else { return }
        reconnect()
    }

    private func performCloudHostLink(token: String, generation: UUID) async throws {
        try Task.checkCancellation()
        guard cloudAuthGeneration == generation, cloudToken == token, cloudHostLinkTask == nil else {
            throw CancellationError()
        }
        let operation = UUID()
        let previousCleanup = cloudCleanupTask
        let link = linkCloudHost
        let localEndpoint = endpoint
        let task = Task {
            await previousCleanup?.value
            try Task.checkCancellation()
            try await link(token, localEndpoint)
        }
        // Publish ownership before the first suspension, for both auth and retry.
        cloudHostLinkTask = task
        cloudHostLinkOperation = operation
        isLinkingCloudHost = true
        cloudHostLinkError = nil
        defer {
            if cloudHostLinkOperation == operation {
                cloudHostLinkTask = nil
                cloudHostLinkOperation = nil
                isLinkingCloudHost = false
            }
        }
        try await withTaskCancellationHandler {
            try await task.value
            try Task.checkCancellation()
        } onCancel: {
            task.cancel()
        }
    }

    func refreshLocalDaemonPath() {
        localDaemonPath = LocalDaemonDiscovery.findExecutable(homeDirectory: NSHomeDirectory())
    }

    // MARK: - WebSocket Loop

    private func startSurfaceConnection() {
        do {
            let connection = try SurfaceConnection(mode: connectionMode)
            refreshTasksTask?.cancel()
            refreshTasksTask = nil
            activeConnection = connection
            feed = SurfaceFeed()
            wsLoopTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        guard let frame = try await connection.next() else { break }
                        guard let self, !Task.isCancelled, self.activeConnection === connection, self.connectionMode == connection.mode else { return }
                        self.receive(frame)
                    } catch {
                        guard let self, !Task.isCancelled, self.activeConnection === connection, self.connectionMode == connection.mode else { return }
                        self.receiveMalformedFrame(error)
                    }
                }
                guard let self, self.activeConnection === connection else { return }
                self.activeConnection = nil
                self.wsLoopTask = nil
                PoolReducer.markDisconnected(state: &self.state)
                self.notifyBadgeIfNeeded()
            }
        } catch {
            errorMessage = error.localizedDescription
            PoolReducer.markDisconnected(state: &state)
            notifyBadgeIfNeeded()
        }
    }

    func receiveMalformedFrame(_ error: Error) {
        // A rejected payload can hide the only completion of a manual refresh.
        workspaceRefresh = nil
        recorder.record(level: .warn, event: "surface_frame_error", detail: error.localizedDescription)
    }

    /// One frame from the live connection. Not private so that a test can deliver one.
    func receive(_ frame: SurfaceFrame) {
        // State observers reconcile pending prompts as soon as the socket opens.
        // The HTTP list displayed during connection setup cannot identify a match.
        switch frame.change {
        case .connecting, .connected, .reconnecting, .stopped:
            sessionsLoaded = false
            projectsCurrent = false
            workspaceRefresh = nil
        default:
            if let workspaceRefresh, frame.refreshGeneration >= workspaceRefresh.generation,
               workspaceRefresh.resource.completes(on: frame.change) {
                self.workspaceRefresh = nil
            }
        }
        let result = feed.metadata(frame, state: state)
            ?? feed.apply(frame, state: &state, now: UInt64(Date().timeIntervalSince1970),
                          delivered: readingNotificationInventory ? nil : retainedNeedsYou)
        VaporAppCoreBridge.shared.reconcileSessionProjections(frame.change, update: result)
        if result.confirmedCatalog, case .projects = frame.change { projectsCurrent = true }
        if result.needsBaseline { activeConnection?.refresh() }
        // A new admitted task frame names a new snapshot even if a removed task
        // reappears with byte-identical values between two UI updates.
        if result.needsBaseline { selectionNeedsSessionList = true }
        if result.loadedSessionList { selectionNeedsSessionList = false; sessionsLoaded = true }
        if wakeHosts != nil, state.hasCurrentHosts {
            wakeHosts = sessionsLoaded ? nil : missionHosts
        }
        switch frame.change {
        case .connected:
            if let shown = errorMessage, shown == connectionErrorMessage { errorMessage = nil }
            connectionErrorMessage = nil
            recorder.record(level: .info, event: "ws_connected")
            if featureRead == .missed { refreshDaemonFeatures() }
            if isPopoverOpen || isMainWindowOpen { maybeAutoSyncUsage(maxAgeSecs: 45) }
        case .reconnecting(let attempt, _):
            recorder.record(level: .warn, event: "ws_disconnected", detail: "attempt=\(attempt)")
            refreshLocalDaemonPath()
        default: break
        }
        if let error = result.accessError { _ = handleReadDenial(error) }
        if result.confirmedHosts { reconcileFeatureHost() }
        if let version = result.daemonVersion { daemonVersion = version }
        if case .connected(hasInitialSnapshot: true) = state.connection, connectionMode.isLocalLoopback,
           !autoDiscoveryAttempted, !hasDaemonURLEnvOverride, !UserDefaults.standard.bool(forKey: discoveryDefaultsKey) {
            autoDiscoveryAttempted = true
            if state.accounts.isEmpty {
                let mode = connectionMode
                Task { [weak self] in
                    guard let self, self.connectionMode == mode else { return }
                    await self.importLocalAccounts()
                }
            } else {
                UserDefaults.standard.set(true, forKey: discoveryDefaultsKey)
            }
        }
        deliver(result.intents, confirmedSessions: result.confirmedTasks && sessionsLoaded,
                listedNeedsYou: result.listedNeedsYou, change: frame.change)
        notifyBadgeIfNeeded()
    }

    /// A read can race the reply to a prompt. Both the live feed and a manual
    /// refresh must close the same window for a follow-up read on denial.
    private func handleReadDenial(_ error: VaporClientError) -> Bool {
        switch error {
        case .unauthorized where connectionMode.isCloudRelay, .httpError(statusCode: 403, _) where connectionMode.isCloudRelay:
            relayDenials &+= 1
            sessionsLoaded = false
            // Keep queued and failed prompts until sign-in expiry is confirmed.
            invalidateConnection()
            state = PoolState()
            handleCloudUnauthorized()
        case .subscriptionRequired:
            if connectionMode.isCloudRelay { relayDenials &+= 1 }
            sessionsLoaded = false
            PoolReducer.markSubscriptionRequired(state: &state)
        default:
            return false
        }
        return true
    }

    private func recordTaskMutation() {
        taskMutationGeneration &+= 1
        if let activeConnection { feed.requireTaskRefresh(activeConnection.refresh()) }
    }

    // MARK: - Task Dispatch & Rex Focus

    private var workspaceRefresh: (resource: WorkspaceWait, generation: UInt64)?
    var refreshingWorkspace: Bool { workspaceRefresh != nil }

    func retryWorkspace(_ resource: WorkspaceWait, connection: UInt64, refresh: () -> UInt64?) {
        guard connection == connectionGeneration, isConnected, !state.subscriptionRequired, !refreshingWorkspace else { return }
        if let generation = refresh() { workspaceRefresh = (resource, generation) }
    }

    @discardableResult func refreshTasksAndProjects() -> UInt64? {
        if let activeConnection { return activeConnection.refresh() }
        refreshTasksTask?.cancel()
        let startGeneration = taskMutationGeneration
        let connection = connectionGeneration
        let activeClient = client
        refreshTasksTask = Task { [weak self] in
            guard let self else { return }
            async let tasksResult: Result<PreparedSessionList, Error> = {
                do { return .success(try await activeClient.fetchSessionList()) } catch { return .failure(error) }
            }()
            async let projectsResult: Result<[ProjectInfo], Error> = {
                do { return .success(try await activeClient.fetchProjects()) } catch { return .failure(error) }
            }()
            async let healthResult: Result<HealthResponse, Error> = {
                do { return .success(try await activeClient.fetchHealth()) } catch { return .failure(error) }
            }()
            // Local vapord answers with this Mac alone; account actions need its host ID to
            // recognize accounts pinned here (`vapor accounts add --host`).
            async let hostsResult: Result<[HostSummary], Error> = {
                do { return .success(try await activeClient.fetchHosts()) } catch { return .failure(error) }
            }()

            let (tasksRes, projectsRes, healthRes, hosts) = await (tasksResult, projectsResult, healthResult, hostsResult)
            // A manual read can straddle switching away and back to the same endpoint.
            guard !Task.isCancelled, self.activeConnection == nil, self.connectionGeneration == connection,
                  self.connectionMode == activeClient.mode else { return }

            // An access failure applies to the connection, including successful
            // siblings in this batch. Do not publish their rows or notifications.
            let failures = [tasksRes.failureError, projectsRes.failureError, healthRes.failureError, hosts.failureError]
            for case let error as VaporClientError in failures.compactMap({ $0 }) {
                if self.handleReadDenial(error) { return }
            }
            guard !self.state.subscriptionRequired else { return }

            if case .success(let list) = tasksRes, self.taskMutationGeneration == startGeneration {
                self.state.installSessions(list)
                self.selectionNeedsSessionList = false
                self.sessionsLoaded = true
                self.deliver([], confirmedSessions: true, listedNeedsYou: list.notifications)
                // The menu bar count comes from the task list, which only this request
                // carries in full: sessions already waiting when the app starts or
                // reconnects must show at once.
                self.notifyBadgeIfNeeded()
            }
            if case .success(let projects) = projectsRes {
                PoolReducer.setProjects(state: &self.state, projects: projects)
                self.projectsCurrent = true
            }
            if case .success(let health) = healthRes {
                self.daemonVersion = health.version
            }
            if case .success(let rows) = hosts {
                PoolReducer.setHosts(state: &self.state, hosts: rows)
                self.reconcileFeatureHost()
                if self.sessionsCurrent { self.wakeHosts = nil }
            }
        }
        return nil
    }

    /// Sends the composer's prompt. The prompt is listed as "Queued" and the composer is
    /// cleared once its queued row is saved and before anything goes over the network. The queued
    /// row then turns into the daemon's session in place (see `PendingDispatchLedger`).
    /// Dispatch does not hold `isBusy`: the composer stays free for the next prompt.
    @ObservationIgnored private var submittingDraftRevisions = Set<UInt64>()

    func dispatchTask() async {
        // The composer empties on the first ⌘↩, so a second one finds nothing to send.
        guard speechInsertion == nil, !currentDraft.hasUnfinishedSpeech, !currentDraft.hasMarkedText,
              ComposerPrompt.canSubmit(text: dispatchPrompt, attachments: composerAttachments) else { return }
        // Direct endpoints share a draft, including its local attachment paths.
        if let problem = destinationProblem { errorMessage = problem; return }
        // Without Rex there is nowhere to open the pane: explain that instead of queueing.
        if explainMissingRexIfNeeded() { return }
        let revision = currentDraft.revision
        guard submittingDraftRevisions.insert(revision).inserted else { return }
        defer { submittingDraftRevisions.remove(revision) }
        let prompt = ComposerPrompt.assemble(text: dispatchPrompt, attachments: composerAttachments)
        let target = sendTarget
        let pending = PendingDispatch(
            prompt: prompt,
            composerText: dispatchPrompt,
            attachments: composerAttachments,
            // The daemon picks the project: from an @name at the start, or the prompt's words.
            project: nil,
            provider: target.model.provider,
            route: target.model.route,
            hostId: target.destination.host,
            connection: connectionMode.connectionKey,
            knownSessions: listedSessions(withPrompt: prompt),
            createdAtSecs: UInt64(Date().timeIntervalSince1970)
        )
        let save = enqueueForSending(pending)
        guard let saved = await finishSaving(save) else { return }
        guard connectionMode == save.mode else {
            pendingDispatches.fail(pending.id, message: Self.switchedBeforeSendMessage, cause: .refused)
            return
        }
        recorder.record(level: .info, event: "dispatch_queued", detail: "row=\(pending.id)")
        await send(pending, mayRestoreDraft: saved.mayRestoreDraft)
    }

    struct QueuedDraft {
        fileprivate let pending: PendingDispatch
        fileprivate let owner: CurrentPromptDraft
        fileprivate let revision: UInt64
        fileprivate let mode: RelayConnectionMode
        fileprivate let denials: UInt64
        fileprivate let menuVisit: UInt64
        fileprivate let scope: UInt64
        fileprivate let choice: UInt64
        fileprivate let preference: SessionModelPreference
    }

    struct SavedDraft {
        let mayRestoreDraft: Bool
    }

    func enqueueForSending(_ pending: PendingDispatch) -> QueuedDraft {
        let save = QueuedDraft(pending: pending, owner: currentDraft, revision: currentDraft.revision,
                               mode: connectionMode, denials: relayDenials, menuVisit: menuHistoryVisit, scope: draftScopeRevision,
                               choice: providerChoiceRevision, preference: modelPreference)
        pendingDispatches.enqueue(pending)
        return save
    }

    func finishSaving(_ save: QueuedDraft) async -> SavedDraft? {
        let pending = save.pending
        guard await dispatchFile.containsSavedRow(pending) else {
            pendingDispatches.remove(pending.id)
            errorMessage = "Vapor could not save your prompt for sending. It remains in the composer."
            return nil
        }
        // A rejected relay read can finish while the disk write is in flight.
        // No launch left this Mac, so keep the draft and remove the unsent row.
        guard !save.mode.isCloudRelay || (save.denials == relayDenials && !state.subscriptionRequired) else {
            pendingDispatches.remove(pending.id)
            return nil
        }
        if save.mode.isCloudRelay, save.mode == connectionMode, allMacsOffline {
            pendingDispatches.remove(pending.id)
            return nil
        }
        // Saving a prompt can overlap an edit, another provider choice, or a
        // return to the same Mac. Only consume the draft we captured.
        let consumed = !save.owner.hasMarkedText && save.owner.consume(revision: save.revision)
            && currentDraft === save.owner
        let submittedChoice = consumed && providerChoiceRevision == save.choice
            && selectedProvider == pending.provider && modelPreference == save.preference
        if submittedChoice { selectedProvider = nil }
        if consumed {
            if browsingPromptHistory, menuHistoryVisit == save.menuVisit, composerIsIdle,
               connectionMode == save.mode, SessionIdentity.same(dispatchHost, pending.hostId),
               visiblePendingDispatches.contains(where: { $0.id == pending.id }) {
                browsingPromptHistory = false
            }
        }
        return SavedDraft(mayRestoreDraft: submittedChoice && draftScopeRevision == save.scope)
    }

    /// A button for one attempt must never act on a different attempt. A row
    /// without a known connection is visible everywhere for draft recovery.
    /// spec[impl ui.action.check-before-repeat]
    private func currentAttempt(_ attempt: PendingDispatch) -> PendingDispatch? {
        guard let row = visiblePendingDispatches.first(where: { SessionIdentity.same($0.id, attempt.id) }),
              row == attempt, SessionIdentity.same(row.connection, attempt.connection),
              SessionIdentity.same(row.hostId, attempt.hostId),
              row.prompt.utf8.elementsEqual(attempt.prompt.utf8),
              row.composerText.utf8.elementsEqual(attempt.composerText.utf8) else { return nil }
        return row
    }

    func retryDispatch(_ attempt: PendingDispatch) async {
        guard let row = currentAttempt(attempt),
              PendingDispatchActions(row, connection: connectionMode, state: state, canEdit: false).recovery != nil,
              let pending = pendingDispatches.requeue(row.id, nowSecs: UInt64(Date().timeIntervalSince1970),
                                                      knownSessions: listedSessions(withPrompt: row.prompt)) else { return }
        await send(pending, mayRestoreDraft: selectedProvider == nil)
    }

    /// A recording owns the composer before the first word arrives. A late refusal and
    /// the Edit button both wait until the last words reach the editor.
    // spec[impl writing.send.draft-only]
    private var composerIsIdle: Bool {
        !speech.isRecordingOpen && speechInsertion == nil && !currentDraft.hasUnfinishedSpeech
            && !currentDraft.hasMarkedText && currentDraft.body.isEmpty
    }

    var canEditFailedDispatch: Bool { composerIsIdle }

    var canFollowDispatchedSession: Bool {
        composerIsIdle && pendingDispatches.visible(selectedHostId: nil, connection: connectionMode.connectionKey).isEmpty
    }

    @discardableResult
    func editFailedDispatch(ifCurrent attempt: PendingDispatch) -> Bool {
        guard let row = currentAttempt(attempt) else { return false }
        return editFailedDispatch(row.id)
    }

    /// Moves a failed prompt back into the empty composer and takes its row off the list.
    /// With a draft in the composer nothing changes and the row stays.
    @discardableResult
    func editFailedDispatch(_ id: String) -> Bool {
        guard canEditFailedDispatch,
              let pending = visiblePendingDispatches.first(where: { $0.id == id && $0.isFailed }) else { return false }
        guard currentDraft.replaceDocument(text: pending.composerText, attachments: pending.attachments) else { return false }
        if currentDraft.flush() { pendingDispatches.remove(id) }
        if let route = pending.route { modelPreference = route }
        selectedProvider = pending.provider
        promptFocusRequest &+= 1
        return true
    }

    func dismissPendingDispatch(_ id: String) {
        guard visiblePendingDispatches.contains(where: { $0.id == id && $0.isFailed }) else { return }
        pendingDispatches.remove(id)
    }

    private func send(_ pending: PendingDispatch, mayRestoreDraft: Bool) async {
        let destination = client
        let denialsAtSend = relayDenials
        let generation = connectionGeneration
        let delivery = activeConnection
        var currentDestination: Bool {
            destination.mode == connectionMode && (!destination.mode.isCloudRelay ||
                (delivery === activeConnection && denialsAtSend == relayDenials && !state.subscriptionRequired))
        }
        var currentRelayRead: Bool {
            currentDestination && generation == connectionGeneration && !Task.isCancelled
        }
        let scope = draftScopeRevision
        let choice = providerChoiceRevision
        let revision = currentDraft.revision
        let preference = modelPreference

        // The all-hosts list can show a refused prompt for another Mac. Only an
        // explicit Edit may move it to a different destination or a newer draft.
        // spec[impl writing.send.draft-only]
        let restoreDraft = { [self, weak owner = currentDraft] (message: String) in
            guard mayRestoreDraft, owner === currentDraft, draftScopeRevision == scope,
                  currentDraft.revision == revision, providerChoiceRevision == choice,
                  selectedProvider == nil, modelPreference == preference,
                  destination.mode == connectionMode,
                  let row = pendingDispatches.pending.first(where: { $0.id == pending.id }) else { return }
            if let host = dispatchHost {
                // Starting a receipted launch can bind a previously unspecified host.
                guard SessionIdentity.same(host, row.hostId) else { return }
            } else {
                guard pending.hostId == nil, state.hosts.isEmpty else { return }
            }
            if editFailedDispatch(pending.id) { errorMessage = message }
        }

        let start = Date()
        var receipt: NativeModelDispatch.Receipt?
        let checking = pending.launchID != nil
        let report = featureReporter()
        do {
            if checking {
                guard case .local(let endpoint) = destination.mode, endpoint == .defaultLocal,
                      pending.connection == destination.mode.connectionKey, pending.hostId != nil,
                      pending.canTrackLaunch else { throw NativeModelDispatch.StartError.unconfirmed }
            }
            var target = pending.hostId
            // A stored retry bypasses the composer.
            if !pending.attachments.isEmpty, destination.mode.route == .remoteDaemon {
                pendingDispatches.fail(pending.id, message: Self.remoteAttachmentNotice, cause: .refused)
                return
            }
            if !pending.attachments.isEmpty, destination.mode.isCloudRelay {
                let thisMac = await localAttachmentHost()
                guard currentRelayRead else {
                    // Nothing was sent. The prompt stays on the connection it was meant for.
                    pendingDispatches.fail(pending.id, message: Self.switchedBeforeSendMessage, cause: .refused)
                    return
                }
                guard let thisMac, target == nil || SessionIdentity.same(target, thisMac) else {
                    // Nothing was sent: hand the draft back so the person can fix the target,
                    // or, with a new draft already in the composer, keep it as a failed row.
                    let message = "Attachments are files on this Mac. Choose this Mac in the Mac picker to send them, or remove them."
                    pendingDispatches.fail(pending.id, message: message)
                    restoreDraft(message)
                    return
                }
                target = thisMac
            }
            var route: SessionModelPreference?
            if pending.route != nil || pending.provider != nil {
                do {
                    let receiptHost: String?
                    if let selected = pending.route {
                        (route, receiptHost) = try await destination.prepareDispatch(selected, hostId: target)
                    } else {
                        receiptHost = try await destination.providerReceiptHost(hostId: target)
                        if receiptHost != nil, !pending.canTrackLaunch { throw VaporClientError.invalidResponse }
                    }
                    guard destination.mode == connectionMode, !Task.isCancelled else { throw CancellationError() }
                    if let id = pending.launchID {
                        guard pendingDispatches.hasQueuedLaunch(pending.id, launchID: id) else { throw CancellationError() }
                        guard let host = receiptHost, let target, host.utf8.elementsEqual(target.utf8) else {
                            throw NativeModelDispatch.StartError.unconfirmed
                        }
                        receipt = .check(id)
                    } else if let host = receiptHost {
                        guard let row = pendingDispatches.beginLaunch(pending.id, on: host),
                              let id = row.launchID else { throw CancellationError() }
                        guard await dispatchFile.containsSavedRow(row) else {
                            pendingDispatches.releaseUnsentLaunch(pending.id, launchID: id)
                            throw VaporClientError.httpError(statusCode: 422, message: "Vapor could not save this launch. Check free space and retry.")
                        }
                        guard destination.mode == connectionMode, !Task.isCancelled,
                              pendingDispatches.hasQueuedLaunch(row.id, launchID: id) else {
                            pendingDispatches.releaseUnsentLaunch(pending.id, launchID: id)
                            throw CancellationError()
                        }
                        receipt = .start(id)
                        target = host
                    }
                } catch {
                    if checking { throw error }
                    // Only the read ran. Keep a recoverable draft, even if the meta request timed out.
                    if error is CancellationError || (destination.mode.isCloudRelay && !currentRelayRead) {
                        pendingDispatches.fail(pending.id, message: Self.switchedBeforeSendMessage, cause: .refused)
                        return
                    }
                    pendingDispatches.fail(pending.id, message: error.localizedDescription, cause: .refused)
                    restoreDraft(error.localizedDescription)
                    // Restore against the original Mac before a denial retires its host list.
                    // A forwarded 403 can concern this operation alone.
                    if destination.mode.isCloudRelay, let denial = error as? VaporClientError {
                        switch denial {
                        case .unauthorized, .subscriptionRequired: _ = handleReadDenial(denial)
                        default: break
                        }
                    }
                    return
                }
            }
            // Metadata lookup can outlive the host list that admitted the launch.
            guard !destination.mode.isCloudRelay || (currentRelayRead && canRouteToMac(target)) else {
                let message = currentRelayRead && allMacsOffline ? Self.offlineNotice : Self.switchedBeforeSendMessage
                pendingDispatches.fail(pending.id, message: message, cause: .refused)
                return
            }
            let req = DispatchRequest(
                prompt: pending.prompt,
                project: pending.project,
                cwd: nil,
                provider: pending.provider,
                hostId: target,
                route: route
            )
            let resp: DispatchResponse
            let personPrompt = !checking && pending.attachments.isEmpty
                && pending.prompt.utf8.elementsEqual(pending.composerText.utf8)
            if case .local(let endpoint) = destination.mode, route != nil || receipt != nil {
                let identify = personPrompt && daemonFeatures?.features.contains("links-writing-v1") == true
                resp = try await NativeModelDispatch.start(req, endpoint: endpoint,
                                                           personPrompt: identify,
                                                           receipt: receipt, run: runModelCLI)
            } else {
                guard receipt == nil && !checking else { throw NativeModelDispatch.StartError.unconfirmed }
                resp = try await destination.dispatchTask(req, personPrompt: personPrompt)
            }
            var task = resp.task
            if task.hostId == nil { task.hostId = target }
            // Settle an accepted prompt exactly once, even after losing access.
            // Only the original relay visit can display, select, or refresh the result.
            pendingDispatches.resolve(pending.id, with: task)
            if let outcome = TelemetryFeature.acceptedDispatch(
                current: currentDestination && !Task.isCancelled, preview: false, recheck: checking
            ) { report(outcome) }
            guard currentDestination, !Task.isCancelled else { return }
            noteDaemonAnswered()
            acceptDispatchedTask(task, hostId: target)
            recorder.record(
                level: .info,
                event: "dispatch_task",
                detail: "id=\(task.id) provider=\(task.provider.rawValue)",
                ms: Int(Date().timeIntervalSince(start) * 1000)
            )
            // The main window follows the new session only while the person is not
            // already writing or waiting on the next one.
            if canFollowDispatchedSession,
               state.selectedHostId == nil || SessionIdentity.same(state.selectedHostId, task.hostId) {
                lastDispatch = DispatchSelection(connection: destination.mode.connectionKey, row: pending.id,
                                                 session: task.hostIdentity)
            }
            refreshTasksAndProjects()
        } catch {
            if checking {
                // Even a refusal of the read says nothing about the earlier launch.
                pendingDispatches.fail(pending.id, message: "Vapor could not confirm the original launch. Check Rex before sending a new request.",
                                       cause: .unconfirmed)
                return
            }
            if case .start(let id) = receipt {
                switch error {
                case is CloudHostLinker.ModelCLIUnavailable, NativeModelDispatch.StartError.insideSession,
                     VaporClientError.httpError(401, _),
                     VaporClientError.httpError(403, _), VaporClientError.httpError(422, _):
                    pendingDispatches.releaseUnsentLaunch(pending.id, launchID: id)
                default:
                    let timeout = Self.isDaemonTimeout(error)
                    let message = timeout ? error.localizedDescription : "Vapor could not confirm the launch. Check the receipt on this Mac."
                    pendingDispatches.fail(pending.id, message: message, cause: timeout ? .timedOut : .unconfirmed)
                    if destination.mode == connectionMode {
                        if timeout { noteDaemonTimeout() }
                        refreshTasksAndProjects()
                    }
                    recorder.record(level: .warn, event: "dispatch_task_failed",
                                    detail: timeout ? "cause=timedOut" : "cause=unconfirmed",
                                    ms: Int(Date().timeIntervalSince(start) * 1000))
                    return
                }
            }
            guard currentDestination else {
                // The person switched to another daemon or lost relay access before an answer. The prompt may
                // have been taken, so the row is kept on its own connection, unanswered,
                // unless the answer was a known failure.
                let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
                let cause = cancelled ? .unconfirmed : Self.dispatchFailureCause(error)
                pendingDispatches.fail(pending.id, message: cause.mayStillStart ? Self.switchedBeforeAnswerMessage : error.localizedDescription,
                                       cause: cause)
                recorder.record(level: .warn, event: "dispatch_connection_changed", detail: "cause=\(cause.rawValue) row=\(pending.id)")
                return
            }
            let message: String
            switch error {
            case VaporClientError.subscriptionRequired:
                PoolReducer.markSubscriptionRequired(state: &state)
                message = error.localizedDescription
            case VaporClientError.unauthorized where destination.mode.isCloudRelay:
                // Nothing was sent. A 401 can be a passing error, so the prompt is kept
                // with Retry; if the sign-in is confirmed expired, `expireCloudSession`
                // takes the relay's rows away.
                pendingDispatches.fail(pending.id, message: error.localizedDescription, cause: .refused, tasks: state.tasks)
                reconcileDispatches()
                handleCloudUnauthorized()
                return
            default:
                message = error.localizedDescription
                if Self.isConnectionFailure(error) { connectionErrorMessage = message }
            }
            let cause = Self.dispatchFailureCause(error)
            pendingDispatches.fail(pending.id, message: message, cause: cause, tasks: state.tasks)
            if pending.route != nil || receipt != nil {
                switch error {
                case is CloudHostLinker.ModelCLIUnavailable, NativeModelDispatch.StartError.insideSession,
                     VaporClientError.httpError(422, _):
                    // No session started. Return the prompt only if the composer is free.
                    restoreDraft(message)
                default:
                    break
                }
            }
            // The session the row was shown as is free: an unanswered row may take it.
            reconcileDispatches()
            recorder.record(level: .error, event: "dispatch_task_failed", detail: "cause=\(cause.rawValue) \(message)",
                            ms: Int(Date().timeIntervalSince(start) * 1000))
            if Self.isDaemonTimeout(error) {
                noteDaemonTimeout()
            } else if Self.isDaemonAnswer(error) {
                noteDaemonAnswered()
            }
            // A relay denial can close the stream before this reply arrives.
            // Keep the row, but don't start separate reads on the denied connection.
            // spec[impl ui.action.check-before-repeat]
            if cause.mayStillStart, currentDestination {
                refreshTasksAndProjects()
            }
        }
    }

    func acceptDispatchedTask(_ task: TaskRecord, hostId: String?) {
        recordTaskMutation()
        let now = UInt64(Date().timeIntervalSince1970)
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(task), nowSecs: now, hostId: hostId)
    }

    /// The request never reached the daemon, so the shown error clears once it connects.
    private static func isConnectionFailure(_ error: Error) -> Bool {
        if case VaporClientError.transportUnavailable = error { return true }
        return error is URLError
    }

    static let switchedBeforeSendMessage = "The connection changed before this prompt was sent."
    static let switchedBeforeAnswerMessage = "The connection changed before the daemon answered."

    /// The daemon itself answered with an error. A relay that refuses access or requests
    /// a sign-in, a request that never connected, and a timeout say nothing about it.
    static func isDaemonAnswer(_ error: Error) -> Bool {
        switch error {
        case VaporClientError.subscriptionRequired, VaporClientError.unauthorized, VaporClientError.transportUnavailable,
             VaporClientError.requestTimedOut:
            return false
        case let error as VaporClientError: return !error.isGatewayTimeout
        default: return false
        }
    }

    /// Whether a failed dispatch is a known failure or an unanswered request.
    static func dispatchFailureCause(_ error: Error) -> PendingDispatch.FailureCause {
        switch error {
        case NativeModelDispatch.StartError.unconfirmed, VaporClientError.invalidResponse, is DecodingError,
             is CancellationError, VaporClientError.httpError(500, _), VaporClientError.httpError(502, _):
            return .unconfirmed
        case VaporClientError.requestTimedOut: return .timedOut
        case VaporClientError.transportUnavailable: return .unreachable
        // The relay or a proxy gave up waiting for the host, which may have taken the prompt.
        case let error as VaporClientError where error.isGatewayTimeout: return .timedOut
        case let error as URLError:
            switch error.code {
            // The request may have been sent before the connection dropped.
            case .networkConnectionLost, .cancelled: return .unconfirmed
            case .timedOut: return .timedOut
            default: return .unreachable
            }
        default: return .refused
        }
    }

    /// Old local snapshots omit the host. An unqualified row can refer to one Mac only.
    private func matchesSessionTarget(_ task: TaskRecord, on host: String?, requiresListing: Bool) -> Bool {
        let sole = state.hosts.count == 1 ? state.hosts[0].hostId : nil
        guard task.hostId != nil || state.hosts.count <= 1,
              SessionIdentity.same(task.hostId ?? sole, host),
              state.selectedHostId == nil || SessionIdentity.same(state.selectedHostId, host),
              state.hosts.isEmpty || state.hosts.contains(where: { SessionIdentity.same($0.hostId, host) }),
              !connectionMode.isCloudRelay || host?.isEmpty == false else { return false }
        if state.tasks.isEmpty { return !requiresListing && !sessionsLoaded && !connectionMode.isCloudRelay }
        var match: TaskRecord?
        for row in state.tasks where SessionIdentity.same(row.id, task.id) {
            guard SessionIdentity.same(row.hostId ?? sole, host) else {
                if task.hostId == nil { return false }
                continue
            }
            guard match == nil else { return false }
            match = row
        }
        guard var current = match else { return false }
        current.hostId = task.hostId
        return current.hasSameArchiveBinding(as: task)
    }

    /// Shows a session in Rex. The daemon finds where the session's pane is now, makes its
    /// tab the active one, and asks Rex to show it. On this Mac the app then brings Rex
    /// forward, once the daemon has said the session is there: Rex comes to the front
    /// already on the right session, and stays where it is when the session is gone.
    ///
    /// Only the latest request's answer acts. A person who clicks another session while
    /// the first is slow gets the second, and the first one's answer, late or failed,
    /// changes nothing.
    func focusTask(_ task: TaskRecord) async {
        let start = Date()
        let destination = client
        let isLocal = destination.mode.isLocalLoopback
        let host = task.hostId ?? (state.hosts.count == 1 ? state.hosts[0].hostId : nil)
        let requiresListing = sessionsLoaded || !state.tasks.isEmpty
        focusRequests &+= 1
        let request = focusRequests
        let isCurrent: RexPresenter.IsCurrent = { [weak self] in
            guard let self, !Task.isCancelled, request == self.focusRequests,
                  destination.mode == self.connectionMode else { return false }
            return self.matchesSessionTarget(task, on: host, requiresListing: requiresListing)
        }
        guard isCurrent() else { return }
        let report = featureReporter()
        if isLocal { rexPresenter.yieldActivation() }
        await performBusyAction(eventName: "focus_task", failure: "Couldn't open this session in Rex") {
            let resp: FocusTaskResponse
            do {
                resp = try await destination.focusTask(id: task.id, hostId: host)
            } catch VaporClientError.httpError(let statusCode, _) where statusCode == 409 {
                // The daemon skipped this request for a later one, and Rex shows that session.
                self.recorder.record(level: .info, event: "open_in_rex_replaced", detail: "id=\(task.id)")
                return
            } catch let error where !isCurrent() {
                // An earlier click failed after a later one asked for another session.
                self.recorder.record(level: .warn, event: "open_in_rex_stale_failed",
                                     detail: "id=\(task.id) \(error.localizedDescription)")
                return
            }
            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
            let latest = isCurrent()
            self.recorder.record(
                level: .info,
                event: "focus_task",
                detail: "id=\(task.id) session=\(resp.rexSession) block=\(resp.focusedBlock) "
                    + "shown=\(!resp.needsAppActivate) latest=\(latest)",
                ms: elapsedMs
            )
            guard latest else { return }
            let sessionFound = !resp.rexSession.isEmpty
            if isLocal, sessionFound {
                // Rex's app refused or was not there to ask: its script interface shows the session.
                let script = resp.needsAppActivate
                    ? RexFocusHelper.appleScript(session: resp.rexSession, label: resp.rexSessionLabel)
                    : nil
                self.presentRex(script: script, isCurrent: isCurrent, report: report)
            } else if sessionFound, !resp.needsAppActivate {
                report(.openInRex)
            }
            if !resp.focusedBlock {
                if !sessionFound {
                    self.showNotice(VaporNotice(
                        tone: .warning,
                        message: "That session is no longer open in Rex."
                    ))
                } else if task.rexBlock?.isEmpty == false {
                    // Rex switched to the right window, but the session's own pane was
                    // closed there: say so rather than leave the person looking for it.
                    let message = isLocal
                        ? "That session's pane is no longer open in Rex. Its window is in front."
                        : "That session's pane is no longer open in Rex on its host."
                    self.showNotice(VaporNotice(tone: .warning, message: message))
                }
            }
        }
    }

    func archiveSession(_ task: TaskRecord, action: SessionArchiveAction) async -> SessionArchiveOutcome? {
        guard allowConnections else { return nil }
        let destination = client
        beginBusy()
        defer { endBusy() }
        do {
            guard !destination.mode.isCloudRelay || task.hostId?.isEmpty == false else {
                showNotice(VaporNotice(tone: .warning, message: "Select the paired host that owns this session before archiving it."))
                return nil
            }
            let expected = task.hostId ?? (state.hosts.count == 1 ? state.hosts[0].hostId : nil)
            let features = try await destination.fetchFeatures(hostId: task.hostId)
            guard currentArchiveSelection(task, origin: destination.mode) != nil, !Task.isCancelled else { return nil }
            guard let features, features.features.contains("confirmed-session-archive"),
                  let host = features.host, !host.isEmpty, expected == nil || SessionIdentity.same(expected, host),
                  matchesSessionTarget(task, on: expected, requiresListing: true) else {
                showNotice(VaporNotice(tone: .warning, message: "The selected host cannot confirm this archive. Check its identity and update its Vapor daemon."))
                return nil
            }
            let outcome = try await destination.archiveSession(task, action: action, confirmedHost: host)
            guard destination.mode == connectionMode, !Task.isCancelled else { return nil }
            return outcome
        } catch {
            guard destination.mode == connectionMode, !Task.isCancelled else { return nil }
            if case VaporClientError.httpError(let code, _) = error, code == 404 || code == 405 {
                showNotice(VaporNotice(tone: .warning, message: "The host could not confirm this archive. Check the session and update its Vapor daemon."))
            } else {
                showNotice(VaporNotice(tone: .warning, message: error.localizedDescription))
            }
            return nil
        }
    }

    /// Closes a session's pane in Rex; the session moves to Closed.
    func closeTask(_ task: TaskRecord) async {
        await controlTask(task, verb: "close", event: "close_task") { client, host in
            try await client.closeTask(id: task.id, updatedAt: task.updatedAtSecs, hostId: host)
        }
    }

    /// Interrupts a working session; it stays open and turns ready once the agent stops.
    func stopTask(_ task: TaskRecord) async {
        await controlTask(task, verb: "stop", event: "stop_task") { client, host in
            try await client.stopTask(id: task.id, hostId: host)
        }
    }

    private func controlTask(
        _ task: TaskRecord,
        verb: String,
        event: String,
        _ call: (VaporClient, String?) async throws -> TaskRecord
    ) async {
        guard allowConnections else { return }
        let destination = client
        let host = task.hostId ?? (state.hosts.count == 1 ? state.hosts[0].hostId : nil)
        func isCurrent() -> Bool {
            !Task.isCancelled && destination.mode == connectionMode
                && matchesSessionTarget(task, on: host, requiresListing: true)
        }
        guard isCurrent() else { return }
        beginBusy()
        defer { endBusy() }
        do {
            let updated = try await call(destination, host)
            guard isCurrent(), updated.hostId == nil || SessionIdentity.same(updated.hostId, host) else { return }
            var bound = updated
            bound.hostId = task.hostId
            guard bound.hasSameArchiveBinding(as: task) else { return }
            recordTaskMutation()
            let now = UInt64(Date().timeIntervalSince1970)
            _ = PoolReducer.reduce(state: &state, event: .taskUpdated(updated), nowSecs: now, hostId: host)
            notifyBadgeIfNeeded()
            recorder.record(level: .info, event: event, detail: "id=\(task.id)")
        } catch where !isCurrent() {
            return
        } catch VaporClientError.httpError(let code, let message)
            where ((code == 404 || code == 405) && message.isEmpty)
            || (code == 403 && message.contains("unavailable through Cloud Relay")) {
            // An older daemon has no such route, or its relay does not forward it.
            showNotice(VaporNotice(tone: .warning, message: "Update the Vapor daemon to \(verb) sessions from here."))
        } catch {
            showNotice(VaporNotice(tone: .warning, message: "Couldn't \(verb) this session: \(error.localizedDescription)"))
            recorder.record(level: .warn, event: "\(event)_failed", detail: error.localizedDescription)
        }
    }

    /// Loads the daemon's extensions for Settings. `reload` first asks the daemon to read
    /// its extensions folder again.
    func refreshPlugins(reload: Bool = false) async {
        // A replay or a preview must never talk to a real daemon.
        guard allowConnections, !isLoadingPlugins else { return }
        isLoadingPlugins = true
        defer { isLoadingPlugins = false }
        do {
            plugins = reload ? try await client.reloadPlugins() : try await client.fetchPlugins()
            pluginsError = nil
        } catch VaporClientError.httpError(let statusCode, _) where reload && (statusCode == 404 || statusCode == 405) {
            pluginsError = "Reloading extensions needs vapord 0.5 or newer. Restart the daemon to pick up changes."
            // Keep the list already shown if the plain fetch fails as well.
            if let listed = try? await client.fetchPlugins() {
                plugins = listed
            }
        } catch {
            pluginsError = error.localizedDescription
        }
    }

    /// Ejects an editable copy of a built-in extension into `~/.config/vapor/plugins/<shortName>`,
    /// reloads `vapord`'s extensions list, and reveals the script in Finder.
    func ejectBuiltinPlugin(_ shortName: String) async {
        guard allowConnections, !isLoadingPlugins, connectionMode.isLocalLoopback else { return }
        pluginsError = nil
        let home = NSHomeDirectory()
        guard let vaporPath = LocalVaporCLIDiscovery.findExecutable(homeDirectory: home) else {
            pluginsError = "Local vapor CLI not found in ~/.local/bin, /opt/homebrew/bin or /usr/local/bin."
            return
        }
        isLoadingPlugins = true
        let outcome = await Task.detached(priority: .userInitiated) {
            Self.runProcess(executable: vaporPath, arguments: ["plugin", "eject", shortName])
        }.value
        isLoadingPlugins = false
        if outcome.status != 0 {
            pluginsError = outcome.stderr.isEmpty
                ? "vapor plugin eject \(shortName) exited with status \(outcome.status)."
                : outcome.stderr
            return
        }
        await refreshPlugins(reload: true)
        let pluginDir = URL(fileURLWithPath: "\(home)/.config/vapor/plugins/\(shortName)", isDirectory: true)
        let scriptFile = pluginDir.appendingPathComponent("name.sh")
        let revealTarget = FileManager.default.fileExists(atPath: scriptFile.path) ? scriptFile : pluginDir
        NSWorkspace.shared.activateFileViewerSelecting([revealTarget])
    }

    /// Brings Rex forward, after running `script` when the daemon could not make Rex's
    /// app show the session itself.
    private func presentRex(script: String?, isCurrent: @escaping RexPresenter.IsCurrent,
                            report: @escaping @MainActor (TelemetryFeature) -> Void) {
        let presenter = rexPresenter
        Task { @MainActor in
            guard isCurrent() else { return }
            let error = await presenter.present(script, isCurrent)
            guard isCurrent() else { return }
            guard let errorCode = error else {
                report(.openInRex)
                return
            }
            self.recorder.record(level: .warn, event: "focus_task_script", detail: "code=\(errorCode)")
            self.showNotice(VaporNotice(
                tone: .warning,
                message: RexFocusHelper.failureMessage(errorCode: errorCode),
                primaryAction: errorCode == -1743
                    ? VaporNoticeAction(label: "Open Automation Settings") {
                        NSWorkspace.shared.open(PermissionKind.automation.settingsURL)
                    }
                    : nil
            ))
        }
    }

    // MARK: - HTTP Actions

    func maybeAutoSyncUsage(maxAgeSecs: UInt64 = 45, minAttemptGapSecs: UInt64 = 30) {
        guard case .connected = state.connection, !isSyncingUsage else { return }
        let now = UInt64(Date().timeIntervalSince1970)
        // Each automatic sync that fails widens the gap, so a daemon that is slow to
        // answer is not asked again every minute.
        guard UsageFreshnessFormatter.mayAttemptAutoSync(lastAttemptSecs: lastUsageSyncAttemptSecs, nowSecs: now,
                                                         minGapSecs: minAttemptGapSecs,
                                                         consecutiveFailures: autoSyncFailures) else { return }
        guard UsageFreshnessFormatter.shouldAutoSync(
            accounts: state.filteredAccounts,
            lastSnapshotAtSecs: state.lastSnapshotAtSecs,
            nowSecs: now,
            maxAgeSecs: maxAgeSecs
        ) else {
            return
        }
        syncUsageTask?.cancel()
        syncUsageTask = Task { [weak self] in
            await self?.syncUsage(userInitiated: false)
        }
    }

    /// A burst of meter updates shares one cached snapshot read. Forecasting finishes
    /// asynchronously on the daemon, so an incomplete read gets one delayed retry.
    func refreshTrailRunways(for meters: Set<TrailRunways.Meter>, settlingDelay: Duration? = nil) async {
        guard allowConnections, connectionMode.isLocalLoopback, !meters.isEmpty else { return }
        let operation = UUID()
        trailRead = operation
        let activeClient = client
        func current() -> Bool {
            !Task.isCancelled && trailRead == operation && connectionMode == activeClient.mode
                && meters == TrailRunways.meters(in: state.filteredAccounts)
        }
        // The daemon evaluates up to two forecasts at a time, with a three-second timeout each.
        let settle = settlingDelay ?? .seconds(min(30, 1 + 3 * ((meters.count + 1) / 2)))
        for delay in [Duration.milliseconds(150), settle] {
            do { try await Task.sleep(for: delay) } catch { return }
            guard current() else { return }
            let result = try? await activeClient.fetchLocalTrailRunways()
            guard current() else { return }
            trailRunways = result ?? TrailRunways()
            rememberEmails()
            let now = UInt64(Date().timeIntervalSince1970)
            if meters.allSatisfy({ trailRunways.hasEstimate(for: $0, at: now) }) { return }
        }
    }

    func probeNow(hostId: String? = nil) async {
        await syncUsage(userInitiated: true, hostId: hostId)
    }

    var canSyncUsage: Bool {
        !isSyncingUsage && !usageTargets(state.selectedHostId).isEmpty
    }

    private func usageTargets(_ hostID: String?) -> [String?] {
        guard connectionMode.isCloudRelay else { return [hostID] }
        if let hostID { return state.uniqueHost(hostID)?.online == true ? [hostID] : [] }
        return state.currentMacChoices.filter(\.online).map { $0.hostId }
    }

    func syncUsage(userInitiated: Bool = false, hostId: String? = nil) async {
        // Asking by hand puts the automatic sync back on its usual schedule, also while
        // an automatic one is in flight and this call has nothing more to do.
        if userInitiated { autoSyncFailures = 0 }
        guard !isSyncingUsage else { return }
        let targetClient = client
        let targetHostId = hostId ?? state.selectedHostId
        let targetHosts = usageTargets(targetHostId)
        guard !targetHosts.isEmpty else { return }
        let operation = UUID()
        usageSyncOperation = operation
        isSyncingUsage = true
        let startSecs = UInt64(Date().timeIntervalSince1970)
        lastUsageSyncAttemptSecs = startSecs
        let previousLatest = UsageFreshnessFormatter.latestSyncTimestamp(
            accounts: state.filteredAccounts,
            lastSnapshotAtSecs: state.lastSnapshotAtSecs
        )
        let start = Date()
        defer {
            if usageSyncOperation == operation {
                isSyncingUsage = false
                usageSyncOperation = nil
            }
        }

        do {
            for target in targetHosts {
                guard !Task.isCancelled, usageSyncOperation == operation,
                      connectionMode == targetClient.mode else { return }
                // Another Mac can leave the list while a previous probe runs.
                if targetClient.mode.isCloudRelay, state.uniqueHost(target)?.online != true { continue }
                let snapshot = try await targetClient.probeSnapshot(hostId: target)
                guard !Task.isCancelled, usageSyncOperation == operation,
                      connectionMode == targetClient.mode else { return }
                // Relay snapshots are aggregated on the event stream. A single
                // host's RPC response must not replace the other hosts' accounts.
                if !targetClient.mode.isCloudRelay, let snapshot {
                    let now = UInt64(Date().timeIntervalSince1970)
                    _ = PoolReducer.reduce(state: &state, event: .snapshot(snapshot), nowSecs: now)
                    notifyBadgeIfNeeded()
                }
            }
            let now = UInt64(Date().timeIntervalSince1970)
            nowSecs = now
            autoSyncFailures = 0
            noteDaemonAnswered()
            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
            recorder.record(
                level: .info,
                event: userInitiated ? "probe_now" : "auto_sync_usage",
                detail: "ok",
                ms: elapsedMs
            )
        } catch {
            guard !Task.isCancelled, usageSyncOperation == operation,
                  connectionMode == targetClient.mode else { return }
            if case VaporClientError.subscriptionRequired = error {
                PoolReducer.markSubscriptionRequired(state: &state)
                errorMessage = error.localizedDescription
                return
            }
            if case VaporClientError.unauthorized = error {
                errorMessage = error.localizedDescription
                return
            }
            if !userInitiated { autoSyncFailures += 1 }
            if Self.isDaemonTimeout(error) { noteDaemonTimeout() } else if Self.isDaemonAnswer(error) { noteDaemonAnswered() }
            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
            recorder.record(
                level: .warn,
                event: userInitiated ? "probe_now_failed" : "auto_sync_usage_failed",
                detail: userInitiated ? error.localizedDescription
                    : "\(error.localizedDescription) next_in=\(UsageFreshnessFormatter.retryGapSecs(consecutiveFailures: autoSyncFailures))s",
                ms: elapsedMs
            )
            let currentLatest = UsageFreshnessFormatter.latestSyncTimestamp(
                accounts: state.filteredAccounts,
                lastSnapshotAtSecs: state.lastSnapshotAtSecs
            )
            let receivedPartialUpdates = (currentLatest ?? 0) > (previousLatest ?? 0)
            if userInitiated && !receivedPartialUpdates {
                showNotice(
                    VaporNotice(
                        tone: .warning,
                        message: "Usage sync is taking longer than usual. Vapor keeps trying in the background.",
                        primaryAction: VaporNoticeAction(label: "Retry") { [weak self] in
                            guard let self, self.connectionMode == targetClient.mode else { return }
                            Task { await self.syncUsage(userInitiated: true, hostId: targetHostId) }
                        }
                    )
                )
            }
        }
    }

    @discardableResult
    func ensureBuiltInPluginsConfigured(homeDir: String = NSHomeDirectory(),
                                       bundlePath: String = Bundle.main.bundlePath) -> Bool {
        guard connectionMode.isLocalLoopback else { return false }
        if let localResetActions { return localResetActions.configure() }
        localBrowserPath = LocalBrowserDiscovery.findExecutable(homeDir: homeDir, bundlePath: bundlePath)
        localClaudeResetPath = LocalPluginDiscovery.findClaudeResetExecutable(homeDir: homeDir, bundlePath: bundlePath)

        // Never persist ephemeral DMG or AppTranslocation paths into ~/.config/vapor/plugins or ~/.local/bin.
        if LocalDaemonDiscovery.isTranslocatedOrDMG(bundlePath: bundlePath) {
            recorder.record(level: .warn, event: "plugin_auto_config_skipped", detail: "translocated_or_dmg")
            return false
        }

        let fm = FileManager.default
        let localBinDir = URL(fileURLWithPath: "\(homeDir)/.local/bin", isDirectory: true)
        var changedAny = false

        // Clean up any stale legacy `claude-reset` plugin manifest pointing at a missing helper
        // bundle — Claude resets are now handled directly via Vapor Browser.
        let legacyResetManifestPath = LocalPluginDiscovery.claudeResetManifestPath(homeDir: homeDir)
        let legacyResetHealth = LocalPluginDiscovery.inspectManifest(atPath: legacyResetManifestPath)
        if case .stale = legacyResetHealth {
            try? fm.removeItem(atPath: legacyResetManifestPath)
            let legacyDir = URL(fileURLWithPath: legacyResetManifestPath).deletingLastPathComponent()
            if (try? fm.contentsOfDirectory(atPath: legacyDir.path))?.isEmpty == true {
                try? fm.removeItem(at: legacyDir)
            }
            recorder.record(level: .info, event: "plugin_stale_removed", detail: "claude-reset (\(legacyResetHealth.summaryLabel))")
            changedAny = true
        } else if case .translocated = legacyResetHealth {
            try? fm.removeItem(atPath: legacyResetManifestPath)
            recorder.record(level: .info, event: "plugin_stale_removed", detail: "claude-reset (\(legacyResetHealth.summaryLabel))")
            changedAny = true
        }

        if let browserExec = localBrowserPath {
            let manifestPath = LocalPluginDiscovery.browserManifestPath(homeDir: homeDir)
            let health = LocalPluginDiscovery.inspectManifest(atPath: manifestPath)
            if health.needsRepair {
                do {
                    let manifestURL = URL(fileURLWithPath: manifestPath)
                    try fm.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let manifest = LocalPluginDiscovery.renderBrowserManifest(executablePath: browserExec)
                    try manifest.write(to: manifestURL, atomically: true, encoding: .utf8)

                    try? fm.createDirectory(at: localBinDir, withIntermediateDirectories: true)
                    let symlinkPath = localBinDir.appendingPathComponent("vapor-browser").path
                    if !fm.fileExists(atPath: symlinkPath) {
                        try? fm.createSymbolicLink(atPath: symlinkPath, withDestinationPath: browserExec)
                    }

                    recorder.record(
                        level: .info,
                        event: "plugin_auto_configured",
                        detail: "browser (\(health.summaryLabel)) -> \(browserExec)"
                    )
                    changedAny = true
                } catch {
                    recorder.record(level: .error, event: "plugin_auto_config_failed", detail: "browser: \(error.localizedDescription)")
                }
            }
        }

        // The daemon watches this directory and reloads repaired manifests in place.
        return changedAny
    }

    /// The name from Sharing settings. `Host.current().localizedName` can block the main
    /// thread for seconds on name resolution.
    nonisolated static func computerName() -> String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Vapor for Mac"
    }

    func canManageLocalAccount(hostId: String?) -> Bool {
        let state = accountPresentation
        guard connectionMode.isLocalLoopback, state.hosts.count <= 1 else { return false }
        guard let hostId else { return true }
        return !hostId.isEmpty && SessionIdentity.same(state.hosts.first?.hostId, hostId)
    }

    private var usesLocalBrowserForSignIn: Bool {
        guard let parts = URLComponents(url: browserBaseURL, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return false }
        return DaemonEndpoint.parse(browserBaseURL.absoluteString)?.isLocalLoopback == true
    }

    /// Browser inventory reports profiles and tabs. Signing in is a person action for one local account.
    func offersBrowserSetup(for account: AccountRecord) -> Bool {
        guard usesManagedHostEndpoint,
              account.provider == .claude || account.provider == .antigravity,
              case .connected(hasInitialSnapshot: true) = state.connection
        else { return false }
        let target = AccountActionTarget(row: account, origin: connectionMode, hosts: state.hosts)
        return target.isLocal && target.canUseHost(in: state) && usesLocalBrowserForSignIn
    }

    private func localBrowserAccount(id: String, hostId: String?) -> AccountRecord? {
        guard canManageLocalAccount(hostId: hostId) else { return nil }
        let candidates = state.accounts.filter { account in
            SessionIdentity.same(account.id, id) && offersBrowserSetup(for: account)
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// A sign-in notice or Browser completion can arrive after the harness moved.
    private func currentBrowserAccount(_ account: AccountRecord, hostId: String?) -> AccountRecord? {
        guard let current = localBrowserAccount(id: account.id, hostId: hostId),
              AccountActionTarget(row: account, origin: connectionMode, hosts: state.hosts).matches(current)
        else { return nil }
        return current
    }

    func openBrowserSignIn(for account: AccountRecord, hostId: String? = nil) {
        let accountId = account.id
        let target = AccountActionTarget(row: account, origin: connectionMode, hosts: state.hosts)
        let targetHostId = hostId ?? target.hostID ?? state.selectedHostId
        guard target.current(in: state, mode: connectionMode) != nil else { return }
        guard let current = currentBrowserAccount(account, hostId: targetHostId) else { return }
        if let localResetActions {
            localResetActions.signIn(accountId)
            return
        }
        let homeDir = NSHomeDirectory()
        let browserPath = localBrowserPath
            ?? LocalBrowserDiscovery.findExecutable(homeDir: homeDir, bundlePath: Bundle.main.bundlePath)
        guard let browserPath else {
            errorMessage = "Vapor Browser not found. Install or start Vapor Browser to sign in."
            return
        }
        localBrowserPath = browserPath

        let displayLabel = AccountDisplayFormatter.cleanLabel(current.label)
        let isAntigravity = current.provider == .antigravity
        let profileName = isAntigravity
            ? (current.exclusiveSlot?.browserProfile.flatMap { $0.isEmpty ? nil : $0 } ?? accountId)
            : accountId
        let message = isAntigravity
            ? "Sign in to Google as \(displayLabel) for Antigravity, then choose Return to agent."
            : "Sign in to Claude for \(displayLabel), then choose Return to agent."

        let process = Process()
        let stdoutPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: browserPath)
        process.arguments = [
            "login",
            profileName,
            isAntigravity ? "https://accounts.google.com" : "https://claude.ai/settings/usage",
            "--daemon-url", browserBaseURL.absoluteString,
            "--message",
            message,
        ]
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        let browserEndpoint = browserBaseURL.absoluteString
        process.terminationHandler = { [weak self] proc in
            let outputData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let handoff = LocalBrowserDiscovery.parseLoginHandoffOutput(outputData)
            if let tabId = handoff.tabId {
                let closer = Process()
                closer.executableURL = URL(fileURLWithPath: browserPath)
                closer.arguments = ["close", tabId, "--url", browserEndpoint]
                closer.standardOutput = FileHandle.nullDevice
                closer.standardError = FileHandle.nullDevice
                try? closer.run()
            }
            guard proc.terminationStatus == 0, handoff.completed else { return }
            Task { @MainActor [weak self] in
                guard let self, target.current(in: self.state, mode: self.connectionMode) != nil,
                      self.currentBrowserAccount(account, hostId: targetHostId) != nil else { return }
                self.refreshBrowserStatus()
                await self.syncUsage(userInitiated: true, hostId: targetHostId)
            }
        }
        do {
            try process.run()
            recorder.record(level: .info, event: isAntigravity ? "antigravity_login_launched" : "claude_reset_login_launched", detail: accountId)
        } catch {
            errorMessage = "Could not open Vapor Browser sign-in window: \(error.localizedDescription)"
            recorder.record(level: .error, event: isAntigravity ? "antigravity_login_failed" : "claude_reset_login_failed", detail: error.localizedDescription)
        }
    }

    private nonisolated static func restartLocalVaporDaemon() -> (status: Int32, stderr: String) {
        let uid = getuid()
        return runProcess(
            executable: "/bin/launchctl",
            arguments: ["kickstart", "-k", "gui/\(uid)/town.vapor.vapord"]
        )
    }

    private func restartResetDaemon() async -> Int32 {
        if let localResetActions { return await localResetActions.restart() }
        return await Task.detached { Self.restartLocalVaporDaemon().status }.value
    }

    private func claimedAccountName(_ id: String, hostId: String?) -> String {
        let candidates = state.accounts.filter {
            SessionIdentity.same($0.id, id)
                && (hostId == nil || SessionIdentity.same(
                    AccountActionTarget(row: $0, origin: connectionMode, hosts: state.hosts).hostID, hostId))
        }
        guard candidates.count == 1, let account = candidates.first else { return id }
        return "\(account.provider.displayName) \(accountTitle(account))"
    }

    struct HarnessSelection {
        let target: AccountActionTarget
        let peer: AccountActionTarget?

        func current(in state: PoolState, mode: RelayConnectionMode) -> Bool {
            guard let current = target.current(in: state, mode: mode), !current.isPreviousLogin else { return false }
            guard let peer else { return target.canUseHost(in: state) }
            guard peer.current(in: state, mode: mode, sibling: true) != nil,
                  let sibling = state.resetSibling(for: current) else { return false }
            return peer.matches(sibling.account) && SessionIdentity.same(peer.hostID, sibling.host.hostId)
        }
    }

    /// A reply for the previous connection can arrive after the person switches back.
    /// An automatic socket retry during a local reset repair keeps the same connection.
    @ObservationIgnored private(set) var connectionGeneration: UInt64 = 0 {
        didSet {
            notificationChanges.checkAccess()
            VaporAppCoreBridge.shared.discardSessionProjections()
            menuToolVisit &+= 1
            windowToolVisit &+= 1
            chapterAccess?.revoke()
            if confirmedNoteLibrary != nil { confirmedNoteLibrary = nil }
        }
    }

    func harnessReplyCheck(_ selection: HarnessSelection?) -> @MainActor () -> Bool {
        let generation = connectionGeneration
        let mode = connectionMode
        return { [weak self] in
            guard let self, !Task.isCancelled, self.connectionGeneration == generation,
                  self.connectionMode == mode else { return false }
            return selection?.current(in: self.state, mode: mode) ?? true
        }
    }

    func claimReset(_ target: AccountActionTarget, via peer: AccountActionTarget? = nil) async {
        let selection = HarnessSelection(target: target, peer: peer)
        await claimReset(accountId: target.row.id, hostId: (peer ?? target).hostID, selection: selection)
    }

    func claimReset(accountId: String, hostId: String? = nil, selection: HarnessSelection? = nil) async {
        let isCurrent = harnessReplyCheck(selection)
        guard isCurrent() else { return }
        let start = Date()
        let targetHostId = hostId ?? state.selectedHostId
        let targetClient = client
        let browserHostId = targetHostId ?? (state.hosts.count == 1 ? state.hosts[0].hostId : nil)
        let browserAccount = localBrowserAccount(id: accountId, hostId: browserHostId)
        let claimAccount = selection.map { ($0.peer ?? $0.target).row } ?? browserAccount
        func matches(_ reply: ClaimResetResponse) -> Bool {
            SessionIdentity.same(reply.accountId, accountId) && (claimAccount.map(reply.matches) ?? true)
        }
        await performBusyAction(eventName: "claim_reset", failure: "Couldn't claim the reset", isCurrent: isCurrent) { [self] in
            var resp = try await targetClient.claimReset(accountId: accountId, hostId: targetHostId, requester: .person)
            guard isCurrent() else { return }
            guard matches(resp) else { throw VaporClientError.invalidResponse }

            // Repair only the daemon that owns this captured local target.
            if self.canManageLocalAccount(hostId: targetHostId),
               (LocalPluginDiscovery.isMissingClaimResetHandler(status: resp.status, reason: resp.reason)
                || (resp.status == "unavailable" && LocalPluginDiscovery.inspectManifest(
                    atPath: LocalPluginDiscovery.claudeResetManifestPath(homeDir: NSHomeDirectory())).needsRepair)) {
                _ = self.ensureBuiltInPluginsConfigured()
                let status = await self.restartResetDaemon()
                if status == 0, isCurrent() {
                    try? await Task.sleep(for: .milliseconds(1200))
                    if isCurrent(), self.canManageLocalAccount(hostId: targetHostId),
                       let retry = try? await targetClient.claimReset(accountId: accountId, hostId: targetHostId, requester: .person) {
                        guard matches(retry) else { throw VaporClientError.invalidResponse }
                        resp = retry
                    }
                }
            }

            guard isCurrent() else { return }
            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
            self.recorder.record(level: .info, event: "claim_reset",
                detail: "account=\(accountId) status=\(resp.status)", ms: elapsedMs)
            let retry = VaporNoticeAction(label: "Retry") { [weak self] in
                Task {
                    guard let self, isCurrent() else { return }
                    await self.claimReset(accountId: accountId, hostId: targetHostId, selection: selection)
                }
            }
            if ["restored", "submitted"].contains(resp.status) {
                let name = self.claimedAccountName(accountId, hostId: targetHostId)
                self.showNotice(VaporNotice(tone: .success, message: "Reset claimed for \(name)."))
                if self.state.hosts.count > 1 {
                    let delaySecs: Double = resp.status == "submitted" ? 2.5 : 0.2
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(delaySecs))
                        guard let self, isCurrent() else { return }
                        await self.syncUsage(userInitiated: false, hostId: nil)
                    }
                }
            } else if LocalPluginDiscovery.needsClaudeResetSignIn(status: resp.status, reason: resp.reason),
                      let browserAccount, self.localBrowserPath != nil,
                      self.currentBrowserAccount(browserAccount, hostId: browserHostId) != nil {
                self.openBrowserSignIn(for: browserAccount, hostId: browserHostId)
                self.showNotice(VaporNotice(tone: .warning,
                    message: Self.resetSignInMessage,
                    primaryAction: VaporNoticeAction(label: "Open Sign-In") { [weak self] in
                        guard let self, isCurrent() else { return }
                        self.openBrowserSignIn(for: browserAccount, hostId: browserHostId)
                    }, secondaryAction: retry))
            } else if LocalPluginDiscovery.isMissingClaimResetHandler(status: resp.status, reason: resp.reason),
                      self.canManageLocalAccount(hostId: targetHostId) {
                self.showNotice(VaporNotice(tone: .warning,
                    message: "Restart vapord so it loads the built-in Claude Reset plugin.",
                    primaryAction: VaporNoticeAction(label: "Start Daemon") { [weak self] in
                        Task {
                            guard let self, isCurrent(), self.canManageLocalAccount(hostId: targetHostId) else { return }
                            await self.startLocalDaemon()
                        }
                    }, secondaryAction: retry))
            } else {
                let claimURL = claimAccount.flatMap { resp.usagePage(for: $0) }
                self.showNotice(VaporNotice(tone: resp.status == "not_offered" ? .info : .error,
                    message: resp.reason.flatMap { $0.isEmpty ? nil : $0 }
                        ?? "Reset could not be claimed (\(resp.status)).",
                    primaryAction: claimURL.map { url in
                        VaporNoticeAction(label: "Open \(resp.provider.displayName) usage") {
                            guard isCurrent() else { return }
                            NSWorkspace.shared.open(url)
                        }
                    }, secondaryAction: retry))
            }
        }
    }

    @discardableResult
    func importLocalAccounts() async -> ImportAccountsResponse? {
        guard connectionMode.isLocalLoopback else {
            errorMessage = "Find logins on the Mac that runs your sessions."
            return nil
        }
        guard accountSyncOperation == nil, verificationOperation == nil else { return nil }
        let targetClient = client
        let operation = UUID()
        accountSyncOperation = operation
        let start = Date()
        defer { if accountSyncOperation == operation { accountSyncOperation = nil } }
        do {
            let response = try await targetClient.importLocalAccounts()
            guard accountSyncOperation == operation, connectionMode == targetClient.mode else { return nil }
            accountInventory = response
            accountDiscoveryRevision &+= 1
            if !hasDaemonURLEnvOverride { UserDefaults.standard.set(true, forKey: discoveryDefaultsKey) }
            activeConnection?.refresh()
            recorder.record(level: .info, event: "import_local_accounts",
                            detail: "imported=\(response.imported.count) skipped=\(response.skipped.count)",
                            ms: Int(Date().timeIntervalSince(start) * 1000))
            if !daemonCapabilities.supports(.accountDiscovery) { await syncUsage() }
            return response
        } catch {
            guard accountSyncOperation == operation, connectionMode == targetClient.mode else { return nil }
            showNotice(VaporNotice(tone: .error, message: "Vapor couldn’t check provider logins. \(error.localizedDescription)",
                                  primaryAction: VaporNoticeAction(label: findLoginsAction) { [weak self] in
                guard let self, self.connectionMode == targetClient.mode else { return }
                Task { await self.importLocalAccounts() }
            }))
            return nil
        }
    }

    func finishLocalSignIn(_ plan: ProfileLoginPlan) async -> String? {
        guard connectionMode.isLocalLoopback, plan.hasCompletedLogin else { return nil }
        let targetClient = client
        guard let receipt = await importLocalAccounts(), targetClient.mode == connectionMode else { return nil }
        func canonicalPath(_ raw: String) -> String {
            URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
        }
        let normalizedPlanDir = canonicalPath(plan.profileDir)
        func match(_ rows: [AccountRecord]) -> AccountRecord? {
            rows.first { row in
                guard row.provider == plan.provider, row.hostId == nil, let dir = row.configDir else { return false }
                return canonicalPath(dir) == normalizedPlanDir
            }
        }
        var matched = match(receipt.imported)
        if matched == nil {
            do {
                let snapshot = try await targetClient.fetchSnapshot()
                guard targetClient.mode == connectionMode, plan.hasCompletedLogin else { return nil }
                matched = match(snapshot.accounts)
            } catch {
                guard targetClient.mode == connectionMode else { return nil }
                if let issue = receipt.profileRegistrationIssue(provider: plan.provider, accountId: plan.accountId) {
                    errorMessage = issue
                } else {
                    errorMessage = "Vapor couldn’t confirm this login. Choose \(findLoginsAction) to check it."
                }
                return nil
            }
        }
        let resolvedId = matched?.id ?? plan.accountId
        if let issue = receipt.profileRegistrationIssue(provider: plan.provider, accountId: resolvedId) {
            errorMessage = issue
            return nil
        }
        if let label = matched?.label { return label }
        errorMessage = "Open Logins to see which harnesses are ready."
        return nil
    }

    /// Builds a collision-free login plan for Claude or Codex, avoiding both existing pool
    /// IDs and any leftover profile directories on disk.
    func buildHarnessLoginPlan(
        provider: ProviderKind,
        label: String,
        homeDirectory: String? = nil,
        operation: UUID = UUID()
    ) throws -> ProfileLoginPlan {
        let home = homeDirectory ?? harnessLoginHomeDirectory
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveSeed: String
        if !trimmed.isEmpty {
            effectiveSeed = trimmed
        } else {
            let count = state.accounts.filter { $0.provider == provider }.count + 1
            effectiveSeed = "\(provider.rawValue)-\(count)"
        }
        var existing = Set(state.accounts.map(\.id))
        existing.formUnion(ProfileLoginPlan.existingProfileSlugs(provider: provider, homeDirectory: home))
        return try ProfileLoginPlan.build(
            provider: provider,
            label: effectiveSeed,
            homeDirectory: home,
            existingIds: existing,
            operation: operation
        )
    }

    /// Starts terminal-free in-app sign-in for Claude, Codex, or Antigravity.
    func startHarnessSignIn(
        provider: ProviderKind,
        label: String,
        homeDirectory: String? = nil
    ) {
        guard connectionMode.isLocalLoopback else {
            harnessLogin = .failed(provider: provider, message: "Sign in to harnesses on the Mac that owns them.")
            return
        }
        cancelHarnessSignIn()
        errorMessage = nil

        let plan: ProfileLoginPlan?
        if provider == .antigravity {
            plan = nil
        } else {
            do {
                plan = try buildHarnessLoginPlan(provider: provider, label: label, homeDirectory: homeDirectory)
            } catch {
                harnessLogin = .failed(provider: provider, message: error.localizedDescription)
                return
            }
        }

        let operation = UUID()
        let runner = HarnessLoginRunner(configuration: harnessLoginConfiguration)
        harnessLoginOperation = operation
        harnessLoginRunner = runner
        harnessLogin = .starting(provider: provider, plan: plan)
        recorder.record(level: .info, event: "harness_login_started", detail: "provider=\(provider.rawValue)")

        runner.start(
            provider: provider,
            plan: plan,
            onAuthURL: { [weak self] url in
                guard let self, self.harnessLoginOperation == operation, self.connectionMode.isLocalLoopback else { return }
                self.harnessLogin = .awaitingBrowser(provider: provider, plan: plan, authURL: url)
            },
            onComplete: { [weak self] result in
                guard let self, self.harnessLoginOperation == operation else { return }
                self.harnessLoginRunner = nil
                guard self.connectionMode.isLocalLoopback else {
                    self.harnessLoginOperation = nil
                    self.harnessLogin = .idle
                    return
                }
                switch result {
                case .success:
                    self.harnessLogin = .finalizing(provider: provider)
                    self.harnessLoginFinalizeTask = Task { @MainActor [weak self] in
                        guard let self else { return }
                        if let plan {
                            let finalLabel = await self.finishLocalSignIn(plan)
                            guard !Task.isCancelled, self.harnessLoginOperation == operation, self.connectionMode.isLocalLoopback else { return }
                            self.harnessLoginOperation = nil
                            self.harnessLoginFinalizeTask = nil
                            if let finalLabel {
                                self.harnessLogin = .idle
                                self.isInlineAddExpanded = false
                                self.showNotice(VaporNotice(tone: .success, message: "Added \(finalLabel) to Logins."))
                            } else {
                                let msg = self.errorMessage ?? "Could not register harness with vapord."
                                self.harnessLogin = .failed(provider: provider, message: msg)
                            }
                        } else {
                            let receipt = await self.importLocalAccounts()
                            guard !Task.isCancelled, self.harnessLoginOperation == operation, self.connectionMode.isLocalLoopback else { return }
                            self.harnessLoginOperation = nil
                            self.harnessLoginFinalizeTask = nil
                            if receipt != nil {
                                self.harnessLogin = .idle
                                self.isInlineAddExpanded = false
                                self.showNotice(VaporNotice(tone: .success, message: "Added \(provider.displayName) to Logins."))
                            } else {
                                let msg = self.errorMessage ?? "Could not sync \(provider.displayName) with vapord."
                                self.harnessLogin = .failed(provider: provider, message: msg)
                            }
                        }
                    }
                case .failure(let error):
                    self.harnessLoginOperation = nil
                    let message = error.localizedDescription
                    self.recorder.record(level: .warn, event: "harness_login_failed", detail: "provider=\(provider.rawValue)")
                    self.harnessLogin = .failed(provider: provider, message: message)
                }
            }
        )

        // If the CLI opens the browser directly without printing the URL immediately,
        // move from "starting" to "awaitingBrowser" after a short beat so the user
        // sees actionable guidance rather than a static spinner.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard let self, self.harnessLoginOperation == operation, self.connectionMode.isLocalLoopback else { return }
            if case .starting(let p, let pl) = self.harnessLogin, p == provider {
                self.harnessLogin = .awaitingBrowser(provider: p, plan: pl, authURL: nil)
            }
        }
    }

    func reopenHarnessSignInLink() {
        guard let url = harnessLogin.authURL else { return }
        harnessLoginConfiguration.openURL(url)
    }

    func cancelHarnessSignIn() {
        harnessLoginOperation = nil
        harnessLoginFinalizeTask?.cancel()
        harnessLoginFinalizeTask = nil
        harnessLoginRunner?.cancel()
        harnessLoginRunner = nil
        if harnessLogin.isActive {
            harnessLogin = .idle
        }
    }

    func clearHarnessLogin() {
        cancelHarnessSignIn()
        harnessLogin = .idle
    }

    func canQualifyAccount(_ account: AccountRecord) -> Bool {
        let state = accountPresentation
        guard account.provider == .codex, account.id.hasPrefix("codex:managed:"),
              daemonCapabilities.supports(.accountDiscovery),
              canManageLocalAccount(hostId: account.hostId ?? account.pinnedHost),
              AccountActionTarget(row: account, origin: connectionMode, hosts: state.hosts).canUseHost(in: state) else { return false }
        if let reason = AccountAvailability.managedReason(for: account) { return reason == "qualification_expired" }
        guard case .limited = account.readiness else { return false }
        return accountInventory?.inventory?.contains {
            $0.accountId == account.id && $0.status == "unavailable" && $0.reason == "qualification_expired"
        } == true
    }

    func qualifyAccount(_ account: AccountRecord) async {
        guard canQualifyAccount(account), verificationOperation == nil, accountSyncOperation == nil else { return }
        let targetClient = client
        let operation = UUID()
        verificationOperation = operation
        verifyingAccount = account.id
        defer {
            if verificationOperation == operation {
                verifyingAccount = nil
                verificationOperation = nil
            }
        }
        do {
            let receipt = try await targetClient.qualifyLocalAccount(id: account.id)
            guard verificationOperation == operation, connectionMode == targetClient.mode else { return }
            accountInventory = accountInventory?.replacingReceipt(for: account.id, with: receipt) ?? receipt
            accountDiscoveryRevision &+= 1
            activeConnection?.refresh()
        } catch {
            guard verificationOperation == operation, connectionMode == targetClient.mode else { return }
            let message: String
            switch error {
            case is CancellationError, is URLError:
                message = "Vapor couldn’t confirm the verification result."
            case VaporClientError.conflict, VaporClientError.httpError(statusCode: 409, message: _):
                message = "The account manager blocked verification. Check this login’s assignment and active sessions."
            default:
                message = "Harness verification failed. Check the account manager."
            }
            showNotice(VaporNotice(tone: .warning, message: message, primaryAction: VaporNoticeAction(label: findLoginsAction) { [weak self] in
                guard let self, self.connectionMode == targetClient.mode else { return }
                Task { await self.importLocalAccounts() }
            }))
        }
    }

    func updateRouting(_ target: AccountActionTarget, hold: Bool) async {
        guard !Task.isCancelled, let current = target.current(in: state, mode: connectionMode),
              current.readiness.isHeld != hold else { return }
        let selection = HarnessSelection(target: target, peer: nil)
        if hold { await holdAccount(id: current.id, hostId: target.hostID, selection: selection) }
        else { await unholdAccount(id: current.id, hostId: target.hostID, selection: selection) }
    }

    func holdAccount(id: String, reason: String? = "Held from Vapor menu bar", hostId: String? = nil,
                     selection: HarnessSelection? = nil) async {
        await performBusyAction(failure: "Couldn't pause routing to this harness", isCurrent: harnessReplyCheck(selection)) {
            try await self.client.holdAccount(id: id, reason: reason, hostId: hostId ?? self.state.selectedHostId)
        }
    }

    func unholdAccount(id: String, hostId: String? = nil, selection: HarnessSelection? = nil) async {
        await performBusyAction(failure: "Couldn't resume routing to this harness", isCurrent: harnessReplyCheck(selection)) {
            try await self.client.unholdAccount(id: id, hostId: hostId ?? self.state.selectedHostId)
        }
    }

    // spec[impl harness.slot.exclusive-switching]
    func activateAccountSlot(_ target: AccountActionTarget) async {
        guard !isBusy, !Task.isCancelled, target.isLocal, target.canUseHost(in: state),
              let current = target.current(in: state, mode: connectionMode),
              current.provider == .antigravity, current.exclusiveSlot?.state == .parked else { return }
        let selection = HarnessSelection(target: target, peer: nil)
        let id = current.id
        await performBusyAction(failure: "Couldn't switch the active Antigravity login", isCurrent: harnessReplyCheck(selection)) {
            let response = try await self.client.activateAccount(id: id)
            if !response.switched {
                throw VaporClientError.httpError(statusCode: 409, message: response.reason ?? "Finish active Antigravity sessions before switching.")
            }
        }
    }

    func renewClaudeSignIn(_ target: AccountActionTarget) async {
        guard !isBusy, !Task.isCancelled, target.isLocal, target.canUseHost(in: state),
              let current = target.current(in: state, mode: connectionMode),
              current.needsClaudeRenewal(at: nowSecs) else { return }
        let selection = HarnessSelection(target: target, peer: nil)
        let id = current.id
        await performBusyAction(failure: "Couldn't renew this Claude sign-in", isCurrent: harnessReplyCheck(selection)) {
            let response = try await self.client.renewAccountSignIn(id: id)
            if !response.renewed {
                throw VaporClientError.httpError(statusCode: 409, message: response.reason ?? "Sign in to claude.ai in Vapor Browser and try again.")
            }
        }
    }

    var localAntigravityLogins: [AccountRecord] {
        state.accounts.filter {
            $0.provider == .antigravity && !$0.isPreviousLogin &&
                AccountActionTarget(row: $0, origin: connectionMode, hosts: state.hosts).isLocal
        }
    }

    var antigravityEnrollmentTarget: AccountActionTarget? {
        guard state.hasCurrentHosts, let first = localAntigravityLogins.first,
              offersBrowserSetup(for: first) else { return nil }
        let target = AccountActionTarget(row: first, origin: connectionMode, hosts: state.hosts)
        return target.current(in: state, mode: connectionMode) == nil ? nil : target
    }

    // spec[impl harness.identity.not-fungible]
    @discardableResult
    func addParkedAntigravity(email rawEmail: String) async -> Bool {
        guard !isBusy, !Task.isCancelled, let target = antigravityEnrollmentTarget else { return false }
        let localAgy = localAntigravityLogins
        let generation = connectionGeneration
        func currentHost() -> Bool {
            !Task.isCancelled && generation == connectionGeneration &&
                target.current(in: state, mode: connectionMode) != nil && target.canUseHost(in: state)
        }
        guard currentHost() else { return false }
        let normalized = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let newId = AccountSlug.defaultHarnessId(provider: .antigravity, email: rawEmail) else {
            errorMessage = "Enter a valid email address for the Antigravity harness."
            return false
        }
        guard !localAgy.contains(where: {
            [$0.nativeLoginEmail, $0.exclusiveSlot?.email, $0.label].contains { $0?.lowercased() == normalized }
        }) else {
            errorMessage = "This Antigravity login is already on this Mac."
            return false
        }
        guard !localAgy.contains(where: { $0.exclusiveSlot?.state == .switching }),
              localAgy.count == 1 || localAgy.allSatisfy({ $0.exclusiveSlot != nil }) else {
            errorMessage = "Wait for Antigravity to finish switching, then refresh the logins."
            return false
        }
        beginBusy()
        defer { endBusy() }
        let targetClient = client
        let record = AccountRecord(
            id: newId,
            label: normalized,
            provider: .antigravity,
            pinnedHost: target.hostID,
            readiness: .ready,
            supportsImages: false
        ).withExclusiveSlot(ExclusiveSlotMeta(
            state: .parked,
            email: normalized
        ))
        do {
            let created = try await targetClient.createHarness(record)
            guard created.provider == .antigravity,
                  created.exclusiveSlot?.state == .parked,
                  created.exclusiveSlot?.email == normalized,
                  created.exclusiveSlot?.browserProfile == created.id else {
                if currentHost() { errorMessage = "Refresh the logins to verify the new Antigravity harness." }
                return false
            }
            guard currentHost() else { return true }
            await syncUsage(userInitiated: false)
            if currentHost(), let added = localAntigravityLogins.first(where: {
                $0.id == created.id && $0.exclusiveSlot == created.exclusiveSlot
            }) {
                openBrowserSignIn(for: added)
            }
            return true
        } catch VaporClientError.httpError(let status, _) where status == 404 || status == 405 {
            if currentHost() { errorMessage = "Update Vapor on this Mac to add another Antigravity login." }
            return false
        } catch {
            guard currentHost() else { return false }
            errorMessage = "Couldn't add Antigravity harness: \(error.localizedDescription)"
            return false
        }
    }

    /// Returns active session count when `vapord` replies with `409 Conflict`, or `nil` on success.
    func removeAccount(_ target: AccountActionTarget, force: Bool = false) async -> UInt32? {
        let isCurrent = harnessReplyCheck(.init(target: target, peer: nil))
        guard isCurrent() else { return nil }
        beginBusy()
        defer { endBusy() }

        do {
            _ = try await client.removeAccount(id: target.row.id, force: force, hostId: target.hostID)
            return nil
        } catch where !isCurrent() {
            return nil
        } catch VaporClientError.conflict(let activeSessions) {
            return activeSessions
        } catch VaporClientError.subscriptionRequired {
            PoolReducer.markSubscriptionRequired(state: &state)
            errorMessage = CompanionStorePolicy.noAccessMessage
            return nil
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func addAccount(record: AccountRecord) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard connectionMode.isLocalLoopback else {
            errorMessage = "Add logins on the Mac that runs your sessions."
            return false
        }
        // A new harness has no row to recheck. A reused local endpoint can report another Mac.
        let sameConnection = harnessReplyCheck(nil)
        let host = state.hosts.first?.hostId
        @MainActor func isCurrent() -> Bool {
            sameConnection() && state.hosts.count <= 1 && SessionIdentity.same(host, state.hosts.first?.hostId)
        }
        guard isCurrent() else { return false }
        let targetClient = client
        beginBusy()
        defer { endBusy() }

        do {
            try await targetClient.addAccount(record)
            guard isCurrent() else { return false }
            try? await targetClient.probeNow()
            return isCurrent()
        } catch where !isCurrent() {
            return false
        } catch VaporClientError.subscriptionRequired {
            PoolReducer.markSubscriptionRequired(state: &state)
            errorMessage = CompanionStorePolicy.noAccessMessage
            return false
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    var daemonUpdateMessage: String? {
        // Relay health reports the Worker's protocol version. A paired host reports capability errors on its own requests.
        guard !connectionMode.isCloudRelay else { return nil }
        return daemonCapabilities.updateMessage
    }

    /// What the connected daemon can do: its feature list, or its version when it has none.
    var daemonCapabilities: DaemonCapabilitySet {
        DaemonCapabilitySet(healthVersion: daemonVersion, features: connectionMode.isLocalLoopback ? daemonFeatures : nil,
                            managesDefaultHost: usesManagedHostEndpoint)
    }

    /// A replacement daemon can report the same version. Consume only accepted
    /// host lists, including the HTTP fallback, and retire the old read before reuse.
    // spec[impl naming.compat.features]
    private func reconcileFeatureHost() {
        guard allowConnections, usesManagedHostEndpoint, state.hosts.count == 1,
              let row = state.hosts.first, row.online, !row.hostId.isEmpty else { return }
        let previous = featureHost ?? daemonFeatures?.host
        featureHost = row.hostId
        guard let previous, !SessionIdentity.same(previous, row.hostId) else { return }
        daemonFeatures = nil
        refreshDaemonFeatures()
    }

    /// Reads `/v2/meta` from the local daemon when its host or version changes, when the panel opens,
    /// and after an update starts. Also polled while an update is pending, so the note clears
    /// once vapord has restarted into it. `followUps` keeps polling every 15 s, that many times,
    /// until the update shows up as staged or no longer needed.
    func refreshDaemonFeatures(followUps: Int = 0) {
        guard allowConnections else { return }
        daemonFeaturesTask?.cancel()
        guard connectionMode.isLocalLoopback, daemonVersion != nil else {
            featureRead = .idle
            featureHost = nil
            daemonFeatures = nil
            return
        }
        let activeClient = client
        let version = daemonVersion
        featureRead = .reading
        daemonFeaturesTask = Task { [weak self] in
            // Retry one transient or out-of-date response. A daemon without the
            // route returns nil, so it needs no retry on each health or host frame.
            var read = false
            for _ in 0..<2 {
                guard !Task.isCancelled, self?.connectionMode == activeClient.mode else { break }
                let features: DaemonFeatures?
                do { features = try await activeClient.fetchFeatures() }
                catch VaporClientError.transportUnavailable, VaporClientError.requestTimedOut,
                      VaporClientError.httpError(500...599, _) { continue }
                catch { break }
                guard let self, !Task.isCancelled, self.connectionMode == activeClient.mode, self.daemonVersion == version else { break }
                if self.usesManagedHostEndpoint, let host = features?.host, let expected = self.featureHost,
                   !SessionIdentity.same(host, expected) {
                    self.daemonFeatures = nil
                    continue
                }
                self.daemonFeatures = features
                read = true
                break
            }
            guard let self, !Task.isCancelled else { return }
            self.featureRead = read ? .idle : .missed
            guard self.connectionMode == activeClient.mode, self.daemonVersion == version else { return }
            if self.daemonFeatures?.updatePending != nil {
                try? await Task.sleep(for: .seconds(60))
                if !Task.isCancelled { self.refreshDaemonFeatures() }
            } else if followUps > 0, self.daemonCapabilities.needsUpdate {
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled { self.refreshDaemonFeatures(followUps: followUps - 1) }
            }
        }
    }

    func installLocalDaemon(updating expectedVersion: String? = nil,
                            launchScript: (String, String) throws -> Void = TerminalLauncher.launchScript) {
        guard usesManagedHostEndpoint else { return }
        if let expectedVersion {
            guard daemonVersion == expectedVersion, daemonCapabilities.needsUpdate else { return }
        }
        do {
            try launchScript(
                LocalDaemonDiscovery.installScript(updating: expectedVersion != nil),
                "vapor-daemon-install"
            )
            recorder.record(level: .info, event: "install_local_daemon", detail: "launched_terminal_script")
            // The Terminal script stages the update; follow it for up to five minutes.
            if expectedVersion != nil { refreshDaemonFeatures(followUps: 20) }
            if expectedVersion != nil { TelemetryController.shared.record(.featureUsed(.daemonUpdate)) }
        } catch {
            showNotice(
                VaporNotice(
                    tone: .error,
                    message: error.localizedDescription,
                    primaryAction: VaporNoticeAction(label: "Copy Command") { [weak self] in
                        guard self?.usesManagedHostEndpoint == true else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(expectedVersion == nil ? LocalDaemonDiscovery.installCommand : LocalDaemonDiscovery.updateCommand, forType: .string)
                    }
                )
            )
        }
    }

    func startLocalDaemon() async {
        guard usesManagedHostEndpoint else { return }
        refreshLocalDaemonPath()
        guard let vapordPath = localDaemonPath else {
            showNotice(
                VaporNotice(
                    tone: .warning,
                    message: "Local vapord binary not found.",
                    primaryAction: VaporNoticeAction(label: "Install in Terminal") { [weak self] in
                        self?.installLocalDaemon()
                    }
                )
            )
            return
        }

        beginBusy()
        defer { endBusy() }

        let vaporCLI = URL(fileURLWithPath: vapordPath)
            .deletingLastPathComponent()
            .appendingPathComponent("vapor")
            .path

        let result: (ok: Bool, detail: String) = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            if fm.isExecutableFile(atPath: vaporCLI) {
                let startRes = Self.runProcess(executable: vaporCLI, arguments: ["daemon", "start"])
                if startRes.status == 0 {
                    return (true, "daemon start ok")
                }
                let installRes = Self.runProcess(executable: vaporCLI, arguments: ["daemon", "install"])
                if installRes.status == 0 {
                    return (true, "daemon install ok")
                }
                let detail = !installRes.stderr.isEmpty ? installRes.stderr : startRes.stderr
                return (false, detail)
            }
            return (false, "vapor CLI not found alongside vapord")
        }.value

        recorder.record(
            level: result.ok ? .info : .error,
            event: "start_local_daemon",
            detail: result.detail.isEmpty ? (result.ok ? "ok" : "failed") : result.detail
        )

        if !result.ok {
            let summary = result.detail.isEmpty
                ? "Could not start local vapord."
                : "Could not start vapord: \(result.detail)"
            showNotice(
                VaporNotice(
                    tone: .error,
                    message: summary,
                    primaryAction: VaporNoticeAction(label: "Open in Terminal") { [weak self] in
                        let script = "#!/bin/zsh -l\ntrap 'rm -f \"$0\"' EXIT\nvapor daemon start || vapor daemon install\n"
                        try? TerminalLauncher.launchScript(script, prefix: "vapor-daemon-start")
                        self?.dismissNotice()
                    },
                    secondaryAction: VaporNoticeAction(label: "Copy Command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("vapor daemon start", forType: .string)
                    }
                )
            )
            try? await Task.sleep(for: .milliseconds(500))
            retryTransport(preservingNotice: true)
            return
        }

        try? await Task.sleep(for: .milliseconds(500))
        retryTransport()
    }

    // MARK: - Vapor Browser Companion (127.0.0.1:7846)

    private struct BrowserRPCStatus: Decodable {
        let ok: Bool
        let error: String?
    }

    // These cases match VaporBrowserCore.DaemonCommand's synthesized Codable
    // representation, including openTab and showWindow's camel-case fields.
    private enum BrowserCommand: Encodable, Sendable {
        case listTabs(profile: String? = nil)
        case openTab(url: String, profile: String)
        case showWindow(tabId: String?, visible: Bool)
    }

    private struct BrowserWindowResult: Decodable, Sendable {
        let message: String
    }

    private enum BrowserActionError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let message): return message }
        }
    }

    func showBrowserSettings(_ visible: Bool) {
        browserSettingsOpen = visible
        recheckVisibleBrowser()
    }

    private func recheckVisibleBrowser() {
        sessionBrowser.recheck(visible: isPopoverOpen || (isMainWindowOpen && NSApp?.isActive == true))
        // The popover has no BrowserSection until its first tab appears.
        // Use the shared foreground clock even when no rows are mounted.
        let visible = isPopoverOpen || (browserSettingsOpen && isMainWindowOpen && NSApp?.isActive == true)
        recheckBrowser(visible: allowConnections && visible, now: .now)
    }

    @discardableResult
    func recheckBrowser(visible: Bool, now: ContinuousClock.Instant) -> Task<Void, Never>? {
        guard visible, !isBusy, !isOpeningBrowser, refreshBrowserTask == nil,
              !browserReadInProgress, browserCheckAt.map({ now >= $0 }) ?? true else { return nil }
        browserCheckAt = now + .seconds(15)
        refreshBrowserStatus()
        return refreshBrowserTask
    }

    private func refreshBrowserStatus() {
        refreshBrowserTask?.cancel()
        refreshBrowserTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.performBrowserStatusRefresh(cancelExistingTask: false)
        }
    }

    private func performBrowserStatusRefresh(cancelExistingTask: Bool = true) async {
        if cancelExistingTask {
            refreshBrowserTask?.cancel()
            refreshBrowserTask = nil
        }
        browserRefreshGeneration &+= 1
        let generation = browserRefreshGeneration
        browserReadInProgress = true
        defer {
            if browserRefreshGeneration == generation {
                browserReadInProgress = false
                if !cancelExistingTask { refreshBrowserTask = nil }
            }
        }

        let baseURL = browserBaseURL
        let decoder = JSONDecoder()

        guard let healthData = try? await sendBrowserRequest(method: "GET", path: "/health", baseURL: baseURL),
              let health = try? decoder.decode(BrowserHealthResponse.self, from: healthData) else {
            guard !Task.isCancelled, browserRefreshGeneration == generation else { return }
            if let binaryPath = findBrowserExecutable() {
                browserStatus = .stopped(binaryPath: binaryPath)
            } else {
                browserStatus = .notInstalled
            }
            return
        }

        let listTabsBody = try? JSONEncoder().encode(BrowserCommand.listTabs())
        async let tabsDataResult: Data? = try? self.sendBrowserRequest(
            method: "POST",
            path: "/rpc",
            body: listTabsBody,
            baseURL: baseURL
        )
        async let profilesDataResult: Data? = try? self.sendBrowserRequest(
            method: "GET",
            path: "/profiles",
            baseURL: baseURL
        )
        let (tabsData, profilesData) = await (tabsDataResult, profilesDataResult)
        guard !Task.isCancelled, browserRefreshGeneration == generation else { return }

        let tabs: [BrowserTab] = {
            guard let tabsData,
                  let envelope = try? decoder.decode(BrowserRPCEnvelope<[BrowserTab]>.self, from: tabsData),
                  envelope.ok,
                  let list = envelope.data else {
                return []
            }
            return list
        }()

        let profiles: [BrowserProfileSummary] = {
            guard let profilesData,
                  let envelope = try? decoder.decode(BrowserRPCEnvelope<BrowserProfilesPayload>.self, from: profilesData),
                  envelope.ok,
                  let payload = envelope.data else {
                return []
            }
            return payload.profiles
        }()

        browserStatus = .running(version: health.version, tabs: tabs, profiles: profiles)
    }

    func closeBrowserTab(tabId: String) async {
        let start = Date()
        await performBusyAction(eventName: "close_browser_tab") {
            let payload: [String: [String: String]] = ["closeTab": ["tabId": tabId]]
            let body = try JSONSerialization.data(withJSONObject: payload)
            let data = try await self.sendBrowserRequest(
                method: "POST",
                path: "/rpc",
                body: body,
                baseURL: self.browserBaseURL
            )
            var rpcError: String?
            if let status = try? JSONDecoder().decode(BrowserRPCStatus.self, from: data), !status.ok {
                rpcError = status.error ?? "Failed to close browser tab."
            }
            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
            self.recorder.record(
                level: rpcError == nil ? .info : .warn,
                event: "close_browser_tab",
                detail: rpcError == nil ? "tabId=\(tabId)" : "tabId=\(tabId) error=\(rpcError!)",
                ms: elapsedMs
            )
            await self.performBrowserStatusRefresh()
            if let rpcError {
                self.errorMessage = rpcError
            }
        }
    }

    func closeAllBrowserTabs() async {
        guard case .running(_, let tabs, _) = browserStatus, !tabs.isEmpty else { return }
        await performBusyAction(eventName: "close_all_browser_tabs") {
            let baseURL = self.browserBaseURL
            for tab in tabs {
                let payload: [String: [String: String]] = ["closeTab": ["tabId": tab.tabId]]
                let body = try JSONSerialization.data(withJSONObject: payload)
                _ = try? await self.sendBrowserRequest(
                    method: "POST",
                    path: "/rpc",
                    body: body,
                    baseURL: baseURL
                )
            }
            await self.performBrowserStatusRefresh()
        }
    }

    func startBrowserDaemon() async {
        await performBusyAction(eventName: "start_browser_daemon") {
            guard let path = self.findBrowserExecutable() else {
                throw BrowserActionError.message("VaporBrowser is not installed. Choose Install Vapor Browser first.")
            }
            try await self.startInstalledBrowser(binaryPath: path)
        }
    }

    private func startInstalledBrowser(binaryPath: String, ready: (() async throws -> Bool)? = nil) async throws {
        guard !LocalDaemonDiscovery.isTranslocatedOrDMG(bundlePath: Bundle.main.bundlePath) else {
            throw BrowserActionError.message("Move Vapor.app to /Applications before starting the bundled VaporBrowser.")
        }
        try await startBrowserService(binaryPath)
        for attempt in 0..<8 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(for: .milliseconds(400)) }
            if let ready {
                if try await ready() { return }
            } else {
                await performBrowserStatusRefresh()
                if case .running = browserStatus { return }
            }
        }
        throw BrowserActionError.message("VaporBrowser started but is not responding yet. Try Open VaporBrowser again.")
    }

    // spec[impl ui.empty.next-action]
    var closedBrowserTabMessage: String {
        let closed = "This browser tab has closed."
        switch browserStatus {
        case .running(_, let tabs, _) where !tabs.isEmpty:
            return "\(closed) Choose another tab."
        case .running:
            return "\(closed) In Settings, choose \(MainSettingsSection.tools.title), then Open Browser."
        default:
            return "\(closed) Check Vapor Browser in Settings under \(MainSettingsSection.tools.title)."
        }
    }

    func openVaporBrowser(tabId: String? = nil) async {
        guard !isOpeningBrowser else { return }
        isOpeningBrowser = true
        let report = featureReporter()
        defer { isOpeningBrowser = false }
        await performBusyAction(eventName: "open_vapor_browser") {
            await self.performBrowserStatusRefresh()
            try Task.checkCancellation()
            switch self.browserStatus {
            case .notInstalled:
                try self.installBrowser()
                self.errorMessage = "Finish installing VaporBrowser in Terminal, then choose Open VaporBrowser again."
                return
            case .stopped(let path):
                try await self.startInstalledBrowser(binaryPath: path)
            case .running:
                break
            }

            // A failed list must remain an error, rather than being interpreted
            // as an empty browser and creating an unexpected new tab.
            let generation = self.browserRefreshGeneration
            let tabs: [BrowserTab] = try await self.browserRPC(.listTabs())
            var target = tabId
            if let tabId {
                guard tabs.contains(where: { $0.tabId == tabId }) else {
                    if self.browserRefreshGeneration == generation,
                       case .running(let version, _, let profiles) = self.browserStatus {
                        self.browserStatus = .running(version: version, tabs: tabs, profiles: profiles)
                    }
                    throw BrowserActionError.message(self.closedBrowserTabMessage)
                }
            } else if tabs.isEmpty {
                let created: BrowserTab = try await self.browserRPC(.openTab(url: "https://vapor.town", profile: "default"))
                target = created.tabId
            }
            let _: BrowserWindowResult = try await self.browserRPC(.showWindow(tabId: target, visible: true))
            if !Task.isCancelled { report(.browserOpen) }
            await self.performBrowserStatusRefresh()
        }
    }

    func installVaporBrowser() {
        do {
            try installBrowser()
            recorder.record(level: .info, event: "install_vapor_browser", detail: "launched_terminal_script")
        } catch {
            errorMessage = error.localizedDescription
            recorder.record(level: .error, event: "install_vapor_browser", detail: error.localizedDescription)
        }
    }

    /// The Browser companion always belongs to this Mac. A matching task ID
    /// from another machine must never expose a local tab.
    var sessionBrowserHost: String? {
        guard usesLocalBrowserForSignIn, !state.subscriptionRequired else { return nil }
        return confirmedApprovalHost
    }

    func prepareSessionBrowser() async throws {
        guard sessionBrowserHost != nil else { throw SessionBrowserStore.Failure.unavailable }
        if try await sessionBrowserReady() { return }
        try Task.checkCancellation()
        guard sessionBrowserHost != nil else { throw SessionBrowserStore.Failure.changed }
        guard let path = findBrowserExecutable() else { throw SessionBrowserStore.Failure.missingBrowser }
        try await startInstalledBrowser(binaryPath: path, ready: sessionBrowserReady)
    }

    // Opening one session does not need the list of unrelated tabs or profiles.
    private func sessionBrowserReady() async throws -> Bool {
        guard let data = try? await sessionBrowserRequest(path: "/health"),
              let health = try? JSONDecoder().decode(BrowserHealthResponse.self, from: data)
        else { return false }
        guard DaemonCapabilities.isAtLeast(health.version, major: 0, minor: 10)
        else { throw SessionBrowserStore.Failure.olderBrowser }
        return true
    }

    func sessionBrowserRPC(_ command: SessionBrowserCommand) async throws -> Data {
        try await sessionBrowserRequest(path: "/rpc", body: JSONEncoder().encode(command))
    }

    private func sessionBrowserRequest(path: String, body: Data? = nil) async throws -> Data {
        guard sessionBrowserHost != nil, let url = URL(string: path, relativeTo: browserBaseURL)
        else { throw SessionBrowserStore.Failure.unavailable }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2.5)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await session.data(for: request, delegate: SessionBrowserLocalRequest())
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count <= 768 * 1024 else { throw SessionBrowserStore.Failure.unavailable }
        return data
    }

    private func browserRPC<T: Decodable & Sendable>(_ command: BrowserCommand) async throws -> T {
        try Task.checkCancellation()
        let body = try JSONEncoder().encode(command)
        let data = try await sendBrowserRequest(method: "POST", path: "/rpc", body: body, baseURL: browserBaseURL)
        let envelope = try JSONDecoder().decode(BrowserRPCEnvelope<T>.self, from: data)
        guard envelope.ok, let payload = envelope.data else {
            throw BrowserActionError.message(envelope.error ?? "VaporBrowser returned an incomplete response. Try again.")
        }
        return payload
    }

    private func sendBrowserRequest(
        method: String,
        path: String,
        body: Data? = nil,
        baseURL: URL
    ) async throws -> Data {
        guard let url = URL(string: path, relativeTo: baseURL) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 2.5
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(
                domain: "VaporBrowser",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: "Vapor Browser returned HTTP \(code)"]
            )
        }
        return data
    }

    // MARK: - Helpers

    private func beginBusy() {
        inFlightCount += 1
        isBusy = true
        errorMessage = nil
    }

    private func endBusy() {
        inFlightCount = max(0, inFlightCount - 1)
        isBusy = inFlightCount > 0
    }

    /// `failure` names the action in a few words ("Couldn't open this session in Rex"), so
    /// the banner reads on its own: the transport's message alone does not say what failed.
    private func performBusyAction(
        eventName: String? = nil,
        failure: String? = nil,
        isCurrent: @MainActor () -> Bool = { true },
        _ work: @escaping () async throws -> Void
    ) async {
        guard isCurrent() else { return }
        beginBusy()
        defer { endBusy() }
        do {
            try await work()
        } catch where !isCurrent() {
            return
        } catch VaporClientError.subscriptionRequired {
            PoolReducer.markSubscriptionRequired(state: &state)
            errorMessage = CompanionStorePolicy.noAccessMessage
            if let eventName {
                recorder.record(level: .warn, event: "\(eventName)_subscription_required", detail: errorMessage)
            }
        } catch VaporClientError.unauthorized {
            errorMessage = VaporClientError.unauthorized.localizedDescription
            if let eventName {
                recorder.record(level: .warn, event: "\(eventName)_unauthorized")
            }
        } catch {
            errorMessage = failure.map { "\($0): \(error.localizedDescription)" } ?? error.localizedDescription
            connectionErrorMessage = Self.isConnectionFailure(error) ? errorMessage : nil
            if let eventName {
                recorder.record(level: .error, event: "\(eventName)_failed", detail: error.localizedDescription)
            }
        }
    }

    /// Runs a short daemon command. A hung command is terminated after `timeout` so the
    /// busy state (and the disabled buttons) can't stick.
    nonisolated static func runProcess(executable: String, arguments: [String],
                                       timeout: TimeInterval = 30) -> (status: Int32, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        proc.standardError = errPipe
        do {
            try proc.run()
            let timedOut = ProcessTimeoutFlag()
            let pid = proc.processIdentifier
            let watchdog = DispatchWorkItem {
                guard proc.isRunning else { return }
                timedOut.set()
                proc.terminate()
                // A process that ignores SIGTERM gets SIGKILL a few seconds later.
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                    if proc.isRunning { kill(pid, SIGKILL) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
            // Read stderr off this thread: a grandchild that inherited it could keep the
            // pipe open after the command itself exits.
            let errBox = ProcessTimeoutFlag.DataBox()
            let readDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
                readDone.signal()
            }
            proc.waitUntilExit()
            watchdog.cancel()
            _ = readDone.wait(timeout: .now() + 1)
            if timedOut.isSet {
                return (-1, "\(URL(fileURLWithPath: executable).lastPathComponent) \(arguments.joined(separator: " ")) did not finish within \(Int(timeout)) seconds")
            }
            let errData = errBox.data
            let errText = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let firstLine = errText.split(separator: "\n").first.map(String.init) ?? ""
            return (proc.terminationStatus, firstLine)
        } catch {
            return (-1, error.localizedDescription)
        }
    }

    private func startTickTimer() {
        stopTickTimer()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.nowSecs = UInt64(Date().timeIntervalSince1970)
                self.lapseSlowDaemonNote(nowSecs: self.nowSecs)
                if self.isPopoverOpen || self.isMainWindowOpen {
                    self.summaries.recheckIfDue { [weak self] in
                        NSApp?.isActive == true && self?.canReadLocalChapters == true
                    }
                    self.recheckVisibleBrowser()
                    self.maybeAutoSyncUsage(maxAgeSecs: 90, minAttemptGapSecs: 60)
                }
            }
        }
    }

    private func stopTickTimer() {
        tickTask?.cancel()
        tickTask = nil
    }

    // MARK: - Needs-you notifications that stay

    /// Posts the reducer's notifications, then withdraws the ones whose request was
    /// answered on any path and keeps the reminder clock running while any are open.
    private func deliver(_ intents: [NotificationIntent], confirmedSessions: Bool, listedNeedsYou: NeedsYouNotificationSnapshot?,
                         change: SurfaceFrame.Change? = nil) {
        let needsYou = state.needsYouTasks
        let changes = reminders.reconcile(needsYou: needsYou)
        var withdrawals = Set(changes.withdraw)
        if confirmedSessions {
            if !withdrawals.isEmpty, let known = listedNeedsYou ?? retainedNeedsYou {
                withdrawals.subtract(known.openIdentifiers)
            }
            withdrawals.formUnion(resolvedRetainedNotifications(listed: listedNeedsYou, change: change))
        }
        if !withdrawals.isEmpty { notificationDelivery.withdraw(withdrawals.sorted()) }
        guard notificationsEnabled else { return }
        let now = UInt64(Date().timeIntervalSince1970)
        func remember(_ intent: NotificationIntent, for task: TaskRecord) {
            retainedNeedsYou?.postedQuestion(task)
            reminders.posted(intent, sinceSecs: task.attention?.sinceSecs ?? 0, nowSecs: now)
        }
        var posted = Set<String>()
        for intent in intents {
            notificationDelivery.post(intent)
            posted.insert(intent.identifier)
            if intent.category == NotificationPolicy.needsYouCategory,
               let task = needsYou.first(where: { NeedsYouReminders.identifier(for: $0) == intent.identifier }) {
                remember(intent, for: task)
            }
        }
        // A new request under an open notification, held back by the reducer's cooldown:
        // replace the banner so it shows what is asked now.
        for task in changes.refresh {
            let intent = NotificationPolicy.needsYouIntent(task: task, approval: state.escalatedApproval(for: task))
            guard !posted.contains(intent.identifier) else { continue }
            notificationDelivery.post(intent)
            remember(intent, for: task)
        }
        // macOS shows no banner while the panel is open, and the person is looking at it.
        if isPopoverOpen { reminders.markSeen() }
        if reminders.open.isEmpty {
            reminderTask?.cancel()
            reminderTask = nil
        } else if reminderTask == nil {
            reminderTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(60))
                    guard let self, !Task.isCancelled else { return }
                    self.remindIfDue()
                }
            }
        }
    }

    // spec[impl notification.needs-you.withdrawn]
    private func resolvedRetainedNotifications(listed: NeedsYouNotificationSnapshot?,
                                                change: SurfaceFrame.Change?) -> Set<String> {
        guard var listed else {
            if case .event(let event, let host) = change,
               let resolved = retainedNeedsYou?.apply(event, host: host, onlyTracked: !readingNotificationInventory) {
                return [resolved]
            }
            return []
        }

        if let retainedNeedsYou {
            let previous = retainedNeedsYou.openIdentifiers
            let resolved = previous.subtracting(listed.openIdentifiers)
            if !readingNotificationInventory { listed.retainOpen(among: previous, continuing: retainedNeedsYou) }
            self.retainedNeedsYou = listed
            return resolved
        }

        retainedNeedsYou = listed
        if !readingNotificationInventory {
            readingNotificationInventory = true
            notificationDelivery.readIdentifiers { [weak self] identifiers in
                guard let self else { return }
                self.readingNotificationInventory = false
                // The session list can change or disconnect during the system read.
                guard let current = self.retainedNeedsYou else { return }
                let existing = identifiers.filter { $0.hasPrefix("needs_you:") }
                let stale = existing.subtracting(current.openIdentifiers)
                self.retainedNeedsYou?.retainOpen(among: existing)
                if !stale.isEmpty { self.notificationDelivery.withdraw(stale.sorted()) }
            }
        }
        return []
    }

    private func remindIfDue() {
        guard notificationsEnabled else { return }
        let now = UInt64(Date().timeIntervalSince1970)
        let state = self.state
        for intent in reminders.due(needsYou: state.needsYouTasks, nowSecs: now, approval: { state.escalatedApproval(for: $0) }) {
            notificationDelivery.post(intent)
        }
    }

    private func notifyBadgeIfNeeded() {
        let badge = state.statusBadge
        if badge != lastReportedBadge {
            lastReportedBadge = badge
            onBadgeChange?(badge)
        }
    }

    // MARK: - Forum & Hold-to-Speak Live Dictation Actions

    private(set) var forumConnection: ForumConnection?
    private(set) var lastForumReply: ForumReplyReceipt?
    private var forumVisit: UInt64 = 0
    @ObservationIgnored private var forumRead: (id: UUID, origin: ForumConnection)?
    private var forumReadFailure: (origin: ForumConnection, reason: String, denied: Bool)?
    private(set) var forumUpdateFailed = false
    @ObservationIgnored private var forumWrite: ForumConnection?
    private(set) var forumActionVisit: UInt64 = 0
    var forumSessionConfirmation: ForumSessionConfirmation?
    var startingForumSession = false

    // Wake and saving the same address clear the cached hosts. Keep the editor
    // only through this reset. A fresh list and read must authorize each write.
    @ObservationIgnored private var forumReconnectGeneration: UInt64?
    private var interruptedForum: ForumConnection?

    // An unfiltered list can gain a second Mac without the person switching.
    // Keep only the drafts until a fresh read from their original Mac.
    // spec[impl writing.body.exact] spec[impl compose.send.observed-revision]
    @ObservationIgnored private var usedSoleForumHost = false
    @ObservationIgnored private var suspendedForum: (origin: ForumConnection, drafts: ForumDrafts)?

    private var forumHost: String? {
        // Keep the editor on the requested Mac. Only a current host can authorize a read.
        if !state.hasCurrentHosts, let host = workspacePageHandoff?.link.hostID { return host }
        if forumReconnectGeneration == connectionGeneration, !state.hasCurrentHosts,
           let interruptedForum { return interruptedForum.hostId }
        let sole = state.hosts.count == 1 ? state.hosts[0].hostId : nil
        guard let host = state.selectedHostId ?? sole, !host.isEmpty,
              state.hosts.contains(where: { SessionIdentity.same($0.hostId, host) }) else { return nil }
        return host
    }

    var canRefreshForum: Bool { state.uniqueHost(forumHost)?.online == true }
    // A reconnect can finish before SwiftUI sees a disconnected frame.
    // Restart only the read. The editor stays with its original destination.
    var forumRefreshID: UInt64? { canRefreshForum ? forumActionVisit : nil }

    var currentForumConnection: ForumConnection {
        ForumConnection(mode: connectionMode, hostId: forumHost, visit: forumVisit)
    }

    // spec[impl ui.empty.next-action]
    var forumReadState: ForumReadState {
        guard allowConnections else { return .ready }
        guard !state.subscriptionRequired else { return .restricted }
        guard isConnected else { return .disconnected }
        let target = currentForumConnection
        guard target.hostId != nil else { return state.hosts.isEmpty ? .disconnected : .chooseMac }
        guard canRefreshForum else { return .disconnected }
        if forumConnection == target { return .ready }
        if let failure = forumReadFailure, failure.origin == target { return .failed(failure.reason) }
        return .loading
    }

    // Retire a read even if the person switches back before the next SwiftUI frame.
    private func invalidateForumIfNeeded(checkMode: Bool = false) {
        if forumReconnectGeneration != nil, state.hasCurrentHosts { forumReconnectGeneration = nil }
        if let page = workspacePageHandoff, state.subscriptionRequired ||
            (state.hasCurrentHosts && page.link.hostID.map { state.uniqueHost($0) == nil } == true) {
            workspacePageHandoff = nil
        }
        if let suspendedForum, state.subscriptionRequired
            || (checkMode && suspendedForum.origin.mode != connectionMode)
            || (state.hosts.isEmpty && forumReconnectGeneration != connectionGeneration)
            || (state.hasCurrentHosts && state.uniqueHost(suspendedForum.origin.hostId) == nil)
            || (state.selectedHostId != nil && !SessionIdentity.same(state.selectedHostId, suspendedForum.origin.hostId)) {
            self.suspendedForum = nil
        }
        guard let previous = forumConnection ?? forumRead?.origin ?? forumReadFailure?.origin ?? interruptedForum else { return }
        // A duplicate blocks every action. A read-only visit can keep its
        // thread, but an interrupted read or private draft needs a unique Mac.
        if state.subscriptionRequired || !SessionIdentity.same(previous.hostId, forumHost)
            || (state.hasCurrentHosts && state.uniqueHost(previous.hostId) == nil
                && (forumConnection == nil || forumDrafts.hasEdits))
            || (checkMode && previous.mode != connectionMode) {
            // Another Mac may join before the restoring read succeeds.
            // Retire that read without replacing the original drafts with
            // the empty editor waiting for it.
            var kept = suspendedForum
            if usedSoleForumHost, !state.subscriptionRequired, state.selectedHostId == nil, state.hosts.count > 1,
               state.uniqueHost(previous.hostId) != nil, previous.mode == connectionMode {
                kept = (previous, forumDrafts)
            }
            retireForum()
            suspendedForum = kept
            return
        }
        if forumConnection != nil { usedSoleForumHost = state.selectedHostId == nil }
        // Keep the reader and drafts across a reconnect, but retire a live gesture.
        if state.uniqueHost(previous.hostId)?.online != true {
            if forumRead != nil || forumReadFailure != nil || forumWrite != nil || startingForumSession {
                forumActionVisit &+= 1
            }
            forumRead = nil
            forumReadFailure = nil
            forumSessionConfirmation = nil
        }
    }

    private func retireForum(keeping editor: ForumConnection? = nil) {
        interruptedForum = editor
        forumActionVisit &+= 1
        if editor == nil {
            forumVisit &+= 1
            usedSoleForumHost = false
            suspendedForum = nil
            forumDrafts = ForumDrafts()
            forumStarts.removeAll()
            selectedForumThreadId = nil
            forumFilter = ""
            forumWrite = nil
        }
        forumRead = nil
        forumReadFailure = nil
        forumSessionConfirmation = nil
        forumConnection = nil
        forumUpdateFailed = false
        lastForumReply = nil
        forumSnapshot = ForumSnapshot()
    }

    // A refusal withdraws this reader. A transport failure can keep the last read.
    func handleForumDenial(_ error: Error) -> Bool {
        guard let denial = error as? VaporClientError else { return false }
        // A Forum operation can be forbidden while the pairing remains valid.
        switch denial {
        case .httpError(statusCode: 403, _): break
        case .unauthorized where !connectionMode.isCloudRelay: break
        default:
            return handleReadDenial(denial)
        }
        retireForum()
        forumReadFailure = (currentForumConnection, denial.localizedDescription, true)
        return true
    }

    var automaticForumReadID: UInt64? {
        guard allowConnections, !state.subscriptionRequired, forumReadFailure?.denied != true else { return nil }
        return forumRefreshID
    }

    // Keep automatic reads serial. A write owns its follow-up read.
    // A refusal waits for the person to choose Retry.
    // spec[impl ui.empty.next-action]
    func watchForum(_ destination: ForumConnection, visible: @MainActor () -> Bool,
                    wait: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async {
        guard let visit = automaticForumReadID else { return }
        while !Task.isCancelled, visible(), automaticForumReadID == visit, currentForumConnection == destination {
            if forumRead == nil && forumWrite == nil { await openForum(automatic: true) }
            guard visible(), automaticForumReadID == visit, currentForumConnection == destination else { return }
            do { try await wait(forumUpdateFailed || forumReadFailure != nil ? .seconds(15) : .seconds(5)) }
            catch { return }
        }
    }

    func openForum(automatic: Bool = false) async {
        guard allowConnections, canRefreshForum, !state.subscriptionRequired, !Task.isCancelled else { return }
        let origin = currentForumConnection
        guard let host = origin.hostId else { return }
        let id = UUID()
        if !automatic { forumReadFailure = nil }
        forumRead = (id, origin)
        defer { if forumRead?.id == id { forumRead = nil } }
        do {
            let snapshot = try await client.fetchForumSnapshot(hostId: host)
            guard !Task.isCancelled, forumRead?.id == id, currentForumConnection == origin else { return }
            if let suspendedForum, suspendedForum.origin.mode == origin.mode,
               SessionIdentity.same(suspendedForum.origin.hostId, host) {
                forumDrafts = suspendedForum.drafts
            }
            suspendedForum = nil
            usedSoleForumHost = state.selectedHostId == nil
            interruptedForum = nil
            forumReadFailure = nil
            forumUpdateFailed = false
            forumConnection = origin
            forumSnapshot = snapshot
        } catch {
            guard !Task.isCancelled, forumRead?.id == id, currentForumConnection == origin else { return }
            if handleForumDenial(error) { return }
            if forumConnection == origin {
                // Keep the open thread and any unsent text available after a failed refresh.
                forumUpdateFailed = true
                forumSessionConfirmation = nil
            } else {
                forumReadFailure = (origin, error.localizedDescription, false)
            }
        }
    }

    func answerForumQuestion(_ question: ForumQuestion, answer: String, keepDecision: Bool) async -> Bool {
        guard forumSnapshot.containsOpenQuestion(question) else { return false }
        return await writeForum("Could not confirm your answer.") { target, host in
            let receipt = try await target.answerForumQuestion(questionId: question.id,
                payload: ForumAnswerRequest(answer: answer, keepDecision: keepDecision), hostId: host, project: question.project)
            guard receipt.confirmsAnswer(to: question) else { throw VaporClientError.invalidResponse }
            return .answer
        }
    }

    func postForumReply(thread: ForumThread, bodyMd: String) async -> Bool {
        guard forumSnapshot.containsThread(thread) else { return false }
        let drafts = forumDrafts
        let pending = drafts.pendingReply(project: thread.project, thread: thread.id, text: bodyMd)
        return await writeForum("Could not confirm your reply.", interruptedReply: {
            (self.forumDrafts === drafts || self.suspendedForum?.drafts === drafts) && pending?() == true
        }) { target, host in
            let receipt = try await target.createForumPost(ForumPostRequest(threadId: thread.id, bodyMd: bodyMd),
                                                          hostId: host, project: thread.project)
            guard SessionIdentity.same(receipt.project, thread.project), SessionIdentity.same(receipt.threadId, thread.id),
                  !receipt.id.isEmpty else { throw VaporClientError.invalidResponse }
            return .reply(ForumReplyReceipt(receipt))
        }
    }

    // A receipt may contain redacted text. Match the destination, never the draft bytes.
    private enum ForumReceipt { case answer, reply(ForumReplyReceipt) }

    private func writeForum(_ failure: String, interruptedReply: (@MainActor () -> Bool)? = nil,
                            send: (VaporClient, String) async throws -> ForumReceipt) async -> Bool {
        guard allowConnections, canRefreshForum, !forumUpdateFailed, !Task.isCancelled, forumWrite == nil,
              let origin = forumConnection, origin == currentForumConnection, let host = origin.hostId else { return false }
        let visit = forumActionVisit
        forumWrite = origin
        defer { if forumWrite == origin { forumWrite = nil } }
        do {
            let receipt = try await send(client, host)
            guard origin == currentForumConnection, visit == forumActionVisit else {
                return interruptedReply?() == true
            }
            await openForum()
            // The original editor received confirmation before the refresh.
            // Only its own visit may show the receipt.
            if origin == currentForumConnection, case let .reply(reply) = receipt {
                lastForumReply = reply
            }
            return true
        } catch {
            guard origin == currentForumConnection, visit == forumActionVisit else { return false }
            if handleForumDenial(error) { return false }
            showNotice(VaporNotice(tone: .warning, message: failure + " " + error.localizedDescription))
            return false
        }
    }

    // MARK: Speech control
    //
    // The audio input opens in one place, `openMicrophone()`, and only for a composer that
    // is on screen, owns the recording, and whose window is the key window. It closes in one
    // place, `releaseMicrophone()`. Every teardown route calls `closeMicrophone(_:)`, which
    // always ends capture on removal. Losing focus also pauses it unless the person
    // opted into background recording for this take.

    /// A composer appeared. Returns a token for `unregisterSpeechComposer`.
    func registerSpeechComposer(_ composer: UUID, window: @escaping @MainActor () -> SpeechOwnerWindow) -> UUID {
        let token = UUID()
        speechComposers[composer] = SpeechComposerPresence(token: token, window: window)
        return token
    }

    /// A composer left the screen. A recording it owns pauses, or its start is cancelled.
    func unregisterSpeechComposer(_ composer: UUID, token: UUID) {
        guard speechComposers[composer]?.token == token else { return }
        speechComposers[composer] = nil
        if speechResumeIn == composer { speechResumeIn = nil }
        if speechComposerID == composer {
            closeMicrophone(.ownerGone)
            speechComposerID = nil
        }
        // Keyboard focus can move before the old editor reports its final insertion.
        guard speechInsertion?.composer == composer else { return }
        settleAppliedInsertion()
        if let request = speechInsertion, request.composer == composer { insertWithoutComposer(request) }
    }

    /// A composer took the keyboard: a recording started from the menu goes there.
    func speechComposerFocused(_ composer: UUID) {
        guard !speech.isRecordingOpen else { return }
        speechComposerID = composer
    }

    /// The single teardown entry: listening pauses and a start is cancelled.
    func closeMicrophone(_ reason: SpeechTeardown) {
        if reason == .ownerGone { speechResumeIn = nil }
        updateSpeech { $0.teardown(reason, awaitingPermission: dictationPending?.awaitingAlert == true, at: Date()) }
        // Defensive: an input held outside listening is released here too.
        if speechCaptureID != nil, speech.phase != .listening, speech.phase != .processing {
            releaseMicrophone()
        }
    }

    /// Quit releases the input immediately, then waits for recognition and a saved
    /// draft. The separate speech service receives its goodbye only on a certain quit.
    func finishSpeechForQuit() -> Task<Bool, Never>? {
        guard !(speechCapture is ServiceSpeechCapture),
              speech.isMicrophoneOpen || speech.phase == .arming || speechFinishing != nil || speechInsertion != nil
                || currentDraft.hasUndeliveredSpeech || currentDraft.hasFailedSpeechSave
        else { return nil }
        let owner = speechCaptureOwner ?? currentDraft
        closeMicrophone(.ownerGone)
        let finishing = speechFinishing
        return Task {
            await finishing?.value
            settleAppliedInsertion()
            if let request = speechInsertion { insertWithoutComposer(request) }
            guard !owner.hasUndeliveredSpeech, owner.flush() else {
                showNotice(VaporNotice(tone: .warning, message: "Vapor could not save your recording. Copy the prompt before quitting."))
                return false
            }
            return true
        }
    }

    func speechWindowClosing(_ id: ObjectIdentifier) {
        if speechOwnerWindow?.identity == id { closeMicrophone(.ownerGone) }
    }

    func setBackgroundRecording(_ enabled: Bool) {
        guard !enabled || speechOwnerIsKey else { return }
        updateSpeech { $0.setBackgroundRecording(enabled); return .none }
        enforceSpeechOwner()
    }

    /// A panel ordered out of sight remains registered until its composer goes away.
    func enforceSpeechOwner() {
        switch speech.phase {
        case .listening:
            if !speechOwnerIsKey { closeMicrophone(.focusLost) }
        case .arming:
            // Before the input opens, only key loss cancels; the open checks everything.
            if !(speechOwnerWindow.map { $0.isKey && $0.isVisible } ?? false) { closeMicrophone(.focusLost) }
        case .idle, .paused, .processing, .failed:
            break
        }
    }

    private var speechOwnerWindow: SpeechOwnerWindow? {
        guard let owner = speechComposerID, let presence = speechComposers[owner] else { return nil }
        return presence.window()
    }

    private var speechOwnerIsKey: Bool { speechOwnerWindow?.allowsCapture ?? false }

    /// The control, Command-Shift-C, or the Dictate menu item in `composer`.
    /// spec[impl settings.local-models.dictation-kept]
    func toggleSpeech(from composer: UUID? = nil) {
        // The mic button and keyboard shortcut both finish the same meeting.
        if meetingCapture != nil, speech.isRecordingOpen { finishSpeech(); return }
        if let composer, composer != speechComposerID, speech.isRecordingOpen {
            switch speech.phase {
            case .paused:
                // Resume where the person is, never at the other composer's stale caret.
                speechComposerID = composer
            case .listening:
                // Pressing Pause on a background recording must leave the input off.
                if !speech.continuesInBackground { speechResumeIn = composer }
            case .arming, .processing, .idle, .failed:
                break
            }
        } else if let composer, !speech.isRecordingOpen {
            speechComposerID = composer
        }
        updateSpeech { $0.press(at: Date()) }
    }

    func speechHoldBegan(from composer: UUID? = nil) {
        guard !speech.isRecordingOpen else { return }
        if let composer { speechComposerID = composer }
        updateSpeech { $0.holdBegan() }
    }

    func speechHoldEnded(send: Bool) {
        updateSpeech { $0.holdEnded(send: send, at: Date()) }
    }

    /// Escape: true when it paused listening.
    func speechEscape() -> Bool {
        var consumed = false
        updateSpeech { control in
            let result = control.escape(at: Date())
            consumed = result.consumed
            return result.effect
        }
        return consumed
    }

    func speechTyped() {
        updateSpeech { $0.typed(at: Date()) }
    }

    /// Returns true when the prompt may be sent now. While listening or finishing it is sent
    /// once the spoken text is in, so no send leaves words behind.
    func speechSend() -> Bool {
        guard meetingCapture == nil else { return false }
        guard speech.isRecordingOpen else { return true }
        var sendsNow = true
        updateSpeech { control in
            let result = control.send(at: Date())
            sendsNow = result.sendsNow
            return result.effect
        }
        return sendsNow
    }

    /// Every send of the draft: the button, Command-Return in the prompt or elsewhere in the
    /// panel, and the main window's dispatch key.
    func sendPrompt(showing route: PromptRoute, document: UUID) {
        let current = promptRoute
        guard route == current else {
            if route.model != current.model { noticeChangedModel() }
            else { noticeChangedDestination() }
            return
        }
        // Opening another prompt keeps the same editor and Mac. Its Send belongs to that document.
        guard document == currentDraft.editorState.documentID else {
            showNotice(VaporNotice(tone: .info, message: "The draft changed. Review it before sending."))
            return
        }
        guard speechInsertion == nil, speechSend(), DispatchBar.canDispatch(self) else { return }
        let intended = sendTarget
        let revision = currentDraft.revision
        Task {
            guard canSendQueuedPrompt(to: intended, revision: revision) else { return }
            await dispatchTask()
        }
    }

    func finishSpeech() {
        updateSpeech { $0.finish(at: Date()) }
    }

    func dismissSpeechFailure() {
        updateSpeech { control in
            control.dismiss()
            return .none
        }
    }

    /// A notice in either composer can outlive the visit to System Settings.
    /// This check never requests access or resumes a recording.
    func refreshSpeechAccessMessage() {
        if let previous = speechAccessFailure, speech.failure != previous, notice?.message != previous {
            speechAccessFailure = nil
        }
        guard speechAccessFailure != nil || speechHint == SpeechControlWords.accessGranted else { return }
        let id = UUID()
        speechAccessRead = id
        speechServices.checkAuthorization { [weak self] status in
            guard let self, speechAccessRead == id else { return }
            speechAccessRead = nil
            reconcileSpeechAccessMessage(status)
        }
    }

    private func reconcileSpeechAccessMessage(_ status: PermissionStatus) {
        if !status.isGranted, speechHint == SpeechControlWords.accessGranted { speechHint = nil }
        guard let previous = speechAccessFailure else { return }
        if case .unavailable(let reason) = status, previous == reason { return }
        if status == .denied, previous == SpeechControlWords.microphoneOff { return }
        speechAccessFailure = nil
        if speech.failure == previous { dismissSpeechFailure() }
        if notice?.message == previous { dismissNotice() }
    }

    private func reportSpeechAccessFailure(_ status: PermissionStatus) {
        let message: String
        if case .unavailable(let reason) = status { message = reason }
        else { message = SpeechControlWords.microphoneOff }
        speechAccessFailure = message
        startFailed(message)
        let settings = status.opensSettings ? VaporNoticeAction(label: "Open Settings") {
            NSWorkspace.shared.open(PermissionKind.microphone.settingsURL)
        } : nil
        showNotice(VaporNotice(tone: .warning, message: message, primaryAction: settings))
    }

    /// The composer applied the request, or found nothing to insert.
    /// Idempotent: a second report of the same id does nothing.
    func speechInserted(_ id: UUID) {
        appliedSpeechInsertions.remove(id)
        guard speechInsertion?.id == id else { return }
        speechInsertion = nil
        afterInsertion()
        reportDictationHold()
    }

    /// The composer put the request's words in the text. Called at once, during the view
    /// update; `speechInserted` follows.
    func speechApplied(_ id: UUID) {
        guard speechInsertion?.id == id else { return }
        appliedSpeechInsertions.insert(id)
    }

    /// A pending request that is already in the text counts as inserted.
    private func settleAppliedInsertion() {
        if let pending = speechInsertion, appliedSpeechInsertions.contains(pending.id) {
            speechInserted(pending.id)
        }
    }

    private func updateSpeech(_ event: (inout SpeechControl) -> SpeechEffect) {
        let before = speech
        var after = speech
        let effect = event(&after)
        speech = after
        if after.sendsAfterInsert && !before.sendsAfterInsert {
            pendingSpeechSend = (sendTarget, currentDraft.lastNonSpeechRevision)
        } else if !after.sendsAfterInsert {
            pendingSpeechSend = nil
        }
        // A distinct take or editor must not inherit an earlier delivery receipt.
        // Settle after entering arming, so a relaunch cannot slip between takes.
        if effect == .startEngine, let pending = speechInsertion,
           !before.isRecordingOpen || pending.composer != speechComposerID {
            speechResumeIn = nil
            settleAppliedInsertion()
            if let request = speechInsertion { insertWithoutComposer(request) }
            if before.sendsAfterInsert {
                showNotice(VaporNotice(tone: .info, message: "Recording started. Review the draft before sending."))
            }
        }
        if after.continuesInBackground && recordingActivity == nil {
            recordingActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Record speech while you use other apps")
        } else if !after.continuesInBackground, let activity = recordingActivity {
            ProcessInfo.processInfo.endActivity(activity)
            recordingActivity = nil
        }
        if speech.phase != .arming {
            // A start that ended leaves no sound or wait behind to open the input later.
            speechCue = nil
            speechOwnerWait = nil
        }
        refreshMicrophoneMark()
        if let announcement = SpeechControlWords.announcement(from: before, to: speech) {
            let element: Any
            if let window = NSApp.keyWindow { element = window } else { element = NSApp as Any }
            NSAccessibility.post(
                element: element,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: announcement,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
        }
        run(effect)
        if !speech.isRecordingOpen && meetingCapture?.active == false { meetingCapture = nil }
        // Only after the effect: a relaunch let go here finds the words in the draft.
        reportDictationHold()
    }

    /// Dictation holds an update's relaunch while a relaunch would cost words: starting,
    /// listening, or turning the last words into text; words the composer has not taken yet;
    /// and a send the words asked for, until it is made. A paused dictation does not: its
    /// words are in the draft, which is kept across the relaunch.
    var dictationHoldsRelaunch: Bool {
        switch speech.phase {
        case .arming, .listening, .processing: return true
        case .idle, .paused, .failed:
            return speechInsertion != nil || speechSendsInFlight > 0
                || currentDraft.hasUndeliveredSpeech || currentDraft.hasFailedSpeechSave
        }
    }

    private func reportDictationHold() {
        let holds = dictationHoldsRelaunch
        guard holds != reportedDictationHold else { return }
        reportedDictationHold = holds
        onDictationHoldChange?(holds)
    }

    /// The mark shows while the control listens or the audio input is held, whichever is longer.
    private func refreshMicrophoneMark() {
        let open = speech.isMicrophoneOpen || speechCapture?.isCapturing == true
        guard open != isMicrophoneOpen else { return }
        isMicrophoneOpen = open
        onMicrophoneOpenChange?(open)
    }

    private func run(_ effect: SpeechEffect) {
        switch effect {
        case .none:
            break
        case .startEngine:
            speechAccessRead = nil
            startSpeech()
        case .cancelStart:
            dictationPending = nil
        case .stopEngine:
            releaseMicrophone()
        case .insert(let text):
            insert(text)
        }
    }

    private func insert(_ text: String) {
        if speech.isHold {
            // Hold to talk puts words in as they are recognised, as it always has.
            currentDraft.appendSpeech(heldSpeech.takeNewWords(from: text), id: heldSpeech.id)
            afterInsertion()
            return
        }
        let movesCaret = speech.lastPauseReason != .typing
        settleAppliedInsertion()
        if let pending = speechInsertion {
            // The last text has not gone in yet: add to it, never replace it.
            speechInsertion = SpeechInsertionRequest(
                composer: pending.composer,
                text: SpeechInsertion.merged(pending.text, text),
                movesCaret: pending.movesCaret && movesCaret
            )
            return
        }
        let request = SpeechInsertionRequest(composer: speechComposerID, text: text, movesCaret: movesCaret)
        currentDraft.recordTiming(capturedTime, for: request.id)
        if let composer = request.composer, speechComposers[composer] != nil {
            speechInsertion = request
        } else {
            insertWithoutComposer(request)
        }
    }

    /// No composer holds the anchor: the text goes at the end of the draft.
    private func insertWithoutComposer(_ request: SpeechInsertionRequest) {
        currentDraft.appendSpeech(request.text, id: request.id)
        if speechInsertion?.id == request.id { speechInsertion = nil }
        afterInsertion()
        reportDictationHold()
    }

    private func noticeChangedDestination() {
        showNotice(VaporNotice(tone: .info, message: "The host changed. Review the draft before sending."))
    }

    private func noticeChangedModel() {
        showNotice(VaporNotice(tone: .info, message: "The model changed. Review the draft before sending."))
    }

    private func canSendQueuedPrompt(to target: SendTarget, revision: UInt64) -> Bool {
        let current = sendTarget
        guard target.destination == current.destination else {
            noticeChangedDestination()
            return false
        }
        guard target.model == current.model else {
            noticeChangedModel()
            return false
        }
        guard currentDraft.revision == revision, !currentDraft.hasMarkedText, !speech.isRecordingOpen else {
            showNotice(VaporNotice(tone: .info, message: "The draft changed. Review it before sending."))
            return false
        }
        return true
    }

    /// After a pause's text is in: send if asked, or resume in the composer a press came from.
    private func afterInsertion() {
        let receipts = pendingSpeechSaves
        pendingSpeechSaves.removeAll()
        let requested = pendingSpeechSend
        pendingSpeechSend = nil
        let intended = speechDestination
        let matches = receipts.allSatisfy { $0.target == intended }
        let acknowledge = { @MainActor [weak self] in
            guard let self, matches, self.speechDestination == intended else { return }
            for receipt in receipts { receipt.acknowledge?() }
        }
        let take = currentDraft.lastDictation
        let saved = !receipts.isEmpty && currentDraft.endSpeech { [weak self] in
            guard let self else { return }
            defer { self.reportDictationHold() }
            if let take, !self.currentDraft.transcripts.contains(where: { $0.id == take }) { return }
            acknowledge()
        }
        if !matches {
            speechResumeIn = nil
            if speech.sendsAfterInsert { noticeChangedDestination() }
            speech.sendHandled()
            return
        }
        if speech.sendsAfterInsert {
            speech.sendHandled()
            guard let requested, requested.target.destination == intended else {
                noticeChangedDestination()
                return
            }
            guard requested.revision == currentDraft.lastNonSpeechRevision, !currentDraft.hasMarkedText else {
                showNotice(VaporNotice(tone: .info, message: "The draft changed. Review it before sending."))
                return
            }
            if DispatchBar.canDispatch(self) {
                speechSendsInFlight += 1
                let revision = currentDraft.revision
                Task {
                    defer {
                        speechSendsInFlight -= 1
                        reportDictationHold()
                    }
                    guard canSendQueuedPrompt(to: requested.target, revision: revision) else { return }
                    if saved { acknowledge() }
                    await dispatchTask()
                }
                return
            } else if !ComposerPrompt.canSubmit(text: dispatchPrompt, attachments: composerAttachments) {
                showNotice(VaporNotice(tone: .info, message: SpeechControlWords.nothingToSend))
            }
        }
        if saved { acknowledge() }
        if let next = speechResumeIn {
            speechResumeIn = nil
            guard speech.phase == .paused, speechComposers[next] != nil else { return }
            speechComposerID = next
            updateSpeech { $0.press(at: Date()) }
        }
    }

    private func startFailed(_ reason: String) {
        updateSpeech { control in
            control.startFailed(reason)
            return .none
        }
    }

    /// Checks the model and the permission, then opens the microphone.
    private func startSpeech() {
        guard !installingSpeech, speechCapture == nil else {
            startFailed(SpeechControlWords.microphoneUnavailable)
            return
        }
        // One path per press, fixed by the capture switch: the in-app engine in every shipped
        // build, else the speech service, which recognises without the in-app model.
        guard speechServiceLink.route == .service || speechServices.modelAvailable() else {
            startFailed(SpeechControlWords.downloadNotice)
            if speech.phase == .failed { dismissSpeechFailure() }
            showNotice(VaporNotice(tone: .info, message: SpeechControlWords.downloadNotice,
                primaryAction: VaporNoticeAction(label: SpeechControlWords.downloadAction) { [weak self] in
                    guard let self, !self.installingSpeech else { return }
                    self.installingSpeech = true
                    self.showNotice(VaporNotice(tone: .info, message: SpeechControlWords.downloading))
                    Task {
                        defer { self.installingSpeech = false }
                        do {
                            try await ModelArtifactStore.shared.installDictationModel()
                            self.showNotice(VaporNotice(tone: .success, message: SpeechControlWords.ready))
                        } catch { self.showNotice(VaporNotice(tone: .warning, message: error.localizedDescription)) }
                    }
                }))
            return
        }
        let request = UUID()
        dictationPending = .checking(request)
        speechServices.checkAuthorization { [weak self] status in
            guard let self, dictationPending == .checking(request), speech.phase == .arming else { return }
            reconcileSpeechAccessMessage(status)
            guard status == .notDetermined else {
                dictationPending = nil
                if status.isGranted { openMicrophone() }
                else { reportSpeechAccessFailure(status) }
                return
            }
            Task {
                // A cancelled start must not raise a prompt. Only the system
                // alert itself can take focus without cancelling this start.
                guard dictationPending == .checking(request), speech.phase == .arming else { return }
                enforceSpeechOwner()
                guard speech.phase == .arming else { return }
                dictationPending = .asking(request)
                let granted = await speechServices.requestAccess()
                guard dictationPending == .asking(request), speech.phase == .arming else { return }
                dictationPending = nil
                reconcileSpeechAccessMessage(granted ? .granted : .denied)
                if granted {
                    openMicrophone()
                    // After Allow the system alert usually leaves the panel without the
                    // keyboard, so the start is refused. Say what to do next.
                    if speech.phase != .listening, speechCapture == nil, speechCue == nil, speechOwnerWait == nil {
                        speechHint = SpeechControlWords.accessGranted
                    }
                } else {
                    reportSpeechAccessFailure(.denied)
                }
            }
        }
    }

    /// Plays the start sound, then opens the input once: on the sound's finish, or after
    /// the fallback if that never arrives. The owner is checked again either way.
    private func playStartCueThenOpen() {
        let cue = UUID()
        speechCue = cue
        let finished: @MainActor () -> Void = { [weak self] in
            guard let self, self.speechCue == cue else { return }
            self.speechCue = nil
            self.speechCuePlayed = true
            self.openMicrophone()
            self.speechCuePlayed = false
        }
        let fallback = speechServices.startCueFallback
        let clock = speechServices.clock
        Task { @MainActor in
            await clock.sleep(fallback)
            finished()
        }
        speechServices.playStartCue(finished)
    }

    /// The owner's window is key and ordered in but not yet reported on screen. Re-check
    /// for a short while, then open with the full check passing or give up with a reason.
    private func waitForOwnerOnScreen() {
        let wait = UUID()
        speechOwnerWait = wait
        let interval = speechServices.ownerRecheckInterval
        let clock = speechServices.clock
        let deadline = clock.now() + speechServices.ownerRecheckLimit
        Task { @MainActor [weak self] in
            while true {
                await clock.sleep(interval)
                guard let self, self.speechOwnerWait == wait, self.speech.phase == .arming else { return }
                let window = self.speechOwnerWindow
                if window?.allowsCapture == true {
                    self.speechOwnerWait = nil
                    self.openMicrophone()
                    return
                }
                let keyAndVisible = window.map { $0.isKey && $0.isVisible } ?? false
                // Checked after the window: a late wake-up still gets its last look.
                if !keyAndVisible || clock.now() >= deadline {
                    self.speechOwnerWait = nil
                    self.updateSpeech { $0.teardown(.ownerGone, awaitingPermission: false, at: Date()) }
                    if keyAndVisible { self.speechHint = SpeechControlWords.windowNotShown }
                    return
                }
            }
        }
    }

    func localSpeechVocabulary() -> SpeechKeywordVocabulary {
        // A recording takes names only from its own connected Mac. Never consult the relay or file paths.
        guard connectionMode.isLocalLoopback, case .connected(hasInitialSnapshot: true) = state.connection,
              state.hosts.count == 1,
              let host = state.hosts.first, host.online, !host.hostId.isEmpty,
              state.selectedHostId == nil || SessionIdentity.same(state.selectedHostId, host.hostId) else {
            return .init(projectNames: [], speakerNames: [])
        }
        var names: [String] = []
        for project in state.projects where project.hostId == nil || SessionIdentity.same(project.hostId, host.hostId) {
            names.append(project.name)
            if let repository = project.worktreeOf { names.append(repository) }
            if names.count >= 300 { break }
        }
        return .init(projectNames: names, speakerNames: [])
    }

    /// The only place the audio input opens. It requires the owning composer on screen with
    /// its window key, checked at the moment before the input opens.
    private func openMicrophone() {
        guard speech.phase == .arming, speechCapture == nil, speechCue == nil, speechOwnerWait == nil else { return }
        guard let window = speechOwnerWindow, window.allowsCapture else {
            if let window = speechOwnerWindow, window.isKey, window.isVisible {
                // Just ordered in: occlusion and screen catch up a moment later.
                waitForOwnerOnScreen()
            } else {
                updateSpeech { $0.teardown(.ownerGone, awaitingPermission: false, at: Date()) }
            }
            return
        }
        speechHint = nil
        if SpeechStartCue.plan(voiceOverRunning: speechServices.isVoiceOverRunning()) == .soundThenOpen,
           !speechCuePlayed {
            playStartCueThenOpen()
            return
        }
        // Never both, and no fallback: a service capture that cannot start fails visibly.
        let capture: SpeechCapture = switch speechServiceLink.route {
        case .inApp: speechServices.makeCapture(localSpeechVocabulary())
        case .service: ServiceSpeechCapture(link: speechServiceLink)
        }
        let id = UUID()
        speechCapture = capture
        speechCaptureID = id
        let meeting = meetingCapture
        let draftOwner = meeting?.draft ?? currentDraft
        speechCaptureOwner = draftOwner
        speechCaptureTarget = speechDestination
        heldSpeech = ConfirmedSpeechDraft()
        dictationPreviewText = ""
        capture.onTranscript = { [weak self] committed, preview in
            guard let self, self.speechCaptureID == id else { return }
            if let meeting {
                meeting.receive(committed)
                self.dictationPreviewText = preview
            } else if self.speech.isHold {
                if !committed.isEmpty {
                    draftOwner.appendSpeech(self.heldSpeech.takeNewWords(from: committed), id: self.heldSpeech.id)
                }
                if self.currentDraft === draftOwner { self.dictationPreviewText = preview }
            } else {
                // The caption shows the words; they go into the text at the pause.
                self.dictationPreviewText = SpeechInsertion.merged(committed, preview)
            }
        }
        capture.onCaptureLost = { [weak self] in
            guard let self, self.speechCaptureID == id else { return }
            self.updateSpeech { $0.captureLost(at: Date()) }
        }
        capture.onCapturingChange = { [weak self] in
            self?.refreshMicrophoneMark()
        }
        do {
            try capture.start()
            dictationReporter = featureReporter()
            let now = Date()
            captureBegan = now
            capturedTime = nil
            meeting?.begin(now)
            updateSpeech { control in
                control.started(at: now)
                if meeting != nil { control.setBackgroundRecording(true) }
                return .none
            }
            recorder.record(level: .info, event: "dictation_started")
        } catch {
            speechCapture = nil
            speechCaptureID = nil
            refreshMicrophoneMark()
            let message = (error as? ServiceSpeechCapture.Failure)?.message ?? SpeechControlWords.microphoneUnavailable
            startFailed(message)
            showNotice(VaporNotice(tone: .warning, message: message))
        }
    }

    /// The only place the audio input closes. The input is released at once; the text
    /// follows when recognition of the tail is done.
    private func releaseMicrophone() {
        dictationPending = nil
        guard let capture = speechCapture, let id = speechCaptureID else {
            // Nothing was open: end the pause with no text.
            if speech.phase == .processing { updateSpeech { $0.transcribed("", error: nil) } }
            return
        }
        speechCaptureID = nil
        let report = dictationReporter
        dictationReporter = nil
        // Synchronous: the input is closed before this returns, whatever follows.
        capture.stop()
        let endedAt = Date()
        let meeting = meetingCapture
        capturedTime = captureBegan.flatMap { MeetingNote.Timing(start: $0, end: endedAt) }
        captureBegan = nil
        if speech.isHold { speechCaptureOwner?.recordTiming(capturedTime, for: heldSpeech.id) }
        refreshMicrophoneMark()
        let target = speechCaptureTarget
        let draftOwner = speechCaptureOwner
        let sameTarget = target == speechDestination
        let lost = speech.lastPauseReason == .captureLost
        speechFinishing = Task {
            // A host change keeps the text and the recovery recording.
            let result = await capture.finish(keepRecoveryFile: !sameTarget)
            speechFinishing = nil
            if !sameTarget || target != speechDestination {
                speechResumeIn = nil
                speech.sendHandled()
            }
            if speechCapture === capture { speechCapture = nil }
            speechCaptureTarget = nil
            speechCaptureOwner = nil
            dictationPreviewText = ""
            refreshMicrophoneMark()
            var error = result.error
            if lost, error == nil { error = SpeechControlWords.microphoneStopped }
            if let error {
                showNotice(VaporNotice(tone: .warning, message: "Dictation stopped. " + error))
            } else if !sameTarget {
                showNotice(VaporNotice(tone: .info,
                    message: "The host changed while you spoke. The text is in the prompt, and the recording is kept on this Mac."))
            }
            recorder.record(level: .info, event: "dictation_finished", detail: "chars=\(result.text.count) capture=\(id.uuidString.prefix(8))")
            if let meeting {
                meeting.receive(result.text, at: endedAt)
                if meeting.finish(endedAt, interrupted: error != nil), sameTarget, target == speechDestination {
                    capture.afterDraftSave?()
                }
                speechResumeIn = nil
                meetingCapture = nil
                updateSpeech { control in
                    control.sendHandled()
                    _ = control.transcribed("", error: error)
                    _ = control.finish(at: Date())
                    return .none
                }
                return
            }
            if !Task.isCancelled, error == nil, !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                report?(.dictation)
            }
            if let draftOwner, draftOwner !== currentDraft {
                let words = speech.isHold ? heldSpeech.takeNewWords(from: result.text) : result.text
                draftOwner.appendSpeech(words, id: heldSpeech.id)
                draftOwner.flush()
                updateSpeech { $0.transcribed("", error: error) }
                return
            }
            settleAppliedInsertion()
            if let target {
                let receipt = sameTarget && target == speechDestination ? capture.afterDraftSave : nil
                pendingSpeechSaves.append(SpeechSave(target: target, acknowledge: receipt))
            }
            updateSpeech { $0.transcribed(result.text, error: error) }
            // A pause that inserted nothing still sends, or says why not, and resumes as asked.
            if speechInsertion == nil, result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { afterInsertion() }
        }
    }
}

private extension Result {
    var failureError: Failure? {
        if case .failure(let err) = self { return err }
        return nil
    }
}

/// Thread-safe flag and buffer for `PoolStore.runProcess`'s watchdog and stderr reader.
private final class ProcessTimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }

    final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = Data()
        var data: Data {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}
