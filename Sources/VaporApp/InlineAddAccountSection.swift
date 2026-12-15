// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Guided, terminal-free provider sign-in and discovery on the connected Mac.
struct InlineAddAccountSection: View {
    let store: PoolStore
    @Binding var isExpanded: Bool

    @State private var provider: ProviderKind = .claude
    @State private var labelDraft = ""
    @State private var isRowHovered = false
    @State private var isSyncHovered = false
    @FocusState private var isNicknameFocused: Bool

    private var showsCard: Bool {
        isExpanded || store.harnessLogin.isActive
    }

    var body: some View {
        Group {
            if showsCard {
                expandedCard
                    .padding(.top, 6)
                    .padding(.bottom, 4)
            } else {
                collapsedRow
            }
        }
        .onChange(of: isExpanded) { _, expanded in
            if !expanded {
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
                    Text("Add login")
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
                    Text(store.accountSyncOperation == nil ? "Import from Mac" : "Importing…")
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
                .disabled(store.accountSyncOperation != nil || store.verifyingAccount != nil)
                .onHover { isSyncHovered = $0 }
                .help("Import existing Claude, Codex, or Antigravity logins from this Mac")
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
                        headline: "Adding \(activeProvider.displayName) to your pool…",
                        detail: "Checking the new login and syncing usage.",
                        authURL: nil,
                        canCancel: false
                    )
                case .failed(let failedProvider, let message):
                    configureStepView
                    VStack(alignment: .leading, spacing: 6) {
                        Text(message)
                            .font(VaporFont.regular(11))
                            .foregroundStyle(VaporTheme.err)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("vapor.inlineAdd.error")
                        HStack(spacing: 7) {
                            Button("Try again") {
                                store.startHarnessSignIn(provider: failedProvider, label: labelDraft)
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        }
                    }
                case .idle:
                    configureStepView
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
            HStack(spacing: 8) {
                Text(store.state.filteredAccounts.isEmpty ? "Add harness" : "Add login")
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.ink)

                Spacer(minLength: 4)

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
            }

            if !store.connectionMode.isLocalLoopback {
                RemoteAccountImportView()
            } else if provider == .antigravity {
                Text("One Antigravity harness per Mac: agy keeps a single login, so signing in to another replaces this one.")
                    .font(VaporFont.regular(11))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button {
                        store.startHarnessSignIn(provider: .antigravity, label: "")
                    } label: {
                        HStack(spacing: 5) {
                            Text("Sign in")
                            VaporGlyphIcon(glyph: .external, size: 11.5)
                        }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .accessibilityIdentifier("vapor.inlineAdd.signIn")

                    Button(store.state.filteredAccounts.isEmpty ? "Sync harnesses" : "Import from Mac") {
                        Task { await store.importLocalAccounts(); closeInlineCard() }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .disabled(store.accountSyncOperation != nil || store.verifyingAccount != nil)
                }
            } else {
                HStack(spacing: 7) {
                    TextField("Nickname (optional, e.g. work)", text: $labelDraft)
                        .textFieldStyle(.plain)
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.ink)
                        .focused($isNicknameFocused)
                        .onSubmit {
                            store.startHarnessSignIn(provider: provider, label: labelDraft)
                        }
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

                    Button {
                        store.startHarnessSignIn(provider: provider, label: labelDraft)
                    } label: {
                        HStack(spacing: 5) {
                            Text("Sign in")
                            VaporGlyphIcon(glyph: .external, size: 11.5)
                        }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .accessibilityIdentifier("vapor.inlineAdd.signIn")
                }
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
                .font(VaporFont.regular(11))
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
