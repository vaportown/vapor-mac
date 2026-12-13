// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

struct AddAccountView: View {
    let store: PoolStore
    @State private var provider: ProviderKind
    @State private var label: String
    @State private var statusMessage: String?
    @State private var copied = false
    @State private var loginOperation = UUID()
    @FocusState private var isLabelFocused: Bool

    init(store: PoolStore, initialProvider: ProviderKind = .claude, initialLabel: String = "") {
        self.store = store
        _provider = State(initialValue: initialProvider)
        _label = State(initialValue: initialLabel)
    }

    private var existingIds: Set<String> {
        var ids = Set(store.state.accounts.map(\.id))
        ids.formUnion(ProfileLoginPlan.existingProfileSlugs(provider: provider, homeDirectory: NSHomeDirectory()))
        return ids
    }

    private var isLabelEmpty: Bool {
        label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var loginPlan: ProfileLoginPlan? {
        try? ProfileLoginPlan.build(
            provider: provider,
            label: label.isEmpty ? "account" : label,
            homeDirectory: NSHomeDirectory(),
            existingIds: existingIds, operation: loginOperation
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            subpageHeader

            VaporSmoothScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if store.connectionMode.isLocalLoopback {
                        localProfileSetup
                    } else {
                        RemoteAccountImportView()
                    }

                    if let statusMessage {
                        Text(statusMessage)
                            .font(VaporFont.regular(12))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let error = store.errorMessage {
                        Text(error)
                            .font(VaporFont.regular(12))
                            .foregroundStyle(VaporTheme.err)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            VaporSubpageBottomBar(leftLabel: "Add harness") {
                store.page = .pool
            }
        }
        .background(VaporTheme.panelBg)
    }

    @ViewBuilder
    private var localProfileSetup: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("PROVIDER")
                    .font(VaporFont.regular(10))
                    .tracking(0.8)
                    .foregroundStyle(VaporTheme.inkSubtle)
                Spacer()
                VaporMiniSegmented(
                    selection: $provider,
                    options: [
                        VaporMiniSegmentedOption(id: .claude, label: "Claude", provider: .claude),
                        VaporMiniSegmentedOption(id: .codex, label: "Codex", provider: .codex),
                    ]
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("HARNESS LABEL")
                    .font(VaporFont.regular(10))
                    .tracking(0.8)
                    .foregroundStyle(VaporTheme.inkSubtle)

                TextField("work or personal@example.com", text: $label)
                    .textFieldStyle(.plain)
                    .font(VaporFont.regular(13.5))
                    .foregroundStyle(VaporTheme.ink)
                    .focused($isLabelFocused)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(VaporTheme.fieldBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                isLabelFocused ? VaporTheme.focusRing : VaporTheme.ruleSubtle,
                                lineWidth: isLabelFocused ? 1 : 0.5
                            )
                    )
            }
        }

        if let plan = loginPlan {
            VaporHairline()

            VStack(alignment: .leading, spacing: 10) {
                Text("ISOLATED PROFILE")
                    .font(VaporFont.regular(10))
                    .tracking(0.8)
                    .foregroundStyle(VaporTheme.inkSubtle)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("ID")
                            .font(VaporFont.bold(12))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .frame(width: 30, alignment: .leading)
                        VaporMonoChip(
                            text: plan.accountId,
                            tint: VaporTheme.providerColor(plan.provider)
                        )
                    }

                    HStack(alignment: .top, spacing: 8) {
                        Text("Dir")
                            .font(VaporFont.bold(12))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .frame(width: 30, alignment: .leading)
                        Text(verbatim: SessionFacts.abbreviate(path: plan.profileDir, home: NSHomeDirectory()))
                            .font(VaporFont.regular(12))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(VaporTheme.calloutBg)
                )

                let inlineCmd = plan.terminalCommand

                HStack(spacing: 8) {
                    if store.harnessLogin.isActive {
                        if store.harnessLogin.authURL != nil {
                            Button("Open sign-in link") {
                                store.reopenHarnessSignInLink()
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                        }
                        if !store.harnessLogin.isFinalizing {
                            Button("Cancel") {
                                store.cancelHarnessSignIn()
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                        }
                    } else {
                        Button("Sign in in browser") {
                            guard store.connectionMode.isLocalLoopback else { return }
                            statusMessage = nil
                            store.startHarnessSignIn(provider: provider, label: label)
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                        .disabled(isLabelEmpty)

                        Button(copied ? "Copied" : "Copy command") {
                            store.clearHarnessLogin()
                            copyToClipboard(inlineCmd)
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                        .disabled(isLabelEmpty)
                    }
                }

                switch store.harnessLogin {
                case .starting(let p, _):
                    Text("Starting \(p.displayName) sign-in…")
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.inkMuted)
                case .awaitingBrowser(let p, _, _):
                    Text("Finish signing in to \(p.displayName) in your browser. Vapor adds this harness automatically once sign-in completes.")
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                case .finalizing(let p):
                    Text("Adding \(p.displayName) to your pool…")
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.inkMuted)
                case .failed(_, let message):
                    Text(message)
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.err)
                        .fixedSize(horizontal: false, vertical: true)
                case .idle:
                    if copied {
                        Button("Verify & add to pool") {
                            Task { await verifyAndAdd(plan: plan) }
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .accent))
                        .disabled(store.isBusy || isLabelEmpty)
                    }
                }
            }
        }
    }

    private var subpageHeader: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    store.page = .pool
                } label: {
                    VaporGlyphIcon(glyph: .chevronLeft, size: 13)
                }
                .buttonStyle(VaporToolButtonStyle())
                .help("Back")
                .accessibilityIdentifier("vapor.addAccount.back")

                Text("Add harness")
                    .font(VaporFont.regular(12.5))
                    .foregroundStyle(VaporTheme.ink)

                Spacer()
            }
            .padding(.horizontal, VaporTheme.horizontalMargin)
            .padding(.vertical, 10)

            VaporHairline()
        }
    }

    private func verifyAndAdd(plan: ProfileLoginPlan) async {
        guard store.connectionMode.isLocalLoopback else {
            statusMessage = "Complete harness setup on the Mac that owns it."
            return
        }
        guard plan.hasCompletedLogin else {
            statusMessage = "Finish signing in with the Terminal command, then verify the harness."
            return
        }

        if await store.finishLocalSignIn(plan) != nil {
            store.page = .pool
        } else {
            statusMessage = store.errorMessage ?? "Check the harness sync result, then retry."
        }
    }

    private func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
    }
}

struct RemoteAccountImportView: View {
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sign in to your provider on the Mac that runs your sessions. Run this command there to sync its harnesses.")
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                VaporMonoChip(text: "vapor pool import", tint: VaporTheme.inkMuted)
                Button(copied ? "Copied" : "Copy command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("vapor pool import", forType: .string)
                    copied = true
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            }
        }
    }
}
