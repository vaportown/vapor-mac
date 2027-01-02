// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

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

            GeometryReader { area in
                VaporSmoothScrollView {
                    choices
                        .padding(.vertical, 20)
                        .frame(maxWidth: 580)
                        .frame(maxWidth: .infinity, minHeight: area.size.height)
                }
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
        // Polling finishes both approved and expired requests.
        .onChange(of: store.isSigningIn) { _, signingIn in
            if !signingIn { safariURL = nil }
        }
    }

    private var choices: some View {
        VStack(spacing: 18) {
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
            }

            if !store.isSigningIn {
                VStack(spacing: 12) {
                    Text(CompanionStorePolicy.desktopHelp)
                        .font(IOSType.reading)
                        .foregroundStyle(VaporTheme.ink)
                        .accessibilityIdentifier("ios.onboarding.setup")
                    IOSDesktopHelp(variant: .primary)
                    Divider().padding(.vertical, 2)
                    Text(CompanionStorePolicy.relayHelp)
                        .font(IOSType.reading)
                        .foregroundStyle(VaporTheme.ink)
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            }

            if store.isSigningIn, let auth = store.deviceAuth {
                VStack(spacing: 14) {
                    Text("Confirm this code in Safari")
                        .font(VaporFont.reading(13))
                        .foregroundStyle(VaporTheme.inkMuted)

                    Text(auth.userCode)
                        .font(VaporFont.bold(28))
                        .tracking(3)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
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

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { approvalActions(auth.preferredVerificationURL) }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(spacing: 12) { approvalActions(auth.preferredVerificationURL) }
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
                    .buttonStyle(.ios(.secondary, fill: true))
                    .accessibilityIdentifier("ios.onboarding.signIn")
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
                }
            }

            if let error = store.errorMessage {
                Text(error)
                    .font(VaporFont.reading(12.5))
                    .foregroundStyle(VaporTheme.err)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
        }
    }

    @ViewBuilder
    private func approvalActions(_ url: URL?) -> some View {
        if let url {
            Button("Open vapor.town") {
                safariURL = CompanionStorePolicy.deviceSignInURL(url)
            }
            .buttonStyle(.ios(.primary))
        }
        Button("Cancel") { store.cancelSignIn() }
            .buttonStyle(.ios(.secondary))
    }
}

/// Keep the instructions available offline, before sign-in and without
/// attaching a session, login, or device identifier to the guide.
struct IOSDesktopHelp: View {
    var variant: IOSButtonVariant = .secondary
    @State private var presented = false

    var body: some View {
        Button {
            presented = true
        } label: {
            Label("How to use Rex", systemImage: "laptopcomputer.and.iphone")
                .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.ios(variant, fill: true))
        .accessibilityIdentifier("ios.desktop.help")
        .sheet(isPresented: $presented) {
            NavigationStack {
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Continue a Vapor session")
                            .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        Text("Keep your Mac or Linux computer awake with Vapor open in Rex.")
                        Text("In Rex on this device, choose Add Remote Host if you haven’t connected that computer yet. Select the computer and open the Vapor pane.")
                        Text("Your agents, logins, and files stay on your computer. Use Nearby sessions with a Mac on this network, open a Vapor pane in Rex, or sign in for computers already connected to Cloud Relay.")
                            .foregroundStyle(.secondary)
                        Link(destination: CompanionStorePolicy.remoteGuide) {
                            Label("Remote access guide", systemImage: "safari")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .accessibilityIdentifier("ios.desktop.guide")
                    }
                    .frame(maxWidth: 560, alignment: .leading)
                    .padding(20)
                    .frame(maxWidth: .infinity)
                }
                .navigationTitle("Rex")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { presented = false }
                            .accessibilityIdentifier("ios.desktop.done")
                    }
                }
            }
            .presentationDragIndicator(.visible)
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
