// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import StoreKit
import UIKit
import VaporMacCore
import VaporUI

enum IOSTab: String, CaseIterable, Hashable, Sendable {
    case tasks
    case pool
    case hosts
    case forum
    case settings
}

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
    var state = PoolState() {
        didSet {
            if state.tasks.isEmpty || state.subscriptionRequired { VaporAppCoreBridge.shared.discardSessionProjections() }
        }
    }
    var cachedSessionsAt: UInt64?
    private var liveSessionsReceived = false
    private var saveViewsTask: Task<Void, Never>?
    var confirmedCache: PairedDeviceCache? {
        isPreview || state.subscriptionRequired ? nil : PairedDeviceCache(mode: client.mode)
    }
    var workspacePageHandoff: WorkspacePageHandoff?
    private var openPageTask: Task<Void, Never>?
    var selectedTab: IOSTab = .tasks {
        didSet { if selectedTab != .tasks { sessionSelection.cancelPending() } }
    }
    var sessionSelection = CompanionSessionSelection()
    var inspectedTaskIdentity: String? {
        didSet { if inspectedTaskIdentity == nil { sessionSelection.dismiss() } }
    }
    var nowSecs: UInt64 = UInt64(Date().timeIntervalSince1970)
    var isBusy = false
    var errorMessage: String?

    // Auth & Billing
    @ObservationIgnored private let draftScopes = ActiveDraftScopes()
    private(set) var currentDraft = CurrentPromptDraft()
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
    var cloudToken: String? {
        didSet {
            guard oldValue != cloudToken else { return }
            sessionSelection.reset()
            inspectedTaskIdentity = nil
            currentDraft.flush()
            speechRecoveries.removeAll()
            let mode = client.mode
            currentDraft = isPreview ? CurrentPromptDraft() : draftScopes.draft(for: mode) { CurrentPromptDraft(paired: mode) }
        }
    }
    var billing: CloudBillingStatus?
    /// The signed-in vapor.town account's email, from `/api/device/current`.
    var accountEmail: String?
    var deviceAuth: DeviceAuthStartResponse?
    var isSigningIn = false
    var accountDeletion = AccountDeletionFlow()

    // vapor.town update policy
    private(set) var portalPolicy = CompanionPolicyState(
        minSupported: UserDefaults.standard.string(forKey: IOSPoolStore.minSupportedKey)
    )
    private var signInExpiredWhileDeleting = false
    static let minSupportedKey = "companion.minSupported"
    static let signInExpiredNotice = AccountDeletionFlow.signInExpiredNotice

    var updateRequired: Bool {
        !isPreview && portalPolicy.requiresUpdate(current: VaporMacVersion.current)
    }

    // Push Registration
    var apnsTokenHex: String?
    var registeredDevice: RegisteredDevice?
    var pushError: String?

    let recorder: FlightRecorder
    let isPreview: Bool
    private let keychain = KeychainTokenStore()
    private let session: URLSession
    private var wsLoopTask: Task<Void, Never>?
    private var activeConnection: SurfaceConnection?
    private var sceneActive = false
    private var activeReplica: PairedOfflineWorkspace?
    private var replicaTask: Task<Void, Never>?
    private var replicaSuspension: Task<Void, Never>?
    private var feed = SurfaceFeed()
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
        // Fail fast offline and require TLS 1.3 minimum for system post-quantum key exchange.
        self.session = URLSession(configuration: VaporClient.makeRelaySessionConfiguration())
        self.recorder = FlightRecorder(logFileURL: FlightRecorder.defaultLogFileURL())
        self.cloudToken = KeychainTokenStore().load()
        let draftMode = client.mode
        self.currentDraft = draftScopes.draft(for: draftMode) { CurrentPromptDraft(paired: draftMode) }
        let expectedToken = self.cloudToken
        if let cache = self.confirmedCache {
            Task { [weak self] in
                guard let rows = await cache.load(SavedSessions.self, name: "sessions"), let self,
                      self.cloudToken == expectedToken, !self.liveSessionsReceived, !self.state.subscriptionRequired else { return }
                self.state.tasks = rows.tasks
                self.state.hosts = rows.hosts
                self.state.projects = rows.projects
                self.cachedSessionsAt = rows.confirmedAt
            }
        }
        self.recorder.record(level: .info, event: "ios_app_initialized", detail: "signedIn=\(self.cloudToken != nil)")
    }

    #if DEBUG
    init(preview scenario: IOSPreviewScenario) {
        self.modelPreference = .init()
        self.isPreview = true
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
        if scenario == .sessionRowActions, let id = IOSPreviewScenario.draftTestID {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
            currentDraft = CurrentPromptDraft(paired: client.mode, root: root)
        }
    }
    #endif

    // MARK: - Lifecycle

    func handleSceneBecameActive() {
        sceneActive = true
        guard !isPreview else { return }
        nowSecs = UInt64(Date().timeIntervalSince1970)
        startTickTimer()
        Task { [weak self] in await self?.refreshUpdatePolicy() }
        guard isSignedIn else { return }
        if wsLoopTask == nil {
            start()
        } else {
            refreshAll()
        }
        Task { [weak self] in
            await self?.refreshBilling()
            await self?.registerPushTokenIfReady()
        }
    }

    func handleSceneDidEnterBackground() {
        sceneActive = false
        stopTickTimer()
        stopConnection()
    }

    func start() {
        guard !isPreview else { return }
        guard sceneActive, isSignedIn, wsLoopTask == nil else { return }
        startSurfaceConnection()
        startReplica()
    }

    func reconnect() {
        errorMessage = nil
        stopConnection()
        PoolReducer.markDisconnected(state: &state)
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
        replicaTask?.cancel()
        replicaTask = nil
        activeReplica = nil
        wsLoopTask?.cancel()
        activeConnection?.stop()
        wsLoopTask = nil
        activeConnection = nil
        feed = SurfaceFeed()
        foregroundFeedback = ForegroundSessionHaptics()
    }

    // MARK: - Sign In / Sign Out (`vapor.town`)

    func startSignIn() async -> URL? {
        guard !isPreview else { return nil }
        cancelSignIn()
        let generation = authGeneration
        isSigningIn = true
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
            recorder.record(level: .error, event: "ios_auth_start_failed", detail: error.companionDescription)
            return nil
        }
    }

    func cancelSignIn() {
        authGeneration = UUID()
        authPollTask?.cancel()
        authPollTask = nil
        isSigningIn = false
        deviceAuth = nil
    }

    private func clearConfirmedViews() {
        saveViewsTask?.cancel()
        if !isPreview { PairedDeviceCache(mode: client.mode)?.clear() }
        cachedSessionsAt = nil
        liveSessionsReceived = false
    }

    private func confirmSessions() {
        guard let cache = confirmedCache else { return }
        liveSessionsReceived = true
        cachedSessionsAt = nil
        saveViewsTask?.cancel()
        let saved = SavedSessions(tasks: state.tasks, projects: state.projects, hosts: state.hosts, confirmedAt: nowSecs)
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
                    self?.pushError = "Device sign-out could not reach vapor.town. Revoke this device from your vapor.town account when you reconnect."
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
        guard !isPreview else { return }
        guard let token = cloudToken, !token.isEmpty else {
            billing = nil
            return
        }
        if accountEmail == nil {
            let client = client
            Task { [weak self] in
                guard let email = try? await client.fetchCurrentDeviceEmail(token: token) else { return }
                if self?.cloudToken == token { self?.accountEmail = email }
            }
        }
        do {
            let status = try await client.fetchBillingStatus(token: token)
            guard cloudToken == token, !Task.isCancelled else { return }
            billing = status
            TelemetryController.shared.learnUserId(client: client, token: token)
            if status.subscriptionRequired {
                suspendReplica()
                clearConfirmedViews()
                let url = status.upgradeUrl.flatMap(URL.init(string:)) ?? RelayConnectionMode.defaultPricingURL
                PoolReducer.markSubscriptionRequired(state: &state, upgradeURL: url)
            } else {
                PoolReducer.clearSubscriptionRequired(state: &state)
                startReplica()
            }
        } catch VaporClientError.unauthorized {
            if cloudToken == token { handleSignInExpired() }
        } catch {
            recorder.record(level: .warn, event: "ios_billing_failed", detail: error.companionDescription)
        }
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

    /// A failed check hides the link and keeps the last minimum version.
    @discardableResult
    func refreshUpdatePolicy(force: Bool = false) async -> ContinuousClock.Instant? {
        guard !isPreview, portalPolicy.beginCheck(at: ContinuousClock.now, force: force) else { return nil }
        let result = await Self.fetchPolicy(client)
        guard let deadline = portalPolicy.finishCheck(result, at: ContinuousClock.now) else {
            recorder.record(level: .warn, event: "ios_update_check_failed")
            return nil
        }
        UserDefaults.standard.set(portalPolicy.minSupported, forKey: Self.minSupportedKey)
        return deadline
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
                            recorder.record(level: .error, event: "ios_auth_keychain_failed", detail: error.localizedDescription)
                            return
                        }
                        cloudToken = token
                        isSigningIn = false
                        deviceAuth = nil
                        recorder.record(level: .info, event: "ios_auth_approved")
                        if let userId = poll.userId { TelemetryController.shared.signedIn(userId: userId, freshSignIn: true) }
                        await refreshBilling()
                        guard !Task.isCancelled, authGeneration == generation, cloudToken == token else { return }
                        await registerPushTokenIfReady()
                        guard !Task.isCancelled, authGeneration == generation, cloudToken == token else { return }
                        start()
                        return
                    }
                case "slow_down":
                    currentInterval = min(30, currentInterval + 5)
                case "expired", "denied":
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
            errorMessage = "Sign-in timed out. Please try again."
        }
    }

    // MARK: - APNs Push Registration

    func handleAPNsDeviceToken(_ hexToken: String) {
        apnsTokenHex = hexToken
        pushError = nil
        recorder.record(level: .info, event: "apns_token_received", detail: String(hexToken.suffix(8)))
        Task { [weak self] in
            await self?.registerPushTokenIfReady()
        }
    }

    func handlePushRegistrationError(_ message: String) {
        pushError = message
        recorder.record(level: .warn, event: "apns_registration_error", detail: message)
    }

    func openWorkspaceURL(_ url: URL) {
        guard !isPreview, isSignedIn, !state.subscriptionRequired, let link = WorkspacePageLink(url) else { return }
        openPageTask?.cancel()
        let target = client
        openPageTask = Task { @MainActor [weak self] in
            guard let self, await target.canOpenWorkspaceLink(link, knownHosts: self.state.hosts),
                  !Task.isCancelled, target.mode == self.client.mode, !self.state.subscriptionRequired else { return }
            if let host = link.hostID { self.selectHost(host) }
            self.workspacePageHandoff = WorkspacePageHandoff(link: link, mode: target.mode)
            self.selectedTab = .forum
        }
    }

    func alreadyShown(_ push: ForegroundSessionHaptics.WaitingPush) -> Bool {
        guard sceneActive, isSignedIn, !isPreview, !updateRequired, UIApplication.shared.applicationState == .active else { return false }
        return foregroundFeedback.suppressBanner(push, state: state, now: nowSecs)
    }

    func handlePushRoute(_ route: PushRoute) {
        guard isSignedIn, !state.subscriptionRequired else { return }
        inspectedTaskIdentity = nil
        sessionSelection.receive(route)
        selectedTab = route.destination == .pool ? .pool : .tasks
        state.selectedHostId = route.hostId
        refreshAll()
    }

    func registerPushTokenIfReady() async {
        guard !isPreview else { return }
        guard let token = cloudToken, !token.isEmpty,
              let apnsTokenHex, !apnsTokenHex.isEmpty else {
            return
        }
        do {
            let device = try await client.registerPushToken(
                apnsToken: apnsTokenHex,
                environment: apnsEnvironment,
                token: token
            )
            guard cloudToken == token, !Task.isCancelled else { return }
            registeredDevice = device
            pushError = nil
            recorder.record(level: .info, event: "apns_token_registered", detail: device.id)
        } catch VaporClientError.unauthorized {
            if cloudToken == token { handleSignInExpired() }
        } catch {
            pushError = error.companionDescription
            recorder.record(level: .warn, event: "apns_register_failed", detail: error.companionDescription)
        }
    }

    // MARK: - WebSocket & Relay Actions

    private func startSurfaceConnection() {
        do {
            let connection = try SurfaceConnection(mode: client.mode)
            activeConnection = connection
            feed = SurfaceFeed()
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
        let update = feed.apply(frame, state: &state, now: nowSecs)
        if update.confirmedTasks { VaporAppCoreBridge.shared.discardSessionProjections() }
        if update.needsBaseline { activeConnection?.refresh() }
        if case .httpError(statusCode: 403, _) = update.accessError {
            endPairing(revokeRemote: false)
            return
        }
        if let error = update.accessError, handleReadAccessError(error) { return }
        if update.confirmedTasks || (liveSessionsReceived && update.confirmedCatalog) { confirmSessions() }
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
            recorder.record(level: .warn, event: "ios_ws_disconnected", detail: "attempt=\(attempt)")
        default: break
        }
    }

    func refreshAll() { activeConnection?.refresh() }

    private func recordTaskMutation() {
        if let activeConnection { feed.requireTaskRefresh(activeConnection.refresh()) }
    }

    func selectHost(_ hostId: String?) {
        sessionSelection.cancelPending()
        PoolReducer.selectHost(state: &state, hostId: hostId)
    }

    func dispatchTask(
        prompt: String,
        project: String?,
        hostId: String?,
        route: SessionModelPreference,
        capture: ReviewedCapture?,
        context: String?,
        owner: CurrentPromptDraft,
        revision: UInt64
    ) async -> Bool {
        guard currentDraft === owner, revision == owner.revision, ComposerPrompt.canSubmit(text: prompt, attachments: []),
              CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: hostId) else { return false }

        let target = client
        beginBusy()
        defer { endBusy() }
        do {
            let host = hostId ?? (state.hosts.count == 1 ? state.hosts[0].hostId : nil)
            let selected: SessionModelPreference?
            if capture != nil || context != nil {
                guard let hostId else { return false }
                let features = try await target.fetchFeatures(hostId: hostId)
                selected = try ReviewedCapture.route(route, host: hostId, features: features, needsFile: capture != nil)
            } else {
                selected = try await target.routeForDispatch(route, hostId: host)
            }
            guard !Task.isCancelled, target.mode == client.mode, currentDraft === owner,
                  owner.revision == revision, CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: host) else { return false }
            let body = prompt + (context.map { "\n\nPhone context\n" + $0 } ?? "")
            let req = DispatchRequest(prompt: body, project: project, hostId: host, route: selected, capture: capture)
            let resp = try await target.dispatchTask(req)
            guard !Task.isCancelled, target.mode == client.mode else { return false }
            recordTaskMutation()
            let now = UInt64(Date().timeIntervalSince1970)
            _ = PoolReducer.reduce(state: &state, event: .taskUpdated(resp.task), nowSecs: now, hostId: host)
            refreshAll()
            return true
        } catch {
            if !Task.isCancelled, target.mode == client.mode {
                // Keep the access notice if the relay closed delivery during this send.
                if state.subscriptionRequired, case VaporClientError.invalidResponse = error { return false }
                handleActionError(error)
            }
            return false
        }
    }

    func probeNow() async {
        let selection = state.selectedHostId
        guard CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: selection) else { return }
        let target = client
        beginBusy()
        defer { endBusy() }
        // "All Macs" probes every online Mac; the relay would otherwise pick one.
        let targets = selection.map { [$0] } ?? state.hosts.filter(\.online).map(\.hostId)
        var firstError: Error?
        for hostId in targets {
            guard !Task.isCancelled, target.mode == client.mode, selection == state.selectedHostId else { return }
            guard CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: hostId) else { continue }
            do {
                try await target.probeNow(hostId: hostId)
            } catch {
                firstError = firstError ?? error
                if case VaporClientError.unauthorized = error { break }
                if case VaporClientError.subscriptionRequired = error { break }
            }
        }
        guard !Task.isCancelled, target.mode == client.mode else { return }
        refreshAll()
        if let firstError {
            handleActionError(firstError)
        }
    }

    func holdAccount(id: String, hostId: String? = nil) async {
        beginBusy()
        defer { endBusy() }
        do {
            try await client.holdAccount(id: id, reason: "Held from Vapor iOS", hostId: hostId ?? state.selectedHostId)
            refreshAll()
        } catch {
            handleActionError(error)
        }
    }

    func unholdAccount(id: String, hostId: String? = nil) async {
        beginBusy()
        defer { endBusy() }
        do {
            try await client.unholdAccount(id: id, hostId: hostId ?? state.selectedHostId)
            refreshAll()
        } catch {
            handleActionError(error)
        }
    }

    func claimReset(accountId: String, hostId: String? = nil) async -> URL? {
        beginBusy()
        defer { endBusy() }
        do {
            let resp = try await client.claimReset(accountId: accountId, hostId: hostId ?? state.selectedHostId, requester: .person)
            refreshAll()
            if !["restored", "submitted"].contains(resp.status),
               let raw = resp.claimUrl,
               let url = URL(string: raw) {
                return url
            }
            if let reason = resp.reason, !reason.isEmpty, !["restored", "submitted"].contains(resp.status) {
                errorMessage = reason
            }
            return nil
        } catch {
            handleActionError(error)
            return nil
        }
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
    func handleReadAccessError(_ error: Error) -> Bool {
        switch error {
        case VaporClientError.subscriptionRequired, VaporClientError.unauthorized:
            handleActionError(error)
            return true
        default: return false
        }
    }

    private func handleActionError(_ error: Error) {
        // The relay's 402 text can name a price, so the App Store build shows its own words.
        if case VaporClientError.subscriptionRequired(let upgradeURL, _) = error {
            suspendReplica()
            clearConfirmedViews()
            PoolReducer.markSubscriptionRequired(state: &state, upgradeURL: upgradeURL)
            errorMessage = CompanionStorePolicy.noAccessMessage
        } else if case VaporClientError.unauthorized = error {
            handleSignInExpired()
        } else {
            errorMessage = error.companionDescription
            connectionErrorMessage = error is URLError ? errorMessage : nil
        }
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
