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

/// "Subscribe on vapor.town" in the United States storefront only. Opens Safari, never an
/// in-app browser. The app rechecks the account when it comes back to the foreground.
struct IOSPurchaseLinkButton: View {
    let url: URL
    var compact = false

    var body: some View {
        Button(CompanionStorePolicy.subscribeTitle) {
            UIApplication.shared.open(url)
        }
        .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: compact))
        .accessibilityIdentifier("ios.purchaseLink")
    }
}

/// Shown when the signed-in account has no Cloud Relay. Every storefront gets the same
/// neutral words; only the United States storefront adds the link-out.
struct IOSAccessBanner: View {
    let store: IOSPoolStore

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "lock.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VaporTheme.accent)
            Text(CompanionStorePolicy.noAccessMessage)
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let url = store.purchaseLinkURL {
                IOSPurchaseLinkButton(url: url, compact: true)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaporTheme.accent.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VaporTheme.accent.opacity(0.32), lineWidth: 0.5))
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
                    .font(VaporFont.bold(22))
                    .foregroundStyle(VaporTheme.ink)
                Text("This version of Vapor for iOS is too old to connect. Install the latest version from the App Store to continue.")
                    .font(VaporFont.regular(14))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                if let url = CompanionAppStore.updateURL {
                    Button("Open the App Store") { UIApplication.shared.open(url) }
                        .buttonStyle(VaporActionButtonStyle(variant: .accent))
                }
            }
        }
        .accessibilityIdentifier("ios.updateRequired")
    }
}

/// Delete account: type the account email, then vapor.town deletes the account and this
/// iPhone returns to sign-in.
struct IOSDeleteAccountView: View {
    @Bindable var store: IOSPoolStore

    var body: some View {
        let flow = store.accountDeletion
        let deleting = flow.phase == .deleting
        VStack(alignment: .leading, spacing: 14) {
            Text("This permanently deletes your vapor.town account and its synced data, ends any subscription on it, and signs out all of your devices. Sessions on your Macs stay on your Macs.")
                .font(VaporFont.regular(13))
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
            Text(flow.accountEmail.map { "Type \($0) to confirm." } ?? "Type the email of your vapor.town account to confirm.")
                .font(VaporFont.regular(13))
                .foregroundStyle(VaporTheme.ink)
            TextField("Email", text: $store.accountDeletion.typedEmail)
                .textContentType(.emailAddress)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(VaporFont.regular(14))
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaporTheme.fieldBg))
                .disabled(deleting)
                .accessibilityIdentifier("ios.deleteAccount.email")
            if case .failed(let message) = flow.phase {
                Text(message)
                    .font(VaporFont.regular(12.5))
                    .foregroundStyle(VaporTheme.err)
            }
            HStack(spacing: 12) {
                Button(deleting ? "Deleting" : "Delete vapor.town account") {
                    Task { await store.confirmAccountDeletion() }
                }
                .buttonStyle(VaporActionButtonStyle(variant: .destructive))
                .disabled(!flow.canSubmit)
                .accessibilityIdentifier("ios.deleteAccount.confirm")
                Button("Cancel") { store.accountDeletion.cancel() }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                    .disabled(deleting)
                if deleting { ProgressView().tint(VaporTheme.inkMuted) }
            }
            Spacer()
        }
        .padding(18)
        .background(VaporTheme.panelBg)
        .navigationTitle("Delete vapor.town account")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(deleting)
    }
}
