// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// What to do when the daemon or the relay cannot be reached: start it, install it, sign
/// in again or upgrade. Shown in place of the lists on every surface.
struct DaemonRecoveryView: View {
    @Bindable var store: PoolStore
    /// Where "Settings" and "Sign In" lead. The main window shows its own settings; the
    /// panel has none, so it opens the main window on them.
    var onShowSettings: (() -> Void)? = nil
    @State private var copiedInstall = false

    private func showSettings() {
        if let onShowSettings {
            onShowSettings()
        } else {
            store.openMainWindow(pane: .settings)
        }
    }

    private static let installCommand = LocalDaemonDiscovery.installCommand

    var body: some View {
        disconnectedView
    }

    private var disconnectedView: some View {
        VStack(alignment: .leading, spacing: 12) {
            VaporSectionHeader(store.connectionMode.isCloudRelay ? "Cloud Relay" : "vapord offline", dotColor: VaporTheme.err)

            if !store.connectionMode.isCloudRelay {
                Text("Offline chat works without vapord. Your session draft stays separate.")
                    .font(VaporFont.reading(12.5))
                    .foregroundStyle(VaporTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vapor.offline.chat.help")
            }

            VStack(alignment: .leading, spacing: 10) {
                if store.connectionMode.isCloudRelay {
                    Text(store.state.subscriptionRequired
                         ? "Upgrade to Vapor Pro, then check your subscription to reconnect your Macs."
                         : "Reconnect to vapor.town to see your Macs, sessions, and harnesses.")
                        .font(VaporFont.reading(12.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        if store.isSignedInToCloud {
                            Button(store.state.subscriptionRequired ? "Check Subscription" : "Retry Cloud Relay") {
                                Task { await store.retryCloudConnection() }
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                            .disabled(store.isBusy)
                            .accessibilityIdentifier("vapor.cloud.retry")
                        }
                        if !store.isSigningInToCloud {
                            Button(store.isSignedInToCloud ? "Sign In Again" : "Sign In") {
                                showSettings()
                                Task { await store.startCloudSignIn() }
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                            .accessibilityIdentifier("vapor.cloud.recoverySignIn")
                        }
                    }
                } else if store.usesManagedHostEndpoint {
                    if store.localDaemonPath != nil {
                        VaporMarkdown("Local vapord is installed but not responding at \(store.endpoint.rawString).",
                                      size: 12.5, ink: VaporTheme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Button("Start Daemon") {
                                Task { await store.startLocalDaemon() }
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                            .disabled(store.isBusy)

                            Button("Retry") {
                                store.retryTransport()
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                        }
                    } else {
                        Text("Install vapor & vapord locally to manage your harnesses.")
                            .font(VaporFont.reading(12.5))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(Self.installCommand)
                            .font(VaporFont.code(11.5))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(VaporTheme.calloutBg)
                            )
                        HStack(spacing: 8) {
                            Button("Install in Terminal") {
                                store.installLocalDaemon()
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .inverted))

                            Button(copiedInstall ? "Copied" : "Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(Self.installCommand, forType: .string)
                                copiedInstall = true
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary))

                            Button("Recheck") {
                                store.retryTransport()
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                        }
                    }
                } else {
                    VaporMarkdownPreview(store.connectionMode.displayURLString, size: 12, ink: VaporTheme.inkMuted,
                                         prefix: "Daemon endpoint: ", selectable: true)
                        .foregroundStyle(VaporTheme.inkMuted)
                    HStack(spacing: 8) {
                        Button("Reconnect") {
                            store.retryTransport()
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted))

                        Button("Settings") {
                            showSettings()
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary))

                        Button("Use Local") {
                            store.daemonURLString = DaemonEndpoint.defaultLocal.rawString
                            store.retryTransport()
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                    }
                }
            }
        }
        .padding(.horizontal, VaporTheme.horizontalMargin)
        .padding(.top, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
