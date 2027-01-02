// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import UIKit
import VaporMacCore
import VaporUI

struct IOSSettingsView: View {
    let store: IOSPoolStore
    let openReviewedSessions: () -> Void
    @State private var advancedExpanded = false
    @State private var confirmLeave = false
    @State private var choosingType = false
    @State private var restoreTextFocus = false
    @State private var settingsScroll = VaporScrollController()
    @AccessibilityFocusState private var textRowFocused: Bool
    @State private var copiedDiagnostics = false
    @AppStorage(VaporHaptics.preferenceKey) private var hapticsEnabled = true

    var body: some View {
        // A hosted UIKit scroll view has its own accessibility tree. Detach
        // the inactive page, retaining its offset across typeface changes.
        if choosingType && store.accountDeletion.phase == .idle {
            VStack(spacing: 0) {
                IOSSheetHeader(title: "Text styles", cancelTitle: "Done", onCancel: closeTypefaces) {
                    EmptyView()
                }
                VaporSmoothScrollView {
                    VaporPhoneTypefaces().padding(IOSMetric.gutter)
                }
            }
            .background(VaporTheme.panelBg)
            .accessibilityAction(.escape) { closeTypefaces() }
        } else {
            settings
        }
    }

    private func closeTypefaces() {
        restoreTextFocus = true
        choosingType = false
    }

    private var settings: some View {
        VStack(spacing: 0) {
            IOSHeader("Settings")
            VaporSmoothScrollView(controller: settingsScroll, initialOffsetY: settingsScroll.verticalOffset) {
                VStack(alignment: .leading, spacing: 16) {
                    IOSGroup {
                        IOSActionRow(title: "Computers", chevron: true) { store.navigate(.tab(.hosts)) }
                            .accessibilityIdentifier("ios.settings.macs")
                        IOSRowDivider()
                        IOSActionRow(title: "Apps on this device", chevron: true) { store.navigate(.tab(.apps)) }
                            .accessibilityIdentifier("ios.settings.apps")
                        IOSRowDivider()
                        IOSActionRow(title: "Open reviewed Sessions view", chevron: true) {
                            guard !store.isPreview else { return }
                            if IOSPlaceMonitor.shared.rules.isEmpty { openReviewedSessions() }
                            else { confirmLeave = true }
                        }
                        .disabled(store.isPreview)
                        .confirmationDialog("Remove place reminders and open reviewed Sessions?",
                                            isPresented: $confirmLeave, titleVisibility: .visible) {
                            Button("Remove reminders and continue", role: .destructive, action: openReviewedSessions)
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Reviewed Sessions cannot handle reminders. You’ll need to set the locations again when you return.")
                        }
                    }
                    IOSGroup(title: "vapor.town account") {
                        IOSValueRow(label: "Email", value: store.accountEmail ?? store.billing?.email ?? "Signed in")
                        IOSRowDivider()
                        let access = store.accessCheck.availability(store.billing, blocked: store.state.subscriptionRequired)
                        IOSValueRow(label: "Cloud Relay", value: access.rawValue,
                                    tint: access == .available ? VaporTheme.ok : VaporTheme.inkMuted)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Cloud Relay")
                            .accessibilityValue(access.rawValue)
                            .accessibilityIdentifier("ios.settings.relayAccess")
                        if store.state.subscriptionRequired || access == .unavailable {
                            IOSRowDivider()
                            if store.state.subscriptionRequired {
                                Text(store.accessCheck.recoveryMessage)
                                    .font(IOSType.caption)
                                    .foregroundStyle(VaporTheme.inkMuted)
                                    .padding(14)
                            }
                            IOSAccessRefresh(store: store, inSettings: true)
                                .padding(.horizontal, 14).padding(.bottom, 12)
                        }
                    }

                    IOSDesktopHelp()

                    IOSGroup(title: "Appearance") {
                        VaporAppearancePicker().fixedSize(horizontal: false, vertical: true).padding(14)
                        IOSRowDivider()
                        IOSActionRow(title: "Text styles", chevron: true) {
                            textRowFocused = false
                            choosingType = true
                        }
                        .accessibilityIdentifier("ios.settings.typefaces")
                        .accessibilityFocused($textRowFocused)
                        .onAppear {
                            if restoreTextFocus {
                                restoreTextFocus = false
                                textRowFocused = true
                            }
                        }
                    }

                    // spec[impl ui.surfaces.shared]
                    IOSGroup(title: "Haptics") {
                        Toggle("Touch feedback", isOn: $hapticsEnabled)
                            .font(IOSType.body)
                            .foregroundStyle(VaporTheme.ink)
                            .toggleStyle(VaporToggleStyle())
                            .accessibilityIdentifier("ios.settings.haptics")
                            .padding(.horizontal, 14)
                            .frame(minHeight: IOSMetric.touch)
                        IOSRowDivider()
                        Text("Feel a tap when you change a selection or a session needs you. Feedback pauses while you record.")
                            .font(IOSType.caption)
                            .foregroundStyle(VaporTheme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(14)
                    }

                    MicrophoneSettings(store: store)
                    NotificationSettings(store: store)

                    if !store.isPreview {
                        IOSAvailabilitySettings()
                        IOSMissionAutomationSettings(store: store)
                        IOSPlaceSettings()
                    }

                    IOSTelemetrySettingsGroup()

                    VaporAdvancedSettings("Extensions, model files, and diagnostics", expanded: $advancedExpanded) {
                        VaporFormGroup {
                            SignedRegistryView(client: store.client, hostId: store.state.selectedHostId,
                                               hostName: store.state.hostName(for: store.state.selectedHostId), enabled: store.isSignedIn && !store.isPreview)
                                .id(ForumConnection(mode: store.client.mode, hostId: store.state.selectedHostId))
                        }
                        VaporFormGroup {
                            SignedRegistryView(client: store.client, hostId: store.state.selectedHostId,
                                               hostName: nil, enabled: store.isSignedIn && !store.isPreview, onDevice: true)
                                .id(ForumConnection(mode: store.client.mode, hostId: store.state.selectedHostId))
                        }

                        IOSGroup(title: "Diagnostics") {
                            IOSActionRow(title: copiedDiagnostics ? "Copied diagnostics JSON" : "Copy diagnostics") {
                                UIPasteboard.general.string = store.diagnosticsJSON()
                                copiedDiagnostics = true
                            }
                            IOSRowDivider()
                            IOSValueRow(label: "Version", value: "v\(VaporMacVersion.current) (\(VaporMacVersion.buildNumber))",
                                        tint: VaporTheme.inkMuted)
                            if let device = store.registeredDevice {
                                IOSRowDivider()
                                IOSValueRow(label: "Push environment", value: device.environment)
                            }
                            if let tail = store.registeredDevice?.tokenTail ?? store.apnsTokenHex.map({ String($0.suffix(8)) }) {
                                IOSRowDivider()
                                IOSValueRow(label: "Device token", value: "…\(tail)")
                            }
                            if LocalModelSettings.showsInternalList() {
                                IOSRowDivider()
                                LocalModelSettings().padding(14)
                            }
                        }
                    }

                    Button("Sign out") { store.signOut() }
                        .buttonStyle(.ios(.destructive, fill: true))

                    Button("Delete vapor.town account") { store.beginAccountDeletion() }
                        .buttonStyle(.ios(.destructive))
                        .disabled(store.isPreview)
                        .accessibilityIdentifier("ios.settings.deleteAccount")
                }
                .padding(IOSMetric.gutter)
            }
            // The scroll view owns a separate UIKit accessibility container.
            .environment(\.vaporViewportConcealed, store.accountDeletion.phase != .idle)
            .background(VaporTheme.panelBg)
        }
        .background(VaporTheme.panelBg)
        .disabled(store.accountDeletion.phase != .idle)
        .accessibilityHidden(store.accountDeletion.phase != .idle)
        .overlay {
            // Deleting the account takes over the pane, like Computers; Cancel returns here.
            if store.accountDeletion.phase != .idle {
                IOSDeleteAccountView(store: store)
            }
        }
    }
}

// spec[impl ui.settings.current] spec[impl ui.settings.confirm]
private struct MicrophoneSettings: View {
    let store: IOSPoolStore
    @Environment(\.openURL) private var openURL

    var body: some View {
        let permission = store.microphone
        IOSGroup(title: "Dictation and meetings") {
            IOSValueRow(label: "Microphone", value: permission.label,
                        tint: permission.access.mayStart ? VaporTheme.ink : VaporTheme.warn)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Microphone")
                .accessibilityValue(Text(verbatim: permission.label))
                .accessibilityIdentifier("ios.microphone.system")
            if !permission.access.mayStart {
                IOSRowDivider()
                IOSActionRow(title: "Open iOS Settings", chevron: true) {
                    guard !store.isPreview, let url = URL(string: UIApplication.openSettingsURLString) else { return }
                    openURL(url)
                }
                .disabled(store.isPreview || permission.requesting)
                .accessibilityIdentifier("ios.microphone.settings")
            }
            #if DEBUG && targetEnvironment(simulator)
            IOSPreview.microphoneControl(in: store)
            #endif
        }
        .onAppear { permission.refresh() }
    }
}

private struct NotificationSettings: View {
    let store: IOSPoolStore
    @Environment(\.openURL) private var openURL
    private var status: PhoneNotifications { store.notifications }

    private var relayLabel: String {
        switch status.registration {
        case .apple: "Waiting for iOS…"
        case .relay: "Registering…"
        case nil: store.registeredDevice == nil ? "Not registered" : "Registered"
        }
    }

    private func value(_ label: String, _ value: String, id: String, warning: Bool = false) -> some View {
        IOSValueRow(label: label, value: value, tint: warning ? VaporTheme.warn : VaporTheme.ink)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityValue(Text(verbatim: value))
            .accessibilityIdentifier("ios.notifications." + id)
    }

    var body: some View {
        IOSGroup(title: "Push notifications") {
            value("iOS", status.systemLabel, id: "system", warning: status.access == .denied && !status.checking)
            IOSRowDivider()
            value("Cloud Relay", relayLabel, id: "relay")
            if let issue = status.issue {
                Text(verbatim: issue).font(IOSType.caption).foregroundStyle(VaporTheme.err)
                    .fixedSize(horizontal: false, vertical: true).padding(14)
            }
            if let access = status.access {
                IOSRowDivider()
                controls(access).disabled(status.busy || store.isPreview)
            }
            #if DEBUG && targetEnvironment(simulator)
            IOSPreview.notificationControl(in: store)
            #endif
        }
        .onAppear { store.refreshNotifications(.inspect) }
    }

    @ViewBuilder
    private func controls(_ access: PhoneNotifications.Access) -> some View {
        switch access {
        case .notDetermined:
            IOSActionRow(title: "Allow notifications") { store.refreshNotifications(.allow) }
                .accessibilityIdentifier("ios.notifications.allow")
        case .unknown:
            IOSActionRow(title: "Check iOS access") { store.refreshNotifications(.inspect) }
        case .denied, .authorized(false), .provisional, .ephemeral:
            IOSActionRow(title: "Open notification settings", chevron: true) {
                guard !store.isPreview, let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
                openURL(url)
            }
            .accessibilityIdentifier("ios.notifications.settings")
        case .authorized(true):
            EmptyView()
        }
        if access.allowsRegistration {
            IOSActionRow(title: store.registeredDevice == nil ? "Register this device" : "Refresh registration") {
                store.refreshNotifications(.retry)
            }
            .accessibilityIdentifier("ios.notifications.register")
        }
    }
}
