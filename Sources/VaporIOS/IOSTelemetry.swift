// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Telemetry for Vapor for iOS (contracts C1 and C2): consent lives in this app's defaults,
/// and the first launch asks before anything is sent.
enum IOSTelemetry {
    @MainActor private static var generation = UUID()

    // A reply can arrive after sign-out or after the person changes sharing.
    // The generation stays in memory. Only a fixed outcome reaches the client.
    @MainActor static func reporter() -> @MainActor (TelemetryFeature) -> Void {
        let controller = TelemetryController.shared
        guard let status = controller.status, status.enabled, !status.needsNotice, status.block == nil else {
            return { _ in }
        }
        let started = generation
        return { feature in
            guard generation == started, let current = controller.status,
                  current.enabled, !current.needsNotice, current.block == nil else { return }
            controller.record(.featureUsed(feature))
        }
    }

    @MainActor static func invalidate() { generation = UUID() }

    @MainActor static func share(_ enabled: Bool) {
        invalidate()
        TelemetryController.shared.setEnabled(enabled)
    }

    @MainActor static func configure() {
        // TestFlight builds carry a sandbox receipt; App Store builds do not.
        let testFlight = Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
        let method: TelemetryInstallMethod = testFlight ? .testflight : .appstore
        TelemetryController.shared.configure(
            app: .vaporIOS, installMethod: method, updateMethod: method,
            consentStore: TelemetryConsentDefaults(), cachesFolder: "town.vapor.ios")
    }
}

/// The first-launch choice. Drawn over the app's root view; nothing is sent until one of
/// the two buttons is pressed.
struct IOSTelemetryPrompt: View {
    var body: some View {
        if TelemetryController.shared.needsNotice {
            ZStack {
                Color.black.opacity(0.55).ignoresSafeArea()
                VStack(alignment: .leading, spacing: 12) {
                    Text(TelemetryNoticeCopy.promptTitle)
                        .font(VaporFont.bold(16))
                        .foregroundStyle(VaporTheme.ink)
                    Text(TelemetryNoticeCopy.promptBody)
                        .font(VaporFont.reading(13))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button("Don't share") { IOSTelemetry.share(false) }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                            .accessibilityIdentifier("vapor.telemetry.decline")
                        Button("Share") { IOSTelemetry.share(true) }
                            .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                            .accessibilityIdentifier("vapor.telemetry.accept")
                    }
                }
                .padding(18)
                .frame(maxWidth: 420, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VaporTheme.panelBg))
                .padding(20)
            }
            .transition(.opacity)
        }
    }
}

/// The Settings switch.
struct IOSTelemetrySettingsGroup: View {
    var body: some View {
        let status = TelemetryController.shared.status
        IOSGroup(title: "Privacy") {
            Toggle(isOn: Binding(
                get: { status.map { $0.enabled && $0.override == nil } ?? false },
                set: { IOSTelemetry.share($0) }
            )) {
                Text(TelemetryNoticeCopy.toggle)
                    .font(IOSType.body)
                    .foregroundStyle(VaporTheme.ink)
            }
            .toggleStyle(VaporToggleStyle())
            .disabled(status == nil || status?.override != nil)
            .accessibilityIdentifier("vapor.settings.telemetry")
            .padding(.horizontal, 14)
            .frame(minHeight: IOSMetric.touch)
            IOSRowDivider()
            Text(TelemetryNoticeCopy.detail)
                .font(IOSType.caption)
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(14)
        }
    }
}
