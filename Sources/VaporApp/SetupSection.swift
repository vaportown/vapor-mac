// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Local setup in the menubar and in General settings.
struct SetupSection: View {
    enum Location {
        case menubar
        case settings(openHarnesses: () -> Void)
    }

    @Bindable var store: PoolStore
    @Environment(\.sessionScroll) private var sessionScroll
    var location: Location = .menubar

    private var inSettings: Bool {
        if case .settings = location { return true }
        return false
    }

    private func openHarnesses() {
        switch location {
        case .menubar: store.openMainWindow(pane: .pool)
        case .settings(let open): open()
        }
    }

    var body: some View {
        if let checklist = store.setupChecklist(at: sessionScroll?.displayTime), inSettings || store.showsSetup(checklist) {
            VStack(alignment: .leading, spacing: 6) {
                let title = inSettings ? "Setup on this Mac" : "Set up"
                VaporSectionHeader("\(title) · \(checklist.doneCount) of \(SetupStep.allCases.count)",
                                   dotColor: VaporTheme.accent) {
                    if !inSettings && checklist.rexInstalled {
                        Button("Hide") { store.isSetupHidden = true }
                            .buttonStyle(.plain)
                            .font(VaporFont.regular(10.5))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .help("Hide setup. You can add logins below.")
                            .accessibilityIdentifier("vapor.setup.hide")
                    }
                }
                ForEach(SetupStep.allCases, id: \.self) { step in
                    row(step, checklist: checklist)
                }
                if inSettings {
                    VaporHairline().padding(.vertical, 6)
                    OpenCodeSetup(store: store)
                    OpenCodeProjectSetup(store: store)
                }
            }
            .padding(.horizontal, inSettings ? 0 : VaporTheme.horizontalMargin)
            .padding(.top, 6)
            .padding(.bottom, 4)
            .onAppear { store.refreshRexInstalled() }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("vapor.setup")
        } else if store.connectionMode.isLocalLoopback, !store.usesManagedHostEndpoint,
                  inSettings || !store.isConnected {
            VStack(alignment: .leading, spacing: 6) {
                Text(store.isConnected ? "Connected to the selected host" : "Reconnect to the selected host")
                    .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.ink)
                if !store.isConnected { SetupServiceActions(store: store) }
            }
            .padding(.horizontal, inSettings ? 0 : VaporTheme.horizontalMargin)
        }
    }

    @ViewBuilder
    private func row(_ step: SetupStep, checklist: SetupChecklist) -> some View {
        let done = checklist.isDone(step)
        let isNext = checklist.next == step
        HStack(alignment: .top, spacing: 8) {
            VaporGlyphIcon(glyph: done ? .pass : .stateReady, size: 13)
                .foregroundStyle(done ? VaporTheme.ok : (isNext ? VaporTheme.accent : VaporTheme.inkSubtle))
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(title(step, done: done, checklist: checklist))
                    .font(VaporFont.regular(12))
                    .foregroundStyle(done ? VaporTheme.inkMuted : VaporTheme.ink)
                if !done {
                    Text(detail(step, checklist: checklist))
                        .font(VaporFont.reading(11))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    if isNext || step == .rex { actions(step, checklist: checklist) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: done ? .combine : .contain)
        .accessibilityIdentifier("vapor.setup.\(step.rawValue)")
    }

    private func title(_ step: SetupStep, done: Bool, checklist: SetupChecklist) -> String {
        switch step {
        case .service:
            if done { return "Vapor service running" }
            return store.localDaemonPath == nil ? "Install the Vapor service" : "Start the Vapor service"
        case .rex:
            if done, let url = store.rexAppURL, let version = RexInstaller.installedVersion(at: url) {
                return "Rex \(version) installed"
            }
            return done ? "Rex installed" : "Install Rex"
        case .harness: return checklist.harnesses.title
        }
    }

    private func detail(_ step: SetupStep, checklist: SetupChecklist) -> String {
        switch step {
        case .service:
            return "vapord routes each prompt to the harness with the most room."
        case .rex:
            if case .failed(let message) = store.rexInstallPhase { return message }
            return "Each session opens in its own Rex pane. Vapor downloads Rex from Superlogical, checks its signature, and installs it."
        case .harness:
            return checklist.harnessDetail
        }
    }

    @ViewBuilder
    private func actions(_ step: SetupStep, checklist: SetupChecklist) -> some View {
        HStack(spacing: 6) {
            switch step {
            case .service:
                SetupServiceActions(store: store)
            case .rex:
                Button(store.rexInstallPhase.label) { store.installRex() }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .disabled(store.rexInstallPhase.isRunning)
                    .accessibilityIdentifier("vapor.setup.installRex")
                Button("Download Page") { store.openRexDownloadPage() }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            case .harness:
                if checklist.harnesses.needsReview {
                    Button("Open Logins", action: openHarnesses)
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .accessibilityIdentifier("vapor.setup.reviewHarnesses")
                } else if case .observed(enrolled: 0, ready: _) = checklist.harnesses,
                          inSettings || !store.isInlineAddExpanded {
                    SetupLoginActions(store: store) {
                        if inSettings { openHarnesses() }
                    }
                }
            }
        }
    }
}

/// Setup and the welcome window offer the same choices before the first login.
struct SetupLoginActions: View {
    let store: PoolStore
    let showLogins: () -> Void

    var body: some View {
        Button(store.findLoginsLabel) {
            Task { await store.findSetupHarnesses() }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
        .disabled(!store.canFindLogins)
        .accessibilityIdentifier("vapor.setup.findHarnesses")
        Button(HarnessSetupInventory.addAction) {
            store.isInlineAddExpanded = true
            showLogins()
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .accessibilityIdentifier("vapor.setup.addHarness")
    }
}

/// Service installation, restart and reconnect use the same endpoint checks on every setup screen.
struct SetupServiceActions: View {
    let store: PoolStore

    var body: some View {
        if !store.usesManagedHostEndpoint {
            Button("Reconnect") { store.retryTransport() }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .accessibilityIdentifier("vapor.setup.reconnect")
        } else if store.localDaemonPath != nil {
            Button("Start Service") { Task { await store.startLocalDaemon() } }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                .disabled(store.isBusy)
        } else {
            Button("Install in Terminal") { store.installLocalDaemon() }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
            Button("Recheck") { store.retryTransport() }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        }
    }
}
