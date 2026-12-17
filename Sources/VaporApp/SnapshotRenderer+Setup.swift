// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

extension SnapshotRenderer {
    /// Render the shipping views with inert clients and a synthetic service. Each
    /// checkpoint checks that its next action fits inside the actual viewport.
    // spec[verify onboarding.harness.first] spec[verify routing.config.visible]
    static func renderOnboarding(to folder: URL, baseNow: UInt64) throws -> [String] {
        var paths: [String] = []
        let missing: [ProviderClient: ClientSetup.State] = [.claude: .missing, .codex: .missing, .agy: .missing]
        let standard = CGSize(width: 660, height: 580)
        let narrow = CGSize(width: 440, height: 520)

        func image(_ name: String, view: some View, size: CGSize, actions: [String]) throws {
            let url = folder.appendingPathComponent(name + ".png")
            try renderPNG(view: view.environment(\.accessibilityEnabled, true), to: url, size: size) { host in
                #if DEBUG
                for id in actions {
                    _ = try element(in: host, id: "vapor.setup." + id, inScroll: true, enabled: true)
                }
                #endif
            }
            paths.append(url.path)
        }

        func page(_ step: OnboardingPage, name: String? = nil, size: CGSize? = nil, permissions: PermissionCenter = .shared,
                  actions: [String] = [], configure: (PoolStore) -> Void = { _ in }) throws {
            let store = makeStore(nowSecs: baseNow, tasks: [])
            store.rexAppURL = nil
            store.state.accounts = []
            store.trailRunways = TrailRunways()
            store.clientSetup.showExample(missing)
            configure(store)
            let model = OnboardingModel()
            model.page = step
            let title = step.title.lowercased().replacingOccurrences(of: " ", with: "-")
            try image(name ?? "60-onboarding-\(step.rawValue)-\(title)",
                      view: OnboardingView(store: store, model: model, permissions: permissions, onFinish: {}),
                      size: size ?? standard, actions: actions)
        }

        let login = AccountRecord(id: "codex:work", label: "Work", provider: .codex, readiness: .ready)
        try page(.logins, actions: ["install.claude", "install.codex", "install.agy", "findHarnesses"])
        try page(.routing, actions: ["installRex", "startDownload.meaning"]) {
            $0.state.accounts = [login]
            $0.clientSetup.showExample([.claude: .missing, .agy: .missing])
        }
        try page(.permissions, size: CGSize(width: 640, height: 520))
        try page(.ready) {
            $0.rexAppURL = rexCommand
            $0.state.accounts = [login]
            $0.clientSetup.showExample([.claude: .missing, .agy: .missing])
        }

        #if DEBUG
        try page(.logins, name: "61-setup-fresh-mac", actions: ["installService", "install.codex"]) {
            $0.state.connection = .disconnected
            $0.localDaemonPath = nil
            $0.daemonVersion = nil
            $0.setupService.phase = .available
        }
        try page(.logins, name: "62-setup-service-recovery", actions: ["retryService", "installInTerminal", "recheckService"]) {
            $0.state.connection = .disconnected
            $0.localDaemonPath = nil
            $0.daemonVersion = nil
            $0.setupService.phase = .failed
        }
        try page(.logins, name: "63-setup-in-progress", size: narrow,
                 actions: ["cancel.claude", "signIn.codex", "install.agy"]) {
            $0.clientSetup.showExample([.claude: .installing(.downloading(38)), .agy: .missing])
        }
        try page(.logins, name: "64-setup-retry", size: narrow,
                 actions: ["signIn.claude", "install.codex", "signIn.agy"]) {
            $0.clientSetup.showExample([.codex: .failed(.verification)])
        }
        try page(.logins, name: "65-setup-another-login", actions: ["signIn.codex", "install.agy"]) {
            $0.rexAppURL = rexCommand
            $0.state.accounts = [login]
            $0.clientSetup.showExample([.agy: .missing])
        }
        try page(.routing, name: "66-setup-search-download", size: narrow, actions: ["cancelDownload.meaning"]) {
            $0.rexAppURL = rexCommand
            $0.featureDownloads.showExample(.downloading)
        }
        try page(.ready, name: "67-setup-incomplete", size: narrow)
        let settings = makeStore(nowSecs: baseNow, tasks: [])
        settings.state.accounts = [login]
        settings.clientSetup.showExample([.codex: .missing])
        try image("68-setup-missing-client", view: makeMainWindow(store: settings) { model, _ in
            model.showSettings(.accounts)
        }, size: CGSize(width: 920, height: 632), actions: ["install.codex"])
        settings.state.accounts = []
        settings.clientSetup.showExample(missing)
        try image("69-setup-logins", view: makeMainWindow(store: settings) { model, _ in
            model.showSettings(.accounts)
        }, size: CGSize(width: 520, height: 610), actions: ["install.claude", "install.codex", "install.agy"])
        settings.featureDownloads.showExample(.interrupted)
        try image("70-setup-search-retry", view: makeMainWindow(store: settings) { model, _ in
            model.showSettings(.general)
        }, size: CGSize(width: 940, height: 832), actions: ["startDownload.meaning"])
        try page(.logins, name: "71-setup-commands", size: narrow, actions: ["registerService", "recheckService"]) {
            $0.state.connection = .disconnected
            $0.localDaemonPath = "/fixture/.local/bin/vapord"
            $0.daemonVersion = nil
            $0.setupService.phase = .registration
        }
        try page(.logins, name: "72-setup-google", actions: ["checkGoogle", "signIn.agy"]) {
            $0.clientSetup.showExample([.claude: .missing, .codex: .missing])
            $0.state.accounts = [AccountRecord(id: "antigravity:local", label: "Local", provider: .antigravity, readiness: .ready)]
            $0.harnessLogin = .failed(provider: .antigravity, message: "The sign-in window closed. Try signing in again.")
        }
        try page(.logins, name: "73-setup-start-retry", actions: ["startService", "recheckService"]) {
            $0.state.connection = .disconnected
            $0.setupService.phase = .existing
            $0.setupService.startIssue = .couldNotStart
        }
        let permissionExample = PermissionCenter()
        permissionExample.freeze([.automation: .unavailable("Install Rex.app in Applications first.")])
        try page(.permissions, name: "74-setup-permission-rex", size: narrow,
                 permissions: permissionExample, actions: ["permissionRex"])
        try page(.logins, name: "75-setup-signed-out-relay", size: narrow, actions: ["useLocal"]) {
            $0.cloudToken = nil
            $0.useCloudRelay = true
        }
        try page(.routing, name: "76-setup-search-repair", size: narrow, actions: ["startDownload.meaning"]) {
            $0.rexAppURL = rexCommand
            $0.featureDownloads.showExample(.damaged)
        }
        #endif
        return paths
    }
}
