import SwiftUI
import UIKit
import VaporMacCore
import VaporUI

struct IOSSettingsView: View {
    let store: IOSPoolStore
    let onRequestPushRegister: () -> Void
    @State private var copiedDiagnostics = false

    /// Account management on vapor.town, offered only where the purchase link-out is allowed.
    private var manageURL: URL? {
        guard store.purchaseLinkURL != nil else { return nil }
        return store.billing?.manageUrl.flatMap(URL.init(string:))
    }

    var body: some View {
        NavigationStack {
            VaporSmoothScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VaporFormGroup {
                        Button("Connected Macs") { store.selectedTab = .hosts }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    }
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
                    VaporFormGroup("Vapor Account") {
                        HStack {
                            Text("Email")
                                .font(VaporFont.regular(13))
                                .foregroundStyle(VaporTheme.inkMuted)
                            Spacer()
                            Text(store.billing?.email ?? "Signed in")
                                .font(VaporFont.regular(13))
                                .foregroundStyle(VaporTheme.ink)
                        }

                        HStack {
                            Text("Plan")
                                .font(VaporFont.regular(13))
                                .foregroundStyle(VaporTheme.inkMuted)
                            Spacer()
                            let isPro = store.billing?.isPro == true
                            VaporMonoChip(
                                text: isPro ? "Vapor Pro" : (store.billing?.plan.capitalized ?? "Free"),
                                tint: isPro ? VaporTheme.ok : VaporTheme.warn
                            )
                        }

                        if store.billing?.isPro == true {
                            if let manageURL {
                                Button("Manage on vapor.town") { UIApplication.shared.open(manageURL) }
                                    .font(VaporFont.bold(13))
                                    .foregroundStyle(VaporTheme.accent)
                            }
                        } else if store.billing != nil {
                            Text(CompanionStorePolicy.noAccessMessage)
                                .font(VaporFont.regular(12.5))
                                .foregroundStyle(VaporTheme.inkMuted)
                            if let url = store.purchaseLinkURL {
                                IOSPurchaseLinkButton(url: url, compact: true)
                            }
                        }
                    }

                    VaporFormGroup("APNs Push Notifications") {
                        HStack {
                            Text("Status")
                                .font(VaporFont.regular(13))
                                .foregroundStyle(VaporTheme.inkMuted)
                            Spacer()
                            if let device = store.registeredDevice {
                                Text("Registered (\(device.environment))")
                                    .font(VaporFont.regular(12.5))
                                    .foregroundStyle(VaporTheme.ok)
                            } else if store.apnsTokenHex != nil {
                                Text("Token Ready")
                                    .font(VaporFont.regular(12.5))
                                    .foregroundStyle(VaporTheme.warn)
                            } else {
                                Text("Not Registered")
                                    .font(VaporFont.regular(12.5))
                                    .foregroundStyle(VaporTheme.inkMuted)
                            }
                        }

                        if let tail = store.registeredDevice?.tokenTail ?? store.apnsTokenHex.map({ String($0.suffix(8)) }) {
                            HStack {
                                Text("Device Token")
                                    .font(VaporFont.regular(13))
                                    .foregroundStyle(VaporTheme.inkMuted)
                                Spacer()
                                Text("…\(tail)")
                                    .font(VaporFont.regular(12.5))
                                    .monospacedDigit()
                                    .foregroundStyle(VaporTheme.ink)
                            }
                        }

                        if let pushError = store.pushError {
                            Text(pushError)
                                .font(VaporFont.regular(12))
                                .foregroundStyle(VaporTheme.err)
                        }

                        Button("Re-register Push") {
                            onRequestPushRegister()
                            Task { await store.registerPushTokenIfReady() }
                        }
                        .font(VaporFont.bold(13))
                        .foregroundStyle(VaporTheme.ink)
                    }

                    VaporFormGroup("Diagnostics") {
                        Button(copiedDiagnostics ? "Copied Diagnostics JSON" : "Copy Diagnostics") {
                            UIPasteboard.general.string = store.diagnosticsJSON()
                            copiedDiagnostics = true
                        }
                        .font(VaporFont.regular(13))
                        .foregroundStyle(VaporTheme.ink)

                        HStack {
                            Text("Version")
                                .font(VaporFont.regular(13))
                                .foregroundStyle(VaporTheme.inkMuted)
                            Spacer()
                            Text("v\(VaporMacVersion.current) (\(VaporMacVersion.buildNumber))")
                                .font(VaporFont.regular(12.5))
                                .foregroundStyle(VaporTheme.inkMuted)
                        }

                        if LocalModelSettings.showsInternalList() {
                            LocalModelSettings()
                        }
                    }

                    VaporFormGroup {
                        Button("Sign Out", role: .destructive) {
                            store.signOut()
                        }
                        .font(VaporFont.bold(13))
                        Button("Delete vapor.town account", role: .destructive) {
                            store.beginAccountDeletion()
                        }
                        .font(VaporFont.bold(13))
                        .accessibilityIdentifier("ios.settings.deleteAccount")
                    }
                }.padding(14)
            }
            .background(VaporTheme.panelBg)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: Binding(
                get: { store.accountDeletion.phase != .idle },
                set: { if !$0 { store.accountDeletion.cancel() } }
            )) {
                IOSDeleteAccountView(store: store)
            }
        }
    }
}
