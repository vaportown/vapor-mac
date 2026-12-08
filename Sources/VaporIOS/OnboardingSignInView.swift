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
                    Image(systemName: "wind")
                        .font(.system(size: 44, weight: .semibold))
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

                    Text("Monitor your harnesses, dispatch sessions to your Macs, and get instant quota alerts.")
                        .font(VaporFont.regular(14))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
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
                                    safariURL = url
                                }
                                .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                            }

                            Button("Cancel") {
                                store.cancelSignIn()
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary))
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
                                Image(systemName: "arrow.up.right.square")
                                Text("Sign in with vapor.town")
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .accent))
                        .disabled(store.isSigningIn)
                        .padding(.horizontal, 24)

                        Text("Connects securely to your Macs running vapord.")
                            .font(VaporFont.regular(12))
                            .foregroundStyle(VaporTheme.inkSubtle)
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

                // Clear Vapor Pro companion prompt (links to vapor.town/pricing, no IAP violation)
                VStack(spacing: 6) {
                    Text("Cloud Relay & APNs push alerts require Vapor Pro ($10/mo).")
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .multilineTextAlignment(.center)

                    Link("Learn more at vapor.town/pricing", destination: RelayConnectionMode.defaultPricingURL)
                        .font(VaporFont.bold(12))
                        .foregroundStyle(VaporTheme.accent)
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
