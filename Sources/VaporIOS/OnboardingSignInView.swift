// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SafariServices
import SwiftUI
import VaporMacCore
import VaporUI

struct OnboardingSignInView: View {
    let store: IOSPoolStore
    let openApps: () -> Void
    @State private var safariURL: URL?

    var body: some View {
        ZStack {
            VaporTheme.panelBg.ignoresSafeArea()

            VStack(spacing: 18) {
                Spacer()

                VStack(spacing: 12) {
                    VaporMark(size: 44)
                        .foregroundStyle(VaporTheme.accent)
                        .frame(width: 80, height: 80)
                        .background(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .fill(VaporTheme.fieldBg)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(VaporTheme.panelRim, lineWidth: 1)
                        )

                    Text("Vapor")
                        .font(VaporFont.bold(28))
                        .foregroundStyle(VaporTheme.ink)

                    Text("Sign in to follow sessions and get quota alerts.")
                        .font(IOSType.reading)
                        .foregroundStyle(VaporTheme.inkMuted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                if !store.isSigningIn {
                    Text("For sessions, install Vapor on your Mac or Linux computer first.")
                        .font(IOSType.reading)
                        .foregroundStyle(VaporTheme.ink)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                        .accessibilityIdentifier("ios.onboarding.setup")
                }

                if store.isSigningIn, let auth = store.deviceAuth {
                    VStack(spacing: 14) {
                        Text("Confirm this code in Safari:")
                            .font(VaporFont.reading(13))
                            .foregroundStyle(VaporTheme.inkMuted)

                        Text(auth.userCode)
                            .font(VaporFont.bold(28))
                            .tracking(3)
                            .foregroundStyle(VaporTheme.ink)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(VaporTheme.calloutBg)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(VaporTheme.rule, lineWidth: 0.5)
                            )

                        HStack(spacing: 12) {
                            if let url = auth.preferredVerificationURL {
                                Button("Open vapor.town") {
                                    safariURL = CompanionStorePolicy.deviceSignInURL(url)
                                }
                                .buttonStyle(IOSButtonStyle(variant: .primary))
                            }

                            Button("Cancel") {
                                store.cancelSignIn()
                            }
                            .buttonStyle(IOSButtonStyle(variant: .secondary))
                        }

                        ProgressView()
                            .tint(VaporTheme.inkMuted)
                            .padding(.top, 4)
                    }
                    .padding(20)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(VaporTheme.fieldBg)
                    )
                    .padding(.horizontal, 24)
                } else {
                    VStack(spacing: 12) {
                        Button {
                            Task {
                                if let url = await store.startSignIn() {
                                    safariURL = url
                                }
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Text("Sign in with vapor.town")
                                VaporGlyphIcon(glyph: .external, size: 13)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(IOSButtonStyle(variant: .primary, fill: true))
                        .disabled(store.isSigningIn)
                        .padding(.horizontal, 24)
                        Text(CompanionStorePolicy.signInFooter)
                            .font(IOSType.caption)
                            .foregroundStyle(VaporTheme.inkMuted)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        if !store.isSigningIn {
                            NearbySessionsButton(store: store)
                            Button("Open Apps", action: openApps)
                                .buttonStyle(.ios(.ghost))
                                .accessibilityHint("Open apps saved on this device.")
                                .accessibilityIdentifier("ios.onboarding.apps")
                        }
                        IOSAccountPortalLink(store: store, inSettings: false)
                    }
                }

                if let error = store.errorMessage {
                    Text(error)
                        .font(VaporFont.reading(12.5))
                        .foregroundStyle(VaporTheme.err)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                Spacer()
            }
        }
        .sheet(isPresented: Binding(
            get: { safariURL != nil },
            set: { if !$0 { safariURL = nil } }
        )) {
            if let safariURL {
                SafariSheetView(url: safariURL)
                    .ignoresSafeArea()
            }
        }
        // Approval happens in the sheet, but the app learns of it by polling: close the sheet as soon as the
        // pairing ends, whether it was approved, denied, or expired.
        .onChange(of: store.isSigningIn) { _, signingIn in
            if !signingIn { safariURL = nil }
        }
    }
}

private struct SafariSheetView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.preferredControlTintColor = UIColor(VaporTheme.accent)
        return controller
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
