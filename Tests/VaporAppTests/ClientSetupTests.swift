// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class ClientSetupTests: XCTestCase {
    private final class Commands: @unchecked Sendable {
        private let lock = NSLock()
        private var files = Set<ProviderClient>()
        private var calls: [ProviderClient] = []
        private var late: ClientInstaller.Progress?

        func installed(_ client: ProviderClient) -> Bool { lock.withLock { files.contains(client) } }

        func add(_ client: ProviderClient) {
            lock.withLock { _ = files.insert(client) }
        }

        func remove(_ client: ProviderClient) {
            lock.withLock { _ = files.remove(client) }
        }

        func record(_ client: ProviderClient, _ progress: @escaping ClientInstaller.Progress) {
            lock.withLock { calls.append(client); late = progress }
        }

        func emit(_ step: ClientInstaller.Step) { lock.withLock { late }?(step) }
        var recorded: [ProviderClient] { lock.withLock { calls } }
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.userCancelled) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testRefreshAndSignInCheckFollowManualInstallAndRemoval() async throws {
        let commands = Commands()
        commands.add(.claude)
        let setup = ClientSetup()
        setup.start(.init(installed: commands.installed, install: { _, _ in XCTFail() }))
        await setup.refresh()?.value
        XCTAssertEqual(setup.states, [.claude: .installed, .codex: .missing, .agy: .missing])
        XCTAssertNil(setup.install(.claude))
        commands.add(.codex)
        setup.refresh()
        try await waitUntil { setup.states[.codex] == .installed }
        XCTAssertTrue(setup.canSignIn(.codex))
        commands.remove(.codex)
        XCTAssertFalse(setup.canSignIn(.codex))
        XCTAssertEqual(setup.states[.codex], .missing)
        XCTAssertEqual(setup.states[.claude], .installed)
    }

    func testGoogleCheckDoesNotSurviveRemovalOrReinstallation() async {
        let commands = Commands()
        commands.add(.agy)
        let setup = ClientSetup()
        setup.start(.init(installed: commands.installed, install: { _, _ in XCTFail() }))
        await setup.refresh()?.value
        setup.setGoogleCheck(1_000)
        XCTAssertEqual(setup.googleCheck, 1_000)
        commands.remove(.agy)
        await setup.refresh()?.value
        setup.setGoogleCheck(1_100)
        commands.add(.agy)
        await setup.refresh()?.value
        XCTAssertNil(setup.googleCheck)
    }

    func testOneDownloadAcrossViewsRejectsDuplicatesAndIgnoresLateProgress() async throws {
        let commands = Commands()
        let setup = ClientSetup()
        setup.start(.init(installed: commands.installed, install: { client, report in
            commands.record(client, report)
            report(.downloading(36))
            try await Task.sleep(for: .seconds(8))
        }))
        try await waitUntil { setup.states[.agy] == .missing }
        let job = try XCTUnwrap(setup.install(.agy))
        defer { job.cancel() }
        XCTAssertNil(setup.install(.agy))
        try await waitUntil { setup.states[.agy] == .installing(.downloading(36)) }
        XCTAssertFalse(setup.canSignIn(.agy))
        setup.refresh()
        commands.emit(.downloading(20))
        commands.emit(.downloading(nil))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(setup.states[.agy], .installing(.downloading(36)))
        setup.cancel(.agy)
        XCTAssertEqual(setup.states[.agy], .stopping)
        await job.value
        commands.emit(.verifying)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(setup.states[.agy], .missing)
        XCTAssertEqual(commands.recorded, [.agy])
    }

    func testFailedInstallSurvivesRecheckThenRetryNeedsTheCommandToExist() async throws {
        let commands = Commands()
        let setup = ClientSetup()
        setup.start(.init(installed: commands.installed, install: { client, report in
            commands.record(client, report)
            if commands.recorded.count == 1 { throw URLError(.networkConnectionLost) }
            if commands.recorded.count == 3 { commands.add(client) }
        }))
        try await waitUntil { setup.states[.codex] == .missing }
        let failed = try XCTUnwrap(setup.install(.codex))
        await failed.value
        await setup.refresh()?.value
        XCTAssertEqual(setup.states[.codex], .failed(.connection))
        let unconfirmed = try XCTUnwrap(setup.install(.codex))
        await unconfirmed.value
        XCTAssertEqual(setup.states[.codex], .failed(.storage))
        let installed = try XCTUnwrap(setup.install(.codex))
        await installed.value
        XCTAssertEqual(setup.states[.codex], .installed)
        XCTAssertTrue(setup.canSignIn(.codex))
        XCTAssertEqual(commands.recorded, [.codex, .codex, .codex])
    }

    func testAppearanceOfAnotherInstallDuringAnErrorWinsAndDoesNotLaunchALogin() async throws {
        let commands = Commands()
        let setup = ClientSetup()
        setup.start(.init(installed: commands.installed, install: { client, _ in
            commands.add(client)
            throw ClientInstallError.conflict
        }))
        try await waitUntil { setup.states[.claude] == .missing }
        let job = try XCTUnwrap(setup.install(.claude))
        await job.value
        XCTAssertEqual(setup.states[.claude], .installed)
        XCTAssertNil(setup.install(.claude))
    }

    func testLocalClientStatusNeverLeaksToOtherHostsOrAmbiguousSnapshots() throws {
        let store = SnapshotRenderer.makeStore(nowSecs: 1_750_000_000, tasks: [])
        store.clientSetup.showExample([.codex: .missing])
        store.state.accounts = [AccountRecord(id: "codex:work", label: "Work", provider: .codex, readiness: .ready)]
        XCTAssertEqual(store.clientState(.codex), .missing)
        XCTAssertEqual(store.setupChecklist?.harnesses, .observed(enrolled: 1, ready: 0))
        XCTAssertEqual(MainSidebarView.HarnessStatus(store: store, accounts: store.state.accounts).label(at: store.nowSecs), "None ready")
        store.clientSetup.showExample()
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), true)
        store.state.accounts[0].hostId = "somewhere-else"
        XCTAssertNil(store.clientState(.codex))
        XCTAssertEqual(store.setupChecklist?.harnesses, .hostUncertain)
        store.state.accounts[0].hostId = nil
        store.state.subscriptionRequired = true
        XCTAssertNil(store.clientState(.codex))
        store.state.subscriptionRequired = false
        let forwarded = try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:9098"))
        for mode in [RelayConnectionMode.local(forwarded), .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture")] {
            store.connectionModeOverride = mode
            XCTAssertNil(store.clientState(.codex))
            XCTAssertNil(store.setupChecklist)
            store.startHarnessSignIn(provider: .codex, label: "")
            guard case .failed = store.harnessLogin else { return XCTFail("Unexpected sign-in") }
        }
    }

    func testSignedOutRelaySelectionStopsSignInEvenWhenTheEndpointDoesNotChange() {
        let store = PoolStore(environment: ["VAPOR_DAEMON_URL": DaemonEndpoint.defaultLocal.rawString, "VAPOR_MAC_LOG_PATH": "/dev/null"],
                              allowConnections: false, loadCloudToken: { nil })
        store.harnessLogin = .starting(provider: .codex, plan: nil)
        XCTAssertTrue(store.managesProviderClients)
        store.setUseCloudRelay(true)
        XCTAssertEqual(store.harnessLogin, .idle)
        XCTAssertTrue(store.needsLocalSetupMode)
        XCTAssertFalse(store.managesProviderClients)
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.accounts = [AccountRecord(id: "codex:work", label: "Work", provider: .codex, readiness: .ready)]
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), false)
        store.setUseCloudRelay(false)
        XCTAssertFalse(store.needsLocalSetupMode)
        XCTAssertTrue(store.managesProviderClients)
    }

    func testLegacyHostnameAndLocalPinsRecognizeTheCurrentHostWithoutGuessingForeignOwnership() {
        let store = SnapshotRenderer.makeStore(nowSecs: 1_750_000_000, tasks: [])
        let host = HostSummary(hostId: "opaque", name: "Desk Mac", online: true, lastSeenSecs: 10, projectCount: 0, activeTasks: 0)
        store.state.hosts = [host]
        for pin in ["local", host.name, host.hostId] {
            let row = AccountRecord(id: "codex:work", label: "Work", provider: .codex, pinnedHost: pin, readiness: .ready)
            store.state.accounts = [row]
            XCTAssertEqual(store.setupChecklist?.harnesses, .observed(enrolled: 1, ready: 1))
            XCTAssertFalse(store.explainMissingProviderIfNeeded())
        }
        store.clientSetup.showExample([.codex: .missing])
        store.state.accounts[0].hostId = "another-host"
        XCTAssertNil(store.clientState(.codex))
        XCTAssertEqual(store.setupChecklist?.harnesses, .hostUncertain)
        XCTAssertFalse(store.explainMissingProviderIfNeeded())
        store.state.accounts.append(AccountRecord(id: "mine", label: "Mine", provider: .codex, pinnedHost: "local", readiness: .ready))
        XCTAssertEqual(store.setupChecklist?.harnesses, .observed(enrolled: 1, ready: 0))
        XCTAssertFalse(store.explainMissingProviderIfNeeded())
        XCTAssertNil(store.setupIssue(for: store.state.accounts[0], at: store.nowSecs))
    }

    func testAntigravityFolderAloneCannotFinishSetupAndFreshnessDoesNotRewriteSnapshot() throws {
        let now: UInt64 = 1_750_000_000
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        let login = AccountRecord(id: "antigravity:local", label: "Local", provider: .antigravity, readiness: .ready)
        store.state.accounts = [login]
        store.trailRunways = TrailRunways()
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), false)
        XCTAssertEqual(MainSidebarView.HarnessStatus(store: store, accounts: [login]).label(at: now), "None ready")
        let json = """
            {"accounts":[{"id":"antigravity:local","provider":"antigravity","label":"Local","readiness":"ready","active_sessions":0,
            "active_frontier_sessions":0,"supports_images":true,"facets":{"vapor-native-login":{"email":"example@example.test","observed_at_secs":\(now)}}}]}
            """
        store.trailRunways = try JSONDecoder().decode(TrailRunways.self, from: Data(json.utf8))
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), true)
        let status = MainSidebarView.HarnessStatus(store: store, accounts: [login])
        XCTAssertEqual(status.label(at: now), "1 ready")
        XCTAssertEqual(status.label(at: now + 900), "1 ready")
        store.nowSecs += 901
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), false)
        XCTAssertEqual(status.label(at: store.nowSecs), "None ready")
        XCTAssertEqual(store.state.accounts, [login])
    }

    func testMissingCommandStopsBeforeProfileCreationEvenIfItWasRemovedAfterTheScan() async throws {
        let store = PoolStore(environment: ["VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false,
                              connectionModeOverride: .local(.defaultLocal))
        store.state.connection = .connected(hasInitialSnapshot: true)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let commands = Commands()
        commands.add(.codex)
        store.clientSetup.start(.init(installed: commands.installed, install: { _, _ in XCTFail() }))
        try await waitUntil { store.clientState(.codex) == .installed }
        commands.remove(.codex)
        store.startHarnessSignIn(provider: .codex, label: "test", homeDirectory: home.path)
        XCTAssertEqual(store.harnessLogin, .idle)
        XCTAssertEqual(store.clientState(.codex), .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path))
        commands.add(.codex)
        await store.clientSetup.refresh()?.value
        XCTAssertEqual(store.clientState(.codex), .installed)
        XCTAssertEqual(store.harnessLogin, .idle)
        let live = HarnessLoginRunner.Configuration.live
        XCTAssertEqual(live.environment["PATH"], RexInstaller.managedCommandDirectories().joined(separator: ":"))
        XCTAssertEqual(live.shellArguments, ["-f", "-c"])
    }

    #if DEBUG
    // spec[verify onboarding.harness.first] spec[verify routing.config.visible]
    func testSkippingDoesNotClaimSuccessAndTheRecoveryActionReturnsToTheMissingStep() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_600, tasks: [])
        store.state.accounts = []
        store.clientSetup.showExample([.claude: .missing, .codex: .missing, .agy: .missing])
        store.rexAppURL = nil
        let model = OnboardingModel()
        let permissions = PermissionCenter()
        permissions.freeze([:])
        let view = OnboardingView(store: store, model: model, permissions: permissions, onFinish: { XCTFail() })
            .environment(\.accessibilityEnabled, true)
        let frame = NSRect(x: 0, y: 0, width: 440, height: 520)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func press(_ id: String) throws {
            let button = try SnapshotRenderer.element(in: host, id: id, enabled: true)
            XCTAssertEqual(button.accessibilityPerformPress?(), true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        }
        XCTAssertEqual(model.page, .logins)
        for client in ProviderClient.allCases {
            _ = try SnapshotRenderer.element(in: host, id: "vapor.setup.install.\(client.rawValue)", inScroll: true,
                                              enabled: true, excluding: "vapor.setup.signIn.\(client.rawValue)")
        }
        for step in [OnboardingPage.routing, .permissions, .ready] {
            try press("vapor.onboarding.continue")
            XCTAssertEqual(model.page, step)
        }
        try press("vapor.onboarding.finishSetup")
        XCTAssertEqual(model.page, .logins)
        store.state.accounts = [AccountRecord(id: "codex:example", label: "Example", provider: .codex, readiness: .ready)]
        store.clientSetup.showExample([.agy: .missing])
        _ = try SnapshotRenderer.element(in: host, id: "vapor.setup.signIn.codex", text: "Add another Codex login", enabled: true)
        model.page = .ready
        try press("vapor.onboarding.finishSetup")
        XCTAssertEqual(model.page, .routing)
        _ = try SnapshotRenderer.element(in: host, id: "vapor.setup.installRex", inScroll: true, enabled: true)
        XCTAssertNil(store.featureDownloads.inspection)
        XCTAssertEqual(store.harnessLogin, .idle)
    }

    func testExampleOpensOneUnsentDraftAndNeverReplacesWhatThePersonIsWriting() throws {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_600, tasks: [])
        store.state.accounts = [AccountRecord(id: "codex:work", label: "Work", provider: .codex, readiness: .ready)]
        store.rexAppURL = URL(fileURLWithPath: "/Applications/Rex.app")
        store.dispatchPrompt = ""
        let model = OnboardingModel()
        model.page = .ready
        var opened = 0
        let view = OnboardingView(store: store, model: model, permissions: .shared, onFinish: { opened += 1 })
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 580),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        let sample = try SnapshotRenderer.element(in: host, id: "vapor.onboarding.example", enabled: true)
        XCTAssertEqual(sample.accessibilityPerformPress?(), true)
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(store.dispatchPrompt, OnboardingView.examplePrompt)
        XCTAssertNil(store.lastDispatch)
        store.dispatchPrompt = "My unsent changes"
        _ = try SnapshotRenderer.element(in: host, id: "vapor.onboarding.continue", enabled: true,
                                         excluding: "vapor.onboarding.example")
        XCTAssertEqual(store.dispatchPrompt, "My unsent changes")
        XCTAssertEqual(opened, 1)
    }

    func testInlineLoginReplacesSignInWithInstallAndSharesProgress() throws {
        _ = NSApplication.shared
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_600, tasks: [])
        store.clientSetup.showExample([.claude: .missing])
        let view = InlineAddAccountSection(store: store, isExpanded: .constant(true))
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        for (state, action) in [(ClientSetup.State.missing, "install"), (.installing(.downloading(42)), "cancel"),
                                (.failed(.connection), "install")] {
            store.clientSetup.showExample([.claude: state])
            _ = try SnapshotRenderer.element(in: host, id: "vapor.setup.\(action).claude", enabled: true,
                                              excluding: "vapor.inlineAdd.signIn")
        }
        store.clientSetup.showExample()
        _ = try SnapshotRenderer.element(in: host, id: "vapor.inlineAdd.signIn", enabled: true,
                                          excluding: "vapor.setup.install.claude")
    }
    #endif
}
