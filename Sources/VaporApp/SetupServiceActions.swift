// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

struct LocalSetupModeAction: View {
    let store: PoolStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Cloud Relay is selected, but you’re signed out. To set up this Mac, switch to Local Daemon. You can sign in to Vapor later in Settings → General.")
                .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
            Button("Use Local Daemon") { store.setUseCloudRelay(false) }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                .disabled(store.isSigningInToCloud)
                .accessibilityIdentifier("vapor.setup.useLocal")
        }
    }
}

struct SetupServiceActions: View {
    let store: PoolStore
    var recovery = false
    @State private var copied = false

    var body: some View {
        actions.onAppear { store.setupService.refresh(store) }
    }

    @ViewBuilder private var actions: some View {
        if store.needsLocalSetupMode {
            LocalSetupModeAction(store: store)
        } else if !store.usesManagedHostEndpoint {
            Button("Reconnect") { store.retryTransport() }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .accessibilityIdentifier("vapor.setup.reconnect")
        } else if store.setupService.phase == .installing {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                detail("Setting up the service on this Mac. It will start automatically.")
            }
            .accessibilityIdentifier("vapor.setup.installingService")
        } else if store.localDaemonPath != nil && !store.setupService.phase.registersService {
            VStack(alignment: .leading, spacing: 6) {
                if let issue = store.setupService.startIssue { detail(issue.guidance) }
                HStack(spacing: 6) {
                    if store.setupService.startIssue != .missingCommand {
                        Button("Start service") { Task { await store.startLocalDaemon() } }
                            .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: !recovery))
                            .accessibilityIdentifier("vapor.setup.startService")
                    }
                    recheck
                }
            }
            .disabled(store.isBusy)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                switch store.setupService.phase {
                case .registration, .registrationFailed:
                    detail(store.setupService.phase == .registration
                           ? "Vapor found its commands on this Mac. Add the service without downloading them again."
                           : "Vapor couldn’t add the service. Check that both commands came from the same installation and no other service is running.")
                    HStack(spacing: 6) {
                        Button(store.setupService.phase == .registration ? "Install service" : "Retry") {
                            store.setupService.install(store, inTerminal: false)
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: !recovery))
                        .accessibilityIdentifier("vapor.setup.registerService")
                        recheck
                    }
                case .available:
                    HStack(spacing: 6) {
                        Button("Install and start") { store.setupService.install(store, inTerminal: false) }
                            .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: !recovery))
                            .accessibilityIdentifier("vapor.setup.installService")
                        recheck
                    }
                case .failed, .terminal:
                    detail(store.setupService.phase == .failed
                           ? "Vapor couldn’t finish setup. Recheck the service or run the installer in Terminal to see what went wrong."
                           : "When the installer finishes in Terminal, come back and recheck the service.")
                    HStack(spacing: 6) {
                        if store.setupService.phase == .failed {
                            Button("Retry") { store.setupService.install(store, inTerminal: false) }
                                .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                                .accessibilityIdentifier("vapor.setup.retryService")
                        }
                        recheck
                    }
                    HStack(spacing: 6) {
                        Button("Install in Terminal") { store.setupService.install(store, inTerminal: true) }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: !recovery))
                            .accessibilityIdentifier("vapor.setup.installInTerminal")
                        if recovery {
                            Button(copied ? "Copied" : "Copy") {
                                NSPasteboard.general.clearContents()
                                copied = NSPasteboard.general.setString(LocalDaemonDiscovery.firstInstallCommand, forType: .string)
                            }
                            .help("Copy the install command")
                            .accessibilityLabel(copied ? "Copied install command" : "Copy install command")
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                        }
                    }
                case .existing:
                    detail("Vapor found an existing installation. Start or repair it with the tool you used to install it, then recheck.")
                    recheck
                case .needsPerson:
                    detail("Open Vapor from Applications and choose this Mac to install the service.")
                    recheck
                case .unsupported:
                    detail("Installing the service requires a Mac with Apple silicon.")
                    recheck
                case .installing:
                    EmptyView()
                }
            }
            .disabled(store.isBusy)
        }
    }

    private var recheck: some View {
        Button("Recheck") {
            store.retryTransport()
            store.setupService.refresh(store, rechecking: true)
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: !recovery))
        .accessibilityIdentifier("vapor.setup.recheckService")
    }

    private func detail(_ text: String) -> some View {
        Text(text)
            .font(VaporFont.reading(recovery ? 12.5 : 11.5))
            .foregroundStyle(VaporTheme.inkMuted)
            .fixedSize(horizontal: false, vertical: true)
    }
}
