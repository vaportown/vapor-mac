// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

/// Records every request and refuses it, so a dispatch that reaches the daemon shows up.
private final class RecordingProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var paths: [String] = []
    private static let lock = NSLock()
    static func reset() { lock.withLock { paths = [] } }
    static var recorded: [String] { lock.withLock { paths } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.withLock { Self.paths.append(request.url?.path ?? "") }
        let response = HTTPURLResponse(url: request.url!, statusCode: request.url?.path == "/v2/meta" ? 404 : 500, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class RexSetupTests: XCTestCase {
    func testRexDiscoveryAndInstallRequireAnExecutableServer() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Rex.app")
        let command = root.appendingPathComponent("rex")
        try files.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: command, withIntermediateDirectories: false)
        func locate() -> URL? {
            RexInstaller.installedURL(application: app, searchDirectories: [root.path])
        }

        XCTAssertEqual(RexInstaller.managedCommandDirectories(home: root.path),
                       [root.path + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"])
        XCTAssertNil(locate(), "A partial app and a searchable directory cannot run a session.")
        do {
            _ = try await RexInstaller.install(destination: app) { _ in XCTFail("An occupied destination must be checked before downloading.") }
            XCTFail("An incomplete copy was reported as installed.")
        } catch RexInstallError.failed(let message) {
            XCTAssertTrue(message.contains("runnable Rex server"))
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: app.path), [])

        let server = app.appendingPathComponent("Contents/Helpers/Rex Server.rex/Contents/MacOS/rex")
        try files.createDirectory(at: server.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: server)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: server.path)
        XCTAssertNil(locate())

        let binary = root.appendingPathComponent("local-server")
        try Data().write(to: binary)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try files.removeItem(at: command)
        try files.createSymbolicLink(at: command, withDestinationURL: binary)
        XCTAssertEqual(locate()?.path, command.path)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: server.path)
        XCTAssertEqual(locate()?.path, command.path, "The host uses its own PATH before the app helper.")
        try files.removeItem(at: command)
        try files.createSymbolicLink(at: command, withDestinationURL: server)
        XCTAssertEqual(locate()?.path, app.path)
        let installed = try await RexInstaller.install(destination: app) { _ in XCTFail("An existing server needs no download.") }
        XCTAssertEqual(installed.path, app.path)
    }

    @MainActor
    private func element(_ root: NSObject, _ id: String) -> AnyObject? {
        findElement(root) { $0.accessibilityIdentifier?() == id }
    }

    @MainActor
    private func findElement(_ root: NSObject, matching: (AnyObject) -> Bool) -> AnyObject? {
        var seen = Set<ObjectIdentifier>()
        func visit(_ item: NSObject) -> NSObject? {
            guard seen.count < 1024, seen.insert(ObjectIdentifier(item)).inserted else { return nil }
            if matching(item) { return item }
            for name in ["accessibilityChildrenInNavigationOrder", "accessibilityChildren"] {
                let selector = NSSelectorFromString(name)
                guard item.responds(to: selector),
                      let children = item.perform(selector)?.takeUnretainedValue() as? NSArray else { continue }
                for case let child as NSObject in children {
                    if let found = visit(child) { return found }
                }
            }
            return nil
        }
        return visit(root)
    }

    @MainActor
    private func containsText(_ root: NSObject, _ text: String) -> Bool {
        findElement(root) { item in
            guard let node = item as? NSObject else { return false }
            for name in ["accessibilityLabel", "accessibilityValue"] {
                let selector = NSSelectorFromString(name)
                if node.responds(to: selector), node.perform(selector)?.takeUnretainedValue() as? String == text {
                    return true
                }
            }
            return false
        } != nil
    }

    @MainActor
    private func makeStore(rex: URL?, browserURL: String? = nil, host: DaemonEndpoint = .defaultLocal, resetActions: PoolStore.LocalResetActions? = nil) -> (PoolStore, URLSession) {
        RecordingProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecordingProtocol.self]
        let session = URLSession(configuration: configuration)
        var environment = ["VAPOR_MAC_LOG_PATH": "/dev/null"]
        environment["VAPOR_BROWSER_URL"] = browserURL
        let store = PoolStore(session: session, environment: environment,
                              allowConnections: false,
                              connectionModeOverride: .local(host), localResetActions: resetActions, locateRex: { rex })
        store.dispatchPrompt = "Fix the flaky test"
        return (store, session)
    }

    @MainActor
    func testSystemReadingsBelongToThisMacOrItsVerifiedSelectedHost() throws {
        let (store, session) = makeStore(rex: nil)
        defer { session.invalidateAndCancel() }
        XCTAssertNotNil(store.installationHealth)
        let host = HostSummary(hostId: "desk", name: "Desk", online: true, lastSeenSecs: 10, projectCount: 0, activeTasks: 0)
        store.state.hosts = [host]
        store.state.selectedHostId = host.hostId
        store.state.connection = .connected(hasInitialSnapshot: true)
        XCTAssertNil(store.installationHealth)
        store.daemonFeatures = DaemonFeatures(version: nil, features: [], host: "other")
        XCTAssertNil(store.installationHealth)
        store.daemonFeatures = DaemonFeatures(version: nil, features: [], host: host.hostId)
        XCTAssertNotNil(store.installationHealth)
        store.state.hosts = [host, host]
        XCTAssertNil(store.installationHealth)
        store.state.hosts = [host]
        func receive(_ raw: String) throws {
            store.receive(try JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8)))
        }
        try receive(#"{"kind":"reconnecting","sequence":2,"attempt":1,"delay_ms":1000}"#)
        XCTAssertNil(store.installationHealth)
        try receive(#"{"kind":"connected","sequence":3}"#)
        let pool = String(decoding: try JSONEncoder().encode(PoolSnapshot(generatedAtSecs: 4, accounts: [])), as: UTF8.self)
        try receive(#"{"kind":"http","resource":"snapshot","sequence":4,"started_sequence":3,"status":200,"body":\#(pool)}"#)
        XCTAssertNil(store.installationHealth)
        let hosts = String(decoding: try JSONEncoder().encode([host]), as: UTF8.self)
        try receive(#"{"kind":"http","resource":"hosts","sequence":5,"started_sequence":3,"status":200,"body":\#(hosts)}"#)
        XCTAssertNotNil(store.installationHealth)
        let forwarded = try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:29992"))
        let (other, forwardedSession) = makeStore(rex: nil, host: forwarded)
        defer { forwardedSession.invalidateAndCancel() }
        XCTAssertNil(other.installationHealth)
    }

    @MainActor
    func testSetupOmitsThisMacInventoryAndKeepsReconnectForAnAlternateLoopback() async throws {
        let alternate = try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:29992"))
        let (store, session) = makeStore(rex: nil, host: alternate)
        defer { session.invalidateAndCancel() }
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.accounts = [AccountRecord(id: "fixture", label: "Fixture", provider: .claude, readiness: .ready)]
        XCTAssertNil(store.setupChecklist)
        XCTAssertFalse(store.explainMissingRexIfNeeded())
        store.state.accounts = []
        await store.findSetupHarnesses()
        store.state.connection = .disconnected
        let view = SetupSection(store: store, location: .settings(openHarnesses: { XCTFail("Unexpected account action") }))
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        let frame = NSRect(x: 0, y: 0, width: 365, height: 320)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNotNil(element(host, "vapor.setup.reconnect"))
        XCTAssertNil(element(host, "vapor.setup.installRex"))
        XCTAssertNil(element(host, "vapor.setup.findHarnesses"))

        let model = OnboardingModel()
        model.page = .logins
        let welcome = NSHostingView(rootView: OnboardingView(store: store, model: model, permissions: .shared, onFinish: {})
            .environment(\.accessibilityEnabled, true))
        window.contentView = welcome
        welcome.frame = NSRect(x: 0, y: 0, width: 640, height: 520)
        welcome.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(containsText(welcome, "Manage the Vapor service, Rex, and harnesses on the computer running your agents."))
        XCTAssertNotNil(element(welcome, "vapor.setup.reconnect"))
        XCTAssertNil(element(welcome, "vapor.setup.reviewHarnesses"))
        XCTAssertTrue(RecordingProtocol.recorded.isEmpty)
    }

    @MainActor
    func testChecklistNeedsAReadyHarnessFromTheCurrentLocalSnapshot() {
        let (store, session) = makeStore(rex: URL(fileURLWithPath: "/Applications/Rex.app"))
        defer { session.invalidateAndCancel() }
        let account = AccountRecord(id: "codex:example", label: "Example", provider: .codex, readiness: .signedOut)
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.accounts = [account]
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), false)
        store.state.accounts[0].readiness = .ready
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), true)
        store.state.accounts[0].hostId = "another-host"
        XCTAssertEqual(store.setupChecklist?.harnesses, .hostUncertain)
        let desk = HostSummary(hostId: "desk", name: "Desk", online: true, lastSeenSecs: 10, projectCount: 0, activeTasks: 0)
        let other = HostSummary(hostId: "other", name: "Other", online: true, lastSeenSecs: 10, projectCount: 0, activeTasks: 0)
        store.state.hosts = [desk]
        store.state.accounts = [
            AccountRecord(id: "mine", label: "Mine", provider: .codex, hostId: "desk", readiness: .signedOut),
            AccountRecord(id: "other", label: "Other", provider: .codex, hostId: "other", readiness: .ready),
        ]
        XCTAssertEqual(store.setupChecklist?.harnesses, .observed(enrolled: 1, ready: 0))
        store.state.hosts = [desk, other]
        XCTAssertEqual(store.setupChecklist?.harnesses, .hostUncertain)
        store.state.hosts = [desk]
        store.state.accounts[0].readiness = .ready
        XCTAssertEqual(store.setupChecklist?.harnesses, .observed(enrolled: 1, ready: 1))
        store.state.connection = .disconnected
        XCTAssertEqual(store.setupChecklist?.harnesses, .awaitingSnapshot)
        store.state.connection = .connected(hasInitialSnapshot: false)
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), false)
        XCTAssertTrue(RecordingProtocol.recorded.isEmpty)
    }

    // spec[verify ui.button.effect]
    @MainActor
    func testWelcomePermissionActionsHaveRoomForTheirLabels() throws {
        let (store, session) = makeStore(rex: nil)
        defer { session.invalidateAndCancel() }
        let model = OnboardingModel()
        model.page = .permissions
        let fixtures: [[PermissionKind: PermissionStatus]] = [
            [.automation: .granted, .notifications: .notDetermined, .microphone: .denied, .loginItem: .needsApproval],
            [:],
            [.automation: .denied, .notifications: .denied, .microphone: .denied, .loginItem: .needsApproval],
        ]
        for fixture in fixtures {
            let permissions = PermissionCenter()
            permissions.freeze(fixture)
            let view = OnboardingView(store: store, model: model, permissions: permissions, onFinish: {})
            let window = mount(view, width: 640)
            defer { withExtendedLifetime(window) {} }
            window.setContentSize(NSSize(width: 640, height: 520))
            let root = try XCTUnwrap(window.contentView)
            root.layoutSubtreeIfNeeded()
            let footer = try XCTUnwrap(element(root, "vapor.onboarding.continue")?.accessibilityFrame?())
            var found = 0
            _ = findElement(root) { item in
                guard item.accessibilityRole?() == .button, let label = item.accessibilityLabel?(),
                      label == "Allow" || label == "Open Settings" else { return false }
                found += 1
                let frame = item.accessibilityFrame?() ?? .zero
                XCTAssertGreaterThanOrEqual(frame.height, 18, label)
                XCTAssertGreaterThan(frame.minY, footer.maxY, label)
                XCTAssertLessThanOrEqual(frame.maxX, window.frame.maxX, label)
                return false
            }
            XCTAssertEqual(found, PermissionKind.allCases.filter { permissions.status($0).actionLabel != nil }.count)
        }
    }

    @MainActor
    func testRexPermissionCanInstallTheAppWithoutRequestingAccessOrReplacingTheCommand() throws {
        let command = URL(fileURLWithPath: "/fixture/bin/rex")
        let (store, session) = makeStore(rex: command)
        defer { session.invalidateAndCancel() }
        let permissions = PermissionCenter()
        let missing = PermissionStatus.unavailable("Install Rex.app in Applications first.")
        permissions.freeze([.automation: missing])
        let view = PermissionRow(kind: .automation, permissions: permissions, store: store)
        let window = mount(view, width: 380)
        defer { window.contentView = nil }
        let root = try XCTUnwrap(window.contentView)
        let button = try XCTUnwrap(element(root, "vapor.setup.permissionRex"))
        XCTAssertEqual(button.accessibilityLabel?(), "Install Rex")
        XCTAssertTrue(view.detail.contains("Option-click"))
        XCTAssertEqual(store.rexAppURL, command)
        XCTAssertEqual(permissions.status(.automation), missing)
        XCTAssertTrue(permissions.requesting.isEmpty)
        XCTAssertTrue(RecordingProtocol.recorded.isEmpty)
    }

    @MainActor
    func testWelcomeReviewOpensTheExistingHarnessListWithoutStartingAnyWork() throws {
        let (store, session) = makeStore(rex: URL(fileURLWithPath: "/Applications/Rex.app"))
        defer { session.invalidateAndCancel() }
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.accounts = [AccountRecord(id: "example", label: "Example", provider: .claude, readiness: .signedOut)]
        let model = OnboardingModel()
        model.page = .logins
        var destination: MainPane?
        store.onOpenMainWindow = { pane, _ in destination = pane }
        let host = NSHostingView(rootView: OnboardingView(store: store, model: model,
                                                          permissions: .shared, onFinish: {})
            .environment(\.accessibilityEnabled, true))
        let frame = NSRect(x: 0, y: 0, width: 640, height: 520)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(containsText(host, "1 signed out"))
        let button = try XCTUnwrap(element(host, "vapor.setup.reviewHarnesses"))
        XCTAssertEqual(button.accessibilityPerformPress?(), true)
        XCTAssertEqual(destination, .pool)
        XCTAssertTrue(RecordingProtocol.recorded.isEmpty)
        // The main window routes .pool to showPool in both regular and compact layouts.
        let destinationView = SnapshotRenderer.makeMainWindow(store: store) { model, _ in model.showPool() }
        let list = NSHostingView(rootView: destinationView.environment(\.accessibilityEnabled, true))
        window.contentView = list
        list.frame = frame
        list.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNotNil(element(list, "vapor.account.row.example"))
        XCTAssertNotNil(element(list, "vapor.account.menu.:example"))
    }

    @MainActor
    func testGeneralSettingsKeepsCompletedSetupAndOpensHarnessesAfterSignOut() throws {
        let (store, session) = makeStore(rex: URL(fileURLWithPath: "/fixture/Rex.app"))
        defer { session.invalidateAndCancel() }
        store.refreshRexInstalled()
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.accounts = [AccountRecord(id: "fixture", label: "Fixture", provider: .claude, readiness: .ready)]
        XCTAssertFalse(store.showsSetup)
        let model = MainWindowModel(defaults: nil)
        model.showSettings(.general)
        let view = MainSettingsView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator(),
                                    canCheckForUpdates: false, onCheckForUpdates: {}, onQuit: {})
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        let frame = NSRect(x: 0, y: 0, width: 540, height: 640)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        func layout() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        layout()
        for step in SetupStep.allCases {
            XCTAssertNotNil(element(host, "vapor.setup.\(step.rawValue)"), step.rawValue)
        }
        func viewport(_ node: NSView) -> VaporOverlayScrollView? {
            if let scroll = node as? VaporOverlayScrollView { return scroll }
            for child in node.subviews {
                if let scroll = viewport(child) { return scroll }
            }
            return nil
        }
        let scroll = try XCTUnwrap(viewport(host))
        let rail = try XCTUnwrap(scroll.verticalScroller)
        for width in [980, 420] {
            window.setContentSize(NSSize(width: width, height: 540))
            layout()
            XCTAssertEqual(scroll.contentView.bounds.width, host.bounds.width, accuracy: 0.5)
            XCTAssertEqual(rail.convert(rail.bounds, to: host).maxX, host.bounds.maxX, accuracy: 0.5)
        }
        XCTAssertNil(element(host, "vapor.setup.hide"))
        store.state.accounts[0].readiness = .signedOut
        layout()
        XCTAssertTrue(containsText(host, "1 signed out"))
        let review = try XCTUnwrap(element(host, "vapor.setup.reviewHarnesses"))
        XCTAssertEqual(review.accessibilityPerformPress?(), true)
        XCTAssertEqual(model.settingsSection, .accounts)
        layout()
        XCTAssertNotNil(element(host, "vapor.account.row.fixture"))
        XCTAssertTrue(RecordingProtocol.recorded.isEmpty)
    }

    // spec[verify ui.button.icon]
    @MainActor
    func testMenuBarBrowserButtonsAndNoticeDismissalNameTheirTargets() throws {
        let tabs = [
            BrowserTab(tabId: "a", profile: "work", url: "https://example.test/notes", title: "Notes", epoch: 1),
            BrowserTab(tabId: "b", profile: "home", url: "https://example.test/notes", title: "Notes", epoch: 1),
            BrowserTab(tabId: "c", profile: "", url: "https://www.example.test/check", title: " ", epoch: 1),
        ]
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [], browserTabs: tabs)
        func button(_ root: NSView, _ id: String, _ label: String) throws -> AnyObject {
            let item = try XCTUnwrap(element(root, id), id)
            XCTAssertEqual(item.accessibilityRole?(), .button)
            XCTAssertEqual(item.accessibilityLabel?(), label)
            let frame = try XCTUnwrap(item.accessibilityFrame?())
            XCTAssertGreaterThanOrEqual(frame.width, 20)
            XCTAssertGreaterThanOrEqual(frame.height, 20)
            return item
        }
        let browser = mount(BrowserSection(store: store), width: VaporTheme.panelWidth)
        defer { withExtendedLifetime(browser) {} }
        let root = try XCTUnwrap(browser.contentView)
        _ = try button(root, "vapor.browser.closeTab.a", "Close tab Notes in work")
        _ = try button(root, "vapor.browser.closeTab.b", "Close tab Notes in home")
        _ = try button(root, "vapor.browser.closeTab.c", "Close tab example.test")
        store.browserStatus = .notInstalled
        root.layoutSubtreeIfNeeded()
        _ = try button(root, "vapor.browser.copyInstall", "Copy install command")

        store.showNotice(VaporNotice(tone: .warning, message: "Tab closed.",
                                    primaryAction: VaporNoticeAction(label: "Retry") { XCTFail("Unexpected retry") }))
        let panel = mount(SnapshotRenderer.makeRoot(store: store), width: VaporTheme.panelWidth)
        defer { withExtendedLifetime(panel) {} }
        let home = try XCTUnwrap(panel.contentView)
        XCTAssertNil(element(home, "vapor.browser.copyInstall"))
        store.browserStatus = .running(version: "1", tabs: tabs, profiles: [])
        home.layoutSubtreeIfNeeded()
        XCTAssertNotNil(element(home, "vapor.browser.closeTab.a"))
        store.browserStatus = .running(version: "1", tabs: [], profiles: [])
        home.layoutSubtreeIfNeeded()
        XCTAssertNil(element(home, "vapor.browser.closeTab.a"))
        XCTAssertFalse(containsText(home, "Vapor Browser"))
        store.browserStatus = .stopped(binaryPath: "/fixture/browser")
        home.layoutSubtreeIfNeeded()
        XCTAssertNil(element(home, "vapor.browser.start"))
        let dismiss = try button(home, "vapor.notice.dismiss", "Dismiss notice")
        XCTAssertTrue(dismiss.accessibilityPerformPress?() == true)
        XCTAssertNil(store.notice)
    }

    @MainActor
    func testHarnessSettingsOpensTheSelectedBrowserAccountAndCanOpenBrowserSetup() throws {
        var logins: [String] = []
        let actions = PoolStore.LocalResetActions(configure: { XCTFail("Unexpected configure"); return false },
            restart: { XCTFail("Unexpected restart"); return 1 }, signIn: { logins.append($0) })
        let (store, session) = makeStore(rex: nil, resetActions: actions)
        defer { session.invalidateAndCancel() }
        let accountID = "claude:fixture"
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.accounts = [AccountRecord(id: accountID, label: "Fixture", provider: .claude, readiness: .ready)]
        store.localBrowserPath = "/fixture/browser"
        store.browserStatus = .running(version: "1", tabs: [], profiles: [
            BrowserProfileSummary(profile: accountID, storeId: "fixture", openTabs: 1, persisted: true)
        ])
        let model = MainWindowModel(defaults: nil)
        model.showSettings(.accounts)
        let view = MainSettingsView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator(),
                                    canCheckForUpdates: false, onCheckForUpdates: {}, onQuit: {})
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        let frame = NSRect(x: 0, y: 0, width: 540, height: 640)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        func layout() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        layout()
        XCTAssertTrue(logins.isEmpty)
        let signIn = try XCTUnwrap(element(host, "vapor.account.webSignIn." + accountID))
        XCTAssertEqual(signIn.accessibilityLabel?(), "Sign in to claude.ai")
        XCTAssertEqual(signIn.accessibilityPerformPress?(), true)
        XCTAssertEqual(logins, [accountID])
        store.localBrowserPath = nil
        store.browserStatus = .notInstalled
        layout()
        XCTAssertNil(element(host, "vapor.account.webSignIn." + accountID))
        let setup = try XCTUnwrap(element(host, "vapor.account.browserSetup." + accountID))
        XCTAssertEqual(setup.accessibilityPerformPress?(), true)
        XCTAssertEqual(model.settingsSection, .tools)
        layout()
        XCTAssertNotNil(element(host, "vapor.browser.install"))
        XCTAssertNotNil(element(host, "vapor.main.apps"))
        XCTAssertEqual(logins, [accountID])
    }

    @MainActor
    func testBrowserSignInRechecksAccountSnapshotAndLocalOriginBeforeOpening() {
        var logins: [String] = []
        let actions = PoolStore.LocalResetActions(configure: { false }, restart: { 1 }, signIn: { logins.append($0) })
        let account = AccountRecord(id: "claude:fixture", label: "Fixture", provider: .claude, readiness: .ready)
        let forwarded = DaemonEndpoint.parse("http://127.0.0.1:9876")!
        let (other, otherSession) = makeStore(rex: nil, host: forwarded, resetActions: actions)
        defer { otherSession.invalidateAndCancel() }
        other.state.connection = .connected(hasInitialSnapshot: true)
        other.state.accounts = [account]
        XCTAssertFalse(other.offersBrowserSetup(for: account))
        other.openBrowserSignIn(for: account)
        XCTAssertTrue(logins.isEmpty)
        for url in ["http://localhost:8070", "https://other.invalid", "http://127.0.0.1:8070/?context=fixture"] {
            let (store, session) = makeStore(rex: nil, browserURL: url, resetActions: actions)
            defer { session.invalidateAndCancel() }
            store.state.accounts = [account]
            store.state.connection = .connected(hasInitialSnapshot: false)
            XCTAssertFalse(store.offersBrowserSetup(for: account))
            store.state.connection = .connected(hasInitialSnapshot: true)
            if url == "http://localhost:8070" {
                XCTAssertTrue(store.offersBrowserSetup(for: account))
                store.state.accounts = []
            } else {
                XCTAssertFalse(store.offersBrowserSetup(for: account))
            }
            store.openBrowserSignIn(for: account)
            XCTAssertTrue(logins.isEmpty)
        }
    }

    @MainActor
    func testDispatchWithoutRexOffersTheInstallAndKeepsThePrompt() async {
        let (store, session) = makeStore(rex: nil)
        defer { session.invalidateAndCancel() }
        await store.dispatchTask()
        XCTAssertFalse(RecordingProtocol.recorded.contains("/v1/dispatch"), "Nothing is sent to vapord without Rex.")
        XCTAssertEqual(store.dispatchPrompt, "Fix the flaky test")
        XCTAssertEqual(store.notice?.primaryAction?.label, "Install Rex")
        XCTAssertEqual(store.setupChecklist?.rexInstalled, false)
        XCTAssertEqual(store.setupChecklist?.canDispatch, false)
    }

    @MainActor
    func testMissingProviderKeepsTheDraftAndDirectsThePersonToLogins() async {
        let (store, session) = makeStore(rex: URL(fileURLWithPath: "/fixture/Rex.app"))
        defer { session.invalidateAndCancel() }
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.clientSetup.showExample([.codex: .missing])
        var destination: MainPane?
        store.onOpenMainWindow = { pane, _ in destination = pane }
        await store.dispatchTask()
        XCTAssertEqual(store.notice?.primaryAction?.label, "Open Logins")
        store.notice?.primaryAction?.perform()
        XCTAssertEqual(destination, .pool)
        store.state.accounts = [AccountRecord(id: "codex:work", label: "Work", provider: .codex, readiness: .ready)]
        await store.dispatchTask()
        XCTAssertTrue(store.notice?.message.contains("Codex") == true)
        let target = AccountActionTarget(row: store.state.accounts[0], origin: store.connectionMode, hosts: [])
        let actions = HarnessMenu.items(for: target, in: store) { _ in XCTFail() }
        XCTAssertFalse(actions.contains { $0.id.hasPrefix("compose.") })
        store.state.accounts.append(AccountRecord(id: "claude:home", label: "Personal", provider: .claude, readiness: .ready))
        store.selectedProvider = .codex
        await store.dispatchTask()
        XCTAssertTrue(RecordingProtocol.recorded.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "Fix the flaky test")
        store.selectedProvider = nil
        store.dismissNotice()
        await store.dispatchTask()
        XCTAssertTrue(RecordingProtocol.recorded.contains("/v1/dispatch"), "Auto can choose Claude.")
    }

    @MainActor
    func testMissingSelectedLoginOpensTheChosenProviderAndKeepsTheDraft() async {
        let (store, session) = makeStore(rex: URL(fileURLWithPath: "/fixture/Rex.app"))
        defer { session.invalidateAndCancel() }
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.accounts = [AccountRecord(id: "claude:home", label: "Home", provider: .claude, readiness: .ready)]
        store.selectedProvider = .codex
        var destination: MainPane?
        store.onOpenMainWindow = { pane, _ in destination = pane }
        for state in [ClientSetup.State.missing, .installed] {
            store.clientSetup.showExample([.codex: state])
            store.isInlineAddExpanded = false
            store.inlineAddProvider = .claude
            await store.dispatchTask()
            XCTAssertTrue(store.notice?.message.contains("Codex") == true)
            store.notice?.primaryAction?.perform()
            XCTAssertEqual(destination, .pool)
            XCTAssertEqual(store.inlineAddProvider, .codex)
            XCTAssertTrue(store.isInlineAddExpanded)
            XCTAssertEqual(store.dispatchPrompt, "Fix the flaky test")
            XCTAssertTrue(RecordingProtocol.recorded.isEmpty)
        }
    }

    @MainActor
    func testDispatchWithRexGoesToTheDaemon() async {
        let (store, session) = makeStore(rex: URL(fileURLWithPath: "/Applications/Rex.app"))
        defer { session.invalidateAndCancel() }
        await store.dispatchTask()
        XCTAssertNotEqual(store.notice?.primaryAction?.label, "Install Rex")
        XCTAssertTrue(RecordingProtocol.recorded.contains("/v1/dispatch"), "The dispatch reaches vapord.")
    }

    @MainActor
    func testTheFirstHarnessHasOneSetupActionAndHideRestoresTheEmptyPool() {
        let (store, session) = makeStore(rex: URL(fileURLWithPath: "/Applications/Rex.app"))
        defer { session.invalidateAndCancel() }
        store.state.connection = .connected(hasInitialSnapshot: true)
        let section = ProviderLoginsSection(store: store, overlayCoordinator: VaporOverlayCoordinator())
        XCTAssertTrue(section.setupOffersFirstHarness)
        var settings = section
        settings.detailed = true
        XCTAssertFalse(settings.setupOffersFirstHarness)
        store.isInlineAddExpanded = true
        XCTAssertFalse(section.setupOffersFirstHarness)
        store.isInlineAddExpanded = false
        store.isSetupHidden = true
        XCTAssertFalse(section.setupOffersFirstHarness)
        store.isSetupHidden = false
        store.state.connection = .connected(hasInitialSnapshot: false)
        XCTAssertFalse(section.setupOffersFirstHarness)
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.accounts = [AccountRecord(id: "example", label: "Test", provider: .codex, readiness: .signedOut)]
        XCTAssertFalse(section.setupOffersFirstHarness)
        XCTAssertTrue(RecordingProtocol.recorded.isEmpty)
    }

    @MainActor
    func testRexStepComesBackAfterHideUntilRexIsInstalled() {
        let (store, session) = makeStore(rex: nil)
        defer { session.invalidateAndCancel() }
        store.isSetupHidden = true
        // Not connected: the service step is open and the Rex step still shows despite Hide.
        XCTAssertTrue(store.showsSetup)
    }
}

extension RexSetupTests {
    /// Lay out the synthetic window without ordering it on screen.
    @MainActor
    private func mount<V: View>(_ view: V, width: CGFloat) -> NSWindow {
        let frame = NSRect(x: 0, y: 0, width: width, height: 620)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        return window
    }

    // spec[verify ui.button.group-label] spec[verify field.forum.discussions]
    @MainActor
    func testWorkspaceBackReturnsToFilteredSessionsWithoutAConnection() throws {
        for width in [MainWindowMetrics.minimumSize.width, 920] {
            for pane in [MainPane.forum, .settings, .pool] {
                let store = SnapshotRenderer.makeStore(nowSecs: 1_000, tasks: [])
                var displayed: MainWindowModel?
                let content = SnapshotRenderer.makeMainWindow(store: store) { model, _ in
                    model.filter = "migration"
                    model.request(.pane(pane), store: store)
                    displayed = model
                }
                let model = try XCTUnwrap(displayed)
                let window = mount(content, width: width)
                defer { withExtendedLifetime(window) {} }
                let view = try XCTUnwrap(window.contentView)
                XCTAssertEqual(model.pane, pane)
                XCTAssertFalse(containsText(view, "@vapor/forum"))
                guard let back = findElement(view, matching: { $0.accessibilityLabel?() == "Back to sessions" }) else {
                    XCTFail("No return from \(pane) at \(width) points")
                    continue
                }
                let frame = try XCTUnwrap(back.accessibilityFrame?())
                XCTAssertGreaterThan(frame.width, 40)
                if width == MainWindowMetrics.minimumSize.width {
                    let left = window.convertFromScreen(frame).minX
                    XCTAssertEqual(left, model.windowButtonsInset, accuracy: 1, "Keep Back next to the window controls")
                }
                XCTAssertTrue(back.accessibilityPerformPress?() == true)
                XCTAssertEqual(model.pane, .sessions)
                XCTAssertEqual(model.filter, "migration")
                XCTAssertFalse(model.compactShowsDetail)
            }
        }
    }

    // spec[verify ui.button.group-label]
    @MainActor
    func testCompactHeaderFollowsTheDisplayedMacWhileTheArrowSelectionMoves() throws {
        let now: UInt64 = 1_765_000_000
        func session(_ host: String, _ title: String, _ project: String, rex: String) -> TaskRecord {
            TaskRecord(id: "same", prompt: "", title: title, provider: .codex, cwd: "/fixture",
                       project: project, rexSession: rex, state: .working, headline: "Reading files",
                       createdAtSecs: now - 1, updatedAtSecs: now, hostId: host)
        }
        let displayed = session("caf\u{e9}", "Review the launch notes before sending them to the team", "release", rex: "one")
        let next = session("cafe\u{301}", "Next", "site", rex: "")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [displayed, next])
        let view = SnapshotRenderer.makeMainWindow(store: store) { model, _ in
            // Keep the viewport compact throughout. A separate resize test
            // checks that entering compact detail flushes the panel delay.
            model.compactLayout = true
            model.select(displayed.hostIdentity, store: store, pushCompactDetail: true)
            model.selection = next.hostIdentity
            XCTAssertEqual(model.panelTask(store)?.hostIdentity, displayed.hostIdentity)
            XCTAssertEqual(model.selectedTask(store)?.hostIdentity, displayed.hostIdentity)
        }
        let narrowWindow = mount(view, width: MainWindowMetrics.minimumSize.width)
        defer { withExtendedLifetime(narrowWindow) {} }
        let narrow = try XCTUnwrap(narrowWindow.contentView)
        let back = try XCTUnwrap(element(narrow, "vapor.compact.back"))
        XCTAssertEqual(back.accessibilityLabel?(), "Back to sessions")
        let backWidth = try XCTUnwrap(back.accessibilityFrame?()).width
        XCTAssertGreaterThan(backWidth, 40)
        XCTAssertLessThanOrEqual(backWidth, 72)
        XCTAssertTrue(containsText(narrow, store.display(displayed).title))
        XCTAssertFalse(containsText(narrow, store.display(next).title))
        let compactRex = try XCTUnwrap(element(narrow, "vapor.compact.rex"))
        XCTAssertEqual(compactRex.accessibilityHelp?(), "Open in Rex")
        XCTAssertFalse(containsText(narrow, "Project release"), "The chip must yield to the title")

        let changed = SnapshotRenderer.makeMainWindow(store: store) { model, _ in
            model.select(next.hostIdentity, store: store, pushCompactDetail: true)
        }
        let wideWindow = mount(changed, width: 560)
        defer { withExtendedLifetime(wideWindow) {} }
        let wide = try XCTUnwrap(wideWindow.contentView)
        XCTAssertTrue(containsText(wide, "Project site"))
        XCTAssertNil(element(wide, "vapor.compact.rex"))

        // spec[verify session.panel.terminal-button]
        let panel = SessionHeaderView(task: displayed, store: store, model: MainWindowModel(defaults: nil),
                                      overlayCoordinator: VaporOverlayCoordinator())
        let panelWindow = mount(panel, width: 390)
        defer { withExtendedLifetime(panelWindow) {} }
        let header = try XCTUnwrap(panelWindow.contentView)
        let rex = try XCTUnwrap(element(header, "vapor.panel.rex"))
        XCTAssertEqual(rex.accessibilityHelp?(), "Open in Rex")
        XCTAssertGreaterThan(try XCTUnwrap(rex.accessibilityFrame?()).width, 32)
        XCTAssertGreaterThan(try XCTUnwrap(element(header, "vapor.main.detail.title")?.accessibilityFrame?()).width, 70)
    }

    @MainActor
    func testLeavingAMissionOffersBothChoicesInsideTheWindow() throws {
        for width in [MainWindowMetrics.minimumSize.width, 920] {
            let store = SnapshotRenderer.makeStore(nowSecs: 1_000, tasks: [])
            let model = MainWindowModel(defaults: nil)
            model.showsMissions = true
            model.hasMissionInput = true
            model.request(.filter, store: store)
            let view = Color.clear.preference(key: VaporMissionHasInput.self, value: true)
                .modifier(MissionNavigationPrompt(store: store, model: model))
            let window = mount(view, width: width)
            defer { withExtendedLifetime(window) {} }
            let root = try XCTUnwrap(window.contentView)
            let keep = try XCTUnwrap(element(root, "vapor.mission.keepEditing"))
            let leave = try XCTUnwrap(element(root, "vapor.mission.discardEdits"))
            let left = try XCTUnwrap(keep.accessibilityFrame?())
            let right = try XCTUnwrap(leave.accessibilityFrame?())
            XCTAssertGreaterThan(left.width, 72)
            XCTAssertGreaterThan(right.width, 72)
            XCTAssertLessThanOrEqual(left.maxX, right.minX)
            XCTAssertGreaterThanOrEqual(left.minX, window.frame.minX)
            XCTAssertLessThanOrEqual(right.maxX, window.frame.maxX + 0.5)
            XCTAssertTrue(keep.accessibilityPerformPress?() == true)
            XCTAssertNil(model.pendingNavigation)
            XCTAssertTrue(model.showsMissions)
        }
    }

    // spec[verify ui.empty.next-action] spec[verify identity.local.not-needed]
    @MainActor
    func testSettingsKeepsSignInAndApprovalInReachWithoutRepeatingControls() throws {
        for width in [CGFloat(PaneSplit.minimumPanelWidth), 664] {
            let (store, session) = makeStore(rex: nil)
            defer { session.invalidateAndCancel() }
            store.cloudToken = nil
            store.state.connection = .connected(hasInitialSnapshot: true)
            let model = MainWindowModel(defaults: nil)
            model.showSettings(.general)
            let view = MainSettingsView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator(),
                                        canCheckForUpdates: false, onCheckForUpdates: {}, onQuit: {})
            let window = mount(view, width: width)
            defer { withExtendedLifetime(window) {} }
            window.setContentSize(NSSize(width: width, height: 520))
            let root = try XCTUnwrap(window.contentView)
            func control(_ id: String) throws -> AnyObject {
                root.layoutSubtreeIfNeeded()
                var matches: [AnyObject] = []
                _ = findElement(root) { item in
                    if item.accessibilityIdentifier?() == "vapor.settings.cloud." + id { matches.append(item) }
                    return false
                }
                XCTAssertEqual(matches.count, 1, id)
                let item = try XCTUnwrap(matches.first)
                let frame = try XCTUnwrap(item.accessibilityFrame?())
                XCTAssertGreaterThan(frame.height, 0, id)
                XCTAssertTrue(window.frame.insetBy(dx: -1, dy: -1).contains(frame), id)
                return item
            }
            _ = try control("signIn")
            _ = try control("upgrade")
            store.isSigningInToCloud = true
            _ = try control("cancel")
            XCTAssertNil(element(root, "vapor.settings.cloud.signIn"))
            XCTAssertNil(element(root, "vapor.settings.cloud.code"))

            store.cloudAuthSession = DeviceAuthStartResponse(
                deviceCode: "private-fixture", userCode: "VAPR-1234", verificationUrl: "https://vapor.town/device",
                expiresAtMs: 2_000_000_000_000, interval: 3
            )
            _ = try control("code")
            XCTAssertTrue(containsText(root, "VAPR-1234"))
            XCTAssertFalse(containsText(root, "private-fixture"))
            // Sign in again keeps the old account until the new approval completes.
            store.cloudToken = "fixture"
            store.state.subscriptionRequired = true
            _ = try control("code")
            XCTAssertNil(element(root, "vapor.settings.cloud.signOut"))
            model.showSettings(.accounts)
            _ = try control("code")
            let cancel = try control("cancel")
            XCTAssertTrue(cancel.accessibilityPerformPress?() == true)
            XCTAssertFalse(store.isSigningInToCloud)
            XCTAssertNil(store.cloudAuthSession)
            XCTAssertTrue(store.isSignedInToCloud)
            _ = try control("upgrade")
            XCTAssertNil(element(root, "vapor.settings.cloud.code"))
            XCTAssertTrue(RecordingProtocol.recorded.isEmpty)
        }
    }

    // spec[verify harness.quota.shared-meters]
    @MainActor
    func testSidebarCountsOnlyUsableLoginsAndLeavesUsageOnTheLogin() {
        let (store, session) = makeStore(rex: nil)
        defer { session.invalidateAndCancel() }
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.nowSecs = 800
        let weekly = QuotaWindow(used: 10_000, resetsAtSecs: 940, windowSecs: 604_800)
        let short = QuotaWindow(used: 0, resetsAtSecs: 1_200, windowSecs: 7_200)
        var row = AccountRecord(id: "local", label: "Work", provider: .codex, readiness: .ready)
        row.usage = UsageSnapshot(observedAtSecs: 700, fiveHour: short, weekly: weekly, groups: [], earnedResetAvailable: false)
        store.state.accounts = [row]
        func label() -> String {
            MainSidebarView.HarnessStatus(store: store, accounts: store.state.filteredAccounts).label(at: store.nowSecs)
        }
        let beforeReset = MainSidebarView.HarnessStatus(store: store, accounts: store.state.filteredAccounts)
        XCTAssertEqual(beforeReset.label(at: 939), "None ready")
        XCTAssertEqual(beforeReset.label(at: 940), "1 ready")
        XCTAssertEqual(store.connectionSubtitle, "vapord online")
        store.nowSecs = 940
        XCTAssertEqual(label(), "1 ready")
        store.state.hosts = [HostSummary(hostId: "desk", name: "Desk", online: false,
                                         lastSeenSecs: 800, projectCount: 1, activeTasks: 0)]
        XCTAssertEqual(label(), "None ready")
        store.state.hosts = [HostSummary(hostId: "desk", name: "Desk", online: true,
                                         lastSeenSecs: 940, projectCount: 1, activeTasks: 0)]
        XCTAssertEqual(label(), "1 ready")
        store.state.accounts = [row, row]
        XCTAssertEqual(label(), "None ready")
        store.state.accounts[1] = AccountRecord(id: "other", label: "Other", provider: .codex, readiness: .signedOut)
        XCTAssertEqual(label(), "1 of 2 ready")
        store.state.connection = .connected(hasInitialSnapshot: false)
        XCTAssertFalse(label().contains("ready"))
        XCTAssertTrue(RecordingProtocol.recorded.isEmpty)
    }

    // spec[verify ui.button.group-label]
    @MainActor
    func testSidebarFooterKeepsTheTabsLoginsAndSettingsOnOneLine() throws {
        let minimum = MainWindowMetrics.sidebarWidth
        for (width, sidebar, count) in [(620, minimum, 1), (960, minimum, 100), (960, minimum + 32, 42), (1440, 500, 7)] {
            let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [])
            store.forumSnapshot.questions = try (0..<count).map { id in
                let data = #"{"id":"q\#(id)","project":"demo","question":"Review?","audience":"owner","author":"Agent","created_at_secs":1,"updated_at_secs":2}"#
                return try JSONDecoder().decode(ForumQuestion.self, from: Data(data.utf8))
            }
            let view = SnapshotRenderer.makeMainWindow(store: store) { model, _ in
                model.showSettings(.accounts)
                model.chosenGridWidth = sidebar
            }
            let window = mount(view, width: CGFloat(width))
            defer { window.contentView = nil }
            let root = try XCTUnwrap(window.contentView)
            func frame(_ id: String) throws -> NSRect {
                let rect = try XCTUnwrap(element(root, id)?.accessibilityFrame?(), id)
                XCTAssertGreaterThanOrEqual(rect.height, 18, id)
                return rect
            }
            let controls = try ["vapor.main.sessions", "vapor.grid.archive", "vapor.main.forum",
                                "vapor.main.status", "vapor.main.settings"].map(frame)
            for (left, right) in zip(controls, controls.dropFirst()) {
                XCTAssertLessThanOrEqual(left.maxX, right.minX)
                XCTAssertEqual(left.midY, right.midY, accuracy: 1)
            }
            XCTAssertGreaterThanOrEqual(controls[0].minX, window.frame.minX)
            XCTAssertLessThanOrEqual(controls[4].maxX - window.frame.minX, sidebar)
            let login = try XCTUnwrap(element(root, "vapor.main.status"))
            XCTAssertTrue(containsText(try XCTUnwrap(login as? NSObject), "2 of 3 ready"))
            if sidebar >= 452 {
                XCTAssertTrue(containsText(root, "Logins"))
                XCTAssertTrue(containsText(root, "2 of 3 ready"))
            }
        }
    }

    @MainActor
    func testSettingsTabsAndReadinessFitTheSmallestSplit() throws {
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [])
        let view = SnapshotRenderer.makeMainWindow(store: store) { model, _ in
            model.showSettings(.accounts)
            model.chosenGridWidth = 300
        }
        let width = CGFloat(VaporSurfaceTokens.regularMinPoints)
        let panel = width - CGFloat(PaneSplit.minimumPanelWidth)
        let window = mount(view, width: width)
        let root = try XCTUnwrap(window.contentView)
        let status = try XCTUnwrap(element(root, "vapor.main.status"))
        XCTAssertEqual(status.accessibilityLabel?(), "Provider logins and usage")
        XCTAssertTrue(containsText(try XCTUnwrap(status as? NSObject), "2 of 3 ready"))
        for section in MainSettingsSection.allCases {
            let control = try XCTUnwrap(element(root, "vapor.main.settings.\(section.rawValue)"))
            let frame = try XCTUnwrap(control.accessibilityFrame?())
            XCTAssertGreaterThan(frame.width, 0)
            XCTAssertGreaterThanOrEqual(frame.minX - window.frame.minX, panel + VaporTheme.horizontalMargin)
            XCTAssertLessThanOrEqual(frame.maxX - window.frame.minX, width - VaporTheme.horizontalMargin)
        }
    }
}
