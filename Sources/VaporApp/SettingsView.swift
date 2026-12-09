import AppKit
import ServiceManagement
import SwiftUI
import VaporMacCore
import VaporUI

struct SettingsView: View {
    let store: PoolStore
    let canCheckForUpdates: Bool
    let onCheckForUpdates: () -> Void
    let onQuit: () -> Void
    /// Inside the main window the page has no header or back bar of its own, and actions
    /// that used to return to the panel's Home stay where they are.
    var embedded = false

    @State private var urlDraft: String
    @State private var launchAtLogin: Bool
    @State private var notificationsToggle: Bool
    /// `false` when macOS shows Vapor's notifications as banners, which leave on their own.
    @State private var notificationDelivery: NotificationDelivery?
    @State private var statusNote: String?
    @FocusState private var isURLFocused: Bool

    private var isTranslocated: Bool {
        LocalDaemonDiscovery.isTranslocatedOrDMG(bundlePath: Bundle.main.bundlePath)
    }

    init(
        store: PoolStore,
        canCheckForUpdates: Bool,
        onCheckForUpdates: @escaping () -> Void,
        onQuit: @escaping () -> Void,
        embedded: Bool = false
    ) {
        self.store = store
        self.canCheckForUpdates = canCheckForUpdates
        self.onCheckForUpdates = onCheckForUpdates
        self.onQuit = onQuit
        self.embedded = embedded
        _urlDraft = State(initialValue: store.daemonURLString)
        _launchAtLogin = State(initialValue: SMAppService.mainApp.status == .enabled)
        _notificationsToggle = State(initialValue: store.notificationsEnabled)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !embedded {
                subpageHeader
            }

            VaporSmoothScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Vapor Cloud Relay (`vapor.town`)
                    cloudRelaySection

                    VaporHairline()

                    // Daemon Endpoint
                    VStack(alignment: .leading, spacing: 8) {
                        Text("DAEMON ENDPOINT")
                            .font(VaporFont.regular(10))
                            .tracking(0.8)
                            .foregroundStyle(VaporTheme.inkSubtle)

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
                                        isURLFocused ? VaporTheme.focusRing : Color.white.opacity(0.06),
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

                    VaporHairline()

                    // Preferences
                    VStack(alignment: .leading, spacing: 10) {
                        Text("PREFERENCES")
                            .font(VaporFont.regular(10))
                            .tracking(0.8)
                            .foregroundStyle(VaporTheme.inkSubtle)

                        Toggle(isOn: $launchAtLogin) {
                            Text("Launch at Login")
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
                    }
                    .task(id: notificationsToggle) {
                        notificationDelivery = await NotificationManager.shared.delivery()
                    }
                    // The person may have changed the style in System Settings and come back.
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        Task { notificationDelivery = await NotificationManager.shared.delivery() }
                    }

                    VaporHairline()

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

                    // Tools & Diagnostics
                    VStack(alignment: .leading, spacing: 10) {
                        Text("TOOLS & DIAGNOSTICS")
                            .font(VaporFont.regular(10))
                            .tracking(0.8)
                            .foregroundStyle(VaporTheme.inkSubtle)

                        HStack(spacing: 8) {
                            let isConnected: Bool = {
                                if case .connected = store.state.connection { return true }
                                return false
                            }()
                            Button("Import local harnesses") {
                                Task {
                                    await store.importLocalAccounts()
                                    if !embedded {
                                        store.page = .pool
                                    }
                                }
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                            .disabled(store.isBusy || !isConnected)

                            Button("Copy diagnostics") {
                                copyDiagnostics()
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                            .accessibilityIdentifier("vapor.settings.copyDiagnostics")
                        }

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
                }
                .padding(14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            if !embedded {
                VaporSubpageBottomBar(
                    leftLabel: "Vapor v\(VaporMacVersion.current) (\(VaporMacVersion.buildNumber))"
                ) {
                    store.page = .pool
                }
            }
        }
        .background(VaporTheme.panelBg)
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

                    HStack(spacing: 8) {
                        if store.cloudBilling?.isPro != true {
                            let upgradeURL = store.cloudBilling?.upgradeUrl.flatMap(URL.init(string:))
                                ?? RelayConnectionMode.defaultPricingURL
                            Button("Upgrade ($10/mo)") {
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

    private var subpageHeader: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    store.page = .pool
                } label: {
                    VaporGlyphIcon(glyph: .chevronLeft, size: 13)
                }
                .buttonStyle(VaporToolButtonStyle())
                .help("Back")
                .accessibilityIdentifier("vapor.settings.back")

                Text("Settings")
                    .font(VaporFont.regular(12.5))
                    .foregroundStyle(VaporTheme.ink)

                Spacer()
            }
            .padding(.horizontal, VaporTheme.horizontalMargin)
            .padding(.vertical, 10)

            VaporHairline()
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
        statusNote = nil
        guard enabled else { return }
        await NotificationLaunch.prepare(enabled: true, welcomeShown: false, center: NotificationManager.shared)
        notificationDelivery = await NotificationManager.shared.delivery()
    }
}
