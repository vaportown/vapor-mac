// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Guided provider sign-in and discovery on the connected Mac.
struct InlineAddAccountSection: View {
    let store: PoolStore
    @Binding var isExpanded: Bool

    @State private var provider: ProviderKind = .claude
    @State private var labelDraft = ""
    @State private var activePlan: ProfileLoginPlan?
    @State private var localError: String?
    @State private var finalizing = false
    @State private var isRowHovered = false
    @State private var isSyncHovered = false
    @FocusState private var isNicknameFocused: Bool

    private var existingIds: Set<String> {
        Set(store.state.accounts.map(\.id))
    }

    var body: some View {
        if isExpanded {
            expandedCard
                .padding(.top, 6)
                .padding(.bottom, 4)
                .task(id: activePlan?.completionMarkerPath) {
                    guard let plan = activePlan else { return }
                    await watchForCompletion(plan: plan)
                }
        } else {
            collapsedRow
        }
    }

    // MARK: - Collapsed Inline Footer Row (`+ Add account`  ·  `Sync local`)

    private var collapsedRow: some View {
        HStack(spacing: 8) {
            Button {
                openInlineCard()
            } label: {
                HStack(spacing: 7) {
                    VaporGlyphIcon(glyph: .add, size: 14)
                        .foregroundStyle(isRowHovered ? VaporTheme.ink : VaporTheme.inkMuted)
                        .frame(width: 20, height: 20)
                    Text("Add harness")
                        .font(VaporFont.regular(12))
                        .foregroundStyle(isRowHovered ? VaporTheme.ink : VaporTheme.inkMuted)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isRowHovered = $0 }
            .accessibilityIdentifier("vapor.accounts.inlineAdd")

            Spacer(minLength: 8)

            if store.connectionMode.isLocalLoopback {
                Button {
                    Task { await store.importLocalAccounts() }
                } label: {
                    Text(store.accountSyncOperation == nil ? "Sync harnesses" : "Syncing…")
                        .font(VaporFont.regular(11))
                        .foregroundStyle(isSyncHovered ? VaporTheme.ink : VaporTheme.inkSubtle)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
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

    // MARK: - Expanded 2-Step Guided Card

    private var expandedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let plan = activePlan, store.connectionMode.isLocalLoopback {
                waitingStepView(plan: plan)
            } else {
                configureStepView
            }

            if let localError {
                Text(localError)
                    .font(VaporFont.regular(11))
                    .foregroundStyle(VaporTheme.err)
                    .fixedSize(horizontal: false, vertical: true)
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
                Text("Add harness")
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
                Text("One Antigravity harness per Mac: agy keeps a single login, so signing in to another replaces this one. Sign in with agy, then sync harnesses.")
                    .font(VaporFont.regular(11))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Sync harnesses") {
                        Task { await store.importLocalAccounts(); closeInlineCard() }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .disabled(store.accountSyncOperation != nil || store.verifyingAccount != nil)
                    Button("Open agy") {
                        do {
                            try TerminalLauncher.launchScript("#!/bin/zsh -l\ntrap 'rm -f \"$0\"' EXIT\nagy\n", prefix: "vapor-agy-login")
                        } catch { localError = error.localizedDescription }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
            } else {
                HStack(spacing: 7) {
                    TextField("Nickname (optional, e.g. work)", text: $labelDraft)
                        .textFieldStyle(.plain)
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.ink)
                        .focused($isNicknameFocused)
                        .onSubmit {
                            startTerminalSignIn()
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
                        startTerminalSignIn()
                    } label: {
                        HStack(spacing: 5) {
                            Text("Sign In")
                            VaporGlyphIcon(glyph: .external, size: 11.5)
                        }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .accessibilityIdentifier("vapor.inlineAdd.signIn")
                }
            }
        }
    }

    private func waitingStepView(plan: ProfileLoginPlan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Circle()
                    .fill(VaporTheme.accent)
                    .frame(width: 6, height: 6)

                Text("Sign in to \(plan.provider.displayName) in Terminal…")
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.ink)

                Spacer()

                Button {
                    closeInlineCard()
                } label: {
                    VaporGlyphIcon(glyph: .close, size: 13.5)
                }
                .buttonStyle(VaporToolButtonStyle())
                .help("Cancel")
            }

            Text("Vapor will add and probe this harness automatically once sign-in completes.")
                .font(VaporFont.regular(11))
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 7) {
                Button("Complete Setup") {
                    Task { await finalizePlan(plan) }
                }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                .disabled(store.isBusy)

                Button("Reopen Terminal") {
                    guard store.connectionMode.isLocalLoopback else { return }
                    do {
                        localError = nil
                        try TerminalLauncher.launch(plan: plan)
                    } catch {
                        localError = error.localizedDescription
                    }
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))

                Spacer()
            }
        }
    }

    // MARK: - Actions & Auto-Completion Watcher

    private func openInlineCard() {
        localError = nil
        activePlan = nil
        isExpanded = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            isNicknameFocused = true
        }
    }

    private func closeInlineCard() {
        activePlan = nil
        localError = nil
        labelDraft = ""
        isExpanded = false
    }

    private func buildPlan(seedLabel: String) throws -> ProfileLoginPlan {
        let effectiveSeed: String
        if !seedLabel.isEmpty {
            effectiveSeed = seedLabel
        } else {
            let count = store.state.accounts.filter { $0.provider == provider }.count + 1
            effectiveSeed = "\(provider.rawValue)-\(count)"
        }
        return try ProfileLoginPlan.build(
            provider: provider,
            label: effectiveSeed,
            homeDirectory: NSHomeDirectory(),
            existingIds: existingIds
        )
    }

    private func startTerminalSignIn() {
        guard store.connectionMode.isLocalLoopback else { return }
        localError = nil
        let trimmed = labelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let plan = try buildPlan(seedLabel: trimmed)
            try TerminalLauncher.launch(plan: plan)
            activePlan = plan
        } catch {
            localError = error.localizedDescription
        }
    }

    private func watchForCompletion(plan: ProfileLoginPlan) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(800))
            if Task.isCancelled || !store.connectionMode.isLocalLoopback { return }
            if plan.hasCompletedLogin {
                await finalizePlan(plan)
                return
            }
        }
    }

    private func finalizePlan(_ plan: ProfileLoginPlan) async {
        guard store.connectionMode.isLocalLoopback else {
            localError = "Complete harness setup on the Mac that owns it."
            return
        }
        guard plan.hasCompletedLogin else {
            localError = "Finish signing in with the provider in Terminal, then complete setup."
            return
        }
        guard !finalizing else { return }
        finalizing = true
        defer { finalizing = false }

        if let finalLabel = await store.finishLocalSignIn(plan) {
            closeInlineCard()
            store.showNotice(
                VaporNotice(
                    tone: .success,
                    message: "\(finalLabel) is in your pool."
                )
            )
        } else {
            localError = store.errorMessage ?? "Could not register harness with vapord."
        }
    }
}
