// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import Observation
import StoreKit
import UIKit
import VaporMacCore
import VaporUI

@MainActor
@Observable
final class IOSPoolStore {
    /// The shown error, when it came from the relay being unreachable.
    private var connectionErrorMessage: String?
    private struct SavedSessions: Codable, Sendable {
        let tasks: [TaskRecord]
        let projects: [ProjectInfo]
        let hosts: [HostSummary]
        let confirmedAt: UInt64
    }
    var forumDrafts = ForumDrafts()
    private(set) var forumSelection = CompanionForumSelection() {
        didSet {
            if oldValue.visit != forumSelection.visit { forumDrafts = ForumDrafts() }
        }
    }
    @ObservationIgnored weak var chapterAccess: SharedChapterAccess?
    let music = PhoneMusic()
    private(set) var phonePanels = PhonePanels()
    let missionGrid = CompanionMissionGrid()
    @ObservationIgnored private var sessionRefresh: PhoneSessionRefresh?
    @ObservationIgnored private var waitingForGeneration: UInt64?
    private(set) var waitingForSessions = false
    private(set) var accountVisit = UUID() {
        didSet {
            endSessionRefresh()
            phonePanels = PhonePanels()
            chapterAccess?.revoke()
            updateMissionAccess()
        }
    }
    var state = PoolState() {
        didSet {
            chapterAccess?.observe(state)
            if (oldValue.hasCurrentHosts && !state.hasCurrentHosts)
                || !SessionIdentity.same(oldValue.selectedHostId, state.selectedHostId) {
                accountVisit = UUID()
            } else if oldValue.hasCurrentHosts != state.hasCurrentHosts || !oldValue.hosts.elementsEqual(state.hosts, by: {
                $0.online == $1.online && SessionIdentity.same($0.hostId, $1.hostId)
            }) {
                updateMissionAccess()
            }
            if state.tasks.isEmpty || state.subscriptionRequired { VaporAppCoreBridge.shared.discardSessionProjections() }
            if navigation.shouldEndMission(from: oldValue, to: state) { navigation.endMission() }
            var selection = forumSelection
            selection.observe(state)
            if selection.visit != forumSelection.visit { forumSelection = selection }
        }
    }
    var cachedSessionsAt: UInt64?
    // A socket or one changed row cannot confirm the other rows left from an earlier connection.
    private(set) var hasSessionList = false {
        didSet {
            if !hasSessionList {
                if oldValue { phonePanels = PhonePanels() }
                chapterAccess?.revoke()
            }
            if hasSessionList { music.reconcile(state.tasks) }
            if oldValue != hasSessionList { updateMissionAccess() }
        }
    }

    private func updateMissionAccess() {
        var live = !isPreview
        #if DEBUG && targetEnvironment(simulator)
        if isPreview { live = IOSPreview.mixedGrid }
        #endif
        missionGrid.observe(state, visit: accountVisit, allowed: live && isSignedIn && hasSessionList)
    }

    // spec[impl mission.grid.section]
    func readMissionGrid(_ ticket: UUID) async {
        guard !Task.isCancelled, ticket == missionGrid.request else { return }
        let source = client
        await missionGrid.load(ticket) { [weak self] host, after in
            guard let self, !Task.isCancelled, self.missionGrid.request == ticket,
                  self.macChoices.permitsMissionSession(host) else { throw CancellationError() }
            do {
                return try await source.missions(host: host, after: after)
            } catch {
                if !Task.isCancelled, self.missionGrid.request == ticket, !self.isPreview {
                    self.handleReadAccessError(error)
                }
                throw error
            }
        }
    }
    var sessionActivity: CompanionSessionActivity {
        CompanionSessionActivity(state, hasSessionList: hasSessionList)
    }
    @ObservationIgnored private var sessionSaves = CompanionSessionSaves()
    private var liveHostsReceived = false
    private var liveProjectsReceived = false
    private var cacheVisit = UUID()
    var macChoices: CompanionMacChoices { CompanionMacChoices(state) }
    private var saveViewsTask: Task<Void, Never>?
    var confirmedCache: PairedDeviceCache? {
        isPreview || state.subscriptionRequired ? nil : PairedDeviceCache(mode: client.mode)
    }
    var navigation = CompanionNavigation()
    var workspacePageHandoff: WorkspacePageHandoff?
    private var openPageTask: Task<Void, Never>?
    private(set) var selectedTab: CompanionTab = .tasks {
        didSet {
            if sessionSelection.reader != nil { sessionSelection.reader = nil }
            if selectedTab != .tasks {
                endSessionRefresh()
                chapterAccess?.revoke()
                sessionSelection.cancelPending()
            }
            if oldValue == .pool && selectedTab != .pool { accountVisit = UUID() }
        }
    }
    var sessionSelection = CompanionSessionSelection() {
        didSet {
            // History and Archive keep the selected row for Back. Its private
            // reader must close even if Back arrives before the next frame.
            if sessionSelection.detail != oldValue.detail || sessionSelection.reader != nil {
                chapterAccess?.revoke()
            }
        }
    }
    var inspectedTaskIdentity: String? {
        didSet { if inspectedTaskIdentity == nil { sessionSelection.dismiss() } }
    }
    var nowSecs: UInt64 = UInt64(Date().timeIntervalSince1970)
    var isBusy = false
    var errorMessage: String?

    // Authentication and relay access
    @ObservationIgnored private let draftScopes = ActiveDraftScopes()
    private(set) var currentDraft = CurrentPromptDraft()

    var launchUnconfirmed: Bool { currentDraft.launchUnconfirmed }
    static let unconfirmedMessage = "Launch unconfirmed. Check Sessions before sending again."

    /// Keep export available if the sheet closes before finalization or a failed write.
    var speechRecoveries: [IOSSpeechRecovery] = []
    var promptShareInbox: PromptShareInbox? {
        guard isSignedIn, currentDraft.shareDestination != nil else { return nil }
        if isPreview {
            #if DEBUG && targetEnvironment(simulator)
            guard IOSPreviewScenario.shareTestID != nil else { return nil }
            #else
            return nil
            #endif
        }
        return PromptShareInbox.device
    }
    private var spacesVisit = UUID()
    var spacesAccount: SpacesAccount? {
        guard !isPreview, isSignedIn else { return nil }
        return SpacesAccount(visit: spacesVisit) { [weak self, spacesVisit] in
            guard let self, self.spacesVisit == spacesVisit else { return nil }
            return self.cloudToken
        }
    }

    var cloudToken: String? {
        didSet {
            guard !SessionIdentity.same(oldValue, cloudToken) else { return }
            music.clear()
            if !isPreview, let oldValue {
                IOSTabKeychain.signedOut()
                PairedReceipt.signedOut()
                let meeting = currentDraft.meeting
                if meeting.active { meeting.finish(Date()) }
                meeting.discard()
                let retired = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: oldValue)
                Task { try? await DeviceMeetingNotes.shared.clear(retired) }
            }
            spacesVisit = UUID()
            accountVisit = UUID()
            accessCheck = CompanionAccessCheck()
            notifications = PhoneNotifications()
            apnsTokenHex = nil
            registeredDevice = nil
            forumSelection.invalidate()
            navigation.endMission()
            openPageTask?.cancel()
            workspacePageHandoff = nil
            sessionSelection.reset()
            inspectedTaskIdentity = nil
            currentDraft.flush()
            speechRecoveries.removeAll()
            let mode = client.mode
            currentDraft = isPreview ? CurrentPromptDraft() : draftScopes.draft(for: mode) { CurrentPromptDraft(paired: mode) }
        }
    }
    var billing: CloudBillingStatus?
    private(set) var accessCheck = CompanionAccessCheck()
    /// The signed-in vapor.town account's email, from `/api/device/current`.
    var accountEmail: String?
    var deviceAuth: DeviceAuthStartResponse?
    var isSigningIn = false
    var accountDeletion = AccountDeletionFlow()

    // vapor.town update policy
    private(set) var updatePolicy = CompanionPolicyState(
        minSupported: UserDefaults.standard.string(forKey: IOSPoolStore.minSupportedKey)
    )
    private var signInExpiredWhileDeleting = false
    static let minSupportedKey = "companion.minSupported"
    static let signInExpiredNotice = AccountDeletionFlow.signInExpiredNotice

    var updateRequired: Bool {
        !isPreview && updatePolicy.requiresUpdate(current: VaporMacVersion.current)
    }

    // Push Registration
    var apnsTokenHex: String?
    var registeredDevice: RegisteredDevice?
    var notifications = PhoneNotifications()
    let microphone: MobileRecording.Permission

    let recorder: FlightRecorder
    let isPreview: Bool
    let panelSizes: PanelSizes
    private let keychain = KeychainTokenStore()
    private let session: URLSession
    private var wsLoopTask: Task<Void, Never>?
    private var activeConnection: SurfaceConnection?
    private var sceneActive = false
    private var activeReplica: PairedOfflineWorkspace?
    private var replicaTask: Task<Void, Never>?
    private var replicaSuspension: Task<Void, Never>?
    private var feed = SurfaceFeed()
    @ObservationIgnored private var recovery = PhoneRecovery()
    @ObservationIgnored private var recoveryReport: (@MainActor (TelemetryFeature) -> Void)?
    @ObservationIgnored private var pairingReport: @MainActor (TelemetryFeature) -> Void = { _ in }
    @ObservationIgnored private var foregroundFeedback = ForegroundSessionHaptics()
    private var tickTask: Task<Void, Never>?
    private var authPollTask: Task<Void, Never>?
    private var authGeneration = UUID()
    private var inFlightCount = 0

    var modelPreference: SessionModelPreference {
        didSet { if !isPreview { modelPreference.save(in: .standard) } }
    }

    var isSignedIn: Bool {
        guard let cloudToken else { return false }
        return !cloudToken.isEmpty
    }

    var apnsEnvironment: String {
        Bundle.main.object(forInfoDictionaryKey: "VaporAPNSEnvironment") as? String == "development"
            ? "sandbox" : "production"
    }

    var client: VaporClient {
        let mode: RelayConnectionMode = .cloudRelay(
            baseURL: RelayConnectionMode.defaultCloudRelayURL,
            token: cloudToken ?? ""
        )
        return VaporClient(mode: mode, session: session, useNativeTransport: !isPreview).connected(to: activeConnection)
    }

    init() {
        self.modelPreference = SessionModelPreference(defaults: .standard)
        self.isPreview = false
        self.panelSizes = PanelSizes(defaults: .standard)
        self.microphone = MobileRecording.Permission(inspect: MobileRecording.Access.current)
        // Fail fast offline and require TLS 1.3 minimum for system post-quantum key exchange.
        self.session = URLSession(configuration: VaporClient.makeRelaySessionConfiguration())
        self.recorder = FlightRecorder(logFileURL: FlightRecorder.defaultLogFileURL())
        self.cloudToken = KeychainTokenStore().load()
        let draftMode = client.mode
        self.currentDraft = draftScopes.draft(for: draftMode) { CurrentPromptDraft(paired: draftMode) }
        let expectedToken = self.cloudToken
        let expectedVisit = cacheVisit
        if let cache = self.confirmedCache {
            Task { [weak self] in
                guard let rows = await cache.load(SavedSessions.self, name: "sessions"), let self,
                      self.cacheVisit == expectedVisit, SessionIdentity.same(self.cloudToken, expectedToken),
                      !self.sessionSaves.receivedTasks, !self.state.subscriptionRequired else { return }
                self.state.tasks = rows.tasks
                // A fresh catalog can arrive before the session list.
                if !self.liveHostsReceived { self.state.hosts = rows.hosts }
                if !self.liveProjectsReceived { self.state.projects = rows.projects }
                self.cachedSessionsAt = rows.confirmedAt
            }
        }
        self.recorder.record(level: .info, event: "ios_app_initialized", detail: "signedIn=\(self.cloudToken != nil)")
    }

    #if DEBUG
    init(preview scenario: IOSPreviewScenario) {
        self.modelPreference = .init()
        self.isPreview = true
        self.panelSizes = PanelSizes()
        self.microphone = MobileRecording.Permission {
            #if targetEnvironment(simulator)
            if IOSPreview.microphoneRecovery { return IOSPreview.microphoneAccess }
            #endif
            return .undetermined
        }
        let config = URLSessionConfiguration.ephemeral
        #if targetEnvironment(simulator)
        config.protocolClasses = scenario == .sessionArchive ? [IOSArchiveJourneyReply.self] : [IOSPreviewNetworkBlocker.self]
        #else
        config.protocolClasses = [IOSPreviewNetworkBlocker.self]
        #endif
        self.session = URLSession(configuration: config)
        self.recorder = FlightRecorder()
        self.cloudToken = nil
        IOSPreview.configure(self, scenario: scenario)
        hasSessionList = state.hasCurrentHosts
        if scenario == .sessionRowActions || scenario == .compactPrompt, let id = IOSPreviewScenario.draftTestID {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
            currentDraft = CurrentPromptDraft(paired: client.mode, root: root)
        }
    }
    #endif

    // MARK: - Lifecycle

    func handleSceneBecameActive() {
        sceneActive = true
        if isSignedIn { microphone.refresh() }
        guard !isPreview else { return }
        PairedReceipt.removeExpired()
        nowSecs = UInt64(Date().timeIntervalSince1970)
        startTickTimer()
        Task { [weak self] in await self?.refreshUpdatePolicy() }
        guard isSignedIn else { return }
        refreshNotifications(.inspect)
        if wsLoopTask == nil {
            start()
        } else {
            refreshAll()
        }
        Task { [weak self, authGeneration] in
            await self?.refreshBilling()
            guard let self, self.authGeneration == authGeneration else { return }
            self.refreshNotifications(.connect)
        }
    }

    func handleSceneDidEnterBackground() {
        sceneActive = false
        accessCheck = CompanionAccessCheck()
        notifications = PhoneNotifications()
        stopTickTimer()
        stopConnection()
    }

    func start() {
        guard !isPreview else { return }
        guard sceneActive, isSignedIn, !state.subscriptionRequired, wsLoopTask == nil else { return }
        startSurfaceConnection()
        startReplica()
    }

    func reconnect() {
        guard !state.subscriptionRequired else { return }
        errorMessage = nil
        stopConnection()
        if isSignedIn { start() }
    }

    private func startReplica() {
        guard !isPreview, sceneActive, isSignedIn, !state.subscriptionRequired, replicaTask == nil else { return }
        let mode = client.mode, suspension = replicaSuspension
        guard let replica = try? PairedOfflineWorkspace.open(for: mode) else { return }
        activeReplica = replica
        replicaTask = Task { [weak self] in
            await suspension?.value
            guard !Task.isCancelled, self?.client.mode == mode else { return }
            await replica.runWhileActive()
        }
    }

    func handleReplicaSuspension(_ notification: Notification) {
        guard !isPreview, isSignedIn, let source = notification.object as? PairedOfflineWorkspace,
              let current = try? PairedOfflineWorkspace.open(for: client.mode), source === current else { return }
        if notification.userInfo?["accessInvalidated"] as? Bool == true {
            handleSignInExpired()
            return
        }
        guard let status = notification.userInfo?["status"] as? Int else { return }
        switch status {
        case 401, 403: handleSignInExpired()
        case 402: handleActionError(VaporClient.classifyHTTPError(statusCode: status, data: Data()))
        default: break
        }
    }

    private func suspendReplica() {
        replicaTask?.cancel()
        replicaTask = nil
        activeReplica = nil
        guard !isPreview, isSignedIn, let replica = try? PairedOfflineWorkspace.open(for: client.mode) else { return }
        replicaSuspension = Task { [weak self] in
            do { try await replica.suspendAccess() }
            catch { self?.recorder.record(level: .warn, event: "replica_access_suspend_failed") }
        }
    }

    private func stopConnection() {
        endSessionRefresh()
        replicaTask?.cancel()
        replicaTask = nil
        activeReplica = nil
        wsLoopTask?.cancel()
        activeConnection?.stop()
        wsLoopTask = nil
        activeConnection = nil
        feed = SurfaceFeed()
        hasSessionList = false
        recovery = PhoneRecovery()
        recoveryReport = nil
        foregroundFeedback = ForegroundSessionHaptics()
        PoolReducer.markDisconnected(state: &state)
    }

    // MARK: - Sign In / Sign Out (`vapor.town`)

    func startSignIn() async -> URL? {
        guard !isPreview else { return nil }
        cancelSignIn()
        let generation = authGeneration
        isSigningIn = true
        IOSTelemetry.invalidate()
        pairingReport = IOSTelemetry.reporter()
        pairingReport(.iosPairStarted)
        errorMessage = nil

        do {
            let startResp = try await client.startDeviceAuth(deviceName: UIDevice.current.name, kind: "ios")
            guard !Task.isCancelled, authGeneration == generation else { return nil }
            deviceAuth = startResp
            recorder.record(level: .info, event: "ios_auth_started")
            let interval = max(2, startResp.interval)
            let deadline = Date(timeIntervalSince1970: Double(startResp.expiresAtMs) / 1_000)
            authPollTask = Task { [weak self] in
                await self?.pollAuthLoop(
                    deviceCode: startResp.deviceCode,
                    intervalSecs: interval,
                    deadline: deadline,
                    generation: generation
                )
            }
            return startResp.preferredVerificationURL.map(CompanionStorePolicy.deviceSignInURL)
        } catch {
            guard authGeneration == generation, !Task.isCancelled else { return nil }
            isSigningIn = false
            deviceAuth = nil
            errorMessage = error.companionDescription
            pairingReport(.iosPairFailed)
            recorder.record(level: .error, event: "ios_auth_start_failed", detail: error.companionDescription)
            return nil
        }
    }

    func cancelSignIn() {
        pairingReport = { _ in }
        authGeneration = UUID()
        authPollTask?.cancel()
        authPollTask = nil
        isSigningIn = false
        deviceAuth = nil
    }

    private func clearConfirmedViews() {
        // Reapproval with the same pairing cannot revive a read that began before a denial.
        cacheVisit = UUID()
        saveViewsTask?.cancel()
        if !isPreview { PairedDeviceCache(mode: client.mode)?.clear() }
        cachedSessionsAt = nil
        sessionSaves = CompanionSessionSaves()
        hasSessionList = false
        liveHostsReceived = false
        liveProjectsReceived = false
    }

    private func saveSessions(confirmedAt: UInt64) {
        guard let cache = confirmedCache else { return }
        cachedSessionsAt = nil
        saveViewsTask?.cancel()
        let saved = SavedSessions(tasks: state.tasks, projects: state.projects, hosts: state.hosts, confirmedAt: confirmedAt)
        saveViewsTask = Task {
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            cache.save(saved, name: "sessions")
        }
    }

    func signOut() { endPairing(revokeRemote: true) }

    /// A revoked or expired device token (401, including `DEVICE_TOKEN_EXPIRED`): forget it
    /// and return to sign-in so the person pairs this iPhone again.
    private func handleSignInExpired() {
        // A delete in flight decides what happened; it signs out when its answer arrives.
        guard accountDeletion.phase != .deleting else {
            signInExpiredWhileDeleting = true
            return
        }
        endPairing(revokeRemote: false, notice: Self.signInExpiredNotice)
    }

    private func endPairing(revokeRemote: Bool, notice: String? = nil) {
        IOSTelemetry.invalidate()
        if accountDeletion.phase != .deleting { accountDeletion = AccountDeletionFlow() }
        suspendReplica()
        clearConfirmedViews()
        inspectedTaskIdentity = nil
        sessionSelection.reset()
        guard !isPreview else {
            cloudToken = nil
            billing = nil
            accountEmail = nil
            registeredDevice = nil
            state = PoolState()
            errorMessage = notice
            return
        }
        cancelSignIn()
        stopConnection()
        if revokeRemote, let token = cloudToken {
            let previousClient = client
            Task { [weak self] in
                do { try await previousClient.revokeCurrentDevice(token: token) }
                catch {
                    guard let self, !self.isSignedIn else { return }
                    self.errorMessage = "Device sign-out could not reach vapor.town. Revoke this device from your vapor.town account when you reconnect."
                }
            }
        }
        UIApplication.shared.unregisterForRemoteNotifications()
        TelemetryController.shared.signedOut()
        IOSMissionAutomations.shared.revokeAll()
        IOSPlaceMonitor.shared.reset()
        PhoneAvailability.reset()
        keychain.delete()
        cloudToken = nil
        billing = nil
        accountEmail = nil
        registeredDevice = nil
        state = PoolState()
        errorMessage = notice
        recorder.record(level: .info, event: "ios_signed_out")
    }

    func refreshBilling() async {
        if isPreview {
            #if DEBUG && targetEnvironment(simulator)
            guard IOSPreviewScenario.current == .accessRetry else { return }
            #else
            return
            #endif
        }
        guard let token = cloudToken, !token.isEmpty else {
            billing = nil
            return
        }
        guard let request = accessCheck.begin() else { return }
        if accountEmail == nil && !isPreview {
            let client = client
            let generation = authGeneration
            Task { [weak self] in
                guard let email = try? await client.fetchCurrentDeviceEmail(token: token) else { return }
                guard let self, self.authGeneration == generation, SessionIdentity.same(self.cloudToken, token) else { return }
                self.accountEmail = email
            }
        }
        do {
            let status = try await client.fetchBillingStatus(token: token)
            try Task.checkCancellation()
            guard let action = accessCheck.finish(request, status: status, blocked: state.subscriptionRequired) else { return }
            billing = status
            if !isPreview { TelemetryController.shared.learnUserId(client: client, token: token) }
            switch action {
            case .deny:
                blockRelay()
            case .reconnect:
                PoolReducer.clearSubscriptionRequired(state: &state)
                if errorMessage == CompanionStorePolicy.noAccessMessage { errorMessage = nil }
                start()
                #if DEBUG && targetEnvironment(simulator)
                if isPreview {
                    state = IOSPreview.workspace(.accessRetry)
                    hasSessionList = state.hasCurrentHosts
                }
                #endif
            case .keepConnection:
                startReplica()
            }
        } catch {
            guard accessCheck.fail(request), !Task.isCancelled else { return }
            if handleReadAccessError(error) { return }
            recorder.record(level: .warn, event: "ios_billing_failed", detail: error.companionDescription)
        }
    }

    func recheckAccess() async {
        guard sceneActive, isSignedIn, !updateRequired,
              state.subscriptionRequired || accessCheck.availability(billing, blocked: false) == .unavailable else { return }
        await refreshBilling()
    }

    private func blockRelay() {
        guard !state.subscriptionRequired else { return }
        stopConnection()
        suspendReplica()
        clearConfirmedViews()
        PoolReducer.markSubscriptionRequired(state: &state)
    }

    // MARK: - Account deletion (App Review guideline 5.1.1(v))

    func beginAccountDeletion() {
        accountDeletion.begin(accountEmail: accountEmail ?? billing?.email)
    }

    func confirmAccountDeletion() async {
        guard !isPreview, let token = cloudToken, !token.isEmpty, let confirm = accountDeletion.submit() else { return }
        let target = client, mode = client.mode
        do {
            try await target.deleteCloudAccount(confirmEmail: confirm, token: token)
            accountDeletion.finish(error: nil)
        } catch {
            accountDeletion.finish(error: error)
        }
        let expiredMeanwhile = signInExpiredWhileDeleting
        signInExpiredWhileDeleting = false
        switch accountDeletion.phase {
        case .deleted:
            recorder.record(level: .info, event: "ios_account_deleted")
            accountDeletion = AccountDeletionFlow()
            if cloudToken == token { endPairing(revokeRemote: false, notice: AccountDeletionFlow.deletedNotice) }
            errorMessage = AccountDeletionFlow.deletedNotice
            eraseLocalData(for: mode)
        case .signedOut:
            let notice = accountDeletion.signedOutNotice
            accountDeletion = AccountDeletionFlow()
            if cloudToken == token { endPairing(revokeRemote: false, notice: notice) }
        default:
            recorder.record(level: .warn, event: "ios_account_delete_failed")
            if expiredMeanwhile, cloudToken == token {
                accountDeletion = AccountDeletionFlow()
                handleSignInExpired()
            }
        }
    }

    /// Removes what this iPhone kept for the deleted account: confirmed views, the paired
    /// replica, archive marks, project colors and device extensions. The Keychain token is gone already.
    private func eraseLocalData(for mode: RelayConnectionMode) {
        PairedDeviceCache(mode: mode)?.clear()
        let suspension = replicaSuspension
        let recorder = recorder
        Task.detached {
            await suspension?.value
            do { try await CompanionSessionArchive.shared.eraseLocalData(for: mode) }
            catch { recorder.record(level: .warn, event: "ios_archive_erase_failed") }
            do { try await CompanionProjectPalette.shared.eraseLocalData(for: mode) }
            catch { recorder.record(level: .warn, event: "ios_project_colours_erase_failed") }
            do { try PairedOfflineWorkspace.eraseLocalData(for: mode) }
            catch { recorder.record(level: .warn, event: "ios_local_data_erase_failed") }
        }
    }

    // MARK: - Update policy

    /// `appstore`, `testflight` (the sandbox receipt environment), or `source` for local builds.
    private nonisolated static func installMethod() async -> String {
        #if DEBUG
        return "source"
        #else
        guard let result = try? await AppTransaction.shared else { return "appstore" }
        let transaction: AppTransaction
        switch result {
        case .verified(let value), .unverified(let value, _): transaction = value
        }
        switch transaction.environment {
        case .sandbox: return "testflight"
        case .xcode: return "source"
        default: return "appstore"
        }
        #endif
    }

    private nonisolated static func fetchPolicy(_ client: VaporClient?) async -> CompanionUpdatePolicy? {
        guard let client else { return nil }
        return try? await client.fetchCompanionUpdatePolicy(version: VaporMacVersion.current, install: installMethod())
    }

    private func refreshUpdatePolicy() async {
        guard !isPreview, updatePolicy.beginCheck(at: ContinuousClock.now) else { return }
        let result = await Self.fetchPolicy(client)
        guard updatePolicy.finishCheck(result, at: ContinuousClock.now) != nil else {
            recorder.record(level: .warn, event: "ios_update_check_failed")
            return
        }
        UserDefaults.standard.set(updatePolicy.minSupported, forKey: Self.minSupportedKey)
    }

    private func pollAuthLoop(deviceCode: String, intervalSecs: Int, deadline: Date, generation: UUID) async {
        var currentInterval = intervalSecs
        while !Task.isCancelled && authGeneration == generation && Date() < deadline {
            try? await Task.sleep(for: .seconds(currentInterval))
            if Task.isCancelled { return }
            do {
                let poll = try await client.pollDeviceAuth(deviceCode: deviceCode)
                guard !Task.isCancelled, authGeneration == generation else { return }
                switch poll.status {
                case "approved", "complete", "authorized":
                    if let token = poll.accessToken, !token.isEmpty {
                        // The server hands the token out once: a failed save cannot be retried by polling again.
                        do { try keychain.save(token: token) } catch {
                            isSigningIn = false
                            deviceAuth = nil
                            errorMessage = "Vapor couldn't save your sign-in to the Keychain. Please sign in again."
                            pairingReport(.iosPairFailed)
                            recorder.record(level: .error, event: "ios_auth_keychain_failed", detail: error.localizedDescription)
                            return
                        }
                        cloudToken = token
                        isSigningIn = false
                        deviceAuth = nil
                        pairingReport(.iosPairReady)
                        recorder.record(level: .info, event: "ios_auth_approved")
                        if let userId = poll.userId { TelemetryController.shared.signedIn(userId: userId, freshSignIn: true) }
                        await refreshBilling()
                        guard !Task.isCancelled, authGeneration == generation, cloudToken == token else { return }
                        refreshNotifications(.connect)
                        start()
                        return
                    }
                case "slow_down":
                    currentInterval = min(30, currentInterval + 5)
                case "expired", "denied":
                    pairingReport(.iosPairFailed)
                    isSigningIn = false
                    deviceAuth = nil
                    errorMessage = poll.error ?? "Sign-in \(poll.status)."
                    return
                default:
                    continue
                }
            } catch {
                guard !Task.isCancelled, authGeneration == generation else { return }
                if case VaporClientError.httpError(let statusCode, _) = error,
                   statusCode == 404 || statusCode == 410 {
                    pairingReport(.iosPairFailed)
                    isSigningIn = false
                    deviceAuth = nil
                    errorMessage = error.companionDescription
                    return
                }
                recorder.record(level: .warn, event: "ios_auth_poll_error", detail: error.companionDescription)
            }
        }
        if !Task.isCancelled, authGeneration == generation {
            isSigningIn = false
            deviceAuth = nil
            pairingReport(.iosPairFailed)
            errorMessage = "Sign-in timed out. Please try again."
        }
    }

    // MARK: - APNs Push Registration

    private var canCheckNotifications: Bool {
        !isPreview && isSignedIn && sceneActive && !IOSReviewedSessions.isSelected
    }

    // spec[impl ui.settings.current]
    // spec[impl ui.settings.confirm]
    func refreshNotifications(_ action: PhoneNotifications.Action) {
        guard canCheckNotifications, let id = notifications.begin(action) else { return }
        Task { [weak self] in
            guard let self, canCheckNotifications else { return }
            if action == .allow {
                guard notifications.ownsPrompt(id) else { return }
                await IOSNotificationAccess.request()
                guard notifications.answered(id) else { return }
            }
            let access = await IOSNotificationAccess.read()
            guard canCheckNotifications else { return }
            performNotificationStep(notifications.checked(id, access: access))
        }
    }

    private func performNotificationStep(_ next: PhoneNotifications.Next?) {
        guard canCheckNotifications, let next else { return }
        switch next {
        case .requestToken(let id):
            UIApplication.shared.registerForRemoteNotifications()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                self?.notifications.finish(.apple(id), error: "iOS didn’t confirm registration. Check your connection and try again.")
            }
        case .register(let id, let token):
            if token != apnsTokenHex { registeredDevice = nil }
            apnsTokenHex = token
            Task { [weak self] in await self?.registerPushToken(id) }
        }
    }

    func handleAPNsDeviceToken(_ hexToken: String) {
        guard canCheckNotifications else { return }
        performNotificationStep(notifications.receivedToken(hexToken))
    }

    func handlePushRegistrationError(_ message: String) {
        guard canCheckNotifications, case .apple(let id) = notifications.registration else { return }
        notifications.finish(.apple(id), error: "iOS couldn’t register this device. Check your connection and try again.")
        recorder.record(level: .warn, event: "apns_registration_error", detail: message)
    }

    func openWorkspaceURL(_ url: URL) {
        guard !isPreview, isSignedIn, !state.subscriptionRequired, let link = WorkspacePageLink(url) else { return }
        openPageTask?.cancel()
        let target = client
        let visit = accountVisit
        let editor = navigation.mission
        openPageTask = Task { @MainActor [weak self] in
            guard let self, await target.canOpenWorkspaceLink(link, knownHosts: self.state.hosts),
                  !Task.isCancelled, self.accountVisit == visit, self.navigation.mission == editor,
                  target.mode == self.client.mode else { return }
            self.navigate(.page(WorkspacePageHandoff(link: link, mode: target.mode)))
        }
    }

    func alreadyShown(_ push: ForegroundSessionHaptics.WaitingPush) -> Bool {
        guard sceneActive, isSignedIn, !isPreview, !updateRequired, UIApplication.shared.applicationState == .active else { return false }
        return foregroundFeedback.suppressBanner(push, state: state, now: nowSecs)
    }

    /// A deliberate choice takes precedence over an older link or a push
    /// whose session has not arrived yet.
    private func cancelPendingNavigation() {
        openPageTask?.cancel()
        sessionSelection.cancelPending()
        workspacePageHandoff = nil
    }

    func showReader(_ reader: CompanionSessionSelection.Reader) {
        cancelPendingNavigation()
        sessionSelection.reader = reader
    }

    func focusSessions() {
        cancelPendingNavigation()
        selectedTab = .tasks
    }

    func beginMission() {
        cancelPendingNavigation()
        chapterAccess?.revoke()
        navigation.beginMission()
    }

    func handlePushRoute(_ route: PushRoute) {
        navigate(.push(route))
    }

    func navigate(_ destination: CompanionNavigation.Destination) {
        openPageTask?.cancel()
        // Settings must remain reachable when the relay is unavailable.
        if !isSignedIn || state.subscriptionRequired {
            guard case .tab = destination else { return }
        }
        guard !navigation.deferWhileEditing(destination) else { return }
        switch destination {
        case .tab(let tab):
            cancelPendingNavigation()
            if tab == .tasks && selectedTab == .tasks { inspectedTaskIdentity = nil }
            selectedTab = tab
        case .push(let route):
            workspacePageHandoff = nil
            inspectedTaskIdentity = nil
            sessionSelection.receive(route)
            selectedTab = route.destination == .pool ? .pool : .tasks
            state.selectedHostId = route.hostId
            refreshAll()
        case .page(let page):
            guard page.mode == client.mode else { return }
            if let host = page.link.hostID { selectHost(host) }
            workspacePageHandoff = page
            selectedTab = .forum
        }
    }

    private func registerPushToken(_ id: UUID) async {
        guard canCheckNotifications, notifications.registration == .relay(id), !Task.isCancelled else { return }
        guard let token = cloudToken, !token.isEmpty,
              let apnsTokenHex, !apnsTokenHex.isEmpty else {
            notifications.unconfirmed(id)
            return
        }
        let pairing = authGeneration
        let request = accessCheck.beginPushRegistration()
        func finishIfCurrent() -> Bool {
            guard notifications.registration == .relay(id) else { return false }
            guard accessCheck.finishPushRegistration(request), !Task.isCancelled, authGeneration == pairing,
                  SessionIdentity.same(cloudToken, token), SessionIdentity.same(self.apnsTokenHex, apnsTokenHex) else {
                notifications.unconfirmed(id)
                return false
            }
            return true
        }
        do {
            let device = try await client.registerPushToken(
                apnsToken: apnsTokenHex,
                environment: apnsEnvironment,
                token: token
            )
            guard finishIfCurrent() else { return }
            notifications.finish(.relay(id))
            registeredDevice = device
            recorder.record(level: .info, event: "apns_token_registered", detail: device.id)
        } catch {
            guard finishIfCurrent() else { return }
            notifications.finish(.relay(id), error: error.companionDescription)
            guard !handleReadAccessError(error) else { return }
            recorder.record(level: .warn, event: "apns_register_failed", detail: error.companionDescription)
        }
    }

    // MARK: - WebSocket & Relay Actions

    private func startSurfaceConnection() {
        do {
            let connection = try SurfaceConnection(mode: client.mode)
            endSessionRefresh()
            activeConnection = connection
            feed = SurfaceFeed()
            hasSessionList = false
            sessionSaves.resetConnection()
            wsLoopTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        guard let frame = try await connection.next() else { break }
                        guard let self, !Task.isCancelled, self.activeConnection === connection, self.client.mode == connection.mode else { return }
                        await self.receive(frame)
                    } catch {
                        guard !Task.isCancelled else { return }
                        self?.recorder.record(level: .warn, event: "surface_frame_error", detail: error.companionDescription)
                    }
                }
                guard let self, self.activeConnection === connection else { return }
                self.endSessionRefresh()
                self.activeConnection = nil
                self.wsLoopTask = nil
                PoolReducer.markDisconnected(state: &self.state)
            }
        } catch {
            errorMessage = error.companionDescription
            PoolReducer.markDisconnected(state: &state)
        }
    }

    private func receive(_ frame: SurfaceFrame) async {
        let update = feed.metadata(frame, state: state)
            ?? feed.apply(frame, state: &state, now: nowSecs)
        if update.confirmedHosts { liveHostsReceived = true }
        if update.confirmedCatalog, case .projects = frame.change { liveProjectsReceived = true }
        VaporAppCoreBridge.shared.reconcileSessionProjections(frame.change, update: update)
        switch frame.change {
        case .connecting, .connected, .reconnecting, .stopped: hasSessionList = false
        default: break
        }
        if update.needsBaseline {
            hasSessionList = false
            activeConnection?.refresh()
        }
        if let error = update.accessError, handleReadAccessError(error, relayConnection: true) { return }
        if update.loadedSessionList, frame.refreshGeneration >= (waitingForGeneration ?? 0) {
            waitingForSessions = false
            waitingForGeneration = nil
        }
        sessionRefresh?.observe(generation: frame.refreshGeneration, loadedSessionList: update.loadedSessionList)
        if let confirmedAt = sessionSaves.confirmedAt(for: frame.change, update: update, now: nowSecs) {
            hasSessionList = true
            if let outcome = recovery.confirmedList() {
                recoveryReport?(outcome)
                recoveryReport = nil
            }
            saveSessions(confirmedAt: confirmedAt)
        }
        if foregroundFeedback.receive(update, state: state,
                                      active: sceneActive && isSignedIn && !isPreview && !updateRequired && VaporHaptics.canPlay,
                                      quiet: PhoneAvailability.shared.quiet(urgent: false), now: nowSecs) {
            VaporHaptics.needsYou()
        }
        switch frame.change {
        case .syncDelta(let sequence):
            await activeReplica?.wakeForRelay(through: sequence)
        case .connected:
            if let shown = errorMessage, shown == connectionErrorMessage { errorMessage = nil }
            connectionErrorMessage = nil
            await activeReplica?.wakeForRelay(through: nil)
        case .reconnecting(let attempt, _):
            if recoveryReport == nil { recoveryReport = IOSTelemetry.reporter() }
            recovery.interrupted()
            recorder.record(level: .warn, event: "ios_ws_disconnected", detail: "attempt=\(attempt)")
        default: break
        }
    }

    func refreshAll() { activeConnection?.refresh() }

    func endSessionRefresh() {
        sessionRefresh?.interrupt()
        waitingForGeneration = nil
        sessionRefresh = nil
        waitingForSessions = false
    }

    /// The Mission grid already watches its own ticket, including cancellation.
    /// Only a fresh resource accepted by this SurfaceFeed ends the list refresh.
    func refreshSessionList() async -> PhoneSessionRefresh.Outcome {
        guard !Task.isCancelled, sceneActive, isSignedIn, !isPreview, selectedTab == .tasks,
              !updateRequired, !state.subscriptionRequired, sessionRefresh == nil else { return .interrupted }
        missionGrid.refresh()
        guard let activeConnection else {
            waitingForSessions = true
            return .timedOut
        }
        waitingForSessions = false
        let generation = activeConnection.refresh()
        waitingForGeneration = generation
        let receipt = PhoneSessionRefresh(generation: generation)
        sessionRefresh = receipt
        let result = await receipt.wait()
        guard sessionRefresh === receipt else { return .interrupted }
        sessionRefresh = nil
        if result == .timedOut {
            guard waitingForGeneration != nil else { return .updated }
            waitingForSessions = true
        }
        return result
    }

    private func recordTaskMutation() {
        if let activeConnection { feed.requireTaskRefresh(activeConnection.refresh()) }
    }

    func selectHost(_ hostId: String?) {
        cancelPendingNavigation()
        if !SessionIdentity.same(hostId, state.selectedHostId) { inspectedTaskIdentity = nil }
        PoolReducer.selectHost(state: &state, hostId: hostId)
    }

    func showSessions(on host: HostSummary) {
        guard macChoices.host(host.hostId) != nil else { return }
        inspectedTaskIdentity = nil
        selectHost(host.hostId)
        selectedTab = .tasks
    }

    func dispatchTask(
        prompt: String,
        project: String?,
        hostId: String?,
        route: SessionModelPreference,
        capture: ReviewedCapture?,
        context: String?,
        owner: CurrentPromptDraft,
        revision: UInt64,
        confirmedRepeat: Bool,
        stillCurrent: () -> Bool
    ) async -> Bool {
        let visit = accountVisit
        guard !Task.isCancelled, sceneActive, isSignedIn, !updateRequired, !isBusy,
              !launchUnconfirmed || confirmedRepeat,
              stillCurrent(), currentDraft === owner, revision == owner.revision, !owner.hasMarkedText,
              ComposerPrompt.canSubmit(text: prompt, attachments: []),
              let launch = CompanionLaunchTarget(host: hostId, state: state, visit: visit) else { return false }

        let target = client
        let report = IOSTelemetry.reporter()
        func activeWorkspace() -> Bool {
            sceneActive && isSignedIn && !updateRequired && !state.subscriptionRequired
                && target.mode == client.mode && currentDraft === owner
        }
        beginBusy()
        defer { endBusy() }
        var attemptedLaunch = false
        do {
            let host = launch.host
            let selected: SessionModelPreference?
            if capture != nil || context != nil {
                guard let hostId else { return false }
                let features = try await target.fetchFeatures(hostId: hostId)
                selected = try ReviewedCapture.route(route, host: hostId, features: features, needsFile: capture != nil)
            } else {
                selected = try await target.routeForDispatch(route, hostId: host)
            }
            // A feature lookup can outlive the sheet or the destination the person reviewed.
            guard !Task.isCancelled, stillCurrent(), activeWorkspace(), owner.revision == revision,
                  !owner.hasMarkedText, launch.current(in: state, visit: accountVisit) else { return false }
            let body = prompt + (context.map { "\n\nPhone context\n" + $0 } ?? "")
            let req = DispatchRequest(prompt: body, project: project, hostId: host, route: selected, capture: capture)
            // spec[impl compose.send.observed-revision]
            guard owner.prepareLaunch(revision: revision, confirmedRepeat: confirmedRepeat) else {
                errorMessage = owner.canRetrySave
                    ? "Vapor couldn’t save your draft. Nothing was sent. Try again."
                    : "Nothing was sent. Copy your prompt before reopening Vapor. Draft storage is unavailable."
                return false
            }
            attemptedLaunch = true
            // spec[impl library.capture.prompt-links+2]
            // Phone context can contain copied text from a page or file.
            let resp = try await target.dispatchTask(req, personPrompt: capture == nil && context == nil)
            if let outcome = TelemetryFeature.acceptedDispatch(
                current: !Task.isCancelled && accountVisit == visit && activeWorkspace(), preview: isPreview, recheck: false
            ) { report(outcome) }
            // The host has accepted the prompt. Only the original visit can show its reply.
            if activeWorkspace() {
                recordTaskMutation()
                if !Task.isCancelled, stillCurrent() {
                    launch.publish(resp, to: &state, visit: accountVisit, nowSecs: UInt64(Date().timeIntervalSince1970))
                }
            }
            return true
        } catch {
            let unconfirmed = attemptedLaunch && Self.mayHaveLaunched(error)
            if attemptedLaunch, !unconfirmed, !confirmedRepeat { owner.rejectLaunch(revision: revision) }
            if !Task.isCancelled, activeWorkspace(), accountVisit == visit {
                if stillCurrent() {
                    let message = unconfirmed ? Self.unconfirmedMessage : Self.dispatchAdvice(error, attemptedLaunch: attemptedLaunch)
                    handleActionError(error, message: message)
                } else { handleReadAccessError(error) }
            }
            return false
        }
    }

    private static func dispatchAdvice(_ error: Error, attemptedLaunch: Bool) -> String? {
        if !attemptedLaunch,
           error is DecodingError || (error as? VaporClientError) == .invalidResponse
            || (error as? URLError)?.code == .cannotParseResponse {
            return "Vapor couldn’t read the response from your computer. Tap Send to try again."
        }
        if (error as? URLError)?.code == .notConnectedToInternet {
            return "You’re offline. Reconnect to send your prompt."
        }
        if case VaporClientError.transportUnavailable = error {
            return "Vapor couldn’t reach Cloud Relay. Check your connection."
        }
        return nil
    }

    // Capability failures precede the write. After dispatch, even a broken response may hide a launch.
    private static func mayHaveLaunched(_ error: Error) -> Bool {
        switch error {
        case is CancellationError, VaporClientError.invalidResponse, VaporClientError.requestTimedOut,
             VaporClientError.httpError(500, _), VaporClientError.httpError(502, _):
            return true
        case let failure as VaporClientError: return failure.isGatewayTimeout
        case let failure as URLError:
            // A malformed or interrupted response can follow a successful POST.
            // Allow a direct retry only when the request could not leave the phone.
            switch failure.code {
            case .badURL, .unsupportedURL, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
                 .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive,
                 .appTransportSecurityRequiresSecureConnection: return false
            default: return true
            }
        default: return false
        }
    }

    func probeNow() async {
        let selection = state.selectedHostId
        let visit = accountVisit
        let target = client
        func isCurrent() -> Bool {
            !Task.isCancelled && sceneActive && isSignedIn && !updateRequired && visit == accountVisit
                && target.mode == client.mode && SessionIdentity.same(selection, state.selectedHostId)
        }
        guard isCurrent(), CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: selection) else { return }
        beginBusy()
        defer { endBusy() }
        // "All computers" probes every online computer; the relay would otherwise pick one.
        let targets = selection.map { [$0] } ?? state.hosts.filter(\.online).map(\.hostId)
        var firstError: Error?
        for hostId in targets {
            guard isCurrent() else { return }
            guard CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: hostId) else { continue }
            do {
                try await target.probeNow(hostId: hostId)
            } catch {
                guard isCurrent(), !handleReadAccessError(error) else { return }
                firstError = firstError ?? error
            }
        }
        guard isCurrent() else { return }
        refreshAll()
        if let firstError {
            handleActionError(firstError)
        }
    }

    enum AccountOutcome { case review(URL), unavailable }

    func performAccount(_ action: CompanionAccountTarget.Action, target: CompanionAccountTarget) async -> AccountOutcome? {
        guard !isBusy, !Task.isCancelled, let row = target.current(in: state, visit: accountVisit),
              !row.isPreviousLogin else { return nil }
        let origin = client
        func isCurrent() -> Bool {
            !Task.isCancelled && origin.mode == client.mode && target.current(in: state, visit: accountVisit) != nil
        }
        beginBusy()
        defer { endBusy() }
        do {
            switch action {
            case .hold:
                guard !row.readiness.isHeld else { return nil }
                try await origin.holdAccount(id: row.id, reason: "Held from Vapor iOS", hostId: target.host)
            case .unhold:
                guard row.readiness.isHeld else { return nil }
                try await origin.unholdAccount(id: row.id, hostId: target.host)
            case .claimReset:
                guard row.usage?.earnedResetAvailable == true else { return nil }
                let reply = try await origin.claimReset(accountId: row.id, hostId: target.host, requester: .person)
                guard isCurrent() else { return nil }
                refreshAll()
                guard reply.matches(row) else { return .unavailable }
                if let page = reply.usagePage(for: row) { return .review(page) }
                return ["restored", "submitted"].contains(reply.status) ? nil : .unavailable
            }
            if isCurrent() { refreshAll() }
        } catch {
            if isCurrent() {
                handleActionError(error)
                return .unavailable
            }
        }
        return nil
    }

    func diagnosticsJSON() -> String {
        let connectionSummary: String = switch state.connection {
        case .disconnected: "disconnected"
        case .connecting: "connecting"
        case .connected(let hasSnap): hasSnap ? "connected" : "connected_awaiting_snapshot"
        case .reconnecting(let attempt, _): "reconnecting(attempt: \(attempt))"
        }
        let snapshot = DiagnosticsSnapshot(
            capturedAtSecs: UInt64(Date().timeIntervalSince1970),
            daemonURL: RelayConnectionMode.defaultCloudRelayURL.absoluteString,
            browserURL: "n/a",
            connectionState: connectionSummary,
            accountCount: state.accounts.count,
            readyAccountCount: state.accounts.filter { $0.readiness.isReady }.count,
            activeTaskCount: state.tasks.filter { $0.state.isActive }.count,
            totalTaskCount: state.tasks.count,
            browserSummary: "ios_client",
            errorMessage: errorMessage,
            recentEvents: recorder.recent(limit: FlightRecorder.defaultMaxEvents)
        )
        if let data = try? snapshot.prettyJSONData(),
           let json = String(data: data, encoding: .utf8) {
            return json
        }
        return "{}"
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

    @discardableResult
    func handleReadAccessError(_ error: Error, relayConnection: Bool = false, current: Bool = true) -> Bool {
        switch CompanionStorePolicy.accessFailure(error, current: current, relayConnection: relayConnection) {
        case .report: return false
        case .ignore: return true
        case .expirePairing:
            handleSignInExpired()
        case .restrict:
            accessCheck.deny()
            billing = nil
            blockRelay()
            errorMessage = CompanionStorePolicy.noAccessMessage
        }
        return true
    }

    func handleActionError(_ error: Error, current: Bool = true, message: String? = nil) {
        guard !handleReadAccessError(error, current: current) else { return }
        errorMessage = message ?? error.companionDescription
        connectionErrorMessage = error is URLError ? errorMessage : nil
    }

    private func startTickTimer() {
        stopTickTimer()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.nowSecs = UInt64(Date().timeIntervalSince1970)
            }
        }
    }

    private func stopTickTimer() {
        tickTask?.cancel()
        tickTask = nil
    }
}

private extension Result {
    var failureError: Failure? {
        if case .failure(let err) = self { return err }
        return nil
    }
}
