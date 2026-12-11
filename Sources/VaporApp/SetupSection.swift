// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// The first-run checklist at the top of Home: the Vapor service, Rex, then a harness.
/// Each step shows its one next action, and the section goes away once all three are done.
struct SetupSection: View {
    @Bindable var store: PoolStore

    var body: some View {
        if let checklist = store.setupChecklist, store.showsSetup {
            VStack(alignment: .leading, spacing: 6) {
                VaporSectionHeader("Set up · \(checklist.doneCount) of \(SetupStep.allCases.count)",
                                   dotColor: VaporTheme.accent) {
                    if checklist.rexInstalled {
                        Button("Hide") { store.isSetupHidden = true }
                            .buttonStyle(.plain)
                            .font(VaporFont.regular(10.5))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .help("Hide setup. Add harnesses any time below.")
                            .accessibilityIdentifier("vapor.setup.hide")
                    }
                }
                ForEach(SetupStep.allCases, id: \.self) { step in
                    row(step, checklist: checklist)
                }
            }
            .padding(.horizontal, VaporTheme.horizontalMargin)
            .padding(.top, 6)
            .padding(.bottom, 4)
            .onAppear { store.refreshRexInstalled() }
            .accessibilityIdentifier("vapor.setup")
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
                        .font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    if isNext || step == .rex { actions(step, checklist: checklist) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.setup.\(step.rawValue)")
    }

    private func title(_ step: SetupStep, done: Bool, checklist: SetupChecklist) -> String {
        switch step {
        case .service:
            if done { return "Vapor service running" }
            return store.usesManagedHostEndpoint ? "Start the Vapor service" : "Connect to the Vapor service"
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
            return checklist.harnesses.detail
        }
    }

    @ViewBuilder
    private func actions(_ step: SetupStep, checklist: SetupChecklist) -> some View {
        HStack(spacing: 6) {
            switch step {
            case .service:
                if store.usesManagedHostEndpoint {
                    Button("Start Service") { Task { await store.startLocalDaemon() } }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .disabled(store.isBusy)
                } else {
                    Button("Reconnect") { store.reconnect() }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
            case .rex:
                Button(store.rexInstallPhase.label) { store.installRex() }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .disabled(store.rexInstallPhase.isRunning)
                    .accessibilityIdentifier("vapor.setup.installRex")
                Button("Download Page") { store.openRexDownloadPage() }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            case .harness:
                if checklist.harnesses.needsReview {
                    Button("Open Harnesses") { store.openMainWindow(pane: .pool) }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .accessibilityIdentifier("vapor.setup.reviewHarnesses")
                } else if case .observed(enrolled: 0, ready: _) = checklist.harnesses {
                    Button(store.accountSyncOperation == nil ? "Find on This Mac" : "Looking…") {
                        Task { await store.importLocalAccounts() }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .disabled(store.accountSyncOperation != nil)
                    .accessibilityIdentifier("vapor.setup.findHarnesses")
                    Button("Add harness") { store.isInlineAddExpanded = true }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
            }
        }
    }
}
