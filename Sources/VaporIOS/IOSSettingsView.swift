import SwiftUI
import UIKit
import VaporMacCore
import VaporUI

struct IOSSettingsView: View {
    let store: IOSPoolStore
    let onRequestPushRegister: () -> Void
    @State private var copiedDiagnostics = false

    private var manageURL: URL {
        if let raw = store.billing?.manageUrl, let url = URL(string: raw) {
            return url
        }
        if let raw = store.billing?.upgradeUrl, let url = URL(string: raw) {
            return url
        }
        return RelayConnectionMode.defaultPricingURL
    }

    var body: some View {
        VStack(spacing: 0) {
            IOSHeader("Settings")
            VaporSmoothScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    IOSGroup {
                        IOSActionRow(title: "Connected Macs", chevron: true) { store.selectedTab = .hosts }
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
                    IOSGroup(title: "vapor.town account") {
                        IOSValueRow(label: "Email", value: store.billing?.email ?? "Signed in")
                        IOSRowDivider()
                        let isPro = store.billing?.isPro == true
                        IOSValueRow(label: "Plan",
                                    value: isPro ? "Vapor Pro" : (store.billing?.plan.capitalized ?? "Free"),
                                    tint: isPro ? VaporTheme.ok : VaporTheme.warn)
                        IOSRowDivider()
                        Link(destination: manageURL) {
                            HStack {
                                Text("Manage on vapor.town").font(IOSType.bodyBold).foregroundStyle(VaporTheme.accent)
                                Spacer()
                                VaporGlyphIcon(glyph: .external, size: 12).foregroundStyle(VaporTheme.inkSubtle)
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: IOSMetric.touch)
                            .contentShape(Rectangle())
                        }
                    }

                    IOSGroup(title: "Push notifications") {
                        if let device = store.registeredDevice {
                            IOSValueRow(label: "Status", value: "Registered (\(device.environment))", tint: VaporTheme.ok)
                        } else if store.apnsTokenHex != nil {
                            IOSValueRow(label: "Status", value: "Token ready", tint: VaporTheme.warn)
                        } else {
                            IOSValueRow(label: "Status", value: "Not registered", tint: VaporTheme.inkMuted)
                        }
                        if let tail = store.registeredDevice?.tokenTail ?? store.apnsTokenHex.map({ String($0.suffix(8)) }) {
                            IOSRowDivider()
                            IOSValueRow(label: "Device token", value: "…\(tail)")
                        }
                        if let pushError = store.pushError {
                            IOSRowDivider()
                            Text(pushError)
                                .font(IOSType.meta)
                                .foregroundStyle(VaporTheme.err)
                                .padding(14)
                        }
                        IOSRowDivider()
                        IOSActionRow(title: "Re-register push") {
                            onRequestPushRegister()
                            Task { await store.registerPushTokenIfReady() }
                        }
                    }

                    IOSGroup(title: "Diagnostics") {
                        IOSActionRow(title: copiedDiagnostics ? "Copied diagnostics JSON" : "Copy diagnostics") {
                            UIPasteboard.general.string = store.diagnosticsJSON()
                            copiedDiagnostics = true
                        }
                        IOSRowDivider()
                        IOSValueRow(label: "Version", value: "v\(VaporMacVersion.current) (\(VaporMacVersion.buildNumber))",
                                    tint: VaporTheme.inkMuted)
                        if LocalModelSettings.showsInternalList() {
                            IOSRowDivider()
                            LocalModelSettings().padding(14)
                        }
                    }

                    Button("Sign out") { store.signOut() }
                        .buttonStyle(.ios(.destructive, fill: true))
                }
                .padding(IOSMetric.gutter)
            }
            .background(VaporTheme.panelBg)
        }
        .background(VaporTheme.panelBg)
    }
}
