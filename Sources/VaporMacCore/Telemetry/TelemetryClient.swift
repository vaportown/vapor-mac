// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Sends a batch body; true when the proxy took it.
public protocol TelemetryTransport: Sendable {
    func send(_ body: Data) async -> Bool
    func fetchConfig() async -> TelemetryRemoteConfig?
}

/// `https://vapor.town/t/batch` and `/t/config` (C3). Never posthog.com directly.
public struct VaporTownTelemetryTransport: TelemetryTransport {
    public static let base = URL(string: "https://vapor.town/t/")!
    private let session: URLSession

    // spec[impl telemetry.proxy.only-destination]
    final class DenyRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 20
        return config
    }

    private static let isolated = URLSession(configuration: configuration(), delegate: DenyRedirects(), delegateQueue: nil)

    public init() { session = Self.isolated }

    public func send(_ body: Data) async -> Bool {
        var request = URLRequest(url: Self.base.appendingPathComponent("batch"), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("1", forHTTPHeaderField: "X-Vapor-Confirm")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpShouldHandleCookies = false
        request.httpBody = body
        guard let (_, response) = try? await session.data(for: request) else { return false }
        return response.url == request.url && ((response as? HTTPURLResponse)?.statusCode ?? 0) / 100 == 2
    }

    public func fetchConfig() async -> TelemetryRemoteConfig? {
        var request = URLRequest(url: Self.base.appendingPathComponent("config"), timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        guard let (data, response) = try? await session.data(for: request),
              response.url == request.url, (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return Self.decodeConfig(data)
    }

    /// A malformed reply cannot lift a cached stop. The local cache has its
    /// own backward-compatible decoder.
    static func decodeConfig(_ data: Data) -> TelemetryRemoteConfig? {
        struct WireConfig: Decodable { let enabled: Bool; let sampleRate: Double }
        guard data.count <= 16_384, let value = try? JSONDecoder().decode(WireConfig.self, from: data),
              (0...1).contains(value.sampleRate) else { return nil }
        return TelemetryRemoteConfig(enabled: value.enabled, sampleRate: value.sampleRate)
    }
}

/// What the settings switch and the first-run notice show.
public struct TelemetryStatus: Equatable, Sendable {
    /// The person's choice in the consent record.
    public var enabled: Bool
    /// The first-run notice has not been shown in this app yet.
    public var needsNotice: Bool
    /// Why nothing is sent, if anything stops it.
    public var block: TelemetryBlock?
    /// An environment variable, managed policy, or build type keeps telemetry off whatever the switch says.
    public var override: TelemetryBlock?

    // A process-local capability for an action, unrelated to the install ID.
    // A caller constructing a status cannot authorize an event.
    fileprivate var recordingRevision: UUID?

    public init(enabled: Bool, needsNotice: Bool, block: TelemetryBlock?, override: TelemetryBlock?) {
        self.enabled = enabled
        self.needsNotice = needsNotice
        self.block = block
        self.override = override
    }
}

/// This app's own telemetry bookkeeping, beside the shared consent record.
struct TelemetryLocalState: Codable, Equatable {
    var appNoticeShown = false
    var needsFreshIdentity: Bool?
    var firstRunSent = false
    var lastActiveDay: String?
    var lastVersion: String?
    var lastVersionInstall: String?
    /// The opaque vapor.town user id while signed in. Never an e-mail address.
    var userId: String?
    /// `install_id|user_id` of the last `$identify`, so it is sent once per pairing.
    var identified: String?
    var remote: TelemetryRemoteConfig?
    var remoteFetchedAt: Double?
}

/// Builds, spools, and sends C2 events for one app. Every event passes `TelemetryGate` when
/// it is recorded and again when it is sent. The local diagnostics log never reaches it.
public actor TelemetryClient {
    public static let maxSpool = 500
    public static let maxAttempts = 3
    public static let maxAge: TimeInterval = 7 * 24 * 3600
    static let configMaxAge: TimeInterval = 24 * 3600

    private let common: TelemetryCommon
    private let consentStore: any TelemetryConsentStore
    private let defaults: UserDefaults
    private let stateKey: String
    private let launchEnvironment: TelemetryEnvironment
    private let managedDisable: @Sendable () -> Bool
    private var environment: TelemetryEnvironment {
        var current = launchEnvironment
        current.managedDisabled = current.managedDisabled || managedDisable()
        return current
    }
    private let transport: any TelemetryTransport
    private let spoolURL: URL?
    private let updateMethod: TelemetryInstallMethod
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let flushDelay: Duration
    /// Events per request; 100 in the app, smaller in tests.
    private let batchSize: Int

    private var consent: TelemetryConsent? {
        didSet {
            if oldValue?.installId != consent?.installId || oldValue?.enabled != consent?.enabled {
                identityRevision = UUID()
            }
        }
    }
    private var local: TelemetryLocalState
    // A signed-in envelope identifies the account, so its distinct ID cannot
    // tell us which local consent authorized a retry. Keep that fact off wire.
    private struct SavedSpool: Codable {
        let generation: String
        let events: [TelemetryEnvelope]
    }
    private var generation: String?
    private var identityRevision = UUID()
    private var spool: [TelemetryEnvelope]
    private var flushTask: Task<Void, Never>?
    private var configTask: Task<Void, Never>?

    /// `defaultsSuite` names the defaults domain for this app's bookkeeping; nil is the app's own.
    public init(common: TelemetryCommon, consentStore: any TelemetryConsentStore, defaultsSuite: String? = nil,
                environment: TelemetryEnvironment, transport: any TelemetryTransport, spoolURL: URL?,
                updateMethod: TelemetryInstallMethod, flushDelay: Duration = .seconds(10), batchSize: Int = 100,
                managedDisable: @escaping @Sendable () -> Bool = { false },
                now: @escaping @Sendable () -> Date = { Date() },
                log: @escaping @Sendable (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }) {
        self.common = common
        self.consentStore = consentStore
        let defaults = defaultsSuite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        self.defaults = defaults
        self.stateKey = "vapor.telemetry.state.\(common.app.rawValue)"
        self.launchEnvironment = environment
        self.managedDisable = managedDisable
        self.transport = transport
        self.spoolURL = spoolURL
        self.updateMethod = updateMethod
        self.flushDelay = flushDelay
        self.batchSize = max(1, batchSize)
        self.now = now
        self.log = log
        self.local = defaults.data(forKey: stateKey).flatMap { try? JSONDecoder().decode(TelemetryLocalState.self, from: $0) }
            ?? TelemetryLocalState()
        let saved = spoolURL.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(SavedSpool.self, from: $0) }
        self.generation = saved?.generation
        self.spool = saved?.events ?? []
    }

    // MARK: - Lifecycle

    /// Reads the consent record (creating it on first run), notes an app update since the
    /// last launch, counts today's use, refreshes the remote switch, and sends anything spooled.
    @discardableResult
    public func start() -> TelemetryStatus {
        reloadConsent()
        observeVersion(atLaunch: true)
        recordDailyActive()
        refreshRemoteConfigIfStale()
        scheduleFlush(after: .zero)
        return status()
    }

    /// Only two permitted launches in one installation can establish an update.
    /// An older copy cannot move the baseline back and recount the same upgrade.
    // spec[impl telemetry.identity.re-enable-rotates]
    private func observeVersion(atLaunch: Bool = false) {
        let current = TelemetryVersion.sanitized(common.appVersion)
        guard block() == nil, let install = consent?.installId, current != "unknown" else {
            clearVersion()
            return
        }
        if local.lastVersionInstall == install, let previous = local.lastVersion {
            guard atLaunch, CompanionVersion.isBelow(previous, minimum: current) else { return }
            record(.updateApplied(from: previous, to: current, method: updateMethod))
        }
        local.lastVersion = current
        local.lastVersionInstall = install
        saveLocal()
    }

    private func clearVersion() {
        guard local.lastVersion != nil || local.lastVersionInstall != nil else { return }
        local.lastVersion = nil
        local.lastVersionInstall = nil
        saveLocal()
    }

    /// The app came to the front: the consent record may have changed in the CLI meanwhile.
    public func becameActive() -> TelemetryStatus {
        reloadConsent()
        observeVersion()
        refreshRemoteConfigIfStale()
        recordDailyActive()
        return status()
    }

    public func status() -> TelemetryStatus {
        var current = TelemetryStatus(enabled: consent?.enabled ?? false, needsNotice: !local.appNoticeShown,
                                      block: block(), override: environment.override)
        if current.block == nil { current.recordingRevision = identityRevision }
        return current
    }

    /// The first-run notice is on screen. Only now may events be sent; the first one counts the install.
    @discardableResult
    public func noticeShown() -> TelemetryStatus {
        guard local.needsFreshIdentity != true else { return status() }
        let time = now()
        change { current in
            guard case .loaded(var record) = current, !record.hasSeenNotice else { return nil }
            record.markNoticeShown(now: time)
            return record
        }
        if !local.appNoticeShown {
            local.appNoticeShown = true
            saveLocal()
        }
        observeVersion()
        if !local.firstRunSent, block() == nil {
            local.firstRunSent = true
            saveLocal()
            record(.installFirstRun)
        }
        recordDailyActive()
        refreshRemoteConfigIfStale()
        return status()
    }

    /// The settings switch. Turning it on starts a new anonymous identity (C1).
    @discardableResult
    public func setEnabled(_ enabled: Bool) -> TelemetryStatus {
        identityRevision = UUID()
        if !enabled {
            local.needsFreshIdentity = true
            clearVersion()
            saveLocal()
        }
        let time = now()
        change { current in
            var record: TelemetryConsent
            switch current {
            case .loaded(let stored):
                record = stored
                if enabled, !stored.enabled || local.needsFreshIdentity == true { record.enable(now: time) }
                if !enabled { record.disable(now: time) }
            case .missing:
                record = TelemetryConsent.fresh(now: time, enabled: enabled)
            case .unreadable:
                // Only an explicit enable replaces a record that cannot be read; it is off already.
                guard enabled else { return nil }
                record = TelemetryConsent.fresh(now: time)
            }
            // Changing the setting here is itself seeing the notice.
            record.markNoticeShown(now: time)
            return record
        }
        if consent?.enabled == enabled { local.needsFreshIdentity = nil }
        if !enabled {
            spool.removeAll()
            saveSpool()
        }
        local.appNoticeShown = true
        local.identified = nil
        saveLocal()
        observeVersion()
        // Turned on before the notice ever counted: this is the install's first event.
        if enabled, !local.firstRunSent, block() == nil {
            local.firstRunSent = true
            saveLocal()
            record(.installFirstRun)
        }
        if enabled { refreshRemoteConfigIfStale() }
        return status()
    }

    // MARK: - Identity

    /// Signed in to vapor.town. `userId` is the opaque account id; anything that looks like
    /// an e-mail address is refused. `freshSignIn` is false when the id is learned for a
    /// sign-in that happened before.
    public func signedIn(userId raw: String, freshSignIn: Bool) {
        identityRevision = UUID()
        guard let userId = Self.validUserId(raw) else { return }
        local.userId = userId
        saveLocal()
        identifyIfNeeded()
        if freshSignIn { record(.accountSignedIn) }
    }

    /// Account discovery is asynchronous. A later sign-in, sign-out, or
    /// consent change supersedes the lookup even when the user ID was nil.
    public func learnUserId(_ fetch: @Sendable () async throws -> String?) async {
        guard block() == nil, local.userId == nil, let initial = consent?.installId else { return }
        let revision = identityRevision
        guard let account = try? await fetch(), !Task.isCancelled, revision == identityRevision else { return }
        reloadConsent()
        guard consent?.installId == initial, block() == nil, local.userId == nil else { return }
        signedIn(userId: account, freshSignIn: false)
    }

    /// Signed out: the last event goes under the account, then the install gets new
    /// anonymous identifiers (C1 reset) and events are anonymous again.
    public func signedOut() {
        identityRevision = UUID()
        guard local.userId != nil else { return }
        record(.accountSignedOut)
        local.userId = nil
        local.identified = nil
        clearVersion()
        if local.needsFreshIdentity == true {
            // A failed opt-out must survive sign-out. Only an explicit choice
            // can authorize sending again.
            saveLocal()
            spool.removeAll()
            saveSpool()
            return
        }
        // Fence the old install before the separate consent write. A crash
        // or read-only preference file must not revive its anonymous ID.
        local.needsFreshIdentity = true
        saveLocal()
        let time = now()
        // Sign-out deliberately sends the final account event under that
        // account. An external reset, even while signing out, revokes the batch.
        let expected = consent?.installId
        var sameChoice = false
        change { current in
            guard case .loaded(var record) = current else { return nil }
            sameChoice = record.enabled && record.installId == expected
            record.rotate(now: time)
            return record
        }
        if consent != nil, consent?.installId != expected {
            local.needsFreshIdentity = nil
            saveLocal()
        }
        if !sameChoice || generation != expected || consent == nil { spool.removeAll() }
        generation = consent?.installId
        saveSpool()
        observeVersion()
    }

    public var signedInUserId: String? { local.userId }

    static func validUserId(_ raw: String) -> String? {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.utf8.count <= 128, !id.contains("@"),
              id.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "-_:.".unicodeScalars.contains($0) }),
              id.unicodeScalars.allSatisfy(\.isASCII) else { return nil }
        return id
    }

    private func identifyIfNeeded() {
        guard let userId = local.userId, let installId = consent?.installId, block() == nil else { return }
        let pair = "\(installId)|\(userId)"
        guard local.identified != pair else { return }
        local.identified = pair
        saveLocal()
        enqueue(.identify(anonDistinctId: installId), distinctId: userId, identified: true)
    }

    // MARK: - Events

    /// An action can finish after a reset in another Vapor app. Recheck the
    /// shared choice and the original account before accepting its outcome.
    // spec[impl telemetry.event.enumerated]
    @discardableResult
    public func recordFeature(_ feature: TelemetryFeature, since began: TelemetryStatus) -> TelemetryStatus {
        reloadConsent()
        if began.recordingRevision == identityRevision, block() == nil {
            record(.featureUsed(feature))
        }
        return status()
    }

    public func record(_ event: TelemetryEvent) {
        guard let consent else { return }
        if environment.isDebugPrinting {
            // Debug printing honours the person's choice and the notice, never sends, and
            // works in builds that would not send.
            guard consent.enabled, consent.hasSeenNotice, local.appNoticeShown,
                  environment.override == nil || environment.override == .unofficialBuild else { return }
            let envelope = makeEnvelope(event)
            if let body = try? TelemetryEnvelope.batchBody([envelope]), let text = String(data: body, encoding: .utf8) {
                log("vapor telemetry (debug, not sent): \(text)")
            }
            return
        }
        guard block() == nil else { return }
        if case .identify = event { return }  // Sent only through `identifyIfNeeded`.
        identifyIfNeeded()
        let envelope = makeEnvelope(event)
        append(envelope)
    }

    private func makeEnvelope(_ event: TelemetryEvent) -> TelemetryEnvelope {
        let identified = local.userId != nil
        return TelemetryEnvelope(event: event, distinctId: local.userId ?? consent?.installId ?? "",
                                 common: common, identified: identified, at: now())
    }

    private func enqueue(_ event: TelemetryEvent, distinctId: String, identified: Bool) {
        append(TelemetryEnvelope(event: event, distinctId: distinctId, common: common, identified: identified, at: now()))
    }

    private func append(_ envelope: TelemetryEnvelope) {
        guard let consent else { return }
        if generation != consent.installId { spool.removeAll() }
        generation = consent.installId
        spool.append(envelope)
        if spool.count > Self.maxSpool { spool.removeFirst(spool.count - Self.maxSpool) }
        saveSpool()
        scheduleFlush(after: flushDelay)
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private func recordDailyActive() {
        let day = Self.dayFormatter.string(from: now())
        guard local.lastActiveDay != day, block() == nil else { return }
        local.lastActiveDay = day
        saveLocal()
        record(.appDailyActive)
    }

    // MARK: - Sending

    /// Sends what is spooled now, in batches of up to `batchSize` (100).
    public func flush() async {
        flushTask = nil
        // One send at a time, so a scheduled flush and an explicit one never send a batch twice.
        while let running = inFlight {
            await running.task.value
            // The finished send's own caller may not have resumed yet to clear it.
            if inFlightID == running.id { inFlight = nil }
        }
        let id = UUID()
        let task = Task { await self.sendSpooled() }
        inFlight = (id, task)
        await task.value
        if inFlightID == id { inFlight = nil }
    }

    private var inFlight: (id: UUID, task: Task<Void, Never>)?
    private var inFlightID: UUID? { inFlight?.id }

    private func sendSpooled() async {
        guard !droppedBecauseBlocked() else { return }
        let cutoff = now().addingTimeInterval(-Self.maxAge)
        spool.removeAll { event in
            event.attempts >= Self.maxAttempts
                || (TelemetryConsent.date(fromRFC3339: event.timestamp).map { $0 < cutoff } ?? true)
        }
        while !spool.isEmpty {
            // The CLI or the settings switch may have turned sending off during the last batch.
            guard !droppedBecauseBlocked() else { return }
            let batch = Array(spool.prefix(batchSize))
            guard let body = try? TelemetryEnvelope.batchBody(batch), body.count <= 256 * 1024 else {
                spool.removeFirst(batch.count)
                continue
            }
            let sent = await transport.send(body)
            let ids = Set(batch.map(\.uuid))
            if sent {
                spool.removeAll { ids.contains($0.uuid) }
            } else {
                for index in spool.indices where ids.contains(spool[index].uuid) { spool[index].attempts += 1 }
                spool.removeAll { $0.attempts >= Self.maxAttempts }
                saveSpool()
                return
            }
        }
        saveSpool()
    }

    /// Reads the consent record again; when sending is blocked, says so, and drops what is
    /// spooled if it was turned off (not just waiting for the notice).
    private func droppedBecauseBlocked() -> Bool {
        reloadConsent()
        if !spool.isEmpty, generation != consent?.installId {
            spool.removeAll()
            saveSpool()
        }
        guard block() != nil else { return false }
        if !spool.isEmpty, environment.override != nil || consent?.enabled != true || local.remote?.enabled == false {
            spool.removeAll()
            saveSpool()
        }
        return true
    }

    public var spooled: [TelemetryEnvelope] { spool }

    private func scheduleFlush(after delay: Duration) {
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.flush()
        }
    }

    private func refreshRemoteConfigIfStale() {
        let fetchedAt = local.remoteFetchedAt.map(Date.init(timeIntervalSince1970:)) ?? .distantPast
        guard now().timeIntervalSince(fetchedAt) >= Self.configMaxAge, configTask == nil,
              environment.override == nil, consent?.enabled == true,
              // Nothing reaches vapor.town, not even this request, before the notice was seen.
              local.appNoticeShown, consent?.hasSeenNotice == true else { return }
        let expected = consent?.installId
        configTask = Task { [weak self] in
            await self?.fetchConfig(install: expected)
        }
    }

    // spec[impl telemetry.consent.remote-off]
    private func fetchConfig(install: String?) async {
        defer { configTask = nil }
        func permitted() -> Bool {
            reloadConsent()
            return install != nil && consent?.installId == install &&
                TelemetryGate.block(consent: consent, environment: environment,
                                    appNoticeShown: local.appNoticeShown, remote: nil) == nil
        }
        guard permitted() else { return }
        let config = await transport.fetchConfig()
        if permitted() { applyRemote(config) }
    }

    private func applyRemote(_ config: TelemetryRemoteConfig?) {
        configTask = nil
        guard let config else { return }
        local.remote = config
        local.remoteFetchedAt = now().timeIntervalSince1970
        observeVersion()
        saveLocal()
    }

    /// For tests: waits for a `/t/config` request in progress, if any.
    func awaitConfigRequest() async {
        if let task = configTask { await task.value }
    }

    /// For tests: the remote switch as if `/t/config` had answered.
    public func setRemoteConfig(_ config: TelemetryRemoteConfig) { applyRemote(config) }

    // MARK: - Storage

    private func block() -> TelemetryBlock? {
        TelemetryGate.block(consent: consent, environment: environment, appNoticeShown: local.appNoticeShown, remote: local.remote)
    }

    /// Reads the record. A missing one is created only where telemetry could run; a run
    /// under an override never writes the shared file.
    private func reloadConsent() {
        guard local.needsFreshIdentity != true else { consent = nil; return }
        switch consentStore.load() {
        case .loaded(let record): consent = record
        case .unreadable: consent = nil
        case .missing: consent = environment.override == nil ? consentStore.loadOrCreate(now: now()) : nil
        }
    }

    private func change(_ body: (TelemetryConsentLoad) -> TelemetryConsent?) {
        do {
            if case .loaded(let record) = try consentStore.update(body) { consent = record } else { consent = nil }
        } catch {
            consent = nil
            log("vapor telemetry: could not save consent")
        }
    }

    private func saveLocal() {
        if let data = try? JSONEncoder().encode(local) { defaults.set(data, forKey: stateKey) }
    }

    private func saveSpool() {
        guard let spoolURL else { return }
        if spool.isEmpty {
            try? FileManager.default.removeItem(at: spoolURL)
            return
        }
        guard let generation,
              let data = try? JSONEncoder().encode(SavedSpool(generation: generation, events: spool)) else { return }
        try? FileManager.default.createDirectory(at: spoolURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: spoolURL, options: .atomic)
    }
}
