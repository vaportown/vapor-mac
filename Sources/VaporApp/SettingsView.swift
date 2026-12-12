// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import ServiceManagement
import SwiftUI
import VaporMacCore
import VaporUI

/// The General settings, a section of the main window's Settings.
struct SettingsView: View {
    let store: PoolStore
    let canCheckForUpdates: Bool
    let onShowHarnesses: () -> Void
    let onCheckForUpdates: () -> Void
    let onQuit: () -> Void

    @State private var advancedExpanded = false
    @State private var urlDraft: String
    @State private var launchAtLogin: Bool
    @State private var notificationsToggle: Bool
    /// How macOS shows Vapor's notifications, for the hint under the Notifications switch.
    @State private var notificationDelivery: NotificationDelivery?
    @State private var statusNote: String?
    @FocusState private var isURLFocused: Bool

    private var isTranslocated: Bool {
        LocalDaemonDiscovery.isTranslocatedOrDMG(bundlePath: Bundle.main.bundlePath)
    }

    init(
        store: PoolStore,
        canCheckForUpdates: Bool,
        onShowHarnesses: @escaping () -> Void,
        onCheckForUpdates: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.store = store
        self.canCheckForUpdates = canCheckForUpdates
        self.onShowHarnesses = onShowHarnesses
        self.onCheckForUpdates = onCheckForUpdates
        self.onQuit = onQuit
        _urlDraft = State(initialValue: store.daemonURLString)
        _launchAtLogin = State(initialValue: SMAppService.mainApp.status == .enabled)
        _notificationsToggle = State(initialValue: store.notificationsEnabled)
    }

    var body: some View {
        VStack(spacing: 0) {
            VaporSmoothScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if store.connectionMode.isLocalLoopback {
                        SetupSection(store: store, location: .settings(openHarnesses: onShowHarnesses))
                        VaporHairline()
                    }

                    if store.offersLocalSystemReadings {
                        LocalSystemReadingsSection(visible: store.isMainWindowOpen)
                        VaporHairline()
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("APPEARANCE")
                            .font(VaporFont.regular(10))
                            .tracking(0.8)
                            .foregroundStyle(VaporTheme.inkSubtle)
                        VaporAppearancePicker()
                    }

                    VaporHairline()

                    // Vapor Cloud Relay (`vapor.town`)
                    cloudRelaySection

                    VaporHairline()

                    // Preferences
                    VStack(alignment: .leading, spacing: 10) {
                        Text("PREFERENCES")
                            .font(VaporFont.regular(10))
                            .tracking(0.8)
                            .foregroundStyle(VaporTheme.inkSubtle)

                        Toggle(isOn: $launchAtLogin) {
                            Text("Open Vapor at login")
                                .font(VaporFont.regular(13))
                                .foregroundStyle(VaporTheme.ink)
                        }
                        .toggleStyle(VaporToggleStyle())
                        .disabled(isTranslocated || !NotificationManager.isBundledApp)
                        .onChange(of: launchAtLogin) { _, enabled in
                            updateLaunchAtLogin(enabled)
                        }

                        if isTranslocated {
                            Text("Move Vapor.app to /Applications to enable Launch at Login.")
                                .font(VaporFont.regular(11.5))
                                .foregroundStyle(VaporTheme.inkMuted)
                        }

                        Toggle(isOn: $notificationsToggle) {
                            Text("Notifications")
                                .font(VaporFont.regular(13))
                                .foregroundStyle(VaporTheme.ink)
                        }
                        .toggleStyle(VaporToggleStyle())
                        .disabled(!NotificationManager.isBundledApp)
                        .onChange(of: notificationsToggle) { _, enabled in
                            Task { await updateNotifications(enabled) }
                        }

                        if notificationsToggle, let hint = notificationHint {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(hint)
                                    .font(VaporFont.regular(11.5))
                                    .foregroundStyle(VaporTheme.inkMuted)
                                    .fixedSize(horizontal: false, vertical: true)
                                Button("Open Notifications settings") {
                                    NotificationManager.shared.openNotificationSettings()
                                }
                                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                                .accessibilityIdentifier("vapor.settings.notificationAlerts")
                            }
                        }

                        TelemetrySettingRow()
                    }
                    .task(id: notificationsToggle) {
                        notificationDelivery = await NotificationManager.shared.delivery()
                    }
                    // The person may have changed the style in System Settings and come back.
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        Task { notificationDelivery = await NotificationManager.shared.delivery() }
                    }

                    VaporHairline()

                    PromptHistoryImportSettings(store: store)

                    // Permissions: what Vapor may do, live, with the way to change each.
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("PERMISSIONS")
                                .font(VaporFont.regular(10))
                                .tracking(0.8)
                                .foregroundStyle(VaporTheme.inkSubtle)
                            Spacer()
                            Button("Show Welcome") { store.onShowOnboarding?() }
                                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                                .accessibilityIdentifier("vapor.settings.showWelcome")
                        }
                        PermissionRow(kind: .automation, permissions: PermissionCenter.shared)
                        PermissionRow(kind: .microphone, permissions: PermissionCenter.shared)
                    }
                    // Read once here; only the welcome window keeps polling.
                    .onAppear { PermissionCenter.shared.refresh() }

                    VaporHairline()

                    ShortcutSettingsSection()

                    VaporHairline()

                    HStack(spacing: 8) {
                        Button("Check for updates...") {
                            onCheckForUpdates()
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .disabled(!canCheckForUpdates)

                        Spacer()

                        Button("Quit Vapor") {
                            onQuit()
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .destructive, compact: true))
                    }

                    VaporHairline()

                    VaporAdvancedSettings("Local connection, model files, and diagnostics", expanded: $advancedExpanded) {
                        localEndpointSettings

                        VaporHairline()

                        HStack(spacing: 8) {
                            let isConnected: Bool = {
                                if case .connected = store.state.connection { return true }
                                return false
                            }()
                            Button("Import local harnesses") {
                                Task { await store.importLocalAccounts() }
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                            .disabled(store.isBusy || !isConnected)

                            Button("Copy diagnostics") {
                                copyDiagnostics()
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                            .accessibilityIdentifier("vapor.settings.copyDiagnostics")
                        }

                        if LocalModelSettings.showsInternalList() {
                            LocalModelSettings()
                        }

                        // Runtime & Built-in Helpers summary
                        HStack(spacing: 10) {
                            Text("vapord \(store.daemonVersion ?? "offline")")
                            Text("·")
                            Text("Reset \(store.localClaudeResetPath != nil ? "ready" : "missing")")
                            Text("·")
                            Text("Browser \(store.localBrowserPath != nil ? "ready" : "missing")")
                        }
                        .font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.inkSubtle)
                    }

                    if let statusNote {
                        HStack(spacing: 8) {
                            Text(statusNote)
                                .font(VaporFont.regular(11.5))
                                .foregroundStyle(VaporTheme.inkMuted)
                                .fixedSize(horizontal: false, vertical: true)
                            if statusNote.localizedCaseInsensitiveContains("System Settings") {
                                Button("Open Settings") {
                                    if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                            }
                        }
                    }
                }
                .padding(14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

        }
        .background(VaporTheme.panelBg)
    }

    private var localEndpointSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Local daemon address")
                .font(VaporFont.regular(10))
                .foregroundStyle(VaporTheme.inkSubtle)

            Text("Set the address Vapor uses for a direct connection to a daemon.")
                .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
            TextField("http://127.0.0.1:7845", text: $urlDraft)
                .textFieldStyle(.plain)
                .font(VaporFont.regular(13))
                .foregroundStyle(VaporTheme.ink)
                .focused($isURLFocused)
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(VaporTheme.fieldBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isURLFocused ? VaporTheme.focusRing : VaporTheme.ruleSubtle,
                            lineWidth: isURLFocused ? 1 : 0.5
                        )
                )

            HStack(spacing: 8) {
                Button("Save & reconnect") {
                    saveURL()
                }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))

                Button("Reset default") {
                    urlDraft = DaemonEndpoint.defaultLocal.rawString
                    saveURL()
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            }
        }
    }

    private var cloudRelaySection: some View {
        let modeBinding = Binding<Bool>(
            get: { store.useCloudRelay },
            set: { store.setUseCloudRelay($0) }
        )

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Vapor Cloud Relay (vapor.town)")
                    .font(VaporFont.bold(12))
                    .foregroundStyle(VaporTheme.inkMuted)
                Spacer()
                if let billing = store.cloudBilling {
                    VaporMonoChip(
                        text: billing.isPro ? "Pro" : billing.plan.capitalized,
                        tint: billing.isPro ? VaporTheme.ok : VaporTheme.warn
                    )
                }
            }

            VaporMiniSegmented(
                selection: modeBinding,
                options: [
                    VaporMiniSegmentedOption(
                        id: false,
                        label: "Local Daemon",
                        accessibilityId: "vapor.settings.mode.local"
                    ),
                    VaporMiniSegmentedOption(
                        id: true,
                        label: "Cloud Relay",
                        accessibilityId: "vapor.settings.mode.cloud"
                    ),
                ]
            )

            if store.isSignedInToCloud {
                VStack(alignment: .leading, spacing: 8) {
                    if store.isLinkingCloudHost {
                        Text("Connecting this Mac…")
                            .font(VaporFont.regular(12))
                            .foregroundStyle(VaporTheme.inkMuted)
                    }
                    if let error = store.cloudHostLinkError {
                        Text(error)
                            .font(VaporFont.regular(12))
                            .foregroundStyle(VaporTheme.err)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Retry Connecting This Mac") {
                            Task { await store.retryCloudHostLink() }
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .disabled(store.isLinkingCloudHost)
                    }
                    if let email = store.cloudBilling?.email, !email.isEmpty {
                        Text(email)
                            .font(VaporFont.regular(12.5))
                            .foregroundStyle(VaporTheme.ink)
                    } else {
                        Text("Signed in to vapor.town")
                            .font(VaporFont.regular(12.5))
                            .foregroundStyle(VaporTheme.ink)
                    }

                    if store.cloudBilling?.isPro != true {
                        Text(CloudBillingStatus.upgradeMessage(for: store.cloudBilling))
                            .font(VaporFont.regular(12))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 8) {
                        if store.cloudBilling?.isPro != true {
                            let upgradeURL = store.cloudBilling?.upgradeUrl.flatMap(URL.init(string:))
                                ?? RelayConnectionMode.defaultPricingURL
                            Button(CloudBillingStatus.upgradeTitle(for: store.cloudBilling)) {
                                NSWorkspace.shared.open(upgradeURL)
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
                            .accessibilityIdentifier("vapor.settings.cloud.upgrade")
                        }

                        Button("Sign Out") {
                            store.signOutOfCloud()
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .destructive, compact: true))
                        .accessibilityIdentifier("vapor.settings.cloud.signOut")
                    }
                }
            } else if store.isSigningInToCloud, let auth = store.cloudAuthSession {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Approve in browser with code:")
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.inkMuted)

                    HStack(spacing: 10) {
                        Text(auth.userCode)
                            .font(VaporFont.bold(15))
                            .foregroundStyle(VaporTheme.ink)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(VaporTheme.calloutBg)
                            )

                        Button("Cancel") {
                            store.cancelCloudSignIn()
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    }
                }
            } else {
                HStack(spacing: 8) {
                    Button("Sign in to vapor.town") {
                        Task { await store.startCloudSignIn() }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .disabled(store.isSigningInToCloud)
                    .accessibilityIdentifier("vapor.settings.cloud.signIn")
                }
            }
        }
    }

    private func copyDiagnostics() {
        let writtenURL = store.writeDiagnosticsSnapshot(to: nil)
        let snapshot = store.makeDiagnosticsSnapshot()
        if let data = try? snapshot.prettyJSONData(),
           let json = String(data: data, encoding: .utf8) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(json, forType: .string)
            if let path = writtenURL?.path {
                statusNote = "Diagnostics copied & saved to \(path)."
            } else {
                statusNote = "Diagnostics copied to clipboard."
            }
        } else {
            statusNote = "Failed to encode diagnostics snapshot."
        }
    }

    private func saveURL() {
        guard let parsed = DaemonEndpoint.parse(urlDraft), parsed.wsEventsURL != nil else {
            statusNote = "Enter a valid http://, https://, ws://, or wss:// URL."
            return
        }
        statusNote = nil
        store.daemonURLString = parsed.rawString
        store.reconnect()
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        guard enabled != (SMAppService.mainApp.status == .enabled) else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            statusNote = nil
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            statusNote = error.localizedDescription
        }
    }

    /// What the person can change in System Settings so a session that needs them reaches them.
    private var notificationHint: String? {
        switch notificationDelivery {
        case .blocked:
            return "Notifications for Vapor are off in System Settings, so a session that needs you can't reach you. Turn on Allow notifications for Vapor."
        case .banners:
            return "Banners leave after a few seconds. Choose Alerts for Vapor so a session that needs you stays on screen until you open it."
        case .alerts, nil:
            return nil
        }
    }

    /// Saves the person's choice, `false` included, and asks macOS when it has never asked.
    /// A denial in System Settings keeps the switch on and shows the hint above.
    private func updateNotifications(_ enabled: Bool) async {
        guard enabled != store.notificationsEnabled else { return }
        store.notificationsEnabled = enabled
        guard enabled else { return }
        await NotificationLaunch.prepare(enabled: true, welcomeShown: false, center: NotificationManager.shared)
        notificationDelivery = await NotificationManager.shared.delivery()
    }
}

/// "Share usage counts and crash reports" (contract C1). Writes the shared consent
/// record, so `vapor telemetry` in the CLI shows the same choice.
struct TelemetrySettingRow: View {
    private var telemetry: TelemetryController { .shared }

    var body: some View {
        let status = telemetry.status
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(
                get: { status.map { $0.enabled && $0.override == nil } ?? false },
                set: { telemetry.setEnabled($0) }
            )) {
                Text(TelemetryNoticeCopy.toggle)
                    .font(VaporFont.regular(13))
                    .foregroundStyle(VaporTheme.ink)
            }
            .toggleStyle(VaporToggleStyle())
            .disabled(status == nil || status?.override != nil)
            .accessibilityIdentifier("vapor.settings.telemetry")

            Text(status?.override != nil ? TelemetryNoticeCopy.overridden : TelemetryNoticeCopy.detail)
                .font(VaporFont.regular(11.5))
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
