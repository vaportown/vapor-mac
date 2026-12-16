// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UIKit
import VaporMacCore
import VaporUI

struct IOSSettingsView: View {
    let store: IOSPoolStore
    let onRequestPushRegister: () -> Void
    let openReviewedSessions: () -> Void
    @State private var advancedExpanded = false
    @State private var confirmLeave = false
    @State private var copiedDiagnostics = false
    @AppStorage(VaporHaptics.preferenceKey) private var hapticsEnabled = true

    var body: some View {
        VStack(spacing: 0) {
            IOSHeader("Settings")
            VaporSmoothScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    IOSGroup {
                        IOSActionRow(title: "Connected Macs", chevron: true) { store.navigate(.tab(.hosts)) }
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
                        let plan = store.accessCheck.plan(store.billing, blocked: store.state.subscriptionRequired)
                        IOSValueRow(label: "Plan", value: plan.rawValue,
                                    tint: plan == .pro ? VaporTheme.ok : VaporTheme.inkMuted)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Plan")
                            .accessibilityValue(plan.rawValue)
                            .accessibilityIdentifier("ios.settings.planStatus")
                        if store.state.subscriptionRequired || plan == .unavailable {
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
                        IOSAccountPortalLink(store: store, inSettings: true)
                    }

                    IOSGroup(title: "Appearance") {
                        VaporAppearancePicker().fixedSize(horizontal: false, vertical: true).padding(14)
                    }

                    // spec[impl ui.surfaces.shared]
                    IOSGroup(title: "Haptics") {
                        Toggle("Touch feedback", isOn: $hapticsEnabled)
                            .font(IOSType.body)
                            .foregroundStyle(VaporTheme.ink)
                            .toggleStyle(VaporToggleStyle())
                            .accessibilityRepresentation { Toggle("Touch feedback", isOn: $hapticsEnabled) }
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

                    IOSGroup(title: "Push notifications") {
                        if store.registeredDevice != nil {
                            IOSValueRow(label: "Status", value: "Registered", tint: VaporTheme.ok)
                        } else if store.apnsTokenHex != nil {
                            IOSValueRow(label: "Status", value: "Token ready", tint: VaporTheme.warn)
                        } else {
                            IOSValueRow(label: "Status", value: "Not registered", tint: VaporTheme.inkMuted)
                        }
                        if let pushError = store.pushError {
                            IOSRowDivider()
                            Text(pushError)
                                .font(IOSType.caption)
                                .foregroundStyle(VaporTheme.err)
                                .padding(14)
                        }
                        IOSRowDivider()
                        IOSActionRow(title: store.registeredDevice == nil ? "Register for notifications" : "Refresh registration") {
                            guard !store.isPreview else { return }
                            onRequestPushRegister()
                            Task { await store.registerPushTokenIfReady() }
                        }
                        .disabled(store.isPreview)
                    }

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
            .background(VaporTheme.panelBg)
        }
        .background(VaporTheme.panelBg)
        .overlay {
            // Deleting the account takes over the pane, like Connected Macs; Cancel returns here.
            if store.accountDeletion.phase != .idle {
                IOSDeleteAccountView(store: store)
            }
        }
    }
}
