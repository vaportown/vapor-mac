// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

@MainActor
final class ModelPickerTests: XCTestCase {
    func testDevicePreferenceAndKeyboardDrillDown() async throws {
        let name = "vapor.model-fixture." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var preference = SessionModelPreference(defaults: defaults)
        XCTAssertEqual(preference, .init())
        let menus = VaporOverlayCoordinator()
        let binding = Binding(get: { preference }, set: { preference = $0; preference.save(in: defaults) })
        XCTAssertFalse(menus.handleHardwareKey(".", modifiers: .command))
        menus.showModelPicker(preference: binding) { true }
        let picker = try XCTUnwrap(menus.modelPicker)
        await picker.refreshSupport()
        XCTAssertEqual(SessionModelChoice.roots, [.auto, .frontier, .standard, .light])
        XCTAssertEqual(SessionModelChoice.frontier.children, [.fable, .astra, .carbon])
        XCTAssertEqual(SessionModelChoice.standard.children, [.opus, .neon, .sol])
        XCTAssertEqual(SessionModelChoice.light.children, [.sonnet, .terra, .hydrogen])
        for tier in SessionModelChoice.roots.dropFirst() {
            XCTAssertEqual(Set(tier.children.compactMap(\.provider)), [.claude, .codex, .antigravity])
        }
        XCTAssertTrue(menus.handleHardwareKey(.downArrow))
        XCTAssertTrue(menus.handleHardwareKey(.rightArrow))
        XCTAssertEqual(picker.highlighted, .fable)
        XCTAssertTrue(menus.handleHardwareKey(.downArrow))
        XCTAssertTrue(menus.handleHardwareKey(".", modifiers: .command))
        XCTAssertTrue(menus.handleHardwareKey(.return))
        XCTAssertFalse(menus.isMenuOpen)
        XCTAssertEqual(SessionModelPreference(defaults: defaults), .init(choice: .astra, ultra: true))
        menus.showModelPicker(preference: binding) { false }
        await menus.modelPicker?.refreshSupport()
        XCTAssertEqual(menus.modelPicker?.highlighted, .astra)
        XCTAssertTrue(menus.handleHardwareKey(.leftArrow))
        XCTAssertEqual(menus.modelPicker?.highlighted, .frontier)
        XCTAssertTrue(menus.handleHardwareKey(.return))
        XCTAssertTrue(menus.isMenuOpen, "An old host cannot silently commit a tier.")
        XCTAssertTrue(menus.handleHardwareKey(".", modifiers: .command))
        XCTAssertTrue(menus.handleHardwareKey(.upArrow))
        XCTAssertTrue(menus.handleHardwareKey(.return))
        XCTAssertEqual(preference, .init())
    }

    func testLocalCommandSendsOneRawPromptAndRequiresTheLocalCredentialOwner() async throws {
        let preference = SessionModelPreference(choice: .carbon, ultra: true)
        let request = DispatchRequest(prompt: "    private\n--ultra\n\n", project: "test", cwd: "/test", hostId: "this-mac", route: preference)
        var calls = 0
        let run: ForumSessionTarget.CLIRunner = { args, input, endpoint in
            calls += 1
            XCTAssertEqual(args, ["dispatch", "--choice", "carbon", "--ultra", "--prompt-stdin", "--json",
                                  "--project", "test", "--cwd", "/test", "--host", "this-mac"])
            XCTAssertEqual(input, Data(request.prompt.utf8))
            XCTAssertEqual(endpoint, .defaultLocal)
            return Data()
        }
        do {
            _ = try await NativeModelDispatch.start(request, route: preference, endpoint: .defaultLocal, run: run)
            XCTFail("A lost receipt has an unknown outcome.")
        } catch { XCTAssertEqual(error as? NativeModelDispatch.StartError, .unconfirmed) }
        let custom = try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:9876"))
        do {
            _ = try await NativeModelDispatch.start(request, route: preference, endpoint: custom, run: run)
            XCTFail("The local credential belongs to a single endpoint.")
        } catch { XCTAssertEqual(calls, 1) }
        XCTAssertEqual(NativeModelDispatch.refusal(in: Data(#"{"status":422,"error":"No parallel runner is available."}"#.utf8)),
                       .httpError(statusCode: 422, message: "No parallel runner is available."))
        XCTAssertNil(NativeModelDispatch.refusal(in: Data(#"{"status":504,"error":"Unknown"}"#.utf8)))
        XCTAssertNil(NativeModelDispatch.refusal(in: Data(#"{"status":422,"error":"two\nlines"}"#.utf8)))
        let auth = try XCTUnwrap(NativeModelDispatch.refusal(in: Data(#"{"status":403,"error":"private detail"}"#.utf8)))
        XCTAssertFalse(auth.localizedDescription.contains("private detail"))
    }

    func testPendingRowsPreserveExactRouteAndLegacyProviderAcrossRestart() throws {
        let route = SessionModelPreference(choice: .terra, ultra: true)
        let selected = PendingDispatch(prompt: "one", composerText: "one", project: nil, provider: nil, route: route,
                                       hostId: "mine", createdAtSecs: 10)
        let legacy = PendingDispatch(prompt: "two", composerText: "two", project: nil, provider: .codex,
                                     hostId: "mine", createdAtSecs: 10)
        let data = try PendingDispatchFile.encode([selected, legacy])
        let decoded = try XCTUnwrap(PendingDispatchFile.decode(data))
        XCTAssertEqual(decoded.map(\.route), [route, nil])
        XCTAssertEqual(decoded.map(\.provider), [nil, .codex])
        XCTAssertThrowsError(try route.dispatchRoute(features: nil))
        XCTAssertThrowsError(try SessionModelPreference(ultra: true).dispatchRoute(features: nil))
        XCTAssertNil(try SessionModelPreference().dispatchRoute(features: nil))
        XCTAssertEqual(try route.dispatchRoute(features: DaemonFeatures(version: nil, features: ["dispatch-model-selection"])), route)
    }
}

private final class ModelDispatchProtocol: URLProtocol, @unchecked Sendable {
    struct Exchange {
        let method: String
        let path: String
        let host: String?
        let authenticated: Bool
        let body: Data
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var exchanges: [Exchange] = []
    nonisolated(unsafe) private static var metaStatus = 200
    nonisolated(unsafe) private static var writeStatus = 422

    nonisolated(unsafe) private static var reply: Data?

    static func reset(meta: Int, write: Int, receipt: Data? = nil) {
        lock.withLock { exchanges = []; metaStatus = meta; writeStatus = write; reply = receipt }
    }
    static var requests: [Exchange] { lock.withLock { exchanges } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        var bytes = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 2048)
            var count = stream.read(&buffer, maxLength: buffer.count)
            while count > 0 {
                bytes.append(contentsOf: buffer.prefix(count))
                count = stream.read(&buffer, maxLength: buffer.count)
            }
        }
        let method = request.httpMethod ?? "GET"
        let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "host_id" }?.value
        let record = Exchange(method: method, path: url.path, host: host,
                              authenticated: request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture", body: bytes)
        let meta = url.path.hasSuffix("/v2/meta")
        let status = Self.lock.withLock {
            Self.exchanges.append(record)
            return meta ? Self.metaStatus : (method == "POST" ? Self.writeStatus : 404)
        }
        if status == 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!
        let payload = meta ? #"{"features":["dispatch-model-selection"]}"# : #"{"error":"No parallel runner is available."}"#
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body = method == "POST" ? Self.lock.withLock { Self.reply } : nil
        client?.urlProtocol(self, didLoad: body ?? Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension ModelPickerTests {
    private func receipt(id: String, host: String?) throws -> Data {
        let task = TaskRecord(id: id, prompt: "launch", title: "fixture", provider: .codex, cwd: "/tmp", project: "demo",
                              rexSession: "demo", state: .launching, headline: "", createdAtSecs: 1, updatedAtSecs: 1,
                              hostId: host)
        return try JSONEncoder().encode(DispatchResponse(task: task))
    }

    func testWrongOrMissingReceiptsKeepThePairedLaunchInTheQueue() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let route = SessionModelPreference(choice: .astra)
        let cases: [(String, String?)] = [("", "paired-mac"), (" \n", "paired-mac"), ("task", nil), ("task", "other-mac")]
        for (id, host) in cases {
            let store = PoolStore(session: session, environment: ["VAPOR_MAC_LOG_PATH": "/dev/null"],
                                  allowConnections: false, connectionModeOverride: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture"))
            store.state.selectedHostId = "paired-mac"
            store.modelPreference = route
            store.dispatchPrompt = "launch"
            ModelDispatchProtocol.reset(meta: 200, write: 200, receipt: try receipt(id: id, host: host))
            await store.dispatchAndWaitForRefresh()
            let row = store.pendingDispatches.pending.first
            XCTAssertEqual(row?.failureCause, .unconfirmed)
            XCTAssertEqual(row?.composerText, "launch")
            XCTAssertEqual(row?.hostId, "paired-mac")
            XCTAssertEqual(row?.route, route)
            XCTAssertNil(store.lastDispatchedTaskId)
            XCTAssertEqual(ModelDispatchProtocol.requests.filter { $0.method == "POST" }.count, 1)
        }
    }

    func testLegacyReceiptMayOmitTheHostButCannotOverrideIt() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture"),
                                 session: session, useNativeTransport: false)
        let request = DispatchRequest(prompt: "launch", hostId: "paired-mac")
        ModelDispatchProtocol.reset(meta: 200, write: 200, receipt: try receipt(id: "task", host: nil))
        let result = try await client.dispatchTask(request)
        XCTAssertEqual(result.task.id, "task")
        for reply in try [receipt(id: "task", host: "other-mac"), receipt(id: " ", host: nil)] {
            ModelDispatchProtocol.reset(meta: 200, write: 200, receipt: reply)
            do {
                _ = try await client.dispatchTask(request)
                XCTFail("The answer did not identify a session on the selected Mac.")
            } catch { XCTAssertEqual(error as? VaporClientError, .invalidResponse) }
        }
    }

    func testPairedLaunchPinsHostAndNeverDowngradesOrResubmits() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845", "VAPOR_MAC_LOG_PATH": "/dev/null"],
                              allowConnections: false, connectionModeOverride: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture"))
        store.state.selectedHostId = "paired-mac"
        let choice = SessionModelPreference(choice: .astra, ultra: true)
        store.modelPreference = choice
        let draft = "    first line\n  second line\n\n"
        for status in [404, 503, 200] {
            ModelDispatchProtocol.reset(meta: status, write: 422)
            store.dispatchPrompt = draft
            await store.dispatchAndWaitForRefresh()
            let requests = ModelDispatchProtocol.requests
            XCTAssertEqual(requests.map(\.path), status == 200 ? ["/api/relay/v2/meta", "/api/relay/v2/dispatch"] : ["/api/relay/v2/meta"])
            XCTAssertTrue(requests.allSatisfy { $0.host == "paired-mac" && $0.authenticated })
            XCTAssertEqual(store.dispatchPrompt, draft)
            XCTAssertEqual(store.modelPreference, choice)
            XCTAssertTrue(store.pendingDispatches.isEmpty)
            if status == 200 {
                let sent = try XCTUnwrap(requests.last)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
                XCTAssertEqual(Set(json.keys), ["prompt", "host_id", "route"])
                XCTAssertEqual(json["host_id"] as? String, "paired-mac")
                XCTAssertEqual(json["prompt"] as? String, draft)
                XCTAssertEqual(json["route"] as? [String: AnyHashable], ["choice": "astra", "ultra": true])
            }
        }
        ModelDispatchProtocol.reset(meta: 200, write: 0)
        await store.dispatchAndWaitForRefresh()
        XCTAssertEqual(ModelDispatchProtocol.requests.filter { $0.method == "POST" }.map(\.path), ["/api/relay/v2/dispatch"])
        let unanswered = try XCTUnwrap(store.pendingDispatches.pending.first)
        XCTAssertEqual(unanswered.failureCause, .timedOut)
        XCTAssertEqual(unanswered.composerText, draft)
        XCTAssertEqual(unanswered.route, choice)
    }
}
