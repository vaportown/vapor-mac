// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import SwiftUI
import VaporUI
import XCTest
import VaporMacCore
@testable import VaporApp

/// A daemon that answers `POST /v1/tasks/{id}/focus` as the test says, per session, and
/// can hold an answer until the test lets it go.
private final class FocusProtocol: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var status = 200
        var body = ""
        /// Answer only once the test calls `release(_:)` for this session.
        var held = false
    }

    final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [String: Reply] = [:]
        private var gates: [String: DispatchSemaphore] = [:]
        private var arrived: [String: DispatchSemaphore] = [:]

        func reset() { lock.withLock { replies = [:]; gates = [:]; arrived = [:] } }
        func set(_ id: String, _ reply: Reply) {
            lock.withLock {
                replies[id] = reply
                gates[id] = DispatchSemaphore(value: 0)
                arrived[id] = DispatchSemaphore(value: 0)
            }
        }
        func reply(_ id: String) -> (Reply, DispatchSemaphore?, DispatchSemaphore?) {
            lock.withLock { (replies[id] ?? Reply(status: 404), gates[id], arrived[id]) }
        }
        func release(_ id: String) { lock.withLock { gates[id] }?.signal() }
        /// Returns once the daemon has the request for `id`.
        func waitForRequest(_ id: String) async {
            let arrived = lock.withLock { self.arrived[id] }
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    arrived?.wait()
                    continuation.resume()
                }
            }
        }
    }

    static let fixture = Fixture()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let parts = request.url?.pathComponents ?? []
        let id = parts.count >= 2 ? parts[parts.count - 2] : ""
        let (reply, gate, arrived) = Self.fixture.reply(id)
        arrived?.signal()
        if reply.held {
            DispatchQueue.global().async { [self] in
                gate?.wait()
                answer(reply)
            }
        } else {
            answer(reply)
        }
    }
    private func answer(_ reply: Reply) {
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// What the store asked of Rex, in place of the Rex that is running.
@MainActor
private final class PresentedRex {
    /// One entry per time Rex was brought forward: the script it was given, if any.
    var scripts: [String?] = []
    var scriptError: Int?
    var beforeActivation: (() -> Void)?

    var presenter: RexPresenter {
        RexPresenter(yieldActivation: {}, present: { script, _ in
            self.scripts.append(script)
            self.beforeActivation?()
            return script == nil ? nil : self.scriptError
        })
    }
}

@MainActor
final class OpenInRexTests: XCTestCase {
    private var rex: PresentedRex!
    private var session: URLSession!

    override func setUp() async throws {
        FocusProtocol.fixture.reset()
        rex = PresentedRex()
    }

    override func tearDown() async throws {
        session?.invalidateAndCancel()
    }

    private func makeStore(mode: RelayConnectionMode = .local(.defaultLocal)) -> PoolStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FocusProtocol.self]
        session = URLSession(configuration: configuration)
        return PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845",
            "VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false, connectionModeOverride: mode,
            rexPresenter: rex.presenter)
    }

    private func task(_ id: String, block: String? = "block:1") -> TaskRecord {
        TaskRecord(id: id, prompt: "fix the flaky test", title: id, provider: .claude, cwd: "/src/vapor", project: "vapor",
                   rexSession: "session:\(id)", rexBlock: block, state: .working, headline: "", createdAtSecs: 1,
                   updatedAtSecs: 1)
    }

    private func found(_ id: String, shown: Bool, focusedBlock: Bool = true) -> String {
        """
        {"focused_block":\(focusedBlock),"needs_app_activate":\(!shown),"rex_session":"session:\(id)",\
        "rex_window":"window:1","rex_block":"block:1","rex_session_label":"vapor"}
        """
    }

    /// Lets the unstructured task that brings Rex forward run.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    // spec[verify session.menu-bar.opens-app] spec[verify ui.row.context-actions]
    func testMenuPermissionOffersItsOwnPaneBesideInspection() async throws {
        let store = makeStore()
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.sessionsLoaded = true
        let request = TaskAttention(kind: .permission, message: "Run the tests?", sinceSecs: 12)
        func row(_ pane: String, hovered: Bool, width: CGFloat) -> NSView {
            let task = TaskRecord(id: "await", prompt: "", title: "Check the release", provider: .codex,
                                  cwd: "/fixture", project: "demo", rexSession: pane, state: .waiting,
                                  headline: "", createdAtSecs: 1, updatedAtSecs: 12, attention: request)
            store.state.tasks = [task]
            let view = TaskRowView(task: task, store: store, showHostBadge: false,
                                   overlayCoordinator: VaporOverlayCoordinator(), isHovering: hovered)
            return NSHostingView(rootView: view.frame(width: width).environment(\.accessibilityEnabled, true))
        }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 396, height: 120),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        let outside = row("", hovered: false, width: 248)
        window.contentView = outside
        XCTAssertNotNil(try? SnapshotRenderer.element(in: outside, id: "vapor.task.await"))
        XCTAssertNotNil(try? SnapshotRenderer.element(in: outside, id: "vapor.session.permission.terminal"), "Missing terminal direction")
        for width: CGFloat in [248, 396] {
            var resting: NSRect?
            for hovered in [false, true] {
                let view = row("session:await", hovered: hovered, width: width)
                window.contentView = view
                let inspect = try SnapshotRenderer.element(in: view, id: "vapor.task.await")
                let open = try XCTUnwrap(try? SnapshotRenderer.element(in: view, id: "vapor.session.permission.rex",
                                                                       text: "Open in Rex", enabled: true), "Missing Open in Rex")
                let frame = try XCTUnwrap(open.accessibilityFrame?())
                XCTAssertLessThanOrEqual(frame.maxY, try XCTUnwrap(inspect.accessibilityFrame?()).minY)
                XCTAssertTrue(try XCTUnwrap(inspect.accessibilityLabel?()).contains(request.message))
                if let resting { XCTAssertEqual(frame, resting) }
                resting = frame
                if hovered && width == 396 {
                    XCTAssertTrue(rex.scripts.isEmpty)
                    FocusProtocol.fixture.set("await", .init(body: found("await", shown: true)))
                    let opened = expectation(description: "Focused the requested pane")
                    rex.beforeActivation = { opened.fulfill() }
                    XCTAssertTrue(open.accessibilityPerformPress?() == true)
                    await fulfillment(of: [opened], timeout: 3)
                    XCTAssertEqual(rex.scripts.count, 1)
                    XCTAssertEqual(store.state.tasks.first?.attention, request)
                }
            }
        }
    }

    func testRexComesForwardOnceTheDaemonHasShownTheSession() async {
        let store = makeStore()
        var reported: [TelemetryFeature] = []
        store.featureReporter = { { reported.append($0) } }
        FocusProtocol.fixture.set("a", .init(body: found("a", shown: true)))

        await store.focusTask(task("a"))
        await settle()
        XCTAssertEqual(reported, [.openInRex])

        // Rex's app switched itself, so there is no script to run: it is brought forward.
        XCTAssertEqual(rex.scripts.count, 1)
        XCTAssertNil(rex.scripts.first ?? "unset")
        XCTAssertNil(store.notice)
        XCTAssertNil(store.errorMessage)
    }

    func testTheScriptShowsTheSessionWhenRexsAppDidNot() async {
        let store = makeStore()
        var reported: [TelemetryFeature] = []
        store.featureReporter = { { reported.append($0) } }
        FocusProtocol.fixture.set("a", .init(body: found("a", shown: false)))
        rex.scriptError = -1743

        await store.focusTask(task("a"))
        await settle()
        XCTAssertEqual(reported, [])

        XCTAssertEqual(rex.scripts.count, 1)
        XCTAssertTrue(rex.scripts.first??.contains(#"whose id ends with "a""#) == true)
        // macOS refused Automation: the notice names the setting.
        XCTAssertTrue(store.notice?.message.contains("Automation") == true)
    }

    func testRexStaysWhereItIsWhenTheSessionIsGone() async {
        let store = makeStore()
        var reported: [TelemetryFeature] = []
        store.featureReporter = { { reported.append($0) } }
        FocusProtocol.fixture.set("a", .init(body: """
            {"focused_block":false,"needs_app_activate":true,"rex_session":"","rex_block":"block:1"}
            """))

        await store.focusTask(task("a"))
        await settle()
        XCTAssertEqual(reported, [])

        XCTAssertTrue(rex.scripts.isEmpty)
        XCTAssertEqual(store.notice?.message, "That session is no longer open in Rex.")
    }

    func testAClosedPaneIsSaidWithItsWindowInFront() async {
        let store = makeStore()
        FocusProtocol.fixture.set("a", .init(body: found("a", shown: true, focusedBlock: false)))

        await store.focusTask(task("a"))
        await settle()

        XCTAssertEqual(rex.scripts.count, 1)
        XCTAssertEqual(store.notice?.message, "That session's pane is no longer open in Rex. Its window is in front.")
    }

    /// The daemon skips a request when a later one, for another session, arrived before
    /// its turn. Nothing failed, and Rex shows the later session.
    func testARequestTheDaemonReplacedIsNotAnError() async {
        let store = makeStore()
        FocusProtocol.fixture.set("a", .init(status: 409, body: "A later request to open another session in Rex replaced this one."))

        await store.focusTask(task("a"))
        await settle()

        XCTAssertTrue(rex.scripts.isEmpty)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(store.notice)
    }

    /// A click on a second session while the first is slow: the second one's answer
    /// acts, and the first one's answer, when it comes, changes nothing.
    func testOnlyTheLatestClicksAnswerActs() async {
        let store = makeStore()
        FocusProtocol.fixture.set("slow", .init(body: found("slow", shown: false), held: true))
        FocusProtocol.fixture.set("b", .init(body: found("b", shown: true)))

        let first = Task { await store.focusTask(task("slow")) }
        await FocusProtocol.fixture.waitForRequest("slow")
        await store.focusTask(task("b"))
        await settle()
        XCTAssertEqual(rex.scripts.count, 1)

        FocusProtocol.fixture.release("slow")
        await first.value
        await settle()
        // The slow answer asked for a script: none ran, and Rex was not brought forward again.
        XCTAssertEqual(rex.scripts.count, 1)
        XCTAssertNil(rex.scripts.first ?? "unset")
        XCTAssertNil(store.notice)
    }

    func testAnEarlierClicksFailureIsNotShown() async {
        let store = makeStore()
        FocusProtocol.fixture.set("slow", .init(status: 502, body: "Rex did not answer in time. Try again.", held: true))
        FocusProtocol.fixture.set("b", .init(body: found("b", shown: true)))

        let first = Task { await store.focusTask(task("slow")) }
        await FocusProtocol.fixture.waitForRequest("slow")
        await store.focusTask(task("b"))
        FocusProtocol.fixture.release("slow")
        await first.value
        await settle()

        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(rex.scripts.count, 1)
    }

    func testDelayedFocusCannotPresentAfterChangingConnection() async {
        let store = makeStore()
        FocusProtocol.fixture.set("slow", .init(body: found("slow", shown: false), held: true))
        let first = Task { await store.focusTask(task("slow")) }
        await FocusProtocol.fixture.waitForRequest("slow")
        store.connectionModeOverride = .local(DaemonEndpoint.parse("http://other.example:7845")!)
        FocusProtocol.fixture.release("slow")
        await first.value
        await settle()
        XCTAssertTrue(rex.scripts.isEmpty)
        XCTAssertNil(store.notice)
        XCTAssertNil(store.errorMessage)
    }

    func testSignInToAnotherHostWhileRexWaitsDoesNotShowOldScriptError() async {
        let store = makeStore()
        FocusProtocol.fixture.set("a", .init(body: found("a", shown: false)))
        rex.scriptError = -1743
        rex.beforeActivation = { [weak store] in
            store?.connectionModeOverride = .local(DaemonEndpoint.parse("http://other.example:7845")!)
        }
        await store.focusTask(task("a"))
        await settle()
        XCTAssertEqual(rex.scripts.count, 1)
        XCTAssertNil(store.notice)
    }

    func testDelayedFocusFailureCannotSurfaceOnAReopenedConnection() async {
        let store = makeStore()
        FocusProtocol.fixture.set("slow", .init(status: 502, body: "A previous host failed.", held: true))
        let first = Task { await store.focusTask(task("slow")) }
        await FocusProtocol.fixture.waitForRequest("slow")
        store.connectionModeOverride = .local(DaemonEndpoint.parse("http://other.example:7845")!)
        store.connectionModeOverride = .local(.defaultLocal)
        FocusProtocol.fixture.release("slow")
        await first.value
        XCTAssertNil(store.errorMessage)
    }

    func testAnUnqualifiedSessionCanOnlyOpenOnOneUnambiguousHost() async {
        let store = makeStore()
        let bare = task("collision")
        var local = bare, peer = bare
        local.hostId = "caf\u{e9}"
        peer.hostId = "cafe\u{301}"
        FocusProtocol.fixture.set(bare.id, .init(body: found(bare.id, shown: true)))
        store.state.hosts = [local, peer].map {
            HostSummary(hostId: $0.hostId!, name: "Mac", online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 1)
        }
        store.state.tasks = [local, peer]
        await store.focusTask(bare)
        await settle()
        XCTAssertTrue(rex.scripts.isEmpty)
        store.state.hosts.removeLast()
        store.state.tasks = [local]
        await store.focusTask(peer)
        await settle()
        XCTAssertTrue(rex.scripts.isEmpty)
        await store.focusTask(bare)
        await settle()
        XCTAssertEqual(rex.scripts.count, 1)
    }

    func testDelayedFocusCannotPresentAfterSameIDMovesToAnotherHost() async {
        let store = makeStore()
        var selected = task("slow")
        selected.hostId = "caf\u{e9}"
        store.state.tasks = [selected]
        FocusProtocol.fixture.set("slow", .init(body: found("slow", shown: false), held: true))
        let first = Task { await store.focusTask(selected) }
        await FocusProtocol.fixture.waitForRequest("slow")
        store.state.tasks[0].hostId = "cafe\u{301}"
        FocusProtocol.fixture.release("slow")
        await first.value
        await settle()
        XCTAssertTrue(rex.scripts.isEmpty)
        XCTAssertNil(store.notice)
        XCTAssertNil(store.errorMessage)
    }

    func testTheLatestClicksFailureIsShown() async {
        let store = makeStore()
        FocusProtocol.fixture.set("a", .init(status: 502, body: "Rex did not answer in time. Try again."))

        await store.focusTask(task("a"))
        await settle()

        XCTAssertEqual(store.errorMessage, "Couldn't open this session in Rex: Rex did not answer in time. Try again.")
        XCTAssertTrue(rex.scripts.isEmpty)
    }

    /// A session on another Mac is shown in the Rex there. The Rex on this Mac is left alone.
    func testASessionOnAnotherHostLeavesThisMacsRexAlone() async {
        let store = makeStore(mode: .local(DaemonEndpoint.parse("http://studio.example:7845")!))
        FocusProtocol.fixture.set("a", .init(body: found("a", shown: true, focusedBlock: false)))

        await store.focusTask(task("a"))
        await settle()

        XCTAssertTrue(rex.scripts.isEmpty)
        XCTAssertEqual(store.notice?.message, "That session's pane is no longer open in Rex on its host.")
    }
}
