// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UIKit
import VaporMacCore
import VaporUI

extension Error {
    /// The relay's 402 text can name a price. The App Store build shows its own words instead.
    var companionDescription: String {
        if case VaporClientError.subscriptionRequired? = self as Error as? VaporClientError {
            return CompanionStorePolicy.noAccessMessage
        }
        return localizedDescription
    }
}

/// Shown when the signed-in account has no Cloud Relay. Neutral words only: the companion
/// names no plan, price, or place to buy (App Review 3.1.1, 3.1.3(f)).
struct IOSAccessBanner: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VaporGlyphIcon(glyph: .info, size: 13)
                .foregroundStyle(VaporTheme.inkMuted)
            Text(CompanionStorePolicy.noAccessMessage)
                .font(IOSType.meta)
                .foregroundStyle(VaporTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous).fill(VaporTheme.fieldBg))
        .overlay(RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous).strokeBorder(VaporTheme.rule, lineWidth: 0.5))
        .accessibilityIdentifier("ios.accessBanner")
    }
}

/// Blocks the app while this version is below vapor.town's `minSupported` for `vapor-ios`.
struct IOSUpdateRequiredView: View {
    var body: some View {
        ZStack {
            VaporTheme.panelBg.ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "arrow.down.app")
                    .font(.system(size: 40, weight: .semibold))
                    .foregroundStyle(VaporTheme.accent)
                Text("Update required")
                    .font(IOSType.title)
                    .foregroundStyle(VaporTheme.ink)
                Text("This version of Vapor for iOS is too old to connect. Install the latest version from the App Store to continue.")
                    .font(IOSType.body)
                    .foregroundStyle(VaporTheme.inkMuted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                if let url = CompanionAppStore.updateURL {
                    Button("Open the App Store") { UIApplication.shared.open(url) }
                        .buttonStyle(.ios(.primary))
                }
            }
        }
        .accessibilityIdentifier("ios.updateRequired")
    }
}

/// Delete account: type the account email, then vapor.town deletes the account and this
/// iPhone returns to sign-in. It covers the Settings pane while open.
struct IOSDeleteAccountView: View {
    @Bindable var store: IOSPoolStore

    var body: some View {
        let flow = store.accountDeletion
        let deleting = flow.phase == .deleting
        VStack(spacing: 0) {
            IOSSheetHeader(title: "Delete vapor.town account", cancelTitle: "Cancel",
                           onCancel: { if !deleting { store.accountDeletion.cancel() } }) {
                if deleting { ProgressView().tint(VaporTheme.inkMuted) }
            }
            VStack(alignment: .leading, spacing: 14) {
                Text("This permanently deletes your vapor.town account and its synced data, ends any subscription on it, and signs out all of your devices. Sessions on your Macs stay on your Macs.")
                    .font(IOSType.body)
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Text(flow.accountEmail.map { "Type \($0) to confirm." } ?? "Type the email of your vapor.town account to confirm.")
                    .font(IOSType.body)
                    .foregroundStyle(VaporTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                TextField("Email", text: $store.accountDeletion.typedEmail)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(IOSType.body)
                    .foregroundStyle(VaporTheme.ink)
                    .padding(.horizontal, 12)
                    .frame(minHeight: IOSMetric.touch)
                    .background(RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous).fill(VaporTheme.fieldBg))
                    .overlay(RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous).strokeBorder(VaporTheme.rule, lineWidth: 0.5))
                    .disabled(deleting)
                    .accessibilityIdentifier("ios.deleteAccount.email")
                if case .failed(let message) = flow.phase {
                    Text(message)
                        .font(IOSType.meta)
                        .foregroundStyle(VaporTheme.err)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(deleting ? "Deleting…" : "Delete vapor.town account") {
                    Task { await store.confirmAccountDeletion() }
                }
                .buttonStyle(.ios(.destructive, fill: true))
                .disabled(!flow.canSubmit)
                .accessibilityIdentifier("ios.deleteAccount.confirm")
                Spacer()
            }
            .padding(IOSMetric.gutter)
        }
        .background(VaporTheme.panelBg.ignoresSafeArea())
    }
}
