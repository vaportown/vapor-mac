// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import VaporMacCore

final class CloudRelayAndMultiHostTests: XCTestCase {
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    /// Exact bytes from vaportown's real Worker/SQLite cloud-contract integration test.
    func testReleaseBuildsSendTheTokenOnlyToTheBuiltInRelay() {
        let fallback = RelayConnectionMode.defaultCloudRelayURL
        XCTAssertEqual(RelayConnectionMode.trustedRelayURL(stored: "https://evil.example/api/relay", allowCustom: false), fallback)
        XCTAssertEqual(RelayConnectionMode.trustedRelayURL(stored: nil, allowCustom: true), fallback)
        XCTAssertEqual(RelayConnectionMode.trustedRelayURL(stored: "http://evil.example/api/relay", allowCustom: true), fallback)
        XCTAssertEqual(RelayConnectionMode.trustedRelayURL(stored: "http://127.0.0.1:8787/api/relay", allowCustom: true).host, "127.0.0.1")
    }

    func testDismissRemovesOnlyTheTaskOnItsOwnMac() {
        func task(_ host: String) -> TaskRecord {
            TaskRecord(id: "task-100-0", prompt: host, title: host, provider: .claude, cwd: "/\(host)",
                       project: host, rexSession: host, state: .idle, headline: "", createdAtSecs: 1,
                       updatedAtSecs: 1, hostId: host)
        }
        var state = PoolState()
        PoolReducer.setTasks(state: &state, tasks: [task("studio"), task("mini")])
        XCTAssertEqual(Set(state.tasks.map(\.hostIdentity)), ["studio:task-100-0", "mini:task-100-0"],
                       "Two Macs' tasks with one ID both stay listed.")
        let update = TaskRecord(id: "task-100-0", prompt: "mini", title: "mini", provider: .claude, cwd: "/mini",
                                project: "mini", rexSession: "mini", state: .working, headline: "busy",
                                createdAtSecs: 1, updatedAtSecs: 2, hostId: nil)
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(update), nowSecs: 3, hostId: "mini")
        XCTAssertEqual(state.tasks.first { $0.hostId == "studio" }?.state, .idle, "An update from one Mac leaves the other alone.")
        XCTAssertEqual(state.tasks.count, 2)
        XCTAssertEqual(state.tasks.first { $0.state == .working }?.hostId, "mini",
                       "The envelope's host is kept on the stored task, not just used to match it.")
        PoolReducer.setTasks(state: &state, tasks: [task("studio"), task("mini")])
        PoolReducer.removeDismissedTask(state: &state, taskId: "task-100-0", hostId: "mini")
        XCTAssertEqual(state.tasks.map(\.hostId), ["studio"], "Task IDs repeat across Macs; the host decides.")
        PoolReducer.removeDismissedTask(state: &state, taskId: "task-100-0", hostId: "elsewhere")
        XCTAssertEqual(state.tasks.count, 1)
    }

    func testActualWorkerCloudContractFixture() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cloud-contract-v1", withExtension: "json", subdirectory: "Fixtures"))
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        func decode<T: Decodable>(_ type: T.Type, _ key: String) throws -> T {
            try decoder.decode(type, from: JSONSerialization.data(withJSONObject: XCTUnwrap(fixture[key])))
        }
        let start = try decode(DeviceAuthStartResponse.self, "deviceStart")
        XCTAssertEqual(start.interval, 3)
        XCTAssertEqual(start.expiresAtMs, 1_765_000_720_000)
        let poll = try decode(DeviceAuthPollResponse.self, "devicePoll")
        XCTAssertEqual(poll.email, "fixture@example.test")
        XCTAssertEqual(poll.userId, "acct_fixture")
        XCTAssertNotNil(poll.accessToken)
        XCTAssertEqual(try decode(RegisteredDevice.self, "pushResponse").environment, "sandbox")
        XCTAssertTrue(try decode(CloudBillingStatus.self, "billingStatus").isPro)
        XCTAssertEqual(try decode(HealthResponse.self, "relayHealth").status, "ok")
        XCTAssertEqual(try decode([HostSummary].self, "hosts").first?.hostId, "mac-studio")
        XCTAssertEqual(try decode([TaskRecord].self, "tasks").first?.hostId, "mac-studio")
        XCTAssertEqual(try decode([ProjectInfo].self, "projects").first?.hostId, "mac-studio")
        let snapshot = try decode(PoolSnapshot.self, "snapshot")
        XCTAssertFalse(snapshot.accounts.isEmpty)
        XCTAssertEqual(snapshot.accounts.first?.hostId, "mac-studio")
        XCTAssertNil(snapshot.accounts.first?.configDir)
        guard case .snapshot(let eventSnapshot) = try decode(PoolEvent.self, "snapshotEvent") else {
            return XCTFail("Worker must send a canonical flat snapshot event")
        }
        XCTAssertEqual(eventSnapshot, snapshot)
    }

    func testMultiHostTaskProjectDispatchAndHostSummaryDecoding() throws {
        let taskJSON = """
        {
          "id": "task-99",
          "prompt": "run test suite on studio",
          "title": "studio-tests",
          "provider": "claude",
          "cwd": "/home/dev/src/vapor",
          "project": "vapor",
          "rex_session": "vapor",
          "rex_window": "tests",
          "rex_block": "blk-9",
          "account_id": "claude:work",
          "session_id": "sess-99",
          "pid": 9001,
          "state": "working",
          "headline": "Running cargo test",
          "created_at_secs": 1765000000,
          "updated_at_secs": 1765000050,
          "host_id": "mac-studio"
        }
        """
        let task = try decoder.decode(TaskRecord.self, from: Data(taskJSON.utf8))
        XCTAssertEqual(task.hostId, "mac-studio")
        XCTAssertEqual(task.id, "task-99")

        // Backward compatibility: host_id omitted decodes as nil
        let legacyTaskJSON = taskJSON.replacingOccurrences(of: ",\n  \"host_id\": \"mac-studio\"", with: "")
        let legacyTask = try decoder.decode(TaskRecord.self, from: Data(legacyTaskJSON.utf8))
        XCTAssertNil(legacyTask.hostId)

        let projectJSON = """
        {
          "name": "vapor",
          "path": "/home/dev/src/vapor",
          "active_rex_session": true,
          "host_id": "mac-studio"
        }
        """
        let project = try decoder.decode(ProjectInfo.self, from: Data(projectJSON.utf8))
        XCTAssertEqual(project.hostId, "mac-studio")
        XCTAssertEqual(project.id, "mac-studio:/home/dev/src/vapor")

        let dispatchReq = DispatchRequest(
            prompt: "deploy relay",
            project: "vapor",
            cwd: nil,
            provider: .codex,
            hostId: "mac-studio"
        )
        let encodedDispatch = try encoder.encode(dispatchReq)
        let decodedDispatch = try decoder.decode(DispatchRequest.self, from: encodedDispatch)
        XCTAssertEqual(decodedDispatch, dispatchReq)
        let rawJSON = try XCTUnwrap(String(data: encodedDispatch, encoding: .utf8))
        XCTAssertTrue(rawJSON.contains("\"host_id\":\"mac-studio\""))

        let hostJSON = """
        {
          "host_id": "mac-studio",
          "name": "Mac Studio",
          "online": true,
          "last_seen_secs": 1765000100,
          "project_count": 4,
          "active_tasks": 2
        }
        """
        let host = try decoder.decode(HostSummary.self, from: Data(hostJSON.utf8))
        XCTAssertEqual(host.id, "mac-studio")
        XCTAssertEqual(host.name, "Mac Studio")
        XCTAssertTrue(host.online)
        XCTAssertEqual(host.projectCount, 4)
        XCTAssertEqual(host.activeTasks, 2)
    }

    func testCloudAuthBillingAndPushModelsDecoding() throws {
        let startJSON = """
        {
          "ok": true,
          "deviceCode": "dev-123",
          "userCode": "VAPR-9876",
          "verificationUrl": "https://vapor.town/device?code=VAPR-9876",
          "expiresAtMs": 1765000600000,
          "intervalSecs": 3
        }
        """
        let start = try decoder.decode(DeviceAuthStartResponse.self, from: Data(startJSON.utf8))
        XCTAssertEqual(start.userCode, "VAPR-9876")
        XCTAssertEqual(start.preferredVerificationURL?.absoluteString, "https://vapor.town/device?code=VAPR-9876")

        let pollJSON = """
        {
          "status": "approved",
          "token": "vpt_fixture",
          "user": { "id": "user-1", "email": "dev@vapor.town" },
          "subscription": { "plan": "pro", "active": true, "status": "active" }
        }
        """
        let poll = try decoder.decode(DeviceAuthPollResponse.self, from: Data(pollJSON.utf8))
        XCTAssertEqual(poll.status, "approved")
        XCTAssertEqual(poll.accessToken, "vpt_fixture")
        XCTAssertEqual(poll.email, "dev@vapor.town")
        XCTAssertEqual(poll.userId, "user-1")
        XCTAssertEqual(poll.plan, "pro")

        let billingJSON = """
        {
          "email": "dev@vapor.town",
          "plan": "pro",
          "active": true,
          "subscription_required": false,
          "upgrade_url": "https://vapor.town/pricing",
          "manage_url": "https://vapor.town/billing"
        }
        """
        let billing = try decoder.decode(CloudBillingStatus.self, from: Data(billingJSON.utf8))
        XCTAssertTrue(billing.isPro)
        XCTAssertEqual(billing.email, "dev@vapor.town")

        let deviceJSON = """
        {
          "ok": true,
          "deviceId": "dev-ios-1",
          "environment": "sandbox"
        }
        """
        let device = try decoder.decode(RegisteredDevice.self, from: Data(deviceJSON.utf8))
        XCTAssertEqual(device.id, "dev-ios-1")
        XCTAssertEqual(device.environment, "sandbox")
        XCTAssertNil(device.tokenTail)
    }

    func testCloudAPIUsesServerDeviceAndPushRequestShapes() throws {
        let client = VaporClient(mode: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture-token"))
        let start = try client.buildStartDeviceAuthRequest(deviceName: "My iPhone", kind: "ios")
        XCTAssertEqual(start.url?.path, "/api/device/start")
        XCTAssertNil(start.value(forHTTPHeaderField: "Authorization"))
        let startBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(start.httpBody)) as? [String: String])
        XCTAssertEqual(startBody, ["deviceName": "My iPhone", "kind": "ios"])

        let poll = try client.buildPollDeviceAuthRequest(deviceCode: "fixture-code")
        XCTAssertEqual(poll.url?.path, "/api/device/poll")
        let pollBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(poll.httpBody)) as? [String: String])
        XCTAssertEqual(pollBody, ["deviceCode": "fixture-code"])

        let push = try JSONEncoder().encode(PushTokenRegistrationRequest(apnsToken: "aabbcc", environment: "sandbox"))
        let pushBody = try XCTUnwrap(JSONSerialization.jsonObject(with: push) as? [String: String])
        XCTAssertEqual(pushBody["apnsToken"], "aabbcc")
        XCTAssertNil(pushBody["apns_token"])
    }

    func testStructuredServerErrorsRemainReadable() {
        let body = Data(#"{"ok":false,"error":{"code":"NO_HOSTS","message":"Connect a Mac first."}}"#.utf8)
        XCTAssertEqual(VaporClient.classifyHTTPError(statusCode: 503, data: body), .httpError(statusCode: 503, message: "Connect a Mac first."))
        let upgrade = Data(#"{"error":{"code":"SUBSCRIPTION_REQUIRED","message":"Vapor Pro is required."},"upgrade_url":"https://vapor.town/pricing"}"#.utf8)
        XCTAssertEqual(VaporClient.classifyHTTPError(statusCode: 402, data: upgrade), .subscriptionRequired(upgradeURL: RelayConnectionMode.defaultPricingURL, message: "Vapor Pro is required."))
    }

    func testPushMetadataRoutesQuotaAlertsAndTaskAttentionToTheirHost() throws {
        let quota = Data(#"{"aps":{"category":"VAPOR_RESET"},"vapor":{"eventType":"reset_eligible","hostId":"studio","accountId":"codex:work"}}"#.utf8)
        let quotaRoute = try decoder.decode(PushRoute.self, from: quota)
        XCTAssertEqual(quotaRoute.destination, .pool)
        XCTAssertEqual(quotaRoute.hostId, "studio")
        let task = Data(#"{"aps":{"category":"VAPOR_TASK"},"vapor":{"eventType":"task_updated","hostId":"mini","taskId":"task-9"}}"#.utf8)
        let taskRoute = try decoder.decode(PushRoute.self, from: task)
        XCTAssertEqual(taskRoute.destination, .tasks)
        XCTAssertEqual(taskRoute.taskId, "task-9")
        XCTAssertEqual(taskRoute.hostId, "mini")
    }

    func testCloudTokensRequireTLSExceptExplicitLoopback() throws {
        for raw in ["http://remote.example/api/relay", "https://user:pass@remote.example/api/relay", "https://remote.example/api/relay?token=x"] {
            let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: raw)!, token: "fixture"))
            XCTAssertThrowsError(try client.buildRequest(method: "GET", path: "/v1/tasks"))
            XCTAssertThrowsError(try client.buildWebSocketRequest())
        }
        let local = VaporClient(mode: .cloudRelay(baseURL: URL(string: "http://127.0.0.1:8080/api/relay")!, token: "fixture"))
        XCTAssertEqual(try local.buildRequest(method: "GET", path: "/v1/tasks").url?.scheme, "http")
        let auth = VaporClient(mode: .local(.defaultLocal), cloudBaseURL: URL(string: "http://remote.example")!)
        XCTAssertThrowsError(try auth.buildStartDeviceAuthRequest(deviceName: "iPhone", kind: "ios"))
    }

    func testDuplicateAccountIdsAndLeaseTokensStayScopedToTheirHosts() {
        let studio = AccountRecord(id: "codex:work", label: "Work", provider: .codex, hostId: "studio", readiness: .ready)
        let mini = AccountRecord(id: "codex:work", label: "Work", provider: .codex, hostId: "mini", readiness: .ready)
        var state = PoolState(accounts: [studio, mini], selectedHostId: "studio")
        XCTAssertNotEqual(studio.hostIdentity, mini.hostIdentity)
        XCTAssertEqual(state.filteredAccounts, [studio])
        var heldMini = mini
        heldMini.readiness = .held(reason: "Held remotely")
        _ = PoolReducer.reduce(state: &state, event: .accountUpdated(heldMini), nowSecs: 1, hostId: "mini")
        XCTAssertEqual(state.accounts[0].readiness, .ready)
        XCTAssertEqual(state.accounts[1].readiness, heldMini.readiness)
        for host in ["studio", "mini"] {
            let lease = Lease(token: 1, sessionId: "session-\(host)", hostId: host, accountId: "codex:work", provider: .codex, tier: .frontier, acquiredAtSecs: 1, expiresAtSecs: 60)
            _ = PoolReducer.reduce(state: &state, event: .leaseAcquired(lease), nowSecs: 1, hostId: host)
        }
        XCTAssertEqual(state.leases.count, 2)
        _ = PoolReducer.reduce(state: &state, event: .leaseReleased(token: 1, sessionId: "session-mini"), nowSecs: 2, hostId: "mini")
        XCTAssertEqual(state.leases.map(\.hostId), ["studio"])
    }

    func testPoolReducerHostFilteringAndSubscriptionGating() {
        var state = PoolState()
        let hosts = [
            HostSummary(hostId: "mbp", name: "MacBook Pro", online: false, lastSeenSecs: 100, projectCount: 2, activeTasks: 0),
            HostSummary(hostId: "studio", name: "Mac Studio", online: true, lastSeenSecs: 200, projectCount: 5, activeTasks: 1),
            HostSummary(hostId: "mini", name: "Mac mini", online: true, lastSeenSecs: 190, projectCount: 3, activeTasks: 2),
        ]
        PoolReducer.setHosts(state: &state, hosts: hosts)
        // Online hosts first, sorted alphabetically
        XCTAssertEqual(state.hosts.map(\.hostId), ["mini", "studio", "mbp"])

        let t1 = TaskRecord(
            id: "t1", prompt: "a", title: "a", provider: .claude,
            cwd: "/a", project: "a", rexSession: "a",
            state: .working, headline: "", createdAtSecs: 10, updatedAtSecs: 20, hostId: "studio"
        )
        let t2 = TaskRecord(
            id: "t2", prompt: "b", title: "b", provider: .codex,
            cwd: "/b", project: "b", rexSession: "b",
            state: .working, headline: "", createdAtSecs: 10, updatedAtSecs: 30, hostId: "mini"
        )
        PoolReducer.setTasks(state: &state, tasks: [t1, t2])
        XCTAssertEqual(state.filteredTasks.count, 2)
        XCTAssertTrue(state.showsSessionHost)

        PoolReducer.selectHost(state: &state, hostId: "studio")
        XCTAssertFalse(state.showsSessionHost)
        XCTAssertEqual(state.filteredTasks.map(\.id), ["t1"])
        XCTAssertEqual(state.hostName(for: "studio"), "Mac Studio")

        // Removing selected host from host list resets selectedHostId to nil
        PoolReducer.setHosts(state: &state, hosts: [hosts[2]])
        XCTAssertNil(state.selectedHostId)
        XCTAssertFalse(state.showsSessionHost)

        // 402 subscription gating
        let upgrade = URL(string: "https://vapor.town/pricing?plan=pro")!
        PoolReducer.markSubscriptionRequired(state: &state, upgradeURL: upgrade)
        XCTAssertTrue(state.subscriptionRequired)
        XCTAssertEqual(state.upgradeURL, upgrade)

        PoolReducer.clearSubscriptionRequired(state: &state)
        XCTAssertFalse(state.subscriptionRequired)
        XCTAssertNil(state.upgradeURL)
    }

    func testVaporClientCloudRelayURLsBearerAuthAndErrorClassification() throws {
        let relayURL = URL(string: "https://vapor.town/api/relay")!
        let cloudClient = VaporClient(mode: .cloudRelay(baseURL: relayURL, token: "vpr_tok_123"))

        let tasksReq = try cloudClient.buildRequest(method: "GET", path: "/v1/tasks")
        XCTAssertEqual(tasksReq.url?.absoluteString, "https://vapor.town/api/relay/v1/tasks")
        XCTAssertEqual(tasksReq.value(forHTTPHeaderField: "Authorization"), "Bearer vpr_tok_123")

        let wsReq = try cloudClient.buildWebSocketRequest()
        XCTAssertEqual(wsReq.url?.absoluteString, "wss://vapor.town/api/relay/v1/events")
        XCTAssertEqual(wsReq.value(forHTTPHeaderField: "Authorization"), "Bearer vpr_tok_123")

        let pushReq = try cloudClient.buildCloudRequest(method: "POST", path: "/api/devices/push-token")
        XCTAssertEqual(pushReq.url?.absoluteString, "https://vapor.town/api/devices/push-token")
        XCTAssertEqual(pushReq.value(forHTTPHeaderField: "Authorization"), "Bearer vpr_tok_123")

        // Local daemon mode has no Bearer header and maps directly to /v1/...
        let localClient = VaporClient(mode: .local(.defaultLocal))
        let localReq = try localClient.buildRequest(method: "GET", path: "/v1/health")
        XCTAssertEqual(localReq.url?.absoluteString, "http://127.0.0.1:7845/v1/health")
        XCTAssertNil(localReq.value(forHTTPHeaderField: "Authorization"))

        let localWS = try localClient.buildWebSocketRequest()
        XCTAssertEqual(localWS.url?.absoluteString, "ws://127.0.0.1:7845/v1/events")
        XCTAssertNil(localWS.value(forHTTPHeaderField: "Authorization"))

        // 402 Payment Required classification
        let body402 = Data(#"{"error":"Upgrade to Pro","upgrade_url":"https://vapor.town/pricing"}"#.utf8)
        let err402 = VaporClient.classifyHTTPError(statusCode: 402, data: body402)
        XCTAssertEqual(
            err402,
            .subscriptionRequired(
                upgradeURL: URL(string: "https://vapor.town/pricing"),
                message: "Upgrade to Pro"
            )
        )

        // 401 Unauthorized classification
        XCTAssertEqual(VaporClient.classifyHTTPError(statusCode: 401, data: Data()), .unauthorized)

        // 409 Conflict classification
        let body409 = Data(#"{"error":"active leases","active_sessions":3}"#.utf8)
        XCTAssertEqual(VaporClient.classifyHTTPError(statusCode: 409, data: body409), .conflict(activeSessions: 3))
    }

    func testRelaySessionConfigurationEnforcesTLS13ForPostQuantumHandshake() {
        let config = VaporClient.makeRelaySessionConfiguration()
        XCTAssertEqual(config.timeoutIntervalForRequest, 15)
        #if canImport(Security)
        XCTAssertFalse(config.waitsForConnectivity)
        XCTAssertEqual(config.tlsMinimumSupportedProtocolVersion, .TLSv13)
        #endif
    }
}
