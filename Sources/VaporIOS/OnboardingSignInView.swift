// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SafariServices
import SwiftUI
import VaporMacCore
import VaporUI

struct OnboardingSignInView: View {
    let store: IOSPoolStore
    @State private var safariURL: URL?

    var body: some View {
        ZStack {
            VaporTheme.panelBg.ignoresSafeArea()

            VStack(spacing: 28) {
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

                    Text("The iPhone companion to Vapor on your Mac. Follow your coding sessions, start new ones on your Mac, and get quota alerts.")
                        .font(IOSType.body)
                        .foregroundStyle(VaporTheme.inkMuted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                if !store.isSigningIn {
                    // App Review and first-time readers: this app needs Vapor set up on a Mac first.
                    IOSGroup(title: "Set up on your Mac first") {
                        setupStep(1, "Install Vapor on your Mac from vapor.town and sign in there.")
                        IOSRowDivider()
                        setupStep(2, "Sign in here with the same vapor.town account. Your Mac's sessions appear on this iPhone.")
                    }
                    .padding(.horizontal, 24)
                    .accessibilityIdentifier("ios.onboarding.setup")
                }

                if store.isSigningIn, let auth = store.deviceAuth {
                    VStack(spacing: 14) {
                        Text("Confirm this code in Safari:")
                            .font(VaporFont.regular(13))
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
                        IOSAccountPortalLink(store: store, inSettings: false)
                    }
                }

                if let error = store.errorMessage {
                    Text(error)
                        .font(VaporFont.regular(12.5))
                        .foregroundStyle(VaporTheme.err)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                Spacer()

                VStack(spacing: 6) {
                    Text(CompanionStorePolicy.signInFooter)
                        .font(IOSType.meta)
                        .foregroundStyle(VaporTheme.inkMuted)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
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

extension OnboardingSignInView {
    fileprivate func setupStep(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(IOSType.bodyBold)
                .foregroundStyle(VaporTheme.accent)
                .frame(width: 16, alignment: .leading)
            Text(text)
                .font(IOSType.meta)
                .foregroundStyle(VaporTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}
