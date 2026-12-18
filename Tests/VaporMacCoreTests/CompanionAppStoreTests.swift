// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class CompanionAppStoreTests: XCTestCase {
    // spec[verify approval-request.left-needs-you]
    func testOnlyCurrentSessionRequestsReachTheBadgeAndNeedsYouSection() {
        func row(_ host: String, _ state: TaskState = .waiting) -> TaskRecord {
            TaskRecord(id: "same", prompt: "", title: "", provider: .codex, cwd: "",
                       project: "fixture", rexSession: "", state: state, headline: "",
                       createdAtSecs: 1, updatedAtSecs: 2, hostId: host,
                       attention: .init(kind: .permission, message: "Allow?", sinceSecs: 2))
        }
        let online = HostSummary(hostId: "studio", name: "Studio", online: true, lastSeenSecs: 2,
                                 projectCount: 1, activeTasks: 1)
        let offline = HostSummary(hostId: "air", name: "Air", online: false, lastSeenSecs: 1,
                                  projectCount: 1, activeTasks: 1)
        let live = row("studio"), saved = row("air"), done = row("retired", .exited)
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), tasks: [saved, live, done],
                              hosts: [online, offline])
        var groups = TaskGroups()
        groups.needsYou = [saved, live]
        groups.done = [done]
        let mixed = CompanionSessionActivity(state, hasSessionList: true)
        XCTAssertEqual(mixed.counts.sessions, 1)
        XCTAssertEqual(mixed.counts.needsYou, 1)
        let sections = mixed.sections(groups)
        XCTAssertEqual(sections.map(\.id), [.needsYou, nil, .done])
        XCTAssertEqual(sections.map(\.rows), [[live], [saved], [done]])
        state.selectedHostId = "air"
        XCTAssertEqual(CompanionSessionActivity(state, hasSessionList: true).counts.needsYou, 0)
        state.selectedHostId = nil
        func expectPaused(_ activity: CompanionSessionActivity) {
            XCTAssertEqual(activity.counts.sessions, 0)
            XCTAssertEqual(activity.counts.needsYou, 0)
            XCTAssertEqual(activity.sections(groups).map(\.rows), [[saved, live], [done]])
            XCTAssertEqual(activity.sections(groups).first?.title, "Updates paused")
        }
        expectPaused(CompanionSessionActivity(state, hasSessionList: false))
        state.connection = .reconnecting(attempt: 1, nextRetrySecs: 1)
        expectPaused(CompanionSessionActivity(state, hasSessionList: true))
        state.connection = .connected(hasInitialSnapshot: true)
        state.hosts.append(online)
        expectPaused(CompanionSessionActivity(state, hasSessionList: true))
        state.hosts.removeLast()
        XCTAssertEqual(CompanionSessionActivity(state, hasSessionList: true).counts.needsYou, 1)
    }

    // spec[verify ui.empty.next-action]
    func testCloudRelayOnlyReopensOnConfirmedAccess() throws {
        var check = CompanionAccessCheck()
        for json in [
            #"{"subscription_required":false}"#,
            #"{"plan":"free","active":true,"subscription_required":false}"#,
            #"{"plan":"pro","active":false,"subscription_required":false}"#,
            #"{"plan":"pro","active":true,"subscription_required":true}"#,
        ] {
            let status = try JSONDecoder().decode(CloudBillingStatus.self, from: Data(json.utf8))
            let id = try XCTUnwrap(check.begin())
            XCTAssertEqual(check.finish(id, status: status, blocked: true), .deny)
            XCTAssertEqual(check.phase, .denied)
        }

        // The server includes trials and grace periods in active.
        for raw in ["trialing", "past_due", "active"] {
            let json = #"{"plan":"pro","active":true,"status":"\#(raw)"}"#
            let status = try JSONDecoder().decode(CloudBillingStatus.self, from: Data(json.utf8))
            let id = try XCTUnwrap(check.begin())
            XCTAssertEqual(check.finish(id, status: status, blocked: true), .reconnect)
            XCTAssertEqual(check.phase, .idle)
            XCTAssertNil(check.finish(id, status: status, blocked: true))
            let repeatID = try XCTUnwrap(check.begin())
            XCTAssertEqual(check.finish(repeatID, status: status, blocked: false), .keepConnection)
        }
    }

    // spec[verify ui.empty.next-action]
    func testAccessRetryIgnoresOldDeviceRepliesAndEarlierChecksAfterRelayDenial() throws {
        var check = CompanionAccessCheck()
        let granted = CloudBillingStatus(plan: "pro", active: true)
        let original = try XCTUnwrap(check.begin())
        XCTAssertNil(check.begin(), "Foreground and a tap must share one request.")
        check.deny()
        XCTAssertNil(check.finish(original, status: granted, blocked: true))
        let oldPairing = try XCTUnwrap(check.begin())
        check = CompanionAccessCheck()
        let current = try XCTUnwrap(check.begin())
        XCTAssertNil(check.finish(oldPairing, status: granted, blocked: true))
        XCTAssertFalse(check.fail(oldPairing), "An obsolete 401 cannot end a different pairing.")
        XCTAssertEqual(check.phase, .checking)
        XCTAssertTrue(check.fail(current))
        XCTAssertEqual(check.phase, .unavailable)
        XCTAssertNil(check.finish(current, status: granted, blocked: true))
        let retry = try XCTUnwrap(check.begin())
        XCTAssertEqual(check.finish(retry, status: granted, blocked: true), .reconnect)
    }

    // spec[verify ui.empty.next-action]
    func testEmptyListsWaitForAccessAndAFullSnapshotBeforeOnboarding() {
        XCTAssertEqual(CompanionStorePolicy.noMacsTitle, "No computers connected yet")
        XCTAssertTrue(CompanionStorePolicy.noMacsMessage.contains("Mac or Linux computer"))
        XCTAssertTrue(CompanionStorePolicy.noMacsMessage.contains("same Vapor login on both devices"))
        var state = PoolState()
        for connection in [ConnectionState.connecting, .connected(hasInitialSnapshot: false),
                           .reconnecting(attempt: 1, nextRetrySecs: 4)] {
            state.connection = connection
            XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions), .syncing)
        }
        state.connection = .disconnected
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .pool), .disconnected)
        state.subscriptionRequired = true
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions), .accessRequired)
        state.subscriptionRequired = false
        state.connection = .connected(hasInitialSnapshot: true)
        for list in CompanionListPlaceholder.List.allCases {
            XCTAssertEqual(CompanionListPlaceholder(state: state, list: list), .unpaired)
        }
    }

    // spec[verify ui.empty.next-action]
    func testCachedOnlineFlagCannotAuthorizeSendingOrRefreshingQuotas() {
        let online = HostSummary(hostId: "studio", name: "Studio", online: true, lastSeenSecs: 1,
                                 projectCount: 0, activeTasks: 0)
        var state = PoolState(hosts: [online])
        for connection in [ConnectionState.disconnected, .connecting, .reconnecting(attempt: 1, nextRetrySecs: 4),
                           .connected(hasInitialSnapshot: false), .connected(hasInitialSnapshot: true), .disconnected] {
            state.connection = connection
            let ready = connection == .connected(hasInitialSnapshot: true)
            XCTAssertEqual(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: online.hostId), ready)
            XCTAssertEqual(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: nil), ready)
        }
    }

    func testEmptySessionsAndPoolReflectTheSelectedMacAndArchivedWork() {
        let offline = HostSummary(hostId: "studio", name: "Studio", online: false, lastSeenSecs: 1,
                                  projectCount: 1, activeTasks: 0)
        let online = HostSummary(hostId: "air", name: "Air", online: true, lastSeenSecs: 2,
                                 projectCount: 0, activeTasks: 0)
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [offline])
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions), .offline(canSwitch: false))
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .pool), .offline(canSwitch: false))
        state.hosts.append(online)
        state.selectedHostId = offline.hostId
        XCTAssertFalse(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: offline.hostId))
        XCTAssertFalse(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: "removed"))
        XCTAssertTrue(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: nil))
        XCTAssertTrue(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: online.hostId))
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions), .offline(canSwitch: true))
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .pool), .offline(canSwitch: true))
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions, hasArchive: true), .archived)
        state.selectedHostId = "removed"
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions), .offline(canSwitch: true))
        state.selectedHostId = online.hostId
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions), .emptySessions)
        state.selectedHostId = nil
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .pool), .emptyPool)
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions, hasArchive: true), .archived)
        state.subscriptionRequired = true
        XCTAssertFalse(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: online.hostId))
    }

    // spec[verify ui.empty.next-action]
    func testSendAndProbeRequireOneExactMacForEachDestination() {
        func mac(_ id: String, online: Bool = true) -> HostSummary {
            HostSummary(hostId: id, name: "Work", online: online, lastSeenSecs: 2, projectCount: 0, activeTasks: 0)
        }
        let first = "café", other = "cafe\u{301}"
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [mac(first), mac(other, online: false)])
        func ready(_ id: String?) -> Bool {
            CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: id)
        }
        XCTAssertTrue(ready(first))
        XCTAssertFalse(ready(other))
        XCTAssertTrue(ready(nil))
        state.hosts = [mac(first), mac(first, online: false)]
        XCTAssertFalse(ready(first))
        XCTAssertFalse(ready(nil))
        state.hosts = [mac("")]
        XCTAssertFalse(ready(""))
        XCTAssertFalse(ready(nil))
        state.hosts = [mac(first), mac(other), mac(other)]
        XCTAssertTrue(ready(first))
        XCTAssertFalse(ready(other))
        XCTAssertFalse(ready(nil), "Automatic routing needs a complete list.")
    }

    // spec[verify ui.action.primary]
    func testLaunchAcknowledgementCannotRestoreSessionsAfterAccessChanges() throws {
        let host = HostSummary(hostId: "studio", name: "Studio", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        let initial = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [host])
        let visit = UUID()
        let launch = try XCTUnwrap(CompanionLaunchTarget(host: nil, state: initial, visit: visit))
        XCTAssertEqual(launch.host, host.hostId)
        let response = launchReply(host: nil) // Older v1 replies can omit the explicitly selected Mac.
        var state = initial
        launch.publish(response, to: &state, visit: visit, nowSecs: 1)
        XCTAssertEqual(state.tasks.map(\.hostId), [host.hostId])
        PoolReducer.markSubscriptionRequired(state: &state)
        launch.publish(response, to: &state, visit: visit, nowSecs: 2)
        XCTAssertTrue(state.tasks.isEmpty)
        XCTAssertNil(CompanionLaunchTarget(host: host.hostId, state: state, visit: visit))

        state = initial
        let restored = UUID()
        XCTAssertFalse(launch.current(in: state, visit: restored))
        launch.publish(response, to: &state, visit: restored, nowSecs: 3)
        XCTAssertTrue(state.tasks.isEmpty, "The same Mac after reconnect needs its own session list.")
        PoolReducer.markDisconnected(state: &state)
        launch.publish(response, to: &state, visit: visit, nowSecs: 4)
        XCTAssertTrue(state.tasks.isEmpty)
    }

    func testLaunchUsesOneCurrentExactMacOrWaitsForTheSessionList() throws {
        func mac(_ id: String, online: Bool = true) -> HostSummary {
            HostSummary(hostId: id, name: "Work", online: online, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        }
        let first = "café", second = "cafe\u{301}", visit = UUID()
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [mac(first), mac(second)])
        let auto = try XCTUnwrap(CompanionLaunchTarget(host: nil, state: state, visit: visit))
        let chosen = try XCTUnwrap(CompanionLaunchTarget(host: first, state: state, visit: visit))
        XCTAssertNil(auto.host)
        chosen.publish(launchReply(host: second), to: &state, visit: visit, nowSecs: 1)
        for id in [nil, "", "absent"] {
            auto.publish(launchReply(host: id), to: &state, visit: visit, nowSecs: 2)
        }
        for replacement in [[mac(first, online: false), mac(second)], [mac(first), mac(first)], [mac(second)]] {
            state.hosts = replacement
            chosen.publish(launchReply(host: first), to: &state, visit: visit, nowSecs: 3)
            auto.publish(launchReply(host: first), to: &state, visit: visit, nowSecs: 4)
        }
        XCTAssertTrue(state.tasks.isEmpty)
        state.hosts = [mac(first), mac(second)]
        auto.publish(launchReply(host: second), to: &state, visit: visit, nowSecs: 5)
        XCTAssertEqual(state.tasks.count, 1)
        XCTAssertTrue(SessionIdentity.same(state.tasks.first?.hostId, second))
    }

    private func launchReply(host: String?) -> DispatchResponse {
        DispatchResponse(task: TaskRecord(id: "session", prompt: "Review", title: "", provider: .codex, cwd: "", project: "",
                                          rexSession: "", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 1, hostId: host))
    }

    // spec[verify ui.empty.next-action]
    func testPushRegistrationBelongsToTheLatestRequestAndAccessVisit() throws {
        var check = CompanionAccessCheck()
        let pro = CloudBillingStatus(plan: "pro", active: true)
        let denied = VaporClient.classifyHTTPError(statusCode: 402, data: Data())
        let first = check.beginPushRegistration()
        let plan = try XCTUnwrap(check.begin())
        XCTAssertEqual(check.finish(plan, status: pro, blocked: false), .keepConnection)
        let second = check.beginPushRegistration()
        XCTAssertTrue(check.finishPushRegistration(second))
        XCTAssertEqual(CompanionStorePolicy.accessFailure(denied, current: check.finishPushRegistration(first),
                                                         relayConnection: false), .ignore)
        XCTAssertEqual(check.plan(pro, blocked: false), .pro)

        let earlier = check.beginPushRegistration()
        let latest = check.beginPushRegistration()
        XCTAssertFalse(check.finishPushRegistration(earlier))
        XCTAssertEqual(CompanionStorePolicy.accessFailure(denied, current: check.finishPushRegistration(latest),
                                                         relayConnection: false), .restrict(RelayConnectionMode.defaultPricingURL))
        XCTAssertFalse(check.finishPushRegistration(latest))

        let beforePlan = check.beginPushRegistration()
        let replacement = try XCTUnwrap(check.begin())
        XCTAssertEqual(check.finish(replacement, status: pro, blocked: true), .reconnect)
        XCTAssertFalse(check.finishPushRegistration(beforePlan))
        let beforeDenial = check.beginPushRegistration()
        check.deny()
        XCTAssertFalse(check.finishPushRegistration(beforeDenial))
        let beforeBackground = check.beginPushRegistration()
        check = CompanionAccessCheck()
        XCTAssertFalse(check.finishPushRegistration(beforeBackground))
    }

    func testAccessFailuresBelongToTheRequestAndItsCurrentVisit() {
        for status in [401, 402, 403, 404, 409, 502] {
            let error = VaporClient.classifyHTTPError(statusCode: status, data: Data())
            for relay in [false, true] {
                XCTAssertEqual(CompanionStorePolicy.accessFailure(error, current: false, relayConnection: relay), .ignore)
                let result = CompanionStorePolicy.accessFailure(error, current: true, relayConnection: relay)
                switch status {
                case 401: XCTAssertEqual(result, .expirePairing)
                case 402: XCTAssertEqual(result, .restrict(RelayConnectionMode.defaultPricingURL))
                case 403: XCTAssertEqual(result, relay ? .expirePairing : .report)
                default: XCTAssertEqual(result, .report)
                }
            }
        }
        XCTAssertEqual(CompanionStorePolicy.accessFailure(VaporClientError.invalidResponse, current: true, relayConnection: true), .report)
    }

    func testSettingsPlanFollowsTheLatestAccessCheck() throws {
        var check = CompanionAccessCheck()
        let pro = CloudBillingStatus(plan: "pro", active: true)
        XCTAssertEqual(check.plan(nil, blocked: false), .unavailable)
        let checkID = try XCTUnwrap(check.begin())
        XCTAssertEqual(check.plan(pro, blocked: false), .checking)
        XCTAssertTrue(check.fail(checkID))
        XCTAssertEqual(check.plan(pro, blocked: false), .unavailable)
        let retry = try XCTUnwrap(check.begin())
        XCTAssertEqual(check.finish(retry, status: pro, blocked: true), .reconnect)
        XCTAssertEqual(check.plan(pro, blocked: false), .pro)
        check.deny()
        XCTAssertEqual(check.plan(pro, blocked: true), .unavailable)
        XCTAssertEqual(check.plan(.init(plan: "free", active: false), blocked: true), .free)
        XCTAssertEqual(check.plan(.init(plan: "pro", active: false), blocked: true), .inactive)
        XCTAssertEqual(check.plan(.init(plan: "other", active: false), blocked: true), .unavailable)
    }

    func testCachedAndAmbiguousMacChoicesCannotClaimAvailability() {
        let first = HostSummary(hostId: "café", name: "Studio", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        let other = HostSummary(hostId: "cafe\u{301}", name: "Laptop", online: false, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        var state = PoolState(hosts: [first, other])
        let saved = CompanionMacChoices(state)
        XCTAssertFalse(saved.isCurrent)
        XCTAssertEqual(saved.hosts.map(\.identityKey), [first.identityKey, other.identityKey])
        XCTAssertEqual(saved.host(other.hostId)?.name, other.name)
        XCTAssertNil(saved.host(nil))
        state.connection = .connected(hasInitialSnapshot: true)
        state.hosts.append(first)
        let ambiguous = CompanionMacChoices(state)
        XCTAssertEqual(ambiguous.hosts.map(\.identityKey), [other.identityKey])
        XCTAssertNil(ambiguous.host(first.hostId))
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .pool), .ambiguousMacs)
        state.hosts = [first, first]
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .hosts), .ambiguousMacs)
        state.subscriptionRequired = true
        XCTAssertFalse(CompanionMacChoices(state).isCurrent)
    }

    func testASnapshotDoesNotAuthorizeTheMacSavedBeforeReconnection() throws {
        let mac = HostSummary(hostId: "studio", name: "Studio", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [mac])
        var feed = SurfaceFeed()
        func receive(_ raw: String) throws {
            _ = feed.apply(try JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8)), state: &state, now: 4)
        }
        try receive(#"{"kind":"reconnecting","sequence":1,"attempt":1,"delay_ms":1000}"#)
        try receive(#"{"kind":"connected","sequence":2}"#)
        let pool = String(decoding: try JSONEncoder().encode(PoolSnapshot(generatedAtSecs: 4, accounts: [])), as: UTF8.self)
        try receive(#"{"kind":"http","resource":"snapshot","sequence":3,"started_sequence":2,"status":200,"body":\#(pool)}"#)
        XCTAssertTrue(state.hasInitialSnapshot)
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions), .syncing)
        XCTAssertFalse(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: nil))
        XCTAssertFalse(CompanionMacChoices(state).permits(mac.hostId))
        let saved = CompanionMacChoices(state)
        XCTAssertEqual(saved.hosts.map(\.hostId), [mac.hostId])
        XCTAssertFalse(saved.permitsMissions)
        XCTAssertFalse(saved.permitsMissionSession(mac.hostId))
        let hosts = String(decoding: try JSONEncoder().encode([mac]), as: UTF8.self)
        try receive(#"{"kind":"http","resource":"hosts","sequence":4,"started_sequence":2,"status":200,"body":\#(hosts)}"#)
        XCTAssertTrue(CompanionMacChoices(state).permits(mac.hostId))
        XCTAssertTrue(CompanionMacChoices(state).permitsMissions)
        XCTAssertTrue(CompanionMacChoices(state).permitsMissionSession(mac.hostId))
    }

    // spec[verify ui.action.primary]
    func testMissionInterviewMustBelongToTheSelectedOnlineMac() {
        let first = HostSummary(hostId: "café", name: "Studio", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        let other = HostSummary(hostId: "cafe\u{301}", name: "Laptop", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [first, other])
        XCTAssertTrue(CompanionMacChoices(state).permitsMissionSession(other.hostId))
        XCTAssertFalse(CompanionMacChoices(state).permitsMissionSession(nil))
        state.selectedHostId = first.hostId
        XCTAssertFalse(CompanionMacChoices(state).permitsMissionSession(other.hostId))
        XCTAssertTrue(CompanionMacChoices(state).permitsMissionSession(first.hostId))
        state.hosts = [first, first, other]
        let ambiguous = CompanionMacChoices(state)
        XCTAssertFalse(ambiguous.permitsMissions)
        XCTAssertFalse(ambiguous.permitsMissionSession(first.hostId))
        state.selectedHostId = nil
        XCTAssertFalse(CompanionMacChoices(state).permitsMissions)
        state.selectedHostId = other.hostId
        XCTAssertTrue(CompanionMacChoices(state).permitsMissionSession(other.hostId))
        state.hosts = [first, HostSummary(hostId: other.hostId, name: "Laptop", online: false,
                                          lastSeenSecs: 2, projectCount: 0, activeTasks: 0)]
        XCTAssertFalse(CompanionMacChoices(state).permitsMissions)
        XCTAssertFalse(CompanionMacChoices(state).permitsMissionSession(other.hostId))
        // All Macs can list work while the Mac that owns the Forum question is offline.
        state.selectedHostId = nil
        XCTAssertTrue(CompanionMacChoices(state).permitsMissions)
        XCTAssertTrue(CompanionMacChoices(state).permitsMissionSession(first.hostId))
        XCTAssertFalse(CompanionMacChoices(state).permitsMissionSession(other.hostId))
        state.hosts = [first]
        XCTAssertFalse(CompanionMacChoices(state).permitsMissionSession(other.hostId))
        state.selectedHostId = first.hostId
        state.subscriptionRequired = true
        XCTAssertFalse(CompanionMacChoices(state).permitsMissionSession(first.hostId))
    }

    // spec[verify ui.action.primary]
    func testPoolControlsNeedOneOnlineHostAndAnUnchangedProfile() throws {
        let first = "café", second = "cafe\u{301}"
        func mac(_ id: String, online: Bool = true) -> HostSummary {
            HostSummary(hostId: id, name: "Work", online: online, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        }
        func account(_ host: String?, config: String = "first") -> AccountRecord {
            AccountRecord(id: "work", label: "Work", provider: .claude, hostId: host, configDir: config, readiness: .ready)
        }
        let a = account(first), b = account(second)
        let visit = UUID()
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), accounts: [a, b],
                              hosts: [mac(first), mac(second, online: false)])
        func target(_ row: AccountRecord) -> CompanionAccountTarget? {
            CompanionAccountTarget(row, state: state, visit: visit)
        }
        let original = try XCTUnwrap(target(a))
        XCTAssertTrue(SessionIdentity.same(original.host, first))
        XCTAssertNil(target(b))
        XCTAssertNil(target(account(nil)))
        XCTAssertNil(original.current(in: state, visit: UUID()))
        state.hosts = [mac(first), mac(second)]
        XCTAssertTrue(SessionIdentity.same(try XCTUnwrap(target(b)).host, second))
        state.selectedHostId = second
        XCTAssertNil(target(a))
        XCTAssertNil(original.current(in: state, visit: visit))
        state.selectedHostId = nil
        state.accounts = [account(first, config: "replacement")]
        XCTAssertNil(original.current(in: state, visit: visit))
        state.accounts = [a, a]
        XCTAssertNil(target(a))
        state.accounts = [a]
        state.accounts[0].usage = UsageSnapshot(observedAtSecs: 3)
        XCTAssertEqual(original.current(in: state, visit: visit)?.usage?.observedAtSecs, 3)
        state.hosts = [mac(first), mac(first)]
        XCTAssertNil(target(a))
        state.hosts = [mac(first)]
        state.connection = .connected(hasInitialSnapshot: false)
        XCTAssertNil(target(a))
        state.connection = .connected(hasInitialSnapshot: true)
        state.accounts = [account(nil)]
        XCTAssertNil(target(account(nil)), "An unqualified relay row does not identify its owner.")
    }

    func testResetRecoveryOnlyOffersTheExpectedUsagePageForTheSameProfile() {
        func link(_ raw: String, status: String = "manual", provider: ProviderKind = .claude, id: String = "café",
                  owner: ProviderKind = .claude) -> URL? {
            let row = AccountRecord(id: "café", label: "Work", provider: owner, hostId: "studio", readiness: .ready)
            let response = ClaimResetResponse(accountId: id, provider: provider, status: status,
                                              reason: nil, claimUrl: raw, source: "fixture")
            return response.usagePage(for: row)
        }
        let page = "https://claude.ai/settings/usage"
        let codex = "https://chatgpt.com/codex/settings/usage"
        XCTAssertEqual(link(codex, provider: .codex, owner: .codex)?.absoluteString, codex)
        XCTAssertNil(link(codex, provider: .antigravity, owner: .antigravity))
        XCTAssertNil(link(page, provider: .unknown("claude"), owner: .unknown("claude")))
        XCTAssertNil(link(page, provider: .codex, owner: .codex))
        XCTAssertEqual(link(page)?.absoluteString, page)
        XCTAssertEqual(link(page + "/")?.absoluteString, page)
        XCTAssertNil(link(page, status: "submitted"))
        XCTAssertNil(link(page, status: "restored"))
        XCTAssertNil(link(page, provider: .codex))
        XCTAssertNil(link(page, id: "cafe\u{301}"))
        for raw in ["vapor://workspace/page", "file:///tmp/usage", "http://claude.ai/settings/usage",
                    "https://claude.ai@other.test/settings/usage", "https://other.test@claude.ai/settings/usage",
                    "https://claude.ai:8443/settings/usage", "https://claude.ai.example.test/settings/usage",
                    "https://claude.ai./settings/usage", "https://claude.ai/%73ettings/usage", page + "#section",
                    page + "?next=elsewhere", page + "\n", "https://chatgpt.com/codex/settings/usage"] {
            XCTAssertNil(link(raw))
        }
    }

    // spec[verify ui.empty.next-action]
    func testSessionCacheDatesOnlyWholeListsAndKeepsFallbackSeparateFromTheSocket() throws {
        var saves = CompanionSessionSaves(), feed = SurfaceFeed(), state = PoolState()
        func receive(_ raw: String) throws -> UInt64? {
            let frame = try JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8))
            let update = feed.apply(frame, state: &state, now: frame.sequence)
            return saves.confirmedAt(for: frame.change, update: update, now: frame.sequence)
        }
        XCTAssertNil(try receive(#"{"kind":"connecting","sequence":1}"#))
        XCTAssertEqual(try receive(#"{"kind":"http","resource":"tasks","sequence":2,"started_sequence":1,"status":200,"body":[]}"#), 2)
        XCTAssertEqual(try receive(#"{"kind":"http","resource":"hosts","sequence":3,"started_sequence":1,"status":200,"body":[]}"#), 2)
        XCTAssertNil(try receive(#"{"kind":"connected","sequence":4}"#))
        XCTAssertTrue(saves.receivedTasks, "Connecting must not let a delayed disk read overwrite the fallback list.")
        XCTAssertNil(try receive(#"{"kind":"http","resource":"hosts","sequence":5,"started_sequence":4,"status":200,"body":[]}"#))
        XCTAssertNil(try receive(#"{"kind":"event","sequence":6,"body":{"type":"task_removed","task_id":"a"}}"#))
        XCTAssertEqual(try receive(#"{"kind":"http","resource":"tasks","sequence":7,"started_sequence":4,"status":200,"body":[]}"#), 7)
        XCTAssertEqual(try receive(#"{"kind":"http","resource":"projects","sequence":8,"started_sequence":4,"status":200,"body":[]}"#), 7)
        XCTAssertEqual(try receive(#"{"kind":"event","sequence":9,"body":{"type":"task_removed","task_id":"b"}}"#), 7)
        XCTAssertNil(try receive(#"{"kind":"reconnecting","sequence":10,"attempt":1,"delay_ms":100}"#))
        XCTAssertNil(try receive(#"{"kind":"http","resource":"hosts","sequence":11,"started_sequence":10,"status":200,"body":[]}"#))
        XCTAssertEqual(try receive(#"{"kind":"http","resource":"tasks","sequence":12,"started_sequence":10,"status":200,"body":[]}"#), 12)
    }

    func testSessionCacheWaitsForAWholeListAfterAnEventGap() {
        var saves = CompanionSessionSaves()
        var event = SurfaceUpdate()
        event.confirmedTasks = true
        let removal = SurfaceFrame.Change.event(.taskRemoved(taskId: "one"), host: "studio")
        XCTAssertNil(saves.confirmedAt(for: removal, update: event, now: 1))
        XCTAssertTrue(saves.receivedTasks)
        var list = event
        list.loadedSessionList = true
        XCTAssertEqual(saves.confirmedAt(for: .tasks([]), update: list, now: 2), 2)
        var gap = SurfaceUpdate()
        gap.needsBaseline = true
        XCTAssertNil(saves.confirmedAt(for: .ignored, update: gap, now: 3))
        XCTAssertNil(saves.confirmedAt(for: removal, update: event, now: 4))
        XCTAssertEqual(saves.confirmedAt(for: .tasks([]), update: list, now: 5), 5)
    }

    // MARK: Companion copy and update policy

    // spec[verify vapor-pro.ios.us-link-switch] spec[verify vapor-pro.ios.other-storefronts]
    func testPortalNeedsBothPositivePolicyAndUnitedStatesStorefront() throws {
        let decode = { (json: String) in
            try JSONDecoder().decode(CompanionUpdatePolicy.self, from: Data(json.utf8))
        }
        let policy = try decode(#"{"minSupported":"0.15.0","iosPurchaseLinkEnabled":true,"upgrade_url":"https://example.test"}"#)
        XCTAssertEqual(policy.minSupported, "0.15.0")
        XCTAssertEqual(policy.portalURL(storefront: "USA")?.absoluteString, "https://vapor.town/account")
        for storefront: String? in [nil, "", "US", "usa", "USA ", "CAN", "GBR", "PRI", "FRA", "JPN"] {
            XCTAssertNil(policy.portalURL(storefront: storefront))
        }
        for json in ["{}", #"{"minSupported":7}"#, #"{"iosPurchaseLinkEnabled":false}"#,
                     #"{"iosPurchaseLinkEnabled":"true"}"#, #"{"iosPurchaseLinkEnabled":1}"#] {
            XCTAssertNil(try decode(json).portalURL(storefront: "USA"))
        }
        XCTAssertNil(CompanionUpdatePolicy().portalURL(storefront: "USA"))
    }

    // spec[verify vapor-pro.ios.us-link-switch]
    func testVisiblePortalApprovalExpiresAtTheReadDeadline() throws {
        let enabled = try JSONDecoder().decode(CompanionUpdatePolicy.self,
            from: Data(#"{"minSupported":"0.14.0","iosPurchaseLinkEnabled":true}"#.utf8))
        var state = CompanionPolicyState()
        let start = ContinuousClock.now
        let expiry = start + .seconds(300)
        XCTAssertNil(state.portalURL(storefront: "USA", at: start))
        XCTAssertTrue(state.beginCheck(at: start))
        XCTAssertFalse(state.beginCheck(at: start + .seconds(1)), "Scene and Settings share one read")
        XCTAssertEqual(state.finishCheck(enabled, at: start + .seconds(2)), expiry)
        XCTAssertEqual(state.portalURL(storefront: "USA", at: expiry - .seconds(1)), CloudBillingStatus.portalURL)
        XCTAssertNil(state.portalURL(storefront: "CAN", at: expiry - .seconds(1)))
        XCTAssertFalse(state.beginCheck(at: expiry - .seconds(1)))
        XCTAssertNil(state.portalURL(storefront: "USA", at: expiry))
        XCTAssertTrue(state.beginCheck(at: expiry))
        XCTAssertNil(state.portalURL(storefront: "USA", at: expiry + .seconds(1)))
        XCTAssertNotNil(state.finishCheck(CompanionUpdatePolicy(), at: expiry + .seconds(2)))
        XCTAssertNil(state.portalURL(storefront: "USA", at: expiry + .seconds(3)))
    }

    // spec[verify vapor-pro.ios.us-link-switch]
    func testTapRecheckFailsClosedWithoutDroppingMinimumOrRetryingOnEveryAppearance() throws {
        let enabled = try JSONDecoder().decode(CompanionUpdatePolicy.self,
            from: Data(#"{"minSupported":"0.15.0","iosPurchaseLinkEnabled":true}"#.utf8))
        let start = ContinuousClock.now
        var state = CompanionPolicyState()
        XCTAssertTrue(state.beginCheck(at: start))
        XCTAssertNotNil(state.finishCheck(enabled, at: start))
        let tap = start + .seconds(4)
        XCTAssertTrue(state.beginCheck(at: tap, force: true))
        XCTAssertNil(state.portalURL(storefront: "USA", at: tap))
        XCTAssertFalse(state.beginCheck(at: tap, force: true))
        XCTAssertFalse(state.beginCheck(at: tap))
        XCTAssertNil(state.finishCheck(nil, at: tap))
        XCTAssertEqual(state.minSupported, "0.15.0")
        XCTAssertNil(state.portalURL(storefront: "USA", at: tap + .seconds(1)))
        XCTAssertFalse(state.beginCheck(at: tap + .seconds(1)))
        let retry = try XCTUnwrap(state.nextCheck)
        XCTAssertTrue(state.beginCheck(at: retry))
        XCTAssertNotNil(state.finishCheck(enabled, at: retry))
        XCTAssertEqual(state.portalURL(storefront: "USA", at: retry), CloudBillingStatus.portalURL)
    }

    func testAReadThatOutlivesItsApprovalWindowCannotReenableThePortal() throws {
        let enabled = try JSONDecoder().decode(CompanionUpdatePolicy.self,
            from: Data(#"{"iosPurchaseLinkEnabled":true}"#.utf8))
        var state = CompanionPolicyState(minSupported: "0.15.0")
        let start = ContinuousClock.now
        let resume = start + .seconds(301)
        XCTAssertTrue(state.beginCheck(at: start))
        XCTAssertNil(state.finishCheck(enabled, at: resume))
        XCTAssertNil(state.portalURL(storefront: "USA", at: resume))
        XCTAssertEqual(state.minSupported, "0.15.0")
        XCTAssertFalse(state.beginCheck(at: resume))
    }

    func testPlanLinksDoNotCarryAPriceEmailOrDeviceCredentials() {
        XCTAssertEqual(CloudBillingStatus.portalURL.absoluteString, "https://vapor.town/account")
    }

    func testNeutralCopyNamesNoPriceOrPurchase() {
        for text in [CompanionStorePolicy.noAccessMessage, CompanionStorePolicy.signInFooter,
                     VaporClientError.subscriptionRequired(upgradeURL: nil, message: nil).localizedDescription] {
            for banned in ["$", "/mo", "price", "upgrade", "buy", "subscribe", "pricing", "Pro"] {
                XCTAssertFalse(text.localizedCaseInsensitiveContains(banned), "\(text) contains \(banned)")
            }
        }
    }

    func testDeviceSignInPageAsksVaporTownToHidePricing() throws {
        let url = CompanionStorePolicy.deviceSignInURL(try XCTUnwrap(URL(string: "https://vapor.town/device?code=MMMM-MMMM")))
        XCTAssertEqual(url.absoluteString, "https://vapor.town/device?code=MMMM-MMMM&client=ios")
        let again = CompanionStorePolicy.deviceSignInURL(url)
        XCTAssertEqual(again.absoluteString, url.absoluteString)
        XCTAssertEqual(CompanionStorePolicy.deviceSignInURL(try XCTUnwrap(URL(string: "https://vapor.town/device"))).absoluteString,
                       "https://vapor.town/device?client=ios")
    }

    // MARK: Minimum supported version

    func testMinimumVersionComparison() {
        XCTAssertTrue(CompanionVersion.isBelow("0.14.3", minimum: "0.15.0"))
        XCTAssertTrue(CompanionVersion.isBelow("0.14.3", minimum: "0.14.10"))
        XCTAssertTrue(CompanionVersion.isBelow("0.9", minimum: "0.9.1"))
        XCTAssertTrue(CompanionVersion.isBelow("1.2.3-beta.1", minimum: "v1.2.4"))
        XCTAssertFalse(CompanionVersion.isBelow("0.14.3", minimum: "0.14.3"))
        XCTAssertFalse(CompanionVersion.isBelow("0.14.3", minimum: "0.14"))
        XCTAssertFalse(CompanionVersion.isBelow("0.14.10", minimum: "0.14.9"))
        XCTAssertFalse(CompanionVersion.isBelow("1.0.0", minimum: "0.99.99"))
        for unreadable in ["", "latest", "1..2", "1.x", "-1.0", "1.2.3.4.5"] {
            XCTAssertFalse(CompanionVersion.isBelow("0.1.0", minimum: unreadable), "\(unreadable) never blocks")
            XCTAssertFalse(CompanionVersion.isBelow(unreadable, minimum: "9.0.0"), "\(unreadable) never blocks")
        }
    }

    func testUpdatePolicyRequiresUpdateOnlyBelowMinimum() throws {
        let json = #"{"product":"vapor-ios","channel":"stable","latest":{"version":"0.15.0"},"rolloutPercent":100,"blocked":[],"minSupported":"0.15.0","iosPurchaseLinkEnabled":true}"#
        let policy = try JSONDecoder().decode(CompanionUpdatePolicy.self, from: Data(json.utf8))
        XCTAssertTrue(policy.requiresUpdate(current: "0.14.3"))
        XCTAssertFalse(policy.requiresUpdate(current: "0.15.0"))
        XCTAssertFalse(CompanionUpdatePolicy().requiresUpdate(current: "0.0.1"))
    }

    func testUpdateCheckRequestNamesTheIOSProductWithoutCredentials() throws {
        let client = VaporClient(mode: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "vpt_secret"))
        let request = try client.buildCompanionUpdateCheckRequest(version: "0.14.3", install: "appstore")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let parts = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.host, "vapor.town")
        XCTAssertEqual(parts.path, "/api/update/check")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }),
                       ["product": "vapor-ios", "version": "0.14.3", "channel": "stable", "os": "ios",
                        "arch": "aarch64", "install": "appstore"])
    }

    // MARK: Account deletion

    func testDeleteAccountRequestCarriesTheDeviceTokenAndConfirmation() throws {
        let client = VaporClient(mode: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "vpt_device"))
        let request = try client.buildDeleteCloudAccountRequest(confirmEmail: "fixture@example.test", token: "vpt_device")
        XCTAssertEqual(request.httpMethod, "DELETE")
        XCTAssertEqual(request.url?.absoluteString, "https://vapor.town/api/account")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer vpt_device")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
        XCTAssertEqual(body, ["confirm": "fixture@example.test"])
    }

    func testDeletionRequiresTheAccountEmail() {
        var flow = AccountDeletionFlow()
        XCTAssertNil(flow.submit(), "Nothing sends before the person opens the confirmation")
        flow.begin(accountEmail: "Person@Example.test")
        XCTAssertEqual(flow.phase, .confirming)
        XCTAssertFalse(flow.canSubmit)
        flow.typedEmail = "someone@example.test"
        XCTAssertFalse(flow.canSubmit)
        XCTAssertNil(flow.submit())
        flow.typedEmail = "  person@example.TEST "
        XCTAssertTrue(flow.canSubmit)
        XCTAssertEqual(flow.submit(), "person@example.TEST")
        XCTAssertEqual(flow.phase, .deleting)
        XCTAssertFalse(flow.canSubmit, "One request at a time")
        XCTAssertNil(flow.submit())
        flow.cancel()
        XCTAssertEqual(flow.phase, .deleting, "Cancel waits for the answer")
        flow.finish(error: nil)
        XCTAssertEqual(flow.phase, .deleted)
    }

    func testDeletionFailureAllowsRetryAndExpiredTokenSignsOut() {
        var flow = AccountDeletionFlow()
        flow.begin(accountEmail: nil)
        flow.typedEmail = "no-at-sign"
        XCTAssertFalse(flow.canSubmit)
        flow.typedEmail = "person@example.test"
        XCTAssertNotNil(flow.submit())
        flow.finish(error: VaporClientError.httpError(statusCode: 400, message: "Confirmation does not match."))
        XCTAssertEqual(flow.phase, .failed("Confirmation does not match."))
        XCTAssertTrue(flow.canSubmit)
        XCTAssertNotNil(flow.submit())
        flow.finish(error: VaporClientError.unauthorized)
        XCTAssertEqual(flow.phase, .signedOut)
        flow.finish(error: nil)
        XCTAssertEqual(flow.phase, .signedOut, "A late answer changes nothing")
        flow.begin(accountEmail: "a@b.test")
        flow.cancel()
        XCTAssertEqual(flow.phase, .idle)
        XCTAssertEqual(flow.typedEmail, "")
    }

    // MARK: Device token expiry

    func testExpiredDeviceTokenIsTreatedLikeRevocation() {
        let expired = Data(#"{"error":{"code":"DEVICE_TOKEN_EXPIRED","message":"Device token expired."}}"#.utf8)
        XCTAssertEqual(VaporClient.classifyHTTPError(statusCode: 401, data: expired), .unauthorized)
        XCTAssertEqual(VaporClient.classifyHTTPError(statusCode: 401, data: Data()), .unauthorized)
        var flow = AccountDeletionFlow()
        flow.begin(accountEmail: "a@b.test")
        flow.typedEmail = "a@b.test"
        _ = flow.submit()
        flow.finish(error: VaporClient.classifyHTTPError(statusCode: 401, data: expired))
        XCTAssertEqual(flow.phase, .signedOut)
    }

    func testCompanionNeverShowsTheRelayPriceText() throws {
        // The production relay's 402 body, from vaportown apps/web/src/worker.ts.
        let production = Data(#"{"ok":false,"error":{"code":"SUBSCRIPTION_REQUIRED","message":"Vapor Pro ($10/mo) is required for Cloud Relay.","upgradeUrl":"https://vapor.town/pricing"}}"#.utf8)
        guard case .subscriptionRequired(_, let message) = VaporClient.classifyHTTPError(statusCode: 402, data: production) else {
            return XCTFail("402 is a subscription error")
        }
        XCTAssertEqual(message, "Vapor Pro ($10/mo) is required for Cloud Relay.")
        let companion = CompanionStorePolicy.subscriptionRequiredDescription(serverMessage: message, companion: true)
        XCTAssertEqual(companion, CompanionStorePolicy.noAccessMessage)
        XCTAssertFalse(companion.contains("$"))
        XCTAssertEqual(CompanionStorePolicy.subscriptionRequiredDescription(serverMessage: message, companion: false), message,
                       "Vapor for Mac keeps the relay's words")
        XCTAssertEqual(CompanionStorePolicy.subscriptionRequiredDescription(serverMessage: "", companion: false),
                       CompanionStorePolicy.noAccessMessage)
        #if os(iOS)
        XCTAssertEqual(VaporClient.classifyHTTPError(statusCode: 402, data: production).localizedDescription,
                       CompanionStorePolicy.noAccessMessage)
        #else
        XCTAssertFalse(CompanionStorePolicy.isCompanionBuild)
        #endif
    }

    func testAnUnansweredDeleteMakesALaterSignOutSayTheAccountMayBeGone() {
        var flow = AccountDeletionFlow()
        flow.begin(accountEmail: "a@b.test")
        flow.typedEmail = "a@b.test"
        _ = flow.submit()
        flow.finish(error: VaporClientError.requestTimedOut(.relay))
        XCTAssertTrue(flow.earlierAttemptUnanswered)
        guard case .failed = flow.phase else { return XCTFail("A timeout can be retried") }
        _ = flow.submit()
        flow.finish(error: VaporClientError.unauthorized)
        XCTAssertEqual(flow.phase, .signedOut)
        XCTAssertEqual(flow.signedOutNotice, AccountDeletionFlow.possiblyDeletedNotice)

        var plain = AccountDeletionFlow()
        plain.begin(accountEmail: "a@b.test")
        plain.typedEmail = "a@b.test"
        _ = plain.submit()
        plain.finish(error: VaporClientError.unauthorized)
        XCTAssertEqual(plain.signedOutNotice, AccountDeletionFlow.signInExpiredNotice)
    }

    func testDeleteFailureTextIsShortAndNeverAPage() {
        var flow = AccountDeletionFlow()
        flow.begin(accountEmail: "a@b.test")
        flow.typedEmail = "a@b.test"
        _ = flow.submit()
        flow.finish(error: VaporClient.classifyHTTPError(statusCode: 502, data: Data("<html><body>Bad gateway</body></html>".utf8)))
        XCTAssertEqual(flow.phase, .failed("vapor.town could not finish the deletion (HTTP 502). Try again later."))
        _ = flow.submit()
        flow.finish(error: VaporClientError.httpError(statusCode: 500, message: String(repeating: "x", count: 500)))
        XCTAssertEqual(flow.phase, .failed("vapor.town could not finish the deletion (HTTP 500). Try again later."))
        XCTAssertFalse(flow.earlierAttemptUnanswered)
    }

    func testRelayPriceTextIsNotTheDefault() {
        let withPrice = Data(#"{"ok":false,"error":{"code":"SUBSCRIPTION_REQUIRED","message":"Vapor Pro ($10/mo) is required for Cloud Relay.","upgradeUrl":"https://vapor.town/pricing"}}"#.utf8)
        guard case .subscriptionRequired(_, let message) = VaporClient.classifyHTTPError(statusCode: 402, data: withPrice) else {
            return XCTFail("402 is a subscription error")
        }
        // The Mac keeps the relay's words; Vapor for iOS replaces them (IOSAccessViews.companionDescription).
        XCTAssertNotNil(message)
        XCTAssertEqual(VaporClientError.subscriptionRequired(upgradeURL: nil, message: nil).localizedDescription,
                       CompanionStorePolicy.noAccessMessage)
    }
}
