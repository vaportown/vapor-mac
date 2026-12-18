// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

private extension EnvironmentValues {
    @Entry var loginScroll: VaporScrollController? = nil
}

extension View {
    func loginViewport(_ controller: VaporScrollController) -> some View {
        coordinateSpace(name: "loginViewport")
            .environment(\.loginScroll, controller)
    }
}

/// Guided, terminal-free provider sign-in and discovery on the connected Mac.
struct InlineAddAccountSection: View {
    let store: PoolStore
    @Binding var isExpanded: Bool

    @State private var provider: ProviderKind = .claude
    @State private var emailDraft = ""
    @State private var labelDraft = ""
    @State private var isRowHovered = false
    @State private var isSyncHovered = false
    @Environment(\.loginScroll) private var scroll
    @FocusState private var isNicknameFocused: Bool

    private var showsCard: Bool {
        isExpanded || store.harnessLogin.isActive
    }

    var body: some View {
        Group {
            if showsCard {
                expandedCard
                    .background {
                        // Keep the controls visible on expansion. Moving rows above
                        // the card must not pull someone back after they scroll away.
                        GeometryReader { proxy in
                            Color.clear.onChange(of: proxy.size.height, initial: true) { old, height in
                                guard height > 0, height >= old, let scroll else { return }
                                let card = proxy.frame(in: .named("loginViewport"))
                                scroll.reveal(top: card.minY - 4, bottom: card.maxY + 4)
                            }
                        }
                    }
                    .padding(.top, 6)
                    .padding(.bottom, 4)
            } else {
                collapsedRow
            }
        }
        .onChange(of: store.harnessLogin, initial: true) { _, login in
            if let active = login.activeProvider { provider = active }
        }
        .onChange(of: isExpanded) { _, expanded in
            if !expanded {
                emailDraft = ""
                labelDraft = ""
            }
        }
    }

    // MARK: - Provider login actions

    private var collapsedRow: some View {
        HStack(spacing: 8) {
            Button {
                openInlineCard()
            } label: {
                HStack(spacing: 7) {
                    VaporGlyphIcon(glyph: .add, size: 14)
                        .foregroundStyle(isRowHovered ? VaporTheme.ink : VaporTheme.inkMuted)
                        .frame(width: 20, height: 20)
                    Text(HarnessSetupInventory.addAction)
                        .font(VaporFont.regular(12))
                        .foregroundStyle(isRowHovered ? VaporTheme.ink : VaporTheme.inkMuted)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isRowHovered = $0 }
            .help("Set up another provider login.")
            .accessibilityIdentifier("vapor.accounts.inlineAdd")

            Spacer(minLength: 8)

            if store.connectionMode.isLocalLoopback {
                Button {
                    Task { await store.importLocalAccounts() }
                } label: {
                    Text(store.findLoginsLabel)
                        .font(VaporFont.regular(12))
                        .foregroundStyle(isSyncHovered ? VaporTheme.ink : VaporTheme.inkMuted)
                        .padding(.horizontal, 7)
                        .frame(minHeight: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isSyncHovered ? VaporTheme.rowHover : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!store.canFindLogins)
                .onHover { isSyncHovered = $0 }
                .help("Add Claude Code, Codex, or Antigravity logins already on the connected Mac.")
                .accessibilityIdentifier("vapor.accounts.syncLocal")
            }
        }
        .padding(.top, 4)
    }

    // MARK: - Expanded Guided Card

    private var expandedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.connectionMode.isLocalLoopback {
                switch store.harnessLogin {
                case .starting(let activeProvider, _):
                    activeStepView(
                        provider: activeProvider,
                        headline: "Starting \(activeProvider.displayName) sign-in…",
                        detail: "Opening your browser to sign in. No terminal window needed.",
                        authURL: nil,
                        canCancel: true
                    )
                case .awaitingBrowser(let activeProvider, _, let authURL):
                    activeStepView(
                        provider: activeProvider,
                        headline: "Finish signing in to \(activeProvider.displayName) in your browser…",
                        detail: "Vapor adds and checks this harness automatically once sign-in completes.",
                        authURL: authURL,
                        canCancel: true
                    )
                case .finalizing(let activeProvider):
                    activeStepView(
                        provider: activeProvider,
                        headline: "Adding \(activeProvider.displayName) login…",
                        detail: "Checking the new login and syncing usage.",
                        authURL: nil,
                        canCancel: false
                    )
                // spec[impl ui.action.primary]
                case .idle, .failed:
                    configureStepView
                    if case .failed(let failedProvider, let message) = store.harnessLogin, failedProvider == provider {
                        Text(message)
                            .font(VaporFont.reading(11))
                            .foregroundStyle(VaporTheme.err)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("vapor.inlineAdd.error")
                    }
                }
            } else {
                configureStepView
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(VaporTheme.calloutBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(VaporTheme.rule, lineWidth: 0.75)
        )
    }

    private var configureStepView: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 0) {
                ViewThatFits(in: .horizontal) {
                    Text(HarnessSetupInventory.addAction)
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.ink)
                        .fixedSize()
                        .padding(.trailing, 8)
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 0)

                if store.connectionMode.isLocalLoopback {
                    VaporMiniSegmented(
                        selection: $provider,
                        options: [
                            VaporMiniSegmentedOption(id: .claude, label: "Claude", provider: .claude),
                            VaporMiniSegmentedOption(id: .codex, label: "Codex", provider: .codex),
                            VaporMiniSegmentedOption(id: .antigravity, label: "AGY", provider: .antigravity),
                        ]
                    )
                }

                Button {
                    closeInlineCard()
                } label: {
                    VaporGlyphIcon(glyph: .close, size: 13.5)
                }
                .buttonStyle(VaporToolButtonStyle())
                .help("Cancel")
                .padding(.leading, 8)
            }

            if !store.connectionMode.isLocalLoopback {
                RemoteAccountImportView()
            } else if provider == .antigravity {
                let hasLocalAgy = store.usesManagedHostEndpoint && !store.localAntigravityLogins.isEmpty
                Text(hasLocalAgy
                     ? "Antigravity keeps one active login per Mac. Add another email to park it here and switch through Vapor Browser."
                     : "Antigravity keeps one active login per Mac. Sign in once here, then add extra emails to switch through Vapor Browser.")
                    .font(VaporFont.reading(11))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                if hasLocalAgy {
                    HStack(spacing: 7) {
                        TextField("name@example.com", text: $emailDraft)
                            .help("Google email for the parked Antigravity harness")
                            .textFieldStyle(.plain)
                            .font(VaporFont.regular(12))
                            .foregroundStyle(VaporTheme.ink)
                            .focused($isNicknameFocused)
                            .onSubmit(addParkedAntigravity)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(VaporTheme.fieldBg)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(
                                        isNicknameFocused ? VaporTheme.focusRing : VaporTheme.ruleSubtle,
                                        lineWidth: isNicknameFocused ? 1 : 0.5
                                    )
                            )
                            .accessibilityIdentifier("vapor.inlineAdd.agyEmail")

                        Button("Add parked") {
                            addParkedAntigravity()
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .disabled(AccountSlug.slugifyEmail(emailDraft) == nil || store.isBusy
                                  || store.antigravityEnrollmentTarget == nil)
                        .accessibilityIdentifier("vapor.inlineAdd.addAgy")
                    }
                }
                HStack(spacing: 8) {
                    signInButton

                    Button(store.findLoginsLabel) {
                        Task { await store.importLocalAccounts() }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .disabled(!store.canFindLogins)
                }
            } else {
                HStack(spacing: 7) {
                    TextField("Optional name", text: $labelDraft)
                        .help("Optional nickname for this login")
                        .accessibilityHint("Optional")
                        .textFieldStyle(.plain)
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.ink)
                        .focused($isNicknameFocused)
                        .onSubmit(signIn)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(VaporTheme.fieldBg)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(
                                    isNicknameFocused ? VaporTheme.focusRing : VaporTheme.ruleSubtle,
                                    lineWidth: isNicknameFocused ? 1 : 0.5
                                )
                        )
                        .accessibilityIdentifier("vapor.inlineAdd.label")

                    signInButton
                }
            }
        }
    }

    private var signInButton: some View {
        Button(action: signIn) {
            HStack(spacing: 5) {
                Text("Sign in")
                VaporGlyphIcon(glyph: .external, size: 11.5)
            }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
        .accessibilityLabel("Sign in to \(provider.displayName)")
        .accessibilityIdentifier("vapor.inlineAdd.signIn")
    }

    private func signIn() {
        store.startHarnessSignIn(provider: provider, label: provider == .antigravity ? "" : labelDraft)
    }

    private func addParkedAntigravity() {
        let email = emailDraft
        Task {
            if await store.addParkedAntigravity(email: email), emailDraft == email {
                emailDraft = ""
                isExpanded = false
            }
        }
    }

    private func activeStepView(
        provider: ProviderKind,
        headline: String,
        detail: String,
        authURL: URL?,
        canCancel: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Circle()
                    .fill(VaporTheme.accent)
                    .frame(width: 6, height: 6)

                Text(headline)
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.ink)

                Spacer()

                if canCancel {
                    Button {
                        closeInlineCard()
                    } label: {
                        VaporGlyphIcon(glyph: .close, size: 13.5)
                    }
                    .buttonStyle(VaporToolButtonStyle())
                    .help("Cancel sign-in")
                }
            }

            Text(detail)
                .font(VaporFont.reading(11))
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 7) {
                if authURL != nil {
                    Button("Open sign-in link") {
                        store.reopenHarnessSignInLink()
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .accessibilityIdentifier("vapor.inlineAdd.openLink")
                }

                if canCancel {
                    Button("Cancel") {
                        closeInlineCard()
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .accessibilityIdentifier("vapor.inlineAdd.cancel")
                }

                Spacer()
            }
        }
    }

    // MARK: - Actions

    private func openInlineCard() {
        store.clearHarnessLogin()
        isExpanded = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            isNicknameFocused = true
        }
    }

    private func closeInlineCard() {
        store.clearHarnessLogin()
        labelDraft = ""
        isExpanded = false
    }
}

private struct RemoteAccountImportView: View {
    private let command = "vapor harness import"
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sign in to your provider on the Mac that runs your sessions, then run this command there.")
                .font(VaporFont.reading(12))
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { commandControls }.fixedSize()
                VStack(alignment: .leading, spacing: 8) { commandControls }
            }
        }
    }

    @ViewBuilder private var commandControls: some View {
        VaporMonoChip(text: command, tint: VaporTheme.inkMuted)
        Button(copied ? "Copied" : "Copy command") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            copied = true
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
    }
}
