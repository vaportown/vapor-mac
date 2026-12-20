// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Settings inside the main window. Accounts and their usage live here, with the browser,
/// extensions and the app's own preferences.
struct MainSettingsView: View {
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel
    @State private var loginScroll = VaporScrollController()
    let overlayCoordinator: VaporOverlayCoordinator
    let canCheckForUpdates: Bool
    let onCheckForUpdates: () -> Void
    let onQuit: () -> Void

    private var options: [VaporMiniSegmentedOption<MainSettingsSection>] {
        MainSettingsSection.allCases.map {
            VaporMiniSegmentedOption(id: $0, label: $0.title, accessibilityId: "vapor.main.settings.\($0.rawValue)")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let tabs = VaporMiniSegmented(selection: $model.settingsSection, options: options)
            ViewThatFits(in: .horizontal) {
                tabs.padding(.horizontal, MainWindowMetrics.detailPadding)
                tabs.padding(.horizontal, VaporTheme.horizontalMargin)
            }
            .padding(.top, 12)
            .padding(.bottom, 10)

            VaporHairline(subtle: true)

            if model.settingsSection == .general || store.isSigningInToCloud ||
                (model.settingsSection == .accounts && (store.connectionMode.isCloudRelay || store.state.subscriptionRequired)) {
                account
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 10)
                    .padding(.horizontal, MainWindowMetrics.detailPadding)
                VaporHairline(subtle: true)
            }

            section
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // Keep approval above the scrolling sections, including when someone signs in again.
    // spec[impl ui.empty.next-action] spec[ref identity.local.not-needed] spec[ref vapor-pro.price.from-billing]
    private var account: some View {
        HStack(spacing: 10) {
            if store.isSigningInToCloud {
                VStack(alignment: .leading, spacing: 3) {
                    if let auth = store.cloudAuthSession {
                        Text("Approve this Mac in your browser")
                            .font(VaporFont.reading(11.5))
                            .foregroundStyle(VaporTheme.inkMuted)
                        Text(verbatim: auth.userCode)
                            .font(VaporFont.bold(15))
                            .foregroundStyle(VaporTheme.ink)
                            .accessibilityIdentifier("vapor.settings.cloud.code")
                    } else {
                        Text("Starting sign-in…")
                            .font(VaporFont.regular(12))
                            .foregroundStyle(VaporTheme.ink)
                    }
                }
                Spacer(minLength: 0)
                Button("Cancel") {
                    guard store.isSigningInToCloud else { return }
                    store.cancelCloudSignIn()
                }
                .buttonStyle(VaporActionButtonStyle(compact: true))
                .fixedSize()
                .accessibilityLabel("Cancel sign-in")
                .accessibilityIdentifier("vapor.settings.cloud.cancel")
            } else {
                let pro = store.cloudBilling?.isPro == true
                let recovery = model.settingsSection == .accounts && !store.isConnected && store.connectionMode.isCloudRelay
                let signIn = !store.isSignedInToCloud && !recovery
                VStack(alignment: .leading, spacing: 3) {
                    Text("vapor.town account")
                        .font(VaporFont.bold(12))
                        .foregroundStyle(VaporTheme.ink)
                    Text(pro ? "Manage your devices, invoices, and plan." : CloudBillingStatus.upgradeMessage(for: store.cloudBilling))
                        .font(VaporFont.reading(11.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 6) {
                    if signIn {
                        Button("Sign in") {
                            Task {
                                guard !store.isSigningInToCloud, !store.isSignedInToCloud else { return }
                                await store.startCloudSignIn()
                            }
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .accessibilityLabel("Sign in to vapor.town")
                        .accessibilityIdentifier("vapor.settings.cloud.signIn")
                    }
                    Button(pro ? "Manage plan" : (store.cloudBilling?.upgradeTitle ?? "Explore Vapor Pro")) {
                        store.openAccountPortal()
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: pro || signIn ? .secondary : .accent, compact: true))
                    .help("Open your vapor.town account in the browser")
                    .accessibilityIdentifier(pro ? "vapor.settings.cloud.billing" : "vapor.settings.cloud.upgrade")
                }
                .layoutPriority(1)
            }
        }
    }

    /// The panel's sections are built to its width; here they sit in a column of the same
    /// measure so rows and meters keep their proportions.
    static let columnWidth: CGFloat = 480
    private var columnInset: CGFloat { MainWindowMetrics.detailPadding - VaporTheme.horizontalMargin }

    @ViewBuilder
    private var section: some View {
        switch model.settingsSection {
        case .accounts:
            if store.isConnected {
                scrolling {
                    ProviderLoginsSection(store: store, overlayCoordinator: overlayCoordinator, detailed: true,
                                    openBrowserSettings: { model.showSettings(.tools) })
                }
            } else {
                DaemonRecoveryView(store: store, onShowSettings: { model.showSettings(.general) })
                    .frame(maxWidth: Self.columnWidth, alignment: .leading)
                    .padding(.horizontal, columnInset)
            }
        case .tools:
            scrolling {
                HStack(spacing: 10) {
                    Button("Open Apps on this Mac") { model.request(.pane(.apps), store: store) }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .accessibilityIdentifier("vapor.main.apps")
                    if case .running = store.browserStatus {
                        Button(store.isOpeningBrowser ? "Opening…" : "Open Browser") {
                            Task { await store.openVaporBrowser() }
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .disabled(store.isOpeningBrowser)
                        .help(VaporShortcut.browser.labelling("Open Vapor Browser"))
                        .accessibilityIdentifier("vapor.main.browser")
                        ViewThatFits(in: .horizontal) {
                            VaporKeycapGroup(VaporShortcut.browser).fixedSize()
                            Color.clear.frame(width: 0, height: 0)
                        }
                    }
                }
                .padding(.horizontal, VaporTheme.horizontalMargin)
                .padding(.vertical, 10)
                BrowserSection(store: store)
                    .onAppear { store.showBrowserSettings(true) }
                    .onDisappear { store.showBrowserSettings(false) }
                ExtensionsSection(store: store)
                    .padding(.horizontal, VaporTheme.horizontalMargin)
                SignedRegistryView(client: store.client, hostId: store.state.selectedHostId,
                                   hostName: store.state.hostName(for: store.state.selectedHostId),
                                   enabled: store.isMainWindowOpen && store.isConnected)
                    .id(ForumConnection(mode: store.connectionMode, hostId: store.state.selectedHostId))
                    .padding(VaporTheme.horizontalMargin)
                if store.connectionMode.isCloudRelay {
                    SignedRegistryView(client: store.client, hostId: store.state.selectedHostId, hostName: nil,
                                       enabled: store.isMainWindowOpen && store.allowConnections, onDevice: true)
                        .id(ForumConnection(mode: store.connectionMode, hostId: store.state.selectedHostId))
                        .padding(VaporTheme.horizontalMargin)
                }
            }
        case .intelligence:
            VaporSmoothScrollView(keepsTopVisible: true) {
                IntelligenceSettings(store: store, overlayCoordinator: overlayCoordinator)
                    .frame(maxWidth: Self.columnWidth, alignment: .leading)
                    .padding(.horizontal, columnInset)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .general:
            SettingsView(
                store: store,
                model: model,
                canCheckForUpdates: canCheckForUpdates,
                onShowHarnesses: { model.showSettings(.accounts) },
                onCheckForUpdates: onCheckForUpdates,
                onQuit: onQuit
            )
        }
    }

    private func scrolling<Content: View>(@ViewBuilder _ content: @escaping () -> Content) -> some View {
        VaporSmoothScrollView(controller: loginScroll) {
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .frame(maxWidth: Self.columnWidth, alignment: .leading)
            .padding(.horizontal, columnInset)
            .padding(.top, 4)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .loginViewport(loginScroll)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// The small programs the daemon runs on session events: which are loaded, what each one
/// handles, and whether its last run failed.
struct ExtensionsSection: View {
    @Bindable var store: PoolStore
    @State private var copiedPath = false

    private var folder: String {
        "\(NSHomeDirectory())/.config/vapor/plugins"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VaporSectionHeader("Extensions") {
                HStack(spacing: 8) {
                    if store.connectionMode.isLocalLoopback {
                        Button("Open folder") {
                            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(URL(fileURLWithPath: folder, isDirectory: true))
                        }
                        .buttonStyle(.plain)
                        .font(VaporFont.regular(10.5))
                        .foregroundStyle(VaporTheme.inkSubtle)
                        .accessibilityIdentifier("vapor.main.extensions.folder")
                    }
                    Button(store.isLoadingPlugins ? "Applying…" : "Apply changes") {
                        Task { await store.refreshPlugins(reload: true) }
                    }
                    .buttonStyle(.plain)
                    .font(VaporFont.regular(10.5))
                    .foregroundStyle(VaporTheme.inkSubtle)
                    .disabled(store.isLoadingPlugins || !store.isConnected || store.connectionMode.isCloudRelay)
                    .help("Read the extensions folder again")
                    .accessibilityIdentifier("vapor.main.extensions.reload")
                }
            }

            Text("Extensions can name sessions and choose a login. Select Customize to edit a copy.")
                .font(VaporFont.reading(11.5))
                .foregroundStyle(VaporTheme.inkMuted)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
                .padding(.bottom, 10)

            if let error = store.pluginsError {
                Text(error)
                    .font(VaporFont.reading(11.5))
                    .foregroundStyle(VaporTheme.warn)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
            }

            if store.connectionMode.isCloudRelay {
                // Extensions are files on the machine that runs vapord, and the relay
                // carries sessions and accounts only.
                note("Open Vapor on the selected Mac to manage its extensions.")
            } else if !store.isConnected {
                note("Connect to see loaded extensions.")
            } else if let plugins = store.plugins {
                if plugins.isEmpty {
                    note("No extensions are loaded.")
                } else {
                    VStack(spacing: 0) {
                        ForEach(plugins) { plugin in
                            row(plugin)
                            if plugin.id != plugins.last?.id {
                                VaporHairline(subtle: true)
                            }
                        }
                    }
                }
            } else if store.pluginsError == nil {
                note("Loading…")
            }
        }
        .task(id: store.isConnected) {
            if store.isConnected, !store.connectionMode.isCloudRelay {
                await store.refreshPlugins()
            }
        }
        .accessibilityIdentifier("vapor.main.extensions")
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(VaporFont.reading(12))
            .foregroundStyle(VaporTheme.inkSubtle)
            .padding(.vertical, 6)
    }

    private func row(_ plugin: PluginInfo) -> some View {
        let handles = (plugin.capabilities + plugin.events).joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(plugin.lastError != nil ? VaporTheme.err : (plugin.enabled ? VaporTheme.ok : VaporTheme.inactiveInk))
                    .frame(width: 5.5, height: 5.5)
                Text(plugin.displayName)
                    .font(VaporFont.regular(12))
                    .foregroundStyle(plugin.enabled ? VaporTheme.ink : VaporTheme.inkMuted)
                    .lineLimit(1)
                if plugin.isBuiltin {
                    VaporMonoChip(text: "built in")
                }
                if !plugin.enabled {
                    VaporMonoChip(text: plugin.isBuiltin ? "replaced" : "off")
                }
                Spacer(minLength: 4)
                if plugin.isBuiltin, plugin.enabled, store.connectionMode.isLocalLoopback {
                    Button("Customize") {
                        Task { await store.ejectBuiltinPlugin(plugin.displayName) }
                    }
                    .buttonStyle(.plain)
                    .font(VaporFont.regular(10.5))
                    .foregroundStyle(VaporTheme.inkSubtle)
                    .disabled(store.isLoadingPlugins)
                    .help("Write an editable copy to ~/.config/vapor/plugins/\(plugin.displayName)")
                    .accessibilityIdentifier("vapor.main.extensions.customize.\(plugin.displayName)")
                } else if !plugin.manifestPath.isEmpty, !plugin.isBuiltin, store.connectionMode.isLocalLoopback {
                    Button("Show") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: plugin.manifestPath)])
                    }
                    .buttonStyle(.plain)
                    .font(VaporFont.regular(10.5))
                    .foregroundStyle(VaporTheme.inkSubtle)
                    .help(plugin.manifestPath)
                }
            }
            if !handles.isEmpty {
                Text(handles)
                    .font(VaporFont.regular(10.5))
                    .foregroundStyle(VaporTheme.inkSubtle)
                    .lineLimit(2)
                    .padding(.leading, 11.5)
            }
            if let error = plugin.lastError, !error.isEmpty {
                Text(error)
                    .font(VaporFont.reading(10.5))
                    .foregroundStyle(VaporTheme.err)
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .padding(.leading, 11.5)
            }
        }
        .padding(.vertical, 7)
        .accessibilityElement(children: .combine)
    }
}
