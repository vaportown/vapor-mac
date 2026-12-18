// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import StoreKit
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

/// The sign-in screen and Settings are mutually exclusive. The portal never receives a
/// device code, email, or app credential. The browser establishes its own sign-in.
/// spec[impl vapor-pro.ios.us-link] spec[impl vapor-pro.ios.storefront-decides]
struct IOSAccountPortalLink: View {
    let store: IOSPoolStore
    let inSettings: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var storefront: String?
    @State private var opening: Task<Void, Never>?
    @State private var isVisible = false

    private var nextCheck: ContinuousClock.Instant? {
        guard scenePhase == .active, storefront == "USA", !store.isPreview else { return nil }
        return store.portalPolicy.nextCheck
    }

    var body: some View {
        VStack(spacing: 0) {
            if scenePhase == .active, !store.updateRequired, store.portalPolicy.portalURL(storefront: storefront) != nil {
                if inSettings {
                    IOSRowDivider()
                    IOSActionRow(title: store.billing?.isPro == true ? "Manage plan on vapor.town" : "Explore Vapor Pro on vapor.town",
                                 chevron: true, action: open)
                        .accessibilityIdentifier("ios.settings.plan")
                } else {
                    Button("Explore Vapor Pro on vapor.town", action: open)
                        .buttonStyle(.ios(.ghost))
                        .accessibilityIdentifier("ios.onboarding.plan")
                }
            }
        }
        .disabled(opening != nil)
        .onAppear { isVisible = true }
        .onDisappear {
            isVisible = false
            opening?.cancel()
            storefront = nil
        }
        .task(id: nextCheck) {
            guard let deadline = nextCheck else { return }
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard !Task.isCancelled else { return }
            await store.refreshUpdatePolicy()
        }
        .task(id: scenePhase) {
            storefront = nil
            guard scenePhase == .active, !store.isPreview else {
                opening?.cancel()
                return
            }
            let current = await Storefront.current
            guard !Task.isCancelled else { return }
            storefront = current?.countryCode
            for await change in Storefront.updates {
                guard !Task.isCancelled else { return }
                storefront = change.countryCode
            }
        }
    }

    private func open() {
        guard opening == nil, isVisible, scenePhase == .active, !store.updateRequired,
              store.portalPolicy.portalURL(storefront: storefront) != nil else { return }
        opening = Task {
            defer { opening = nil }
            guard !Task.isCancelled, let deadline = await store.refreshUpdatePolicy(force: true),
                  !Task.isCancelled else { return }
            let current = await Storefront.current?.countryCode
            guard !Task.isCancelled, isVisible, UIApplication.shared.applicationState == .active,
                  current == storefront, store.portalPolicy.nextCheck == deadline,
                  store.isSignedIn == inSettings, !store.updateRequired,
                  let url = store.portalPolicy.portalURL(storefront: current) else { return }
            await UIApplication.shared.open(url)
        }
    }
}

/// The relay's access banner stays neutral on every storefront.
struct IOSAccessBanner: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VaporGlyphIcon(glyph: .info, size: 13)
                .foregroundStyle(VaporTheme.inkMuted)
            Text(CompanionStorePolicy.noAccessMessage)
                .font(IOSType.caption)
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

struct IOSAccessRefresh: View {
    let store: IOSPoolStore
    var inSettings = false

    var body: some View {
        VaporActionLabel(.refresh, target: "Cloud Relay access", hint: "Check whether you can use Cloud Relay.",
                         disabledReason: store.accessCheck.phase == .checking ? "Checking Cloud Relay access…" : nil)
            .button { Task { await store.recheckAccess() } }
            .buttonStyle(.ios(inSettings ? .secondary : .primary))
            .accessibilityIdentifier(inSettings ? "ios.settings.refresh" : "ios.access.refresh")
    }
}

extension CompanionAccessCheck {
    var recoveryMessage: String {
        switch phase {
        case .idle, .denied: CompanionStorePolicy.noAccessMessage
        case .checking: "Checking Cloud Relay access…"
        case .unavailable: "Vapor couldn't check Cloud Relay access. Check your connection and try again."
        }
    }
}

/// spec[impl ui.empty.next-action]
struct IOSAccessRecovery: View {
    let store: IOSPoolStore
    var offersSettings = true

    var body: some View {
        if store.state.subscriptionRequired {
            VaporStatusCard(title: "Cloud Relay access", message: store.accessCheck.recoveryMessage) {
                IOSAccessRefresh(store: store)
                if offersSettings {
                    Text("To switch logins, sign out in Settings.")
                        .font(IOSType.caption)
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    VaporActionLabel(.openSettings, hint: "Open Vapor settings to sign out.")
                        .button { store.navigate(.tab(.settings)) }
                        .buttonStyle(.ios(.secondary))
                        .accessibilityIdentifier("ios.access.settings")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(store.accessCheck.phase == .unavailable ? "ios.access.unavailable" : "ios.accessBanner")
        }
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
                    .font(IOSType.reading)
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
                Text("This permanently deletes your vapor.town account and its synced data, ends any subscription on it, and signs out all of your devices. Sessions stored on your computers stay there.")
                    .font(IOSType.reading)
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Text(flow.accountEmail.map { "Type \($0) to confirm." } ?? "Type the email of your vapor.town account to confirm.")
                    .font(IOSType.reading)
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
                        .font(IOSType.caption)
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
