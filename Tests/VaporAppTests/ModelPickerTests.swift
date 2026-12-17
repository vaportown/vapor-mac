// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

// Avoid local account and installation discovery in the dispatch fixtures.
private let dispatchEnvironment = ["VAPOR_DAEMON_URL": DaemonEndpoint.defaultLocal.rawString, "VAPOR_MAC_LOG_PATH": "/dev/null"]

@MainActor
final class ModelPickerTests: XCTestCase {
    func testSheetTargetsRetainFortyFourPointsAfterScalingAndPixelRounding() {
        // Leave room for a full physical pixel at each edge on a 2x display.
        let displayed = VaporTheme.sheetTouch * 377 / 393
        XCTAssertGreaterThanOrEqual(displayed - 1, 44)
    }

    func testOfflineComposerSkipsStoredCloudCredentials() {
        var reads = 0
        let store = PoolStore(
            environment: dispatchEnvironment.filter { $0.key != "VAPOR_DAEMON_URL" },
            allowConnections: false,
            loadCloudToken: {
                reads += 1
                return nil
            },
            locateRex: { nil })
        XCTAssertFalse(store.hasDaemonURLEnvOverride)
        XCTAssertEqual(reads, 0)
        XCTAssertNil(store.cloudToken)
    }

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
            _ = try await NativeModelDispatch.start(request, endpoint: .defaultLocal, run: run)
            XCTFail("A lost receipt has an unknown outcome.")
        } catch { XCTAssertEqual(error as? NativeModelDispatch.StartError, .unconfirmed) }
        let custom = try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:9876"))
        do {
            _ = try await NativeModelDispatch.start(request, endpoint: custom, run: run)
            XCTFail("The local credential belongs to a single endpoint.")
        } catch { XCTAssertEqual(calls, 1) }
        var identified = false
        do {
            let writing = DispatchRequest(prompt: "Read https://example.org", hostId: "this-mac", route: preference)
            _ = try await NativeModelDispatch.start(writing, endpoint: .defaultLocal, personPrompt: true) { args, input, _ in
                identified = args.last == "--person-prompt"
                XCTAssertEqual(input, Data(writing.prompt.utf8))
                return Data()
            }
        } catch { XCTAssertEqual(error as? NativeModelDispatch.StartError, .unconfirmed) }
        XCTAssertTrue(identified)
        XCTAssertEqual(NativeModelDispatch.refusal(in: Data(#"{"status":422,"error":"No parallel runner is available."}"#.utf8)),
                       .httpError(statusCode: 422, message: "No parallel runner is available."))
        XCTAssertNil(NativeModelDispatch.refusal(in: Data(#"{"status":504,"error":"Unknown"}"#.utf8)))
        XCTAssertNil(NativeModelDispatch.refusal(in: Data(#"{"status":422,"error":"two\nlines"}"#.utf8)))
        let auth = try XCTUnwrap(NativeModelDispatch.refusal(in: Data(#"{"status":403,"error":"private detail"}"#.utf8)))
        XCTAssertFalse(auth.localizedDescription.contains("private detail"))
    }

    // spec[verify writing.send.draft-only]
    func testDispatchAgainReplacesThePriorProviderWithoutSending() {
        let store = PoolStore(environment: dispatchEnvironment, allowConnections: false, locateRex: { nil })
        let model = MainWindowModel(defaults: nil)
        let cases: [(ProviderKind, ProviderKind?)] = [
            (.antigravity, .antigravity), (.unknown("future"), nil), (.codex, .codex), (.claude, .claude)
        ]
        for (provider, expected) in cases {
            store.selectedProvider = provider == .codex ? .claude : .codex
            let task = TaskRecord(id: "original", prompt: "launch", title: "fixture", provider: provider,
                                  cwd: "/tmp", project: "demo", rexSession: "demo", state: .launching,
                                  headline: "", createdAtSecs: 1, updatedAtSecs: 1)
            SessionActions.dispatchAgain(task, store: store, model: model)
            XCTAssertEqual(store.selectedProvider, expected)
            XCTAssertEqual(store.dispatchPrompt, task.prompt)
            XCTAssertTrue(store.pendingDispatches.isEmpty)
        }
    }

    func testProviderLaunchCannotDropTheReceiptOrMixSelections() async throws {
        let key = NativeModelDispatch.Receipt.start(String(repeating: "1", count: 32))
        let capture = try XCTUnwrap(ReviewedCapture(kind: .text, data: Data("selection".utf8)))
        let cases: [(DispatchRequest, NativeModelDispatch.Receipt?)] = [
            (.init(prompt: "launch", provider: .codex, hostId: "studio"), nil),
            (.init(prompt: "launch", provider: .codex), key),
            (.init(prompt: "launch", provider: .unknown("other"), hostId: "studio"), key),
            (.init(prompt: "launch", provider: .codex, hostId: "studio", route: .init()), key),
            (.init(prompt: "launch", provider: .codex, hostId: "studio", capture: capture), key)
        ]
        for (request, receipt) in cases {
            do {
                _ = try await NativeModelDispatch.start(request, endpoint: .defaultLocal, receipt: receipt) { _, _, _ in
                    XCTFail("No launch was authorized")
                    return Data()
                }
                XCTFail("An incomplete provider request cannot start a session")
            } catch { XCTAssertEqual(error as? NativeModelDispatch.StartError, .unconfirmed) }
        }
    }

    func testProviderReceiptRequiresTheDefaultEndpointAndMatchingHost() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let custom = try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:9876"))
        let relay = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture")
        let features = #"{"host":"studio","features":["local-dispatch-provider-receipts-v1"]}"#
        ModelDispatchProtocol.reset(meta: 200, write: 0, metadata: features)
        for mode in [relay, .local(custom)] {
            let client = VaporClient(mode: mode, session: session)
            let host = try await client.providerReceiptHost(hostId: "studio")
            XCTAssertNil(host)
        }
        XCTAssertTrue(ModelDispatchProtocol.requests.isEmpty)
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        for received in ["", "  ", "another"] {
            ModelDispatchProtocol.reset(meta: 200, write: 0,
                                        metadata: features.replacingOccurrences(of: "studio", with: received))
            do {
                _ = try await client.providerReceiptHost(hostId: "studio")
                XCTFail("This is not the selected host")
            } catch { XCTAssertEqual(error as? VaporClientError, .invalidResponse) }
            XCTAssertEqual(ModelDispatchProtocol.requests.map(\.method), ["GET"])
        }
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
        let author: String?
        let body: Data
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var exchanges: [Exchange] = []
    nonisolated(unsafe) private static var metaStatus = 200
    nonisolated(unsafe) private static var writeStatus = 422

    nonisolated(unsafe) private static var reply: Data?

    nonisolated(unsafe) private static var metadata: String?

    static func reset(meta: Int, write: Int, receipt: Data? = nil, metadata: String? = nil) {
        lock.withLock {
            exchanges = []; metaStatus = meta; writeStatus = write; reply = receipt
            Self.metadata = metadata
        }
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
                              authenticated: request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture",
                              author: request.value(forHTTPHeaderField: "X-Vapor-Prompt-Author")
                                ?? URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "prompt_author" }?.value,
                              body: bytes)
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
        let features = Self.lock.withLock { Self.metadata } ?? #"{"features":["dispatch-model-selection"]}"#
        let payload = meta ? features : #"{"error":"No parallel runner is available."}"#
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body = method == "POST" ? Self.lock.withLock { Self.reply } : nil
        client?.urlProtocol(self, didLoad: body ?? Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension ModelPickerTests {
    // spec[verify writing.send.draft-only]
    func testLocalSessionRefusalRestoresOnlyAnIdleDraftAndNeverSendsAgain() async throws {
        let features = #"{"host":"studio","features":["dispatch-model-selection","local-dispatch-receipts-v1"]}"#
        try await checkRefusal(features: features, provider: nil)
        try await checkRefusal(features: #"{"host":"studio","features":["local-dispatch-provider-receipts-v1"]}"#, provider: .claude)
    }

    // spec[verify writing.send.draft-only]
    func testRetryRefusalKeepsTheOriginalHostUntilExplicitEdit() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mode = RelayConnectionMode.local(.defaultLocal)
        for (host, available) in [("studio", ["other"]), ("studio", ["one", "two"]), ("caf\u{e9}", ["cafe\u{301}"])] {
            let url = folder.appendingPathComponent(UUID().uuidString)
            let row = PendingDispatch(prompt: "private", composerText: "private", project: nil, provider: .claude,
                                      hostId: host, connection: mode.connectionKey, createdAtSecs: 100)
            var queue = PendingDispatchLedger()
            queue.enqueue(row)
            queue.fail(row.id, message: "Try again", cause: .refused)
            try PendingDispatchFile.encode(queue.unsettled).write(to: url)
            let store = PoolStore(
                session: session, environment: dispatchEnvironment,
                allowConnections: false, connectionModeOverride: mode, locateRex: { nil },
                pendingDispatchesURL: url, currentDraftURL: url.appendingPathExtension("draft"),
                runModelCLI: { _, _, _ in XCTFail("The original host is unavailable"); return Data() })
            store.state.selectedHostId = host
            PoolReducer.setHosts(state: &store.state, hosts: available.map(dispatchHost))
            XCTAssertNil(store.state.selectedHostId)
            ModelDispatchProtocol.reset(meta: 200, write: 500, metadata: #"{"host":"\#(available[0])","features":[]}"#)
            let original = try XCTUnwrap(store.visiblePendingDispatches.first)
            await store.retryDispatch(original)
            XCTAssertEqual(ModelDispatchProtocol.requests.map(\.path), ["/v2/meta"])
            try assertKeptDraft(store, at: url, host: host, provider: .claude)
        }
    }

    private func dispatchHost(_ id: String) -> HostSummary {
        HostSummary(hostId: id, name: id, online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
    }

    private func assertKeptDraft(_ store: PoolStore, at url: URL, host: String?, provider: ProviderKind?,
                                 next: ProviderKind? = nil) throws {
        store.flushPendingDispatches()
        XCTAssertEqual(store.dispatchPrompt, "")
        XCTAssertEqual(store.selectedProvider, next)
        guard let row = store.visiblePendingDispatches.first else { return XCTFail("Lost the refused draft") }
        XCTAssertTrue(SessionIdentity.same(row.hostId, host))
        XCTAssertEqual(row.failureCause, .refused)
        XCTAssertNil(row.launchID)
        XCTAssertEqual(row.provider, provider)
        let saved = try XCTUnwrap(PendingDispatchFile.decode(Data(contentsOf: url))?.first)
        XCTAssertEqual(saved.id, row.id)
        XCTAssertTrue(SessionIdentity.same(saved.hostId, host))
        XCTAssertEqual(saved.composerText, "private")
        XCTAssertEqual(saved.provider, provider)
        XCTAssertEqual(saved.route, row.route)
        XCTAssertNil(saved.launchID)
        XCTAssertTrue(store.editFailedDispatch(row.id))
        XCTAssertEqual(store.dispatchPrompt, "private")
        XCTAssertEqual(store.selectedProvider, provider)
        XCTAssertTrue(store.pendingDispatches.isEmpty)
    }

    // spec[verify writing.send.draft-only]
    func testLateLaunchRefusalCannotTakeOverAnotherComposer() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        enum Change { case provider, model, draft, host, connection, settings }
        let cases: [(target: String?, hosts: [String], provider: ProviderKind?, pin: Bool, next: Change?)] = [
            ("studio", ["other"], .claude, true, nil),
            ("studio", ["one", "two"], nil, true, nil),
            (nil, ["other"], .claude, true, nil),
            (nil, ["one", "two"], .claude, true, nil),
            (nil, ["other"], nil, false, nil),
            ("studio", ["studio"], .claude, true, .provider),
            ("studio", ["studio"], nil, true, .model),
            ("studio", ["studio"], .claude, true, .draft),
            ("studio", ["studio", "other"], .claude, true, .host),
            ("studio", ["studio"], .claude, true, .connection),
            ("studio", ["studio"], .claude, true, .settings)
        ]
        for change in cases {
            let features = change.pin
                ? #"{"host":"studio","features":["dispatch-model-selection","local-dispatch-receipts-v1","local-dispatch-provider-receipts-v1"]}"#
                : #"{"host":"studio","features":["dispatch-model-selection"]}"#
            ModelDispatchProtocol.reset(meta: 200, write: 500, metadata: features)
            let url = folder.appendingPathComponent(UUID().uuidString)
            var calls = 0
            weak var composer: PoolStore?
            let hosts = change.hosts.map(dispatchHost)
            let store = PoolStore(
                session: session, environment: dispatchEnvironment,
                allowConnections: false, connectionModeOverride: change.next == .settings ? nil : .local(.defaultLocal),
                locateRex: { nil },
                pendingDispatchesURL: url, currentDraftURL: url.appendingPathExtension("draft"),
                runModelCLI: { args, _, _ in
                    calls += 1
                    XCTAssertEqual(args.contains("--request-id"), change.pin)
                    let store = try XCTUnwrap(composer)
                    PoolReducer.setHosts(state: &store.state, hosts: hosts)
                    switch change.next {
                    case .provider:
                        store.selectedProvider = .codex
                    case .model:
                        store.modelPreference = .init()
                    case .host:
                        store.selectHost("other")
                        store.selectHost("studio")
                    case .draft:
                        store.selectHost("other")
                        store.dispatchPrompt = "next"
                        store.dispatchPrompt = ""
                        store.selectHost("studio")
                    case .connection:
                        let owner = store.currentDraft
                        let other = try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:17845"))
                        store.connectionModeOverride = .local(other)
                        store.dispatchPrompt = "other draft"
                        store.connectionModeOverride = .local(.defaultLocal)
                        XCTAssertTrue(store.currentDraft === owner)
                    case .settings:
                        let original = store.daemonURLString
                        store.daemonURLString = "http://127.0.0.1:17845"
                        XCTAssertNotEqual(store.connectionMode, .local(.defaultLocal))
                        store.daemonURLString = original
                        XCTAssertEqual(store.connectionMode, .local(.defaultLocal))
                    case nil:
                        break
                    }
                    if change.provider == nil { throw NativeModelDispatch.StartError.insideSession }
                    throw VaporClientError.httpError(statusCode: 422, message: "Refused")
                })
            composer = store
            store.state.selectedHostId = change.target
            store.modelPreference = .init(choice: .astra)
            store.selectedProvider = change.provider
            store.dispatchPrompt = "private"
            await store.dispatchAndWaitForRefresh()
            XCTAssertEqual(calls, 1)
            XCTAssertFalse(ModelDispatchProtocol.requests.contains { $0.method == "POST" })
            if change.next == .model { XCTAssertEqual(store.modelPreference, .init()) }
            if change.next == .connection {
                let disk = CurrentPromptDraft(file: url.appendingPathExtension("draft"))
                XCTAssertEqual(disk.body.text, "other draft")
                XCTAssertEqual(store.dispatchPrompt, "other draft")
                let row = try XCTUnwrap(store.visiblePendingDispatches.first)
                XCTAssertFalse(store.editFailedDispatch(row.id))
                store.dispatchPrompt = ""
            }
            try assertKeptDraft(store, at: url, host: change.pin ? "studio" : nil,
                                provider: change.provider, next: change.next == .provider ? .codex : nil)
        }
    }

    // spec[verify writing.send.draft-only]
    func testChangingLocalEndpointWhileSavingCannotConsumeTheNextDraft() async throws {
        try await checkSaving(.endpoint)
    }

    // spec[verify writing.send.draft-only]
    func testSavingOnlyConsumesTheSubmittedProviderChoice() async throws {
        for change in [WhileSaving.otherHost, .reselected, .newProvider, .sameHost, .returning] {
            try await checkSaving(change)
        }
    }

    private enum WhileSaving { case endpoint, otherHost, reselected, newProvider, sameHost, returning }

    private func checkSaving(_ change: WhileSaving) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = folder.appendingPathComponent("draft.json")
        let queue = folder.appendingPathComponent("pending.json")
        let target = DispatchQueue(label: "test.pending-dispatch")
        let other = try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:17845"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        ModelDispatchProtocol.reset(meta: 500, write: 500)
        let store = PoolStore(
            session: session, environment: dispatchEnvironment,
            allowConnections: false, connectionModeOverride: .local(.defaultLocal), locateRex: { nil },
            pendingDispatchesURL: queue, pendingWriteTarget: target, currentDraftURL: draft,
            runModelCLI: { _, _, _ in XCTFail("Preflight did not complete"); return Data() })
        let owner = store.currentDraft
        PoolReducer.setHosts(state: &store.state, hosts: ["studio", "other"].map(dispatchHost))
        store.selectHost("studio")
        store.selectedProvider = .claude
        store.dispatchPrompt = "private"
        let queued = expectation(description: "The prompt entered the queue")
        withObservationTracking { _ = store.pendingDispatches.pending.count } onChange: { queued.fulfill() }
        target.suspend()
        let sending = Task { await store.dispatchTask() }
        do {
            defer { target.resume() }
            await fulfillment(of: [queued], timeout: 3)
            switch change {
            case .endpoint:
                store.connectionModeOverride = .local(other)
                store.dispatchPrompt = "other draft"
                store.selectedProvider = .codex
                XCTAssertTrue(store.currentDraft.flush())
            case .sameHost:
                store.selectedProvider = .claude
            case .otherHost, .reselected, .newProvider, .returning:
                store.selectHost("other")
                if change == .reselected { store.selectedProvider = .claude }
                if change == .newProvider { store.selectedProvider = .codex }
                if change == .returning { store.selectHost("studio") }
            }
        }
        await sending.value
        store.flushPendingDispatches()
        XCTAssertTrue(owner.flush())
        let expectedText = change == .endpoint ? "other draft" : ""
        let expectedProvider: ProviderKind?
        switch change {
        case .endpoint, .newProvider: expectedProvider = .codex
        case .reselected, .sameHost: expectedProvider = .claude
        case .otherHost, .returning: expectedProvider = nil
        }
        XCTAssertEqual(CurrentPromptDraft(file: draft).body.text, expectedText, "\(change)")
        XCTAssertEqual(store.dispatchPrompt, expectedText, "\(change)")
        XCTAssertEqual(store.selectedProvider, expectedProvider, "\(change)")
        XCTAssertEqual(ModelDispatchProtocol.requests.map(\.path), change == .endpoint ? [] : ["/v2/meta"])
        guard let row = store.pendingDispatches.pending.first else { return XCTFail("Lost the queued row after \(change)") }
        let saved = try XCTUnwrap(PendingDispatchFile.decode(Data(contentsOf: queue))?.first)
        XCTAssertEqual(saved.id, row.id)
        XCTAssertEqual(saved.hostId, "studio")
        XCTAssertEqual(saved.composerText, "private")
        XCTAssertEqual(saved.provider, .claude)
        XCTAssertEqual(saved.failureCause, .refused)
        XCTAssertNil(saved.launchID)
    }

    private func checkRefusal(features: String, provider: ProviderKind?) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        for writing in [false, true] {
            ModelDispatchProtocol.reset(meta: 200, write: 500, metadata: features)
            let path = folder.appendingPathComponent(UUID().uuidString)
            var calls = 0
            weak var composer: PoolStore?
            let store = PoolStore(
                session: session,
                environment: dispatchEnvironment,
                allowConnections: false, connectionModeOverride: .local(.defaultLocal), locateRex: { nil },
                pendingDispatchesURL: path.appendingPathComponent("pending.json"),
                currentDraftURL: path.appendingPathComponent("draft.json"),
                runModelCLI: { args, _, _ in
                    calls += 1
                    XCTAssertTrue(args.contains("--request-id"))
                    if writing { composer?.dispatchPrompt = "next prompt" }
                    throw NativeModelDispatch.StartError.insideSession
                })
            composer = store
            store.modelPreference = .init(choice: .astra)
            store.selectedProvider = provider
            store.dispatchPrompt = "unsent prompt"
            await store.dispatchAndWaitForRefresh()
            store.flushPendingDispatches()
            XCTAssertEqual(calls, 1)
            XCTAssertFalse(ModelDispatchProtocol.requests.contains { $0.method == "POST" })
            XCTAssertEqual(store.dispatchPrompt, writing ? "next prompt" : "unsent prompt")
            XCTAssertEqual(store.modelPreference.choice, .astra)
            XCTAssertEqual(store.selectedProvider, writing ? nil : provider)
            if writing {
                let row = try XCTUnwrap(store.pendingDispatches.pending.first)
                XCTAssertEqual(row.composerText, "unsent prompt")
                XCTAssertEqual(row.provider, provider)
                XCTAssertNil(row.launchID)
                XCTAssertEqual(row.failureCause, .refused)
            } else {
                XCTAssertTrue(store.pendingDispatches.isEmpty)
                XCTAssertEqual(store.errorMessage, NativeModelDispatch.StartError.insideSession.localizedDescription)
            }
        }
    }

    // spec[verify writing.send.draft-only]
    // spec[verify ui.action.check-before-repeat]
    func testMissingCLIRecoversOnlyANewLaunchAndPreservesAnEarlierCheck() async throws {
        try await checkMissingCLI(provider: nil)
        try await checkMissingCLI(provider: .claude)
    }

    private func checkMissingCLI(provider: ProviderKind?) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let features = #"{"host":"studio","features":["dispatch-model-selection","local-dispatch-receipts-v1","local-dispatch-provider-receipts-v1"]}"#
        let other = dispatchHost("other")
        enum Attempt: CaseIterable { case idle, writing, switching, checking }
        for attempt in Attempt.allCases {
            ModelDispatchProtocol.reset(meta: 200, write: 500, metadata: features)
            let path = folder.appendingPathComponent(UUID().uuidString)
            let url = path.appendingPathComponent("pending.json")
            var keys = [String]()
            weak var composer: PoolStore?
            let store = PoolStore(
                session: session,
                environment: dispatchEnvironment,
                allowConnections: false, connectionModeOverride: .local(.defaultLocal), locateRex: { nil },
                pendingDispatchesURL: url,
                currentDraftURL: path.appendingPathComponent("draft.json"),
                runModelCLI: { args, bytes, endpoint in
                    let saved = try XCTUnwrap(PendingDispatchFile.decode(Data(contentsOf: url))?.first)
                    let key = try XCTUnwrap(saved.launchID)
                    XCTAssertEqual(saved.provider, provider)
                    XCTAssertEqual(args.contains("--provider"), provider != nil)
                    XCTAssertTrue(args.contains(key))
                    XCTAssertEqual(args.contains("--check-receipt"), !keys.isEmpty)
                    keys.append(key)
                    if attempt == .checking, keys.count == 1 { throw NativeModelDispatch.StartError.unconfirmed }
                    if attempt == .writing { composer?.dispatchPrompt = "next" }
                    if attempt == .switching, let composer {
                        PoolReducer.setHosts(state: &composer.state, hosts: [other])
                    }
                    return try await CloudHostLinker.run(executable: path.appendingPathComponent("missing").path,
                                                         arguments: args, input: bytes, endpoint: endpoint,
                                                         timeout: .seconds(1), modelDispatch: true)
                })
            composer = store
            store.modelPreference = .init(choice: .astra)
            store.selectedProvider = provider
            store.dispatchPrompt = "original"
            await store.dispatchAndWaitForRefresh()
            XCTAssertEqual(keys.count, 1)
            switch attempt {
            case .idle:
                XCTAssertEqual(store.dispatchPrompt, "original")
                XCTAssertEqual(store.selectedProvider, provider)
                XCTAssertTrue(store.pendingDispatches.isEmpty)
                XCTAssertNotNil(store.errorMessage)
            case .writing:
                let row = try XCTUnwrap(store.pendingDispatches.pending.first)
                XCTAssertNil(row.launchID)
                XCTAssertEqual(row.failureCause, .refused)
                XCTAssertEqual(row.composerText, "original")
                XCTAssertEqual(store.dispatchPrompt, "next")
            case .switching:
                let row = try XCTUnwrap(store.pendingDispatches.pending.first)
                XCTAssertEqual(row.hostId, "studio")
                XCTAssertEqual(row.provider, provider)
                XCTAssertEqual(row.failureCause, .refused)
                XCTAssertNil(row.launchID)
                XCTAssertTrue(store.dispatchPrompt.isEmpty)
            case .checking:
                let row = try XCTUnwrap(store.pendingDispatches.pending.first)
                await store.retryAndWaitForRefresh(row.id)
                let retained = try XCTUnwrap(store.pendingDispatches.pending.first)
                XCTAssertEqual(keys, [try XCTUnwrap(row.launchID), try XCTUnwrap(retained.launchID)])
                XCTAssertEqual(retained.launchID, row.launchID)
                XCTAssertEqual(retained.failureCause, .unconfirmed)
                XCTAssertEqual(retained.recovery, .checkLaunch)
                XCTAssertTrue(store.dispatchPrompt.isEmpty)
            }
            store.flushPendingDispatches()
            XCTAssertFalse(ModelDispatchProtocol.requests.contains { $0.method == "POST" })
        }
    }


    private func receipt(id: String, host: String?, prompt: String = "launch", block: String? = "pane",
                         session: String? = nil, origin: TaskOrigin? = nil) throws -> Data {
        let task = TaskRecord(id: id, prompt: prompt, title: "fixture", provider: .codex, cwd: "/tmp", project: "demo",
                              rexSession: "demo", rexBlock: block, sessionId: session, state: .launching, headline: "",
                              createdAtSecs: 1, updatedAtSecs: 1, hostId: host, origin: origin)
        return try JSONEncoder().encode(DispatchResponse(task: task))
    }

    // spec[verify writing.send.reconcile]
    func testReceiptRequiresTheExactPromptAndALaunchedSession() async throws {
        let key = String(repeating: "a", count: 32)
        let prompt = "café\n"
        let named = DispatchRequest(prompt: prompt, provider: .claude, hostId: "studio")
        let model = DispatchRequest(prompt: prompt, hostId: "studio", route: .init())
        let invalid = try [
            receipt(id: "original", host: "studio", prompt: prompt, block: nil),
            receipt(id: "original", host: "studio", prompt: "different"),
            receipt(id: "original", host: "studio", prompt: "cafe\u{301}\n"),
            receipt(id: "original", host: "studio", prompt: prompt, origin: .terminal),
            receipt(id: "original", host: "studio", prompt: prompt, origin: .unknown("other")),
            receipt(id: " original", host: "studio", prompt: prompt),
            receipt(id: "orig\u{0}inal", host: "studio", prompt: prompt),
            receipt(id: "original", host: "studio", prompt: prompt, block: "pane\u{a0}"),
            receipt(id: "original", host: "studio", prompt: prompt, block: "pan\ne"),
            receipt(id: "original", host: "studio", prompt: prompt, block: nil, session: " wrapper"),
            receipt(id: "original", host: "studio", prompt: prompt, block: nil, session: "wrap\u{7f}per")
        ]
        let attached = try receipt(id: "original", host: "studio", prompt: prompt, block: nil,
                                   session: "wrapper", origin: .dispatch)
        for (request, action) in [(named, NativeModelDispatch.Receipt.start(key)), (model, .check(key))] {
            for (index, data) in invalid.enumerated() {
                do {
                    _ = try await NativeModelDispatch.start(request, endpoint: .defaultLocal, receipt: action) { _, _, _ in data }
                    XCTFail("Accepted invalid launch reply \(index).")
                } catch { XCTAssertEqual(error as? NativeModelDispatch.StartError, .unconfirmed) }
            }
            let result = try await NativeModelDispatch.start(request, endpoint: .defaultLocal, receipt: action) { _, _, _ in attached }
            XCTAssertEqual(result.task.sessionId, "wrapper")
            XCTAssertEqual(result.task.provider, .codex)
        }
        let oldReply = try receipt(id: "legacy", host: "studio", prompt: prompt, block: nil)
        let legacy = try await NativeModelDispatch.start(model, endpoint: .defaultLocal) { _, _, _ in oldReply }
        XCTAssertEqual(legacy.task.id, "legacy")
    }

    func testLostLocalReplySurvivesRestartAndCanOnlyCheckTheSameHost() async throws {
        try await checkLostReply(provider: nil)
    }

    // spec[verify writing.send.reconcile]
    func testLostProviderReplyChecksOnlyTheOriginalLaunchAfterRestart() async throws {
        for provider in [ProviderKind.claude, .codex, .antigravity] {
            try await checkLostReply(provider: provider)
        }
    }

    private func checkLostReply(provider: ProviderKind?) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("pending.json")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let modelFeatures = #"{"host":"studio","features":["dispatch-model-selection","local-dispatch-receipts-v1"]}"#
        let features = provider == nil ? modelFeatures : #"{"host":"studio","features":[{"name":"local-dispatch-provider-receipts-v1","levels":[1]}]}"#
        let selection = provider.map { ["--provider", $0 == .antigravity ? "agy" : $0.rawValue] } ?? ["--choice", "astra"]
        // The current task can have moved to a different provider since its launch.
        let incomplete = try receipt(id: "unconfirmed", host: "studio", block: nil)
        let success = try receipt(id: "original", host: "studio")
        var calls = [[String]]()
        func makeStore() -> PoolStore {
            PoolStore(session: session, environment: dispatchEnvironment,
                      allowConnections: false, connectionModeOverride: .local(.defaultLocal), locateRex: { nil }, pendingDispatchesURL: url,
                      runModelCLI: { args, bytes, endpoint in
                let saved = try XCTUnwrap(PendingDispatchFile.decode(Data(contentsOf: url))?.first)
                let key = try XCTUnwrap(saved.launchID)
                XCTAssertEqual(key.count, 32)
                XCTAssertEqual(saved.hostId, "studio")
                XCTAssertEqual(saved.provider, provider)
                XCTAssertEqual(saved.route, provider == nil ? .init(choice: .astra) : nil)
                XCTAssertEqual(endpoint, .defaultLocal)
                XCTAssertEqual(bytes, Data("launch".utf8))
                XCTAssertEqual(args, ["dispatch"] + selection + ["--prompt-stdin", "--json",
                                      "--host", "studio", "--request-id", key] + (calls.isEmpty ? [] : ["--check-receipt"]))
                calls.append(args)
                switch calls.count {
                case 1: throw VaporClientError.requestTimedOut(.localDaemon)
                case 2: throw VaporClientError.httpError(statusCode: 422, message: "Check denied")
                case 3: return incomplete
                default: return success
                }
            })
        }
        ModelDispatchProtocol.reset(meta: 200, write: 0, metadata: features)
        let original = makeStore()
        original.modelPreference = .init(choice: .astra)
        original.selectedProvider = provider
        original.dispatchPrompt = "launch"
        await original.dispatchAndWaitForRefresh()
        original.flushPendingDispatches()
        let row = try XCTUnwrap(original.pendingDispatches.pending.first)
        XCTAssertFalse(ModelDispatchProtocol.requests.contains { $0.method == "POST" })
        XCTAssertEqual(row.retryLabel, "Check launch")
        XCTAssertEqual(row.failureCause, .timedOut)
        XCTAssertEqual(original.daemonTimeouts, 1)
        let reopened = makeStore()
        var incompatible = [features.replacingOccurrences(of: "studio", with: "another"),
                            #"{"host":"studio","features":["dispatch-model-selection"]}"#,
                            #"{"host":"studio","features":[]}"#]
        if provider != nil { incompatible.append(modelFeatures) }
        incompatible.append(#"{"host":"another","features":[]}"#)
        let responses = incompatible.map { (200, $0) } + [401, 402, 403, 404, 405].map { ($0, "{}") }
        for (status, meta) in responses {
            ModelDispatchProtocol.reset(meta: status, write: 500, metadata: meta)
            await reopened.retryAndWaitForRefresh(row.id)
            XCTAssertEqual(calls.count, 1)
            XCTAssertFalse(ModelDispatchProtocol.requests.contains { $0.method == "POST" })
            XCTAssertEqual(reopened.pendingDispatches.pending.first?.launchID, row.launchID)
            reopened.flushPendingDispatches()
            let saved = try XCTUnwrap(PendingDispatchFile.decode(Data(contentsOf: url))?.first)
            XCTAssertEqual(saved.launchID, row.launchID)
            XCTAssertEqual(saved.hostId, row.hostId)
            XCTAssertEqual(saved.provider, row.provider)
            XCTAssertEqual(saved.route, row.route)
        }
        ModelDispatchProtocol.reset(meta: 200, write: 0, metadata: features)
        await reopened.retryAndWaitForRefresh(row.id)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(reopened.pendingDispatches.pending.first?.failureCause, .unconfirmed)
        XCTAssertTrue(reopened.dispatchPrompt.isEmpty)
        await reopened.retryAndWaitForRefresh(row.id)
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(reopened.pendingDispatches.pending.first?.launchID, row.launchID)
        XCTAssertNil(reopened.lastDispatch)
        await reopened.retryAndWaitForRefresh(row.id)
        XCTAssertEqual(calls.count, 4)
        if let first = calls.first, let last = calls.last { XCTAssertEqual(first, Array(last.dropLast())) }
        XCTAssertTrue(reopened.pendingDispatches.isEmpty)
        XCTAssertEqual(reopened.lastDispatch?.session, "studio:original")
        XCTAssertEqual(reopened.lastDispatch?.row, row.id)
        XCTAssertEqual(reopened.lastDispatch?.connection, row.connection)
        XCTAssertFalse(ModelDispatchProtocol.requests.contains { $0.method == "POST" })
        reopened.flushPendingDispatches()
        XCTAssertTrue(makeStore().pendingDispatches.isEmpty)
    }

    // spec[verify naming.compat.features]
    func testAReportedHostMismatchCannotReceiveThePromptThroughLegacyDispatch() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let providers: [ProviderKind?] = [.claude, nil]
        for (target, other) in [("studio", "another"), ("caf\u{e9}", "cafe\u{301}")] {
            let metadata = #"{"host":"\#(other)","features":[]}"#
            for provider in providers {
                ModelDispatchProtocol.reset(meta: 200, write: 0, metadata: metadata)
                let path = folder.appendingPathComponent(UUID().uuidString)
                let store = PoolStore(
                    session: session,
                    environment: dispatchEnvironment,
                    allowConnections: false, connectionModeOverride: .local(.defaultLocal), locateRex: { nil },
                    pendingDispatchesURL: path.appendingPathComponent("pending.json"),
                    currentDraftURL: path.appendingPathComponent("draft.json"),
                    runModelCLI: { _, _, _ in XCTFail("The reply named a different Mac"); return Data() })
                store.state.selectedHostId = target
                store.selectedProvider = provider
                store.dispatchPrompt = "private prompt"
                await store.dispatchAndWaitForRefresh()
                XCTAssertEqual(ModelDispatchProtocol.requests.map(\.path), ["/v2/meta"])
                XCTAssertEqual(store.dispatchPrompt, "private prompt")
                XCTAssertEqual(store.selectedProvider, provider)
                XCTAssertTrue(store.pendingDispatches.isEmpty)
            }
        }
    }

    // spec[verify naming.compat.no-feature-list]
    func testAHostWithoutProviderReceiptsGetsOneLegacyWrite() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let cases: [(Int, String?)] = [(200, nil), (200, "studio"), (404, "studio"), (405, "studio")]
        for (code, target) in cases {
            let features = #"{"host":"studio","features":["dispatch-model-selection","local-dispatch-receipts-v1"]}"#
            ModelDispatchProtocol.reset(meta: code, write: 0, metadata: features)
            let store = PoolStore(
                session: session,
                environment: dispatchEnvironment,
                allowConnections: false, connectionModeOverride: .local(.defaultLocal), locateRex: { nil },
                runModelCLI: { _, _, _ in XCTFail("The host lacks provider receipts"); return Data() })
            store.state.selectedHostId = target
            store.selectedProvider = .claude
            store.dispatchPrompt = "launch"
            await store.dispatchAndWaitForRefresh()
            let writes = ModelDispatchProtocol.requests.filter { $0.method == "POST" }
            XCTAssertEqual(writes.map(\.path), ["/v1/dispatch"])
            let request = try JSONDecoder().decode(DispatchRequest.self, from: XCTUnwrap(writes.first).body)
            XCTAssertEqual(request.provider, .claude)
            XCTAssertEqual(request.hostId, target)
            XCTAssertNil(request.route)
            let row = try XCTUnwrap(store.pendingDispatches.pending.first)
            XCTAssertEqual(row.provider, .claude)
            XCTAssertNil(row.launchID)
            XCTAssertEqual(row.failureCause, .timedOut)
        }
    }

    func testAQueuedDraftOnDiskDoesNotProveItsLaunchIDWasSaved() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("pending.json")
        let store = PendingDispatchStore(url: url)
        var ledger = PendingDispatchLedger()
        let row = PendingDispatch(prompt: "launch", composerText: "launch", project: nil, provider: nil, route: .init(),
                                  hostId: nil, connection: "local:test", createdAtSecs: 100)
        ledger.enqueue(row)
        store.save(ledger.unsettled)
        let saved = await store.containsSavedRow(row)
        XCTAssertTrue(saved)
        let bound = try XCTUnwrap(ledger.beginLaunch(row.id, on: "studio"))
        let stale = await store.containsSavedRow(bound)
        XCTAssertFalse(stale)
        store.save(ledger.unsettled)
        let durable = await store.containsSavedRow(bound)
        XCTAssertTrue(durable)
        XCTAssertNil(ledger.beginLaunch(row.id, on: "studio"))
    }

    private func choosePairedMac(_ store: PoolStore) {
        let mac = dispatchHost("paired-mac")
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.hosts = [mac]
        store.state.selectedHostId = mac.hostId
    }

    func testWrongOrMissingReceiptsKeepThePairedLaunchInTheQueue() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let route = SessionModelPreference(choice: .astra)
        let cases: [(String, String?)] = [("", "paired-mac"), (" \n", "paired-mac"), ("task", nil), ("task", "other-mac")]
        for (id, host) in cases {
            let store = PoolStore(session: session, environment: dispatchEnvironment,
                                  allowConnections: false,
                                  connectionModeOverride: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture"),
                                  locateRex: { nil })
            choosePairedMac(store)
            store.modelPreference = route
            store.dispatchPrompt = "launch"
            ModelDispatchProtocol.reset(meta: 200, write: 200, receipt: try receipt(id: id, host: host))
            await store.dispatchAndWaitForRefresh()
            let row = store.pendingDispatches.pending.first
            XCTAssertEqual(row?.failureCause, .unconfirmed)
            XCTAssertEqual(row?.composerText, "launch")
            XCTAssertEqual(row?.hostId, "paired-mac")
            XCTAssertEqual(row?.route, route)
            XCTAssertNil(store.lastDispatch?.session)
            XCTAssertEqual(ModelDispatchProtocol.requests.filter { $0.method == "POST" }.count, 1)
        }
    }

    // spec[verify library.capture.prompt-links+2]
    func testLinkCaptureSignalOnlyAccompaniesTextSentToOneMac() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture"),
                                 session: session, useNativeTransport: false)
        let prompt = "Read https://example.org"
        let route = SessionModelPreference(choice: .astra)
        let file = try XCTUnwrap(ReviewedCapture(kind: .text, data: Data(prompt.utf8)))
        let legacy = DispatchRequest(prompt: prompt, hostId: "paired-mac")
        let routed = DispatchRequest(prompt: prompt, hostId: "paired-mac", route: route)
        let share = DispatchRequest(prompt: prompt, hostId: "paired-mac", route: route, capture: file)
        ModelDispatchProtocol.reset(meta: 200, write: 200, receipt: try receipt(id: "task", host: "paired-mac"))
        _ = try await client.dispatchTask(legacy)
        _ = try await client.dispatchTask(legacy, personPrompt: true)
        _ = try await client.dispatchTask(routed, personPrompt: true)
        _ = try await client.dispatchTask(share, personPrompt: true)
        _ = try await client.dispatchTask(.init(prompt: prompt), personPrompt: true)
        XCTAssertEqual(ModelDispatchProtocol.requests.map(\.author), [nil, "person", "person", nil, nil])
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

    // spec[verify ui.model.choices] spec[verify ui.action.primary]
    func testTheRelayNeedsOneMacForAModelOrUltraBeforeSending() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        let store = PoolStore(session: session, environment: dispatchEnvironment, allowConnections: false,
                              connectionModeOverride: mode, locateRex: { nil })
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true),
                                hosts: ["studio", "laptop"].map(dispatchHost))
        store.dispatchPrompt = "Review this"
        ModelDispatchProtocol.reset(meta: 200, write: 500)
        XCTAssertTrue(DispatchBar.canDispatch(store))
        let automatic = try await store.client.routeForDispatch(.init(), hostId: nil)
        XCTAssertNil(automatic)
        for choice in [SessionModelPreference(choice: .astra), .init(choice: .frontier), .init(ultra: true)] {
            store.modelPreference = choice
            let reason = DispatchBar.sendDisabledReason(store)
            XCTAssertTrue(reason?.contains("Auto") == true && reason?.contains("Ultra") == true)
            XCTAssertFalse(DispatchBar.canDispatch(store))
            do {
                _ = try await store.client.routeForDispatch(choice, hostId: nil)
                XCTFail("The relay needs a Mac for this selection")
            } catch VaporClientError.httpError(422, _) {}
        }
        XCTAssertTrue(ModelDispatchProtocol.requests.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "Review this")

        let row = PendingDispatch(prompt: "Draft", composerText: "Draft", project: nil, provider: nil,
                                  route: store.modelPreference, hostId: nil, connection: mode.connectionKey,
                                  createdAtSecs: 1, phase: .failed("Choose a Mac.", .refused))
        let actions = PendingDispatchActions(row, connection: mode, state: store.state, canEdit: true)
        XCTAssertNil(actions.recovery)
        XCTAssertTrue(actions.canEdit)
        // Local attachments resolve this Mac before model discovery.
        store.composerAttachments = [ComposerAttachment(kind: .file, path: "/tmp/document")]
        XCTAssertTrue(DispatchBar.canDispatch(store))
        store.composerAttachments = []
        store.selectedProvider = .codex
        XCTAssertTrue(DispatchBar.canDispatch(store), "A provider-only launch takes the legacy route.")
        store.selectedProvider = nil
        store.selectHost("studio")
        XCTAssertTrue(DispatchBar.canDispatch(store))
        store.state.connection = .connected(hasInitialSnapshot: false)
        XCTAssertFalse(DispatchBar.canDispatch(store))
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.selectHost(nil)
        store.state.hosts = [dispatchHost("studio")]
        XCTAssertTrue(DispatchBar.canDispatch(store))
        store.state.hosts = []
        XCTAssertFalse(DispatchBar.canDispatch(store))
        store.connectionModeOverride = .local(.defaultLocal)
        XCTAssertTrue(DispatchBar.canDispatch(store))
    }

    func testPairedLaunchPinsHostAndNeverDowngradesOrResubmits() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let store = PoolStore(session: session, environment: dispatchEnvironment,
                              allowConnections: false,
                              connectionModeOverride: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture"),
                              locateRex: { nil })
        choosePairedMac(store)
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
                XCTAssertEqual(sent.author, "person")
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

#if DEBUG
extension ModelPickerTests {
    // spec[verify writing.send.reconcile] spec[verify ui.action.check-before-repeat]
    func testMenuSendChecksOriginalLaunch() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pending = folder.appendingPathComponent("pending.json")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDispatchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        ModelDispatchProtocol.reset(meta: 200, write: 500, metadata:
            #"{"host":"studio","features":["dispatch-model-selection","local-dispatch-receipts-v1"]}"#)
        let prompt = "Check the cafe\u{301} logs.\nExplain the first error."
        let refusal = "Vapor couldn't verify available models on this host. Check Harnesses and retry."
        let launched = TaskRecord(id: "original", prompt: prompt, title: "Check the café logs", provider: .codex,
                                  cwd: "/tmp", project: "demo", rexSession: "demo", rexBlock: "pane", state: .launching,
                                  headline: "", createdAtSecs: 1, updatedAtSecs: 1, hostId: "studio",
                                  facets: ["vapor.routing": .object(["work_class": "routine", "choice": "astra",
                                                                     "family_order": .array(["astra"])])])
        let success = try JSONEncoder().encode(DispatchResponse(task: launched))
        var keys = [String]()
        let store = PoolStore(session: session, environment: dispatchEnvironment, allowConnections: false,
                              findBrowserExecutable: { nil }, connectionModeOverride: .local(.defaultLocal),
                              locateRex: { SnapshotRenderer.rexCommand }, pendingDispatchesURL: pending,
                              currentDraftURL: folder.appendingPathComponent("draft.json"),
                              runModelCLI: { args, bytes, endpoint in
            let saved = try XCTUnwrap(PendingDispatchFile.decode(Data(contentsOf: pending))?.first)
            let key = try XCTUnwrap(saved.launchID)
            XCTAssertEqual(saved.hostId, "studio")
            XCTAssertNil(saved.provider)
            XCTAssertEqual(saved.route, .init(choice: .astra))
            XCTAssertEqual(endpoint, .defaultLocal)
            XCTAssertEqual(bytes, Data(prompt.utf8))
            XCTAssertEqual(args, ["dispatch", "--choice", "astra", "--prompt-stdin", "--json", "--host", "studio",
                                  "--request-id", key] + (keys.count == 2 ? ["--check-receipt"] : []))
            keys.append(key)
            switch keys.count {
            case 1: throw VaporClientError.httpError(statusCode: 422, message: refusal)
            case 2: throw VaporClientError.requestTimedOut(.localDaemon)
            default: return success
            }
        })
        defer { store.flushPendingDispatches() }
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true), accounts: [
            AccountRecord(id: "codex:work", label: "Work", provider: .codex, readiness: .ready)
        ])
        store.browserStatus = .running(version: LocalBrowserDiscovery.pinnedVersion, tabs: [], profiles: [])
        store.sessionsLoaded = true
        store.nowSecs = 1
        var selected: String?
        store.onOpenMainWindow = { _, id in selected = id }

        _ = NSApplication.shared
        VaporFonts.register()
        let menus = VaporOverlayCoordinator()
        let panel = offscreen(SnapshotRenderer.makeRoot(store: store, overlayCoordinator: menus),
                              size: CGSize(width: VaporTheme.panelWidth, height: VaporTheme.panelHeight))
        defer { panel.close() }
        let menu = try XCTUnwrap(panel.contentView)
        @MainActor func editor(in view: NSView) -> VaporComposerTextView? {
            if let editor = view as? VaporComposerTextView { return editor }
            for child in view.subviews {
                if let editor = editor(in: child) { return editor }
            }
            return nil
        }
        @MainActor func press(_ id: String, _ text: String? = nil, inScroll: Bool = false) throws {
            let button = try SnapshotRenderer.element(in: menu, id: id, text: text, inScroll: inScroll, enabled: true)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, id)
        }
        @MainActor func waitFor(_ done: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(done())
            menu.layoutSubtreeIfNeeded()
        }

        let field = try XCTUnwrap(editor(in: menu))
        field.insertText(prompt, replacementRange: NSRange(location: 0, length: 0))
        try press("vapor.dispatch.model", "Model, Auto")
        for key: KeyEquivalent in [.downArrow, .rightArrow, .downArrow, .return] {
            XCTAssertTrue(menus.handleHardwareKey(key))
        }
        XCTAssertEqual(store.modelPreference, .init(choice: .astra))
        XCTAssertTrue(keys.isEmpty)
        _ = try SnapshotRenderer.element(in: menu, id: "vapor.dispatch.model", text: "Model, Astra")
        try press("vapor.dispatch.send", "Send prompt")
        try await waitFor { store.notice?.message == refusal }
        let refusedKey = try XCTUnwrap(keys.first)
        XCTAssertTrue(store.visiblePendingDispatches.isEmpty)
        XCTAssertEqual(Data(store.dispatchPrompt.utf8), Data(prompt.utf8))
        XCTAssertEqual(Data(field.string.utf8), Data(prompt.utf8))
        XCTAssertTrue(store.currentDraft.canRestoreSubmitted)
        XCTAssertNil(store.currentDraft.previous(.submitted), "The menu already shows the refused prompt in the editor")
        _ = try SnapshotRenderer.element(in: menu, text: refusal)
        _ = try SnapshotRenderer.element(in: menu, id: "vapor.dispatch.model", text: "Model, Astra")
        try await checkpoint("menu-model-refused", in: menu)
        try press("vapor.notice.dismiss")

        try press("vapor.dispatch.send", "Send prompt")
        try await waitFor { store.visiblePendingDispatches.first?.failureCause == .timedOut }
        await store.refreshTasksTask?.value
        let row = try XCTUnwrap(store.visiblePendingDispatches.first)
        let originalKey = try XCTUnwrap(row.launchID)
        XCTAssertNotEqual(originalKey, refusedKey)
        XCTAssertEqual(keys, [refusedKey, originalKey])
        XCTAssertTrue(field.string.isEmpty && store.dispatchPrompt.isEmpty)
        XCTAssertNil(store.lastDispatch)
        _ = try SnapshotRenderer.element(in: menu, text: "Launch unconfirmed · choose Check launch", inScroll: true)
        try await checkpoint("menu-launch-unconfirmed", in: menu)
        try press("vapor.dispatch.pending.failed", row.title + ", Launch unconfirmed", inScroll: true)
        XCTAssertEqual(selected, row.id)

        let detail = offscreen(SnapshotRenderer.makeMainWindow(store: store) { model, _ in
            model.navigate(selecting: selected, store: store)
        }, size: MainWindowMetrics.defaultSize)
        defer { detail.close() }
        let view = try XCTUnwrap(detail.contentView)
        let check = try SnapshotRenderer.element(in: view, id: "vapor.dispatch.pending.detail.retry",
                                                 text: "Check launch", inScroll: true, enabled: true)
        try await checkpoint("menu-check-launch", in: view)
        XCTAssertEqual(check.accessibilityPerformPress?(), true)
        try await waitFor { store.state.tasks.count == 1 }
        await store.refreshTasksTask?.value
        XCTAssertEqual(keys, [refusedKey, originalKey, originalKey])
        XCTAssertFalse(ModelDispatchProtocol.requests.contains { $0.method == "POST" })
        XCTAssertTrue(store.visiblePendingDispatches.isEmpty)
        XCTAssertEqual(store.state.tasks.map(\.hostIdentity), ["studio:original"])
        XCTAssertEqual(store.lastDispatch?.session, "studio:original")
        XCTAssertEqual(store.lastDispatch?.row, row.id)
        _ = try SnapshotRenderer.element(in: menu, id: "vapor.dispatch.model", text: "Model, Astra")
        let recovered = try SnapshotRenderer.element(in: menu, id: "vapor.task.original", inScroll: true)
        let label = try XCTUnwrap(recovered.accessibilityLabel?())
        XCTAssertTrue(label.contains("Requested Astra"), label)
        try await checkpoint("menu-launch-found", in: menu)
    }

    private func offscreen<V: View>(_ view: V, size: CGSize) -> NSWindow {
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: SnapshotRenderer.snapshotAppearance)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }

    private func checkpoint(_ name: String, in view: NSView) async throws {
        guard let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"] else { return }
        // Only the optional PNG waits for the list’s visual transition. The test waits on state and controls.
        try await Task.sleep(for: .seconds(SessionListMotion.flashDuration))
        view.displayIfNeeded()
        let url = URL(fileURLWithPath: folder).appendingPathComponent(name + ".png")
        try SnapshotRenderer.writePNG(view, to: url, size: view.bounds.size)
    }
}
#endif
