// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

/// The app's one telemetry pipeline (contracts C1 and C2), shared by Vapor for Mac and Vapor
/// for iOS. Nothing is collected until `configure` runs, which only the shipping app does:
/// renders, journeys, and tests never configure it.
@MainActor
@Observable
public final class TelemetryController {
    public static let shared = TelemetryController()

    /// Nil until configured.
    public private(set) var status: TelemetryStatus?
    @ObservationIgnored private var client: TelemetryClient?
    @ObservationIgnored private var identityRevision = UUID()
    @ObservationIgnored private var collector: AnyObject?

    public init() {}

    public var isConfigured: Bool { client != nil }

    /// The first-run notice is due: telemetry is on and nothing has been sent from this app.
    public var needsNotice: Bool {
        guard let status else { return false }
        return status.needsNotice && status.override == nil && status.block != .unreadableConsent
    }

    public func configure(app: TelemetryApp, installMethod: TelemetryInstallMethod, updateMethod: TelemetryInstallMethod,
                          consentStore: any TelemetryConsentStore, cachesFolder: String,
                          environment: TelemetryEnvironment? = nil) {
        guard client == nil else { return }
        let environment = environment ?? TelemetryEnvironment(
            variables: ProcessInfo.processInfo.environment,
            isOfficialBuild: OfficialBuild.isOfficial,
            managedDisabled: false)
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(cachesFolder, isDirectory: true)
        let client = TelemetryClient(
            common: TelemetryCommon.current(app: app, installMethod: installMethod),
            consentStore: consentStore, environment: environment,
            transport: VaporTownTelemetryTransport(),
            spoolURL: caches.appendingPathComponent("telemetry-spool.json"),
            updateMethod: updateMethod, managedDisable: { Self.managedDisabled() })
        self.client = client
        Task {
            let status = await client.start()
            self.status = status
            // Reports from the last run are read once the consent record is loaded.
            self.startCrashCollection(client: client, environment: environment,
                                      markerURL: caches.appendingPathComponent("exception-marker.json"))
        }
    }

    private func startCrashCollection(client: TelemetryClient, environment: TelemetryEnvironment, markerURL: URL) {
        #if canImport(MetricKit) && (os(macOS) || os(iOS))
        // Crash collection runs only where events could be sent or printed; a debug or fork
        // build leaves no exception marker behind.
        guard !Self.managedDisabled(), environment.override == nil || environment.isDebugPrinting else { return }
        let collector = CrashCollector(appModules: ["Vapor"], markerURL: markerURL) { exception in
            Task { await client.record(.exception(exception)) }
        }
        collector.start()
        self.collector = collector
        #endif
    }

    /// The notice is on screen now.
    public func noticeShown() {
        update { await $0.noticeShown() }
    }

    public func setEnabled(_ enabled: Bool) {
        identityRevision = UUID()
        update { await $0.setEnabled(enabled) }
    }

    public func becameActive() {
        update { await $0.becameActive() }
    }

    /// Capture consent before starting work. The actor checks it again when
    /// the result arrives, including resets from another app.
    public func featureReporter() -> @MainActor (TelemetryFeature) -> Void {
        guard let began = status, began.enabled, !began.needsNotice, began.block == nil else {
            return { _ in }
        }
        let revision = identityRevision
        return { [weak self] feature in
            guard let self, revision == self.identityRevision else { return }
            self.update { await $0.recordFeature(feature, since: began) }
        }
    }

    public func record(_ event: TelemetryEvent) {
        guard let client else { return }
        Task { await client.record(event) }
    }

    /// `userId` is the opaque vapor.town account id, never the e-mail address.
    public func signedIn(userId: String, freshSignIn: Bool) {
        identityRevision = UUID()
        update { client in
            await client.signedIn(userId: userId, freshSignIn: freshSignIn)
            return await client.status()
        }
    }

    /// A sign-in from before this version: learn its account id once from vapor.town.
    public func learnUserId(client: VaporClient, token: String) {
        guard let telemetry = self.client else { return }
        let revision = identityRevision
        Task {
            guard revision == identityRevision else { return }
            await telemetry.learnUserId { try await client.fetchCurrentDeviceUserId(token: token) }
            if revision == identityRevision { self.status = await telemetry.status() }
        }
    }

    public func signedOut() {
        identityRevision = UUID()
        update { client in
            await client.signedOut()
            return await client.status()
        }
    }

    public func flush() async {
        await client?.flush()
    }

    private func update(_ change: @escaping @Sendable (TelemetryClient) async -> TelemetryStatus) {
        guard let client else { return }
        Task {
            let status = await change(client)
            self.status = status
        }
    }

    /// macOS managed preference `town.vapor` `DisableTelemetry`.
    nonisolated static func managedDisabled() -> Bool {
        #if os(macOS)
        let value = CFPreferencesCopyAppValue("DisableTelemetry" as CFString, "town.vapor" as CFString)
        return (value as? Bool) == true
        #else
        return false
        #endif
    }
}
