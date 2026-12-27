// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import VaporMacCore

private final class MemoryConsentStore: TelemetryConsentStore, @unchecked Sendable {
    private let lock = NSLock()
    var rejectWrites = false
    var unreadable = false
    private var stored: TelemetryConsentLoad
    init(_ initial: TelemetryConsentLoad = .missing) { stored = initial }
    func load() -> TelemetryConsentLoad { lock.withLock { unreadable ? .unreadable : stored } }
    func update(_ change: (TelemetryConsentLoad) -> TelemetryConsent?) throws -> TelemetryConsentLoad {
        try lock.withLock {
            if unreadable { return .unreadable }
            if let next = change(stored) {
                if rejectWrites { throw CocoaError(.fileWriteNoPermission) }
                stored = .loaded(next)
            }
            return stored
        }
    }
    var consent: TelemetryConsent? { if case .loaded(let c) = load() { return c } else { return nil } }
}

private final class RecordingTransport: TelemetryTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [Data] = []
    private var configFetches = 0
    var succeeds = true
    var onSend: (@Sendable () -> Void)?
    var onConfig: (@Sendable () -> TelemetryRemoteConfig?)?
    func send(_ body: Data) async -> Bool { lock.withLock { bodies.append(body) }; onSend?(); return succeeds }
    func fetchConfig() async -> TelemetryRemoteConfig? {
        lock.withLock { configFetches += 1 }
        return onConfig?()
    }
    var configFetchCount: Int { lock.withLock { configFetches } }
    var events: [[String: Any]] {
        lock.withLock { bodies }.flatMap { body -> [[String: Any]] in
            let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            return object?["batch"] as? [[String: Any]] ?? []
        }
    }
    var sendCount: Int { lock.withLock { bodies.count } }
}

final class TelemetryTests: XCTestCase {
    private let official = TelemetryEnvironment(variables: [:], isOfficialBuild: true, managedDisabled: false)
    private let now = Date(timeIntervalSince1970: 1_765_000_000)

    private func makeClient(store: MemoryConsentStore = MemoryConsentStore(), transport: RecordingTransport = RecordingTransport(),
                            environment: TelemetryEnvironment? = nil, version: String = "0.14.3",
                            managedDisable: @escaping @Sendable () -> Bool = { false },
                            defaults: String? = nil, batchSize: Int = 100, spool: URL? = nil) -> (TelemetryClient, MemoryConsentStore, RecordingTransport) {
        let suite = defaults ?? "telemetry-tests-\(UUID().uuidString)"
        let common = TelemetryCommon(app: .vaporMac, appVersion: version, build: "46", channel: .stable, os: "macos",
                                     osVersion: "27.2", arch: "aarch64", installMethod: .dmg)
        let fixed = now
        let client = TelemetryClient(common: common, consentStore: store, defaultsSuite: suite,
                                     environment: environment ?? official, transport: transport, spoolURL: spool,
                                     updateMethod: .sparkle, flushDelay: .seconds(3600), batchSize: batchSize,
                                     managedDisable: managedDisable, now: { fixed }, log: { _ in })
        return (client, store, transport)
    }

    // MARK: Consent precedence (C1)

    func testMissingRecordIsCreatedOnButSendsNothingUntilTheNotice() async {
        let (client, store, transport) = makeClient()
        let status = await client.start()
        XCTAssertEqual(store.consent?.enabled, true)
        XCTAssertNil(store.consent?.noticeShownAt)
        XCTAssertEqual(status.block, .noticePending)
        XCTAssertTrue(status.needsNotice)
        await client.record(.featureUsed(.dispatch))
        await client.flush()
        XCTAssertEqual(transport.sendCount, 0)

        let after = await client.noticeShown()
        XCTAssertNil(after.block)
        XCTAssertNotNil(store.consent?.noticeShownAt)
        await client.flush()
        XCTAssertEqual(transport.events.map { $0["event"] as? String }, ["install_first_run", "app_daily_active"])
    }

    func testEveryOverrideBeatsAnEnabledRecord() {
        var consent = TelemetryConsent.fresh(now: now)
        consent.markNoticeShown(now: now)
        XCTAssertNil(TelemetryGate.block(consent: consent, environment: official, appNoticeShown: true, remote: nil))
        let cases: [([String: String], Bool, Bool, TelemetryBlock)] = [
            (["VAPOR_TELEMETRY_DISABLED": "1"], true, false, .environmentDisabled),
            (["DO_NOT_TRACK": "yes"], true, false, .doNotTrack),
            (["CI": ""], true, false, .continuousIntegration),
            ([:], true, true, .managedPolicy),
            ([:], false, false, .unofficialBuild),
        ]
        for (variables, officialBuild, managed, expected) in cases {
            let environment = TelemetryEnvironment(variables: variables, isOfficialBuild: officialBuild, managedDisabled: managed)
            XCTAssertEqual(TelemetryGate.block(consent: consent, environment: environment, appNoticeShown: true, remote: nil), expected)
        }
        for value in ["0", "false", "FALSE", ""] {
            let environment = TelemetryEnvironment(variables: ["DO_NOT_TRACK": value], isOfficialBuild: true, managedDisabled: false)
            XCTAssertNil(environment.override, value)
        }
        XCTAssertEqual(TelemetryGate.block(consent: nil, environment: official, appNoticeShown: true, remote: nil), .unreadableConsent)
        XCTAssertEqual(TelemetryGate.block(consent: consent, environment: official, appNoticeShown: false, remote: nil), .noticePending)
        XCTAssertEqual(TelemetryGate.block(consent: consent, environment: official, appNoticeShown: true,
                                           remote: TelemetryRemoteConfig(enabled: false, sampleRate: 1)), .remoteDisabled)
        consent.disable(now: now)
        XCTAssertEqual(TelemetryGate.block(consent: consent, environment: official, appNoticeShown: true, remote: nil), .disabledByPerson)
    }

    func testDisableKeepsIdsEnableAndSignOutRotateThem() async {
        let (client, store, transport) = makeClient()
        await client.start()
        await client.noticeShown()
        await client.flush()
        let sentBefore = transport.sendCount
        let firstId = store.consent!.installId
        await client.record(.featureUsed(.dispatch))
        await client.setEnabled(false)
        XCTAssertEqual(store.consent?.enabled, false)
        XCTAssertEqual(store.consent?.installId, firstId)
        await client.record(.featureUsed(.dispatch))
        await client.flush()
        XCTAssertEqual(transport.sendCount, sentBefore, "turning off drops what was spooled")
        await client.setEnabled(true)
        XCTAssertNotEqual(store.consent?.installId, firstId)
        XCTAssertNotNil(store.consent?.noticeShownAt)
    }

    func testDebugPrintingNeverSends() async {
        let printed = LockedLines()
        // A build that may not send never creates the record, so this one already exists.
        let store = MemoryConsentStore(.loaded(TelemetryConsent.fresh(now: now)))
        let transport = RecordingTransport()
        let common = TelemetryCommon(app: .vaporMac, appVersion: "0.14.3", build: "46", channel: .dev, os: "macos",
                                     osVersion: "27.2", arch: "aarch64", installMethod: .dmg)
        let client = TelemetryClient(common: common, consentStore: store, defaultsSuite: UUID().uuidString,
                                     environment: TelemetryEnvironment(variables: ["VAPOR_TELEMETRY_DEBUG": "1"], isOfficialBuild: false,
                                                                       managedDisabled: false),
                                     transport: transport, spoolURL: nil, updateMethod: .sparkle, flushDelay: .seconds(3600),
                                     log: { printed.append($0) })
        await client.start()
        await client.noticeShown()
        await client.record(.featureUsed(.dictation))
        await client.flush()
        XCTAssertEqual(transport.sendCount, 0)
        XCTAssertTrue(printed.lines.contains { $0.contains("\"feature_used\"") })
    }

    func testNothingIsRequestedBeforeTheNoticeNotEvenConfig() async {
        let (client, _, transport) = makeClient()
        await client.start()
        await client.flush()
        await client.awaitConfigRequest()
        XCTAssertEqual(transport.configFetchCount, 0)
        XCTAssertEqual(transport.sendCount, 0)
        await client.noticeShown()
        await client.awaitConfigRequest()
        XCTAssertEqual(transport.configFetchCount, 1)
    }

    // spec[verify telemetry.proxy.only-destination]
    func testTelemetryTransportIsIsolatedAndRejectsRedirects() throws {
        let configuration = VaporTownTelemetryTransport.configuration()
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let endpoint = VaporTownTelemetryTransport.base.appendingPathComponent("batch")
        let task = session.dataTask(with: endpoint)
        let other = try XCTUnwrap(URL(string: "https://example.invalid/"))
        let callback = LockedLines()
        for code in [301, 302, 303, 307, 308] {
            let response = try XCTUnwrap(HTTPURLResponse(url: endpoint, statusCode: code, httpVersion: nil, headerFields: nil))
            VaporTownTelemetryTransport.DenyRedirects().urlSession(session, task: task,
                willPerformHTTPRedirection: response, newRequest: URLRequest(url: other)) { redirected in
                    callback.append(redirected == nil ? "denied" : "followed")
                }
        }
        XCTAssertEqual(callback.lines, Array(repeating: "denied", count: 5))
    }

    // spec[verify telemetry.consent.remote-off]
    func testMalformedConfigCannotLiftAStop() {
        func decode(_ text: String) -> TelemetryRemoteConfig? {
            VaporTownTelemetryTransport.decodeConfig(Data(text.utf8))
        }
        for invalid in ["{}", "[]", #"{"enabled":false}"#, #"{"sampleRate":1}"#,
                        #"{"enabled":1,"sampleRate":1}"#, #"{"enabled":true,"sampleRate":-1}"#,
                        #"{"enabled":true,"sampleRate":1.1}"#, #"{"enabled":true,"sampleRate":null}"#,
                        String(repeating: " ", count: 16_384) + #"{"enabled":true,"sampleRate":1}"#] {
            XCTAssertNil(decode(invalid))
        }
        XCTAssertEqual(decode(#"{"enabled":true,"sampleRate":1.0,"minVersion":{}}"#), .init(enabled: true, sampleRate: 1))
        XCTAssertEqual(decode(#"{"enabled":false,"sampleRate":0}"#), .init(enabled: false, sampleRate: 0))
    }

    func testManagedPolicyStopsTheNextBatchAndConfigReply() async {
        let policy = LockedLines()
        let (client, _, transport) = makeClient(managedDisable: { !policy.lines.isEmpty }, batchSize: 1)
        transport.onConfig = {
            policy.append("disabled")
            return .init(enabled: false, sampleRate: 0)
        }
        _ = await client.setEnabled(true)
        await client.awaitConfigRequest()
        await client.flush()
        let status = await client.status()
        XCTAssertEqual(status.block, .managedPolicy)
        XCTAssertEqual(transport.sendCount, 0)
        let next = LockedLines()
        let (active, _, batches) = makeClient(managedDisable: { !next.lines.isEmpty }, batchSize: 1)
        batches.onSend = { next.append("disabled") }
        _ = await active.setEnabled(true)
        await active.record(.featureUsed(.dispatch))
        await active.record(.featureUsed(.openInRex))
        await active.flush()
        XCTAssertEqual(batches.sendCount, 1)
        let remaining = await active.spooled
        XCTAssertTrue(remaining.isEmpty)
    }

    func testConfigReplyCannotCrossAnExternalReset() async {
        let (client, store, transport) = makeClient()
        let time = now
        transport.onConfig = {
            _ = try? store.update { current in
                guard case .loaded(var record) = current else { return nil }
                record.rotate(now: time)
                return record
            }
            return .init(enabled: false, sampleRate: 1)
        }
        _ = await client.setEnabled(true)
        await client.awaitConfigRequest()
        let status = await client.status()
        XCTAssertNil(status.block)
    }

    func testTurningOnInSettingsCountsTheInstallOnce() async {
        let (client, _, transport) = makeClient()
        await client.start()
        await client.setEnabled(true)
        await client.flush()
        await client.setEnabled(false)
        await client.setEnabled(true)
        await client.noticeShown()
        await client.flush()
        XCTAssertEqual(transport.events.filter { $0["event"] as? String == "install_first_run" }.count, 1)
    }

    func testTurningOffBetweenBatchesDropsTheRest() async {
        // No start(): its immediate flush would send while events are still being recorded.
        let (client, store, transport) = makeClient(batchSize: 4)
        await client.setEnabled(true)
        for _ in 0..<9 { await client.record(.featureUsed(.dispatch)) }
        let spooled = await client.spooled.count
        XCTAssertGreaterThan(spooled, 4)
        let time = now
        transport.onSend = { _ = try? store.update { current in
            guard case .loaded(var record) = current else { return nil }
            record.disable(now: time)
            return record
        } }
        await client.flush()
        XCTAssertEqual(transport.sendCount, 1, "the second batch is not sent once the record says off")
        let left = await client.spooled
        XCTAssertTrue(left.isEmpty)
    }

    func testUnreadableRecordStaysOffUntilAnExplicitEnable() async {
        let store = MemoryConsentStore(.unreadable)
        let (client, _, transport) = makeClient(store: store)
        let status = await client.start()
        XCTAssertEqual(status.block, .unreadableConsent)
        await client.setEnabled(false)
        XCTAssertEqual(store.load(), .unreadable, "turning off does not replace it")
        await client.record(.featureUsed(.dispatch))
        await client.flush()
        XCTAssertEqual(transport.sendCount, 0)
        let enabled = await client.setEnabled(true)
        XCTAssertNil(enabled.block)
        XCTAssertEqual(store.consent?.enabled, true)
    }

    // spec[verify telemetry.consent.overrides+2]
    func testDoNotTrackSuppressesAllFeaturesAndConfigEvenAfterNotice() async {
        for flags in [["DO_NOT_TRACK": "1"], ["DO_NOT_TRACK": "yes", "VAPOR_TELEMETRY_DEBUG": "1"],
                      ["VAPOR_TELEMETRY_DISABLED": "true"], ["CI": ""]] {
            let suite = "telemetry-dnt-" + UUID().uuidString
            let (previous, store, _) = makeClient(version: "0.14.1", defaults: suite)
            _ = await previous.setEnabled(true)
            await previous.awaitConfigRequest()
            await previous.flush()
            let old = await previous.status()
            let env = TelemetryEnvironment(variables: flags, isOfficialBuild: true, managedDisabled: false)
            let (client, _, transport) = makeClient(store: store, environment: env, defaults: suite)
            await client.start()
            let status = await client.becameActive()
            XCTAssertNotNil(status.block)
            for feature in TelemetryFeature.allCases {
                await client.recordFeature(feature, since: old)
                await client.recordFeature(feature, since: status)
                await client.record(.featureUsed(feature))
            }
            await client.awaitConfigRequest()
            await client.flush()
            let remaining = await client.spooled
            XCTAssertTrue(remaining.isEmpty)
            XCTAssertEqual(transport.configFetchCount, 0)
            XCTAssertEqual(transport.sendCount, 0)
        }
    }

    func testOverriddenRunsNeverCreateTheRecord() async {
        let store = MemoryConsentStore()
        let (client, _, _) = makeClient(store: store, environment: TelemetryEnvironment(
            variables: ["DO_NOT_TRACK": "1"], isOfficialBuild: true, managedDisabled: false))
        let status = await client.start()
        XCTAssertEqual(status.block, .doNotTrack)
        XCTAssertEqual(store.load(), .missing)
    }

    // MARK: Identity

    func testIdentifyOnceWithUserIdThenSignOutRotatesAndGoesAnonymous() async {
        let (client, store, transport) = makeClient()
        await client.start()
        await client.noticeShown()
        let anon = store.consent!.installId
        await client.signedIn(userId: "acct_fixture", freshSignIn: true)
        await client.signedIn(userId: "acct_fixture", freshSignIn: false)
        await client.signedIn(userId: "someone@example.test", freshSignIn: true)
        await client.signedOut()
        await client.record(.featureUsed(.dispatch))
        await client.flush()
        let events = transport.events
        let names = events.compactMap { $0["event"] as? String }
        XCTAssertEqual(names.filter { $0 == "$identify" }.count, 1)
        let identify = events.first { $0["event"] as? String == "$identify" }!
        XCTAssertEqual(identify["distinct_id"] as? String, "acct_fixture")
        XCTAssertEqual((identify["properties"] as? [String: Any])?["$anon_distinct_id"] as? String, anon)
        let signedOut = events.first { $0["event"] as? String == "account_signed_out" }!
        XCTAssertEqual(signedOut["distinct_id"] as? String, "acct_fixture")
        XCTAssertEqual((signedOut["properties"] as? [String: Any])?["$process_person_profile"] as? Bool, true)
        let last = events.last!
        XCTAssertEqual(last["event"] as? String, "feature_used")
        XCTAssertEqual(last["distinct_id"] as? String, store.consent?.installId)
        XCTAssertNotEqual(store.consent?.installId, anon)
        XCTAssertEqual((last["properties"] as? [String: Any])?["$process_person_profile"] as? Bool, false)
        XCTAssertFalse(String(describing: events).contains("@"), "no e-mail address is ever sent")
    }

    func testPhoneInstallMethodRequiresKnownReceipt() {
        XCTAssertEqual(TelemetryInstallMethod.phone(receipt: "receipt"), .appstore)
        XCTAssertEqual(TelemetryInstallMethod.phone(receipt: "sandboxReceipt"), .testflight)
        XCTAssertEqual(TelemetryInstallMethod.phone(receipt: nil), .unknown)
        XCTAssertEqual(TelemetryInstallMethod.phone(receipt: "other"), .unknown)
    }

    func testRelaunchRollbackAndUnknownVersionDoNotCountAsUpdates() async {
        let defaults = "telemetry-tests-" + UUID().uuidString
        let store = MemoryConsentStore()
        for version in ["0.14.10", "0.14.10", "0.14.9", "0.14.10", "unknown", "0.14.11"] {
            let (client, _, transport) = makeClient(store: store, version: version, defaults: defaults)
            await client.start()
            await client.noticeShown()
            await client.flush()
            XCTAssertFalse(transport.events.contains { $0["event"] as? String == "update_applied" })
        }
    }

    // spec[verify telemetry.identity.re-enable-rotates]
    func testVersionHistoryCannotSpanAnOptOutOverrideOrReset() async throws {
        for action in ["disable", "reset", "override", "notice"] {
            let suite = "telemetry-version-tests-" + UUID().uuidString
            let (first, store, _) = makeClient(version: "0.13.0", defaults: suite)
            await first.start()
            if action != "notice" { await first.noticeShown() }
            await first.awaitConfigRequest()
            await first.flush()
            if action == "disable" { _ = await first.setEnabled(false) }
            if action == "reset" || action == "disable" {
                _ = try store.update { current in
                    guard case .loaded(var record) = current else { return nil }
                    if action == "reset" { record.rotate(now: now) } else { record.enable(now: now) }
                    return record
                }
            }
            if action == "override" {
                let disabled = TelemetryEnvironment(variables: ["DO_NOT_TRACK": "1"], isOfficialBuild: true, managedDisabled: false)
                let (hidden, _, _) = makeClient(store: store, environment: disabled, version: "0.14.0", defaults: suite)
                await hidden.start()
                await hidden.flush()
            }
            let (next, _, transport) = makeClient(store: store, version: "0.15.0", defaults: suite)
            await next.start()
            await next.noticeShown()
            await next.flush()
            XCTAssertFalse(transport.events.contains { $0["event"] as? String == "update_applied" }, action)
            let (later, _, accepted) = makeClient(store: store, version: "0.16.0", defaults: suite)
            await later.start()
            await later.flush()
            XCTAssertEqual(accepted.events.filter { $0["event"] as? String == "update_applied" }.count, 1, action)
        }
    }

    func testAppUpdateBetweenLaunchesIsReported() async {
        let defaults = "telemetry-tests-\(UUID().uuidString)"
        let store = MemoryConsentStore()
        let (first, _, _) = makeClient(store: store, version: "0.14.2", defaults: defaults)
        await first.start()
        await first.noticeShown()
        let transport = RecordingTransport()
        let (second, _, _) = makeClient(store: store, transport: transport, version: "0.14.3", defaults: defaults)
        await second.start()
        await second.flush()
        XCTAssertFalse(transport.events.contains { $0["event"] as? String == "app_daily_active" })
        let applied = transport.events.first { $0["event"] as? String == "update_applied" }
        let properties = applied?["properties"] as? [String: Any]
        XCTAssertEqual(properties?["from_version"] as? String, "0.14.2")
        XCTAssertEqual(properties?["to_version"] as? String, "0.14.3")
        XCTAssertEqual(properties?["method"] as? String, "sparkle")
    }

    // spec[verify telemetry.event.enumerated]
    func testOnlyAcceptedNewDispatchesAndNewlyVisibleWindowsCount() {
        for current in [false, true] {
            for preview in [false, true] {
                for recheck in [false, true] {
                    let event = TelemetryFeature.acceptedDispatch(current: current, preview: preview, recheck: recheck)
                    XCTAssertEqual(event, current && !preview && !recheck ? .dispatch : nil)
                }
                XCTAssertEqual(TelemetryFeature.openedWindow(wasVisible: preview, visible: current),
                               current && !preview ? .mainWindow : nil)
            }
        }
    }

    // spec[verify telemetry.identity.re-enable-rotates]
    func testDelayedActionsRequireTheSamePermissionAndAccount() async throws {
        let store = MemoryConsentStore(.loaded(.fresh(now: now)))
        let (client, _, _) = makeClient(store: store)
        let pending = await client.becameActive()
        let allowed = await client.noticeShown()
        await client.recordFeature(.dispatch, since: pending)
        await client.recordFeature(.dispatch, since: TelemetryStatus(
            enabled: true, needsNotice: false, block: nil, override: nil))
        await client.signedIn(userId: "test-account", freshSignIn: false)
        await client.recordFeature(.openInRex, since: allowed)
        let beforeReset = await client.status()
        _ = try store.update { current in
            guard case .loaded(var record) = current else { return nil }
            record.rotate(now: now)
            return record
        }
        let afterReset = await client.recordFeature(.browserOpen, since: beforeReset)
        let beforeOptOut = await client.spooled
        XCTAssertFalse(beforeOptOut.contains { $0.event == "feature_used" })
        _ = await client.setEnabled(false)
        let reenabled = await client.setEnabled(true)
        await client.recordFeature(.dictation, since: afterReset)
        await client.recordFeature(.iosPairReady, since: allowed)
        let beforeSignOut = await client.spooled
        XCTAssertFalse(beforeSignOut.contains { $0.event == "feature_used" })
        await client.signedOut()
        await client.recordFeature(.iosReplySent, since: reenabled)
        let rejected = await client.spooled
        XCTAssertFalse(rejected.contains { $0.event == "feature_used" })
        let current = await client.status()
        let outcomes: [TelemetryFeature] = [.dictation, .dispatch, .mainWindow, .browserOpen, .openInRex]
        for feature in outcomes {
            XCTAssertEqual(TelemetryEvent.featureUsed(feature).properties, ["feature": .string(feature.rawValue)])
            await client.recordFeature(feature, since: current)
        }
        let accepted = await client.spooled
        XCTAssertEqual(accepted.filter { $0.event == "feature_used" }.count, outcomes.count)
    }

    // spec[verify telemetry.event.never-content]
    func testPhoneOutcomesHaveOnlyFixedLabelsAndRetriesPreserveUUIDs() async throws {
        let outcomes = TelemetryFeature.allCases.filter { $0.rawValue.hasPrefix("ios_") }
        XCTAssertEqual(outcomes.count, 7)
        let transport = RecordingTransport()
        transport.succeeds = false
        let store = MemoryConsentStore(.loaded(.fresh(now: now)))
        let (client, _, _) = makeClient(store: store, transport: transport)
        _ = await client.becameActive()
        for feature in outcomes { await client.record(.featureUsed(feature)) }
        let beforeNotice = await client.spooled
        XCTAssertTrue(beforeNotice.isEmpty)
        await client.noticeShown()
        for feature in outcomes {
            let event = TelemetryEvent.featureUsed(feature)
            XCTAssertEqual(event.properties, ["feature": .string(feature.rawValue)])
            await client.record(event)
        }
        await client.flush()
        let pending = await client.spooled
        let features = pending.filter { $0.event == "feature_used" }
        XCTAssertEqual(features.count, outcomes.count)
        transport.succeeds = true
        await client.flush()
        let sent = transport.events.filter { $0["event"] as? String == "feature_used" }
        for item in features {
            XCTAssertEqual(sent.filter { $0["uuid"] as? String == item.uuid }.count, 2)
        }
        _ = await client.setEnabled(false)
        for feature in outcomes { await client.record(.featureUsed(feature)) }
        let afterDisable = await client.spooled
        XCTAssertTrue(afterDisable.isEmpty)
    }

    // spec[verify telemetry.identity.re-enable-rotates]
    func testResetRetiresAnonymousAndIdentifiedRowsBeforeRetry() async throws {
        let store = MemoryConsentStore(.loaded(.fresh(now: now)))
        let transport = RecordingTransport()
        transport.succeeds = false
        let (client, _, _) = makeClient(store: store, transport: transport)
        await client.noticeShown()
        await client.signedIn(userId: "signed-in", freshSignIn: true)
        await client.record(.featureUsed(.iosPairReady))
        await client.flush()
        let pending = await client.spooled
        XCTAssertTrue(pending.contains { $0.distinctId == "signed-in" })
        _ = try store.update { current in
            guard case .loaded(var record) = current else { return nil }
            record.rotate(now: now)
            return record
        }
        transport.succeeds = true
        await client.flush()
        let retired = await client.spooled
        XCTAssertTrue(retired.isEmpty)
        XCTAssertEqual(transport.sendCount, 1)
    }

    func testSignOutWithFailedRotationBlocksTheOldInstallAcrossRestarts() async throws {
        let store = MemoryConsentStore(.loaded(.fresh(now: now)))
        let suite = UUID().uuidString
        let (client, _, _) = makeClient(store: store, defaults: suite)
        await client.noticeShown()
        await client.signedIn(userId: "previous", freshSignIn: true)
        store.rejectWrites = true
        await client.signedOut()
        await client.record(.featureUsed(.iosReplySent))
        let afterSignOut = await client.spooled
        XCTAssertTrue(afterSignOut.isEmpty)
        let (restart, _, _) = makeClient(store: store, defaults: suite)
        let blocked = await restart.becameActive()
        XCTAssertNotNil(blocked.block)
        let prior = store.consent?.installId
        store.rejectWrites = false
        let permitted = await restart.setEnabled(true)
        XCTAssertNil(permitted.block)
        XCTAssertNotEqual(store.consent?.installId, prior)
    }

    func testFailedDisableAndUnreadableSignOutCannotSilentlyResume() async throws {
        for signingOut in [false, true] {
            let suite = UUID().uuidString
            let store = MemoryConsentStore(.loaded(.fresh(now: now)))
            let (client, _, _) = makeClient(store: store, defaults: suite)
            await client.noticeShown()
            let first = try XCTUnwrap(store.consent?.installId)
            if signingOut {
                await client.signedIn(userId: "previous", freshSignIn: true)
                store.unreadable = true
                _ = await client.becameActive()
                await client.signedOut()
                store.unreadable = false
            } else {
                await client.signedIn(userId: "previous", freshSignIn: true)
                store.rejectWrites = true
                await client.setEnabled(false)
                store.rejectWrites = false
                await client.signedOut()
            }
            let active = await client.becameActive()
            XCTAssertNotNil(active.block)
            let (restart, _, transport) = makeClient(store: store, defaults: suite)
            let restored = await restart.becameActive()
            XCTAssertNotNil(restored.block)
            await restart.record(.featureUsed(.iosReplySent))
            await restart.flush()
            XCTAssertEqual(transport.sendCount, 0)
            let choice = await restart.setEnabled(true)
            XCTAssertNil(choice.block)
            XCTAssertNotEqual(store.consent?.installId, first)
        }
    }

    func testStaleAccountLookupCannotIdentifyAFreshChoiceOrAccount() async {
        for transition in 0...3 {
            let store = MemoryConsentStore(.loaded(.fresh(now: now)))
            let (client, _, _) = makeClient(store: store)
            await client.noticeShown()
            await client.learnUserId {
                switch transition {
                case 0: await client.signedOut()
                case 1: await client.signedIn(userId: "replacement", freshSignIn: true)
                case 2:
                    await client.setEnabled(false)
                    await client.setEnabled(true)
                default: break
                }
                return "initial"
            }
            let account = await client.signedInUserId
            let expected: String? = transition == 3 ? "initial" : (transition == 1 ? "replacement" : nil)
            XCTAssertEqual(account, expected)
        }
    }

    func testSpoolGenerationSurvivesRestartButStaysOffWire() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let suite = UUID().uuidString
        let store = MemoryConsentStore(.loaded(.fresh(now: now)))
        let (first, _, _) = makeClient(store: store, defaults: suite, spool: file)
        await first.noticeShown()
        await first.record(.featureUsed(.iosReplyUnknown))
        let written = await first.spooled
        let (restart, _, _) = makeClient(store: store, defaults: suite, spool: file)
        let restored = await restart.spooled
        XCTAssertEqual(restored, written)
        let body = try TelemetryEnvelope.batchBody(restored)
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("generation"))
        _ = try store.update { current in
            guard case .loaded(var record) = current else { return nil }
            record.rotate(now: now)
            return record
        }
        let (afterReset, _, transport) = makeClient(store: store, defaults: suite, spool: file)
        await afterReset.flush()
        XCTAssertEqual(transport.sendCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testFirstConfirmedListAfterReconnectEmitsOnce() {
        var recovery = PhoneRecovery()
        XCTAssertNil(recovery.confirmedList())
        recovery.interrupted()
        recovery.interrupted()
        XCTAssertEqual(recovery.confirmedList(), .iosRecovered)
        XCTAssertNil(recovery.confirmedList())
        recovery.interrupted()
        recovery = PhoneRecovery()
        XCTAssertNil(recovery.confirmedList())
    }

    func testFailedSendsRetryThenDrop() async {
        let transport = RecordingTransport()
        transport.succeeds = false
        let (client, _, _) = makeClient(transport: transport)
        await client.start()
        await client.noticeShown()
        for _ in 0..<5 { await client.flush() }
        XCTAssertEqual(transport.sendCount, TelemetryClient.maxAttempts)
        let remaining = await client.spooled
        XCTAssertTrue(remaining.isEmpty)
    }

    // MARK: Allowlist conformance (C2)

    func testEveryEventIsOnTheAllowlistWithOnlyAllowedProperties() throws {
        let exception = TelemetryException(type: "EXC_BAD_ACCESS / SIGSEGV", value: "boom", frames: [], handled: false,
                                           crashAppVersion: "0.14.3")
        let events: [TelemetryEvent] = [.installFirstRun, .appDailyActive, .accountSignedIn, .accountSignedOut,
                                        .identify(anonDistinctId: "x"), .exception(exception)]
            + TelemetryFeature.allCases.map { .featureUsed($0) }
            + TelemetryUpdateCheckResult.allCases.map { .updateChecked($0) }
            + TelemetryInstallMethod.allCases.map { .updateApplied(from: "0.1.0", to: "/secret/path", method: $0) }
        let common = TelemetryCommon(app: .vaporIOS, appVersion: "0.14.3", build: "46", channel: .stable, os: "ios",
                                     osVersion: "27.2", arch: "aarch64", installMethod: .appstore)
        for event in events {
            XCTAssertTrue(TelemetryEvent.allowedNames.contains(event.name), event.name)
            let allowed = try XCTUnwrap(TelemetryEvent.allowedProperties[event.name], event.name)
            let envelope = TelemetryEnvelope(event: event, distinctId: "d", common: common, identified: false, at: now)
            XCTAssertTrue(Set(envelope.properties.keys).isSubset(of: allowed.union(TelemetryCommon.keys)), event.name)
            for (key, value) in event.properties where key != "$exception_list" {
                if case .string(let text) = value { XCTAssertFalse(text.contains("/"), "\(event.name).\(key)") }
            }
        }
        let body = try TelemetryEnvelope.batchBody([TelemetryEnvelope(event: .appDailyActive, distinctId: "d", common: common,
                                                                      identified: false, at: now)])
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let event = try XCTUnwrap((wire["batch"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(event.keys), ["event", "distinct_id", "uuid", "timestamp", "properties"])
        XCTAssertEqual(event["timestamp"] as? String, "2025-12-06T05:46:40.000Z")
        let fraction = Date(timeIntervalSince1970: 0.125)
        XCTAssertEqual(TelemetryConsent.rfc3339(fraction), "1970-01-01T00:00:00.125Z")
        XCTAssertEqual(TelemetryConsent.date(fromRFC3339: "1970-01-01T00:00:00.125Z"), fraction)
        XCTAssertNil(TelemetryConsent.date(fromRFC3339: "invalid"))
        XCTAssertEqual(TelemetryConsent.rfc3339(now), "2025-12-06T05:46:40.000Z")
        XCTAssertEqual((event["properties"] as? [String: Any])?["app"] as? String, "vapor-ios")
        XCTAssertEqual((event["properties"] as? [String: Any])?["schema_v"] as? Int, 1)
    }

    /// FlightRecorder stays on the Mac: no telemetry source refers to it.
    func testTelemetryNeverReadsTheFlightRecorder() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/VaporMacCore/Telemetry")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("FlightRecorder") || text.contains("FlightEvent"), file.lastPathComponent)
        }
    }

    // MARK: Scrubber

    func testScrubberRemovesPersonalDataAndSecrets() {
        let home = "/" + "Users/alice/Projects/app/main.swift"
        let raw = """
        open \(home) failed for alice@example.com with Bearer abc.def-123 \
        key sk-ant-api03-abcdefghijk jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.c2lnbmF0dXJl \
        url https://bob:hunter2@vapor.town/x?token=vpt_123&password=pw aws AKIAABCDEFGHIJKLMNOP \
        home /home/bob/.config and /private/var/x
        """
        let scrubbed = TelemetryScrubber.scrub(raw)
        for secret in ["alice", "bob", "hunter2", "abc.def-123", "abcdefghijk", "eyJhbGci", "vpt_123", "=pw", "AKIAABCDEFGHIJKLMNOP",
                       "vapor.town", "Projects", "private", "/"] {
            XCTAssertFalse(scrubbed.contains(secret), secret)
        }
        XCTAssertTrue(scrubbed.hasPrefix("open [path] failed for <email> with Bearer <redacted>"), scrubbed)
        XCTAssertTrue(scrubbed.contains("url [url] aws <aws-key>"), scrubbed)
        XCTAssertEqual(TelemetryScrubber.scrub("see ~/notes.txt and file:///tmp/x"), "see [path] and [url]")
        XCTAssertEqual(TelemetryScrubber.scrub("EXC_BAD_ACCESS / SIGSEGV"), "EXC_BAD_ACCESS / SIGSEGV")
        XCTAssertLessThanOrEqual(TelemetryScrubber.scrub(String(repeating: "é", count: 2000)).utf8.count, 1024)
    }

    func testMetricKitTreeBecomesScrubbedInnermostFirstFrames() throws {
        let json = """
        {"callStackPerThread":true,"callStacks":[
          {"threadAttributed":false,"callStackRootFrames":[{"binaryName":"other","offsetIntoBinaryTextSegment":1}]},
          {"threadAttributed":true,"callStackRootFrames":[
            {"binaryName":"libsystem_kernel.dylib","binaryUUID":"7D3E1E8C-0B5D-3A3B-9C0E-1A2B3C4D5E6F","offsetIntoBinaryTextSegment":4096,
             "subFrames":[{"binaryName":"Vapor","offsetIntoBinaryTextSegment":8192,"subFrames":[{"binaryName":"dyld","offsetIntoBinaryTextSegment":16}]}]}]}]}
        """
        let frames = CrashReport.frames(callStackTreeJSON: Data(json.utf8), appModules: ["Vapor"])
        XCTAssertEqual(frames.map(\.module), ["libsystem_kernel.dylib", "Vapor", "dyld"])
        XCTAssertEqual(frames.map(\.inApp), [false, true, false])
        XCTAssertEqual(frames[1].offset, 8192)
        let exception = CrashReport.crash(frames: frames, exceptionType: 1, signal: 11, objcExceptionName: nil,
                                          objcFormatString: nil, appVersion: "0.14.3")
        XCTAssertEqual(exception.type, "EXC_BAD_ACCESS / SIGSEGV")
        XCTAssertEqual(exception.value, "", "no free-form text for a signal crash")
        let objc = CrashReport.crash(frames: frames, exceptionType: 10, signal: 6, objcExceptionName: "NSRangeException",
                                     objcFormatString: "*** index %lu beyond bounds [0 .. %lu]", appVersion: "0.14.3")
        XCTAssertEqual(objc.type, "NSRangeException")
        XCTAssertEqual(objc.value, "*** index %lu beyond bounds [0 .. %lu]")
        XCTAssertEqual(exception.fingerprint.count, 32)
        let properties = TelemetryEvent.exception(exception).properties
        XCTAssertEqual(properties["handled"], .bool(false))
        XCTAssertEqual(properties["crash_app_version"], .string("0.14.3"))
    }

    func testExceptionMarkerParsesSymbolsAndIsReportedOnce() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("marker-\(UUID().uuidString).json")
        ExceptionMarker(name: "NSInvalidArgumentException", symbols: ["0   CoreFoundation   0x0000000180a1b2c3 __exceptionPreprocess + 164",
                                  "1   Vapor   0x0000000100a1b2c3 $s5Vapor3fooyyF + 12"],
                        appVersion: "0.14.3", at: now).write(to: url)
        let marker = try XCTUnwrap(ExceptionMarker.take(from: url))
        XCTAssertNil(ExceptionMarker.take(from: url))
        let exception = marker.exception(appModules: ["Vapor"])
        XCTAssertEqual(exception.value, "", "the composed reason is never kept")
        XCTAssertEqual(exception.frames.map(\.function), ["__exceptionPreprocess", "$s5Vapor3fooyyF"])
        XCTAssertEqual(exception.frames.map(\.inApp), [false, true])
    }

    func testConsentFileRoundTripsWithNullNoticeAndPrivateMode() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = TelemetryConsentFile.defaultURL(environment: ["XDG_CONFIG_HOME": root.path], home: root)
        XCTAssertEqual(url.path, root.appendingPathComponent("vapor/telemetry.json").path)
        let file = TelemetryConsentFile(url: url)
        XCTAssertEqual(file.load(), .missing)
        let created = try XCTUnwrap(file.loadOrCreate(now: now))
        XCTAssertEqual(file.load(), .loaded(created))
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("\"notice_shown_at\" : null"))
        XCTAssertEqual(created.salt.count, 64)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("vapor/telemetry.lock").path))
        try Data(#"{"schema":1,"install_id":"x"}"#.utf8).write(to: url)
        XCTAssertEqual(file.load(), .unreadable, "a record without enabled and salt is unreadable")
        XCTAssertNil(file.loadOrCreate(now: now))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), #"{"schema":1,"install_id":"x"}"#, "never overwritten")
    }

    func testSha256KnownAnswer() {
        XCTAssertEqual(TelemetryHash.hex(TelemetryHash.sha256(Array("abc".utf8))),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(TelemetryHash.hex(TelemetryHash.sha256([])),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        // This message needs a second block for its padding and length.
        let padded = Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)
        XCTAssertEqual(TelemetryHash.hex(TelemetryHash.sha256(padded)),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        XCTAssertEqual(TelemetryHash.hex([0, 1, 15, 16, 127, 128, 255]), "00010f107f80ff")
    }
}

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ line: String) { lock.withLock { stored.append(line) } }
    var lines: [String] { lock.withLock { stored } }
}
