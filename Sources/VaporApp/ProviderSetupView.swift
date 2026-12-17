// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// The same provider rows appear on first launch and in Logins. Installing a
/// client never starts a browser login or grants it access to a project.
// spec[impl onboarding.harness.first] spec[impl harness.provider.grouping]
// spec[impl onboarding.harness.several]
struct ProviderSetupView: View {
    @Bindable var store: PoolStore
    var showsReceipt = true
    @State private var importFailed = false

    private var discoveryDetail: String {
        if importFailed { return "Couldn’t check logins. Check the Vapor service and try again." }
        if showsReceipt, let receipt = store.accountInventory { return receipt.summary }
        return "Already signed in? Import your logins."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if store.harnessLogin.isActive {
                InlineAddAccountSection(store: store, isExpanded: $store.isInlineAddExpanded)
            } else {
                VStack(spacing: 0) {
                    ForEach(ProviderClient.allCases, id: \.self) { client in
                        if client != ProviderClient.allCases.first { VaporHairline(subtle: true) }
                        ProviderSetupRow(store: store, client: client)
                            .padding(.vertical, 10)
                    }
                }
                .padding(.horizontal, 12)
                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 8))
                if store.state.hasInitialSnapshot, store.managesProviderClients {
                    HStack(spacing: 8) {
                        Button(store.findLoginsLabel) {
                            store.clientSetup.refresh()
                            importFailed = false
                            Task { importFailed = await store.importLocalAccounts() == nil }
                        }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                            .disabled(!store.canImportLogins)
                            .accessibilityIdentifier("vapor.setup.findHarnesses")
                        Text(discoveryDetail)
                            .font(VaporFont.reading(11.5))
                            .foregroundStyle(importFailed ? VaporTheme.warn : VaporTheme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if store.clientSetup.states.values.contains(.missing) {
                    Text("Vapor verifies the publisher’s signature and installs the command in ~/.local/bin. Then choose Sign in to open your browser.")
                        .font(VaporFont.reading(11.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 5)
                }
            }
        }
        .onAppear { store.clientSetup.refresh() }
    }
}

struct ProviderSetupRow: View {
    let store: PoolStore
    let client: ProviderClient
    var standalone = false
    var besideLogin = false
    @State private var rechecked = false

    private var state: ClientSetup.State { store.clientState(client.provider) ?? .checking }

    private var unconfirmed: Bool {
        client == .agy && store.state.hasInitialSnapshot && store.state.accounts.contains {
            store.isLocalSetupAccount($0) && store.needsLoginCheck($0, at: store.nowSecs)
        }
    }

    private var accounts: [AccountRecord] {
        guard store.state.hasInitialSnapshot else { return [] }
        return store.localSetupAccounts.filter {
            $0.provider == client.provider && !$0.isPreviousLogin
        }
    }

    private var detail: String {
        switch state {
        case .checking: return "Checking this Mac…"
        case .missing:
            if !accounts.isEmpty { return "Install \(client.name) to use your saved login." }
            switch client {
            case .claude: return "Use your Claude login."
            case .codex: return "Use your ChatGPT login."
            case .agy: return "Use your Google login."
            }
        case .installed:
            guard store.state.hasInitialSnapshot else { return "Installed. Connect the Vapor service to sign in." }
            let ready = accounts.filter { AccountAvailability.isReady($0, now: store.nowSecs) }.count
            if client == .agy {
                if ready > 0 { return "One login ready on this Mac." }
                if unconfirmed {
                    return store.checkingAntigravity ? "Checking Google sign-in…"
                        : "Google sign-in hasn’t been confirmed. Signing in replaces the current Antigravity login on this Mac."
                }
                return "Sign in with Google. Antigravity keeps one login on this Mac and replaces any previous one."
            }
            if ready > 0 { return ready == 1 ? "One login ready." : "\(ready) logins ready." }
            if !accounts.isEmpty {
                return SetupChecklist(serviceReady: true, rexInstalled: false, accounts: accounts, now: store.nowSecs).harnessDetail
            }
            return client == .codex ? "Installed. Sign in with ChatGPT." : "Installed. Sign in with Claude."
        case .installing(.checking): return "Finding the Mac download…"
        case .installing(.downloading(let percent)):
            return percent.map { "Downloading · \($0)%" } ?? "Downloading from \(client.publisher)…"
        case .installing(.verifying): return "Checking \(client.publisher)’s signature…"
        case .stopping: return "Stopping the download…"
        case .failed(let error): return error.message(for: client)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                if !besideLogin {
                    VaporProviderIcon(provider: client.provider, size: 19, tint: VaporTheme.providerColor(client.provider))
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    if !besideLogin {
                        HStack(spacing: 6) {
                            Text(client.name)
                                .font(VaporFont.bold(12.5))
                                .foregroundStyle(VaporTheme.ink)
                            if state == .installed && accounts.contains(where: { AccountAvailability.isReady($0, now: store.nowSecs) }) {
                                VaporGlyphIcon(glyph: .pass, size: 12)
                                    .foregroundStyle(VaporTheme.ok)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                    Text(detail)
                        .font(VaporFont.reading(11.5))
                        .foregroundStyle(isFailure ? VaporTheme.warn : VaporTheme.inkMuted)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                action.fixedSize()
            }
            if state == .installed && unconfirmed && !store.checkingAntigravity {
                Button("Check sign-in again") { Task { await store.recheckAntigravity() } }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .disabled(!store.canImportLogins)
                    .help("Look for provider logins on this Mac and check the Google sign-in again.")
                    .accessibilityIdentifier("vapor.setup.checkGoogle")
            } else if case .failed = state {
                HStack(spacing: 7) {
                    Button("Installation guide") { NSWorkspace.shared.open(client.instructions) }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .accessibilityLabel("\(client.name) installation guide")
                    recheck
                }
            }
            if case .failed(let provider, let message) = store.harnessLogin,
               provider == client.provider, state == .installed,
               client != .agy || !accounts.contains(where: { AccountAvailability.isReady($0, now: store.nowSecs) }) {
                Text(message)
                    .font(VaporFont.reading(11.5))
                    .foregroundStyle(VaporTheme.err)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vapor.setup.signInError.\(client.rawValue)")
            }
            if standalone && !besideLogin && state == .missing { recheck }
            if rechecked && (state == .missing || isFailure) {
                Text("Vapor couldn’t find \(client.rawValue). Check ~/.local/bin, /opt/homebrew/bin, or /usr/local/bin.")
                    .font(VaporFont.reading(11))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.setup.client.\(client.rawValue)")
    }

    private var isFailure: Bool {
        if case .failed = state { return true }
        return false
    }

    private var recheck: some View {
        Button("Check again") {
            Task {
                rechecked = false
                await store.clientSetup.refresh()?.value
                rechecked = true
            }
        }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .accessibilityLabel("Check for \(client.name) again")
    }

    @ViewBuilder private var action: some View {
        switch state {
        case .missing, .failed:
            let title = state == .missing ? "Install" : "Retry"
            Button(title) {
                rechecked = false
                store.installClient(client)
            }
                .buttonStyle(VaporActionButtonStyle(variant: standalone ? .inverted : .secondary, compact: true))
                .help("Install \(client.name) from \(client.publisher) in ~/.local/bin.")
                .accessibilityLabel("\(title) \(client.name)")
                .accessibilityIdentifier("vapor.setup.install.\(client.rawValue)")
        case .installing:
            Button("Cancel") { store.clientSetup.cancel(client) }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .accessibilityLabel("Cancel \(client.name) installation")
                .accessibilityIdentifier("vapor.setup.cancel.\(client.rawValue)")
        case .installed:
            if store.state.hasInitialSnapshot {
                let another = !accounts.isEmpty && client != .agy
                if client != .agy || (!store.checkingAntigravity && !accounts.contains(where: { AccountAvailability.isReady($0, now: store.nowSecs) })) {
                    Button(another ? "Add another" : "Sign in") {
                        store.startHarnessSignIn(provider: client.provider, label: "")
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: another || store.setupChecklist?.isDone(.harness) == true ? .secondary : .inverted, compact: true))
                    .disabled(!store.canFindLogins)
                    .accessibilityLabel(another ? "Add another \(client.name) login" : "Sign in to \(client.name)")
                    .accessibilityIdentifier("vapor.setup.signIn.\(client.rawValue)")
                }
            }
        case .checking, .stopping: EmptyView()
        }
    }
}
