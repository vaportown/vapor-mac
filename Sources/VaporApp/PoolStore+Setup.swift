// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import VaporMacCore

/// First-run setup on this Mac: the Vapor service, Rex, and a first harness.
extension PoolStore {
    /// Setup describes this Mac, so it applies only when Vapor talks to its own service.
    var setupChecklist: SetupChecklist? {
        guard usesManagedHostEndpoint else { return nil }
        let inventory: HarnessSetupInventory
        if !state.hasInitialSnapshot {
            inventory = .awaitingSnapshot
        } else if !setupHostKnown || needsLocalSetupMode {
            inventory = .hostUncertain
        } else {
            let unavailable = Set<ProviderKind>(ProviderClient.allCases.compactMap { client in
                if let status = clientState(client.provider), status != .installed { return client.provider }
                return nil
            })
            return SetupChecklist(serviceReady: isConnected, rexInstalled: rexAppURL != nil, accounts: localSetupAccounts,
                                  now: nowSecs, unavailableClients: unavailable)
        }
        return SetupChecklist(serviceReady: isConnected, rexInstalled: rexAppURL != nil, harnesses: inventory)
    }

    /// The host can discover Antigravity's profile directory before anyone signs in.
    /// Treat only a fresh native login as ready. Leave the host snapshot untouched.
    var localSetupAccounts: [AccountRecord] {
        state.accounts.compactMap { account in
            guard isLocalSetupAccount(account) else { return nil }
            var value = account
            if needsLoginCheck(account, at: nowSecs) { value.readiness = .unknown("Unconfirmed login") }
            return value
        }
    }

    func needsLoginCheck(_ account: AccountRecord, at now: UInt64) -> Bool {
        managesProviderClients && account.provider == .antigravity && account.id == "antigravity:local"
            && account.readiness.isReady && trailRunways.nativeLogin(for: account, at: now) == nil
    }

    func setupIssue(for account: AccountRecord, at now: UInt64) -> String? {
        guard !account.isPreviousLogin, isLocalSetupAccount(account) else { return nil }
        if let status = clientState(account.provider), status.needsInstall {
            return "Install \(ProviderClient(account.provider)?.name ?? account.provider.displayName) to use this login."
        }
        guard needsLoginCheck(account, at: now) else { return nil }
        return checkingAntigravity ? "Checking Google sign-in…" : "Google sign-in hasn’t been confirmed."
    }

    var showsSetup: Bool {
        guard let checklist = setupChecklist, !checklist.isComplete else { return false }
        // Rex is required to dispatch, so its step returns even after Hide.
        return !isSetupHidden || !checklist.rexInstalled
    }

    func refreshRexInstalled() {
        let url = locateRex()
        if url != rexAppURL { rexAppURL = url }
    }

    // A custom loopback address can forward to another machine.
    var findLoginsAction: String { usesManagedHostEndpoint ? HarnessSetupInventory.findAction : "Find on host" }
    var loginDiscoveryDetail: String {
        usesManagedHostEndpoint ? HarnessSetupInventory.firstLoginDetail : "Look for provider logins on the connected host."
    }
    var findLoginsLabel: String { accountSyncOperation == nil && !checkingAntigravity ? findLoginsAction : "Looking…" }
    var canFindLogins: Bool { accountSyncOperation == nil && verifyingAccount == nil && !harnessLogin.isActive }
    var canImportLogins: Bool { canFindLogins && !checkingAntigravity }

    func findSetupHarnesses() async {
        guard setupChecklist?.harnesses == .observed(enrolled: 0, ready: 0) else { return }
        await importLocalAccounts()
    }

    func installRex(requiringApplication: Bool = false) {
        guard usesManagedHostEndpoint, allowConnections, !hasDaemonURLEnvOverride, !rexInstallPhase.isRunning else { return }
        refreshRexInstalled()
        // A standalone server can run sessions. Option-click also needs the app.
        if let rexAppURL, !requiringApplication || rexAppURL.pathExtension == "app" {
            if requiringApplication { PermissionCenter.shared.refresh([.automation]) }
            else { RexInstaller.open(rexAppURL) }
            return
        }
        recorder.record(level: .info, event: "install_rex", detail: "start")
        rexInstallPhase = .checking
        Task { @MainActor in
            do {
                let url = try await RexInstaller.install { phase in
                    // A late download report must not step back over a later phase or the end.
                    if case .downloading = phase {
                        switch self.rexInstallPhase {
                        case .checking, .downloading: break
                        default: return
                        }
                    }
                    guard self.rexInstallPhase.isRunning else { return }
                    self.rexInstallPhase = phase
                }
                rexInstallPhase = .idle
                rexAppURL = url
                recorder.record(level: .info, event: "install_rex", detail: "installed")
                if requiringApplication {
                    PermissionCenter.shared.refresh([.automation])
                    return
                }
                RexInstaller.open(url)
                showNotice(VaporNotice(tone: .success, message: "Rex is installed. Send a prompt to open a session in Rex."))
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                recorder.record(level: .error, event: "install_rex", detail: String(describing: error))
                rexInstallPhase = .failed(message)
                refreshRexInstalled()
            }
        }
    }

    func openRexDownloadPage() {
        guard usesManagedHostEndpoint else { return }
        NSWorkspace.shared.open(RexDistribution.downloadPageURL)
    }

    /// Only intervene for a known local setup gap. A mixed pool may have
    /// another eligible provider, and the host owns routing and quota decisions.
    func explainMissingProviderIfNeeded() -> Bool {
        guard managesProviderClients, !hasDaemonURLEnvOverride, state.hasInitialSnapshot,
              !clientSetup.states.isEmpty else { return false }
        let selected = selectedProvider ?? modelPreference.choice.provider
        guard !state.accounts.contains(where: {
            !$0.isPreviousLogin && (selected == nil || $0.provider == selected) && !isLocalSetupAccount($0)
        }) else { return false }
        let logins = localSetupAccounts.filter { !$0.isPreviousLogin }
        let candidates = logins.filter { selected == nil || $0.provider == selected }
        let missingSelection = selected.flatMap(clientState)?.needsInstall == true
        let newLogin = candidates.isEmpty ? selected.flatMap(ProviderClient.init) : nil
        guard newLogin != nil || missingSelection || logins.isEmpty || (!candidates.isEmpty && candidates.allSatisfy({
            clientState($0.provider)?.needsInstall == true
        })) else { return false }
        let affected = Set(candidates.map(\.provider))
        let client = (selected ?? (affected.count == 1 ? affected.first : nil)).flatMap(ProviderClient.init)
        let message: String
        if let newLogin {
            message = "Set up a \(newLogin.name) login to use your selection. Your prompt is here when you return."
        } else if let client, clientState(client.provider)?.needsInstall == true {
            message = "Finish installing \(client.name) in Logins. Your prompt is here when you return."
        } else {
            message = "Set up a provider in Logins to start a session. Your prompt is here when you return."
        }
        showNotice(VaporNotice(tone: .warning, message: message, primaryAction: VaporNoticeAction(label: "Open Logins") { [weak self] in
            guard let self else { return }
            self.dismissNotice()
            if let newLogin, self.managesProviderClients, !self.harnessLogin.isActive, !self.isInlineAddExpanded {
                self.inlineAddProvider = newLogin.provider
                self.isInlineAddExpanded = true
            }
            self.openMainWindow(pane: .pool)
        }))
        return true
    }

    /// Before a dispatch on this Mac: Rex runs every session, so without it the dispatch
    /// would fail. Offers the install instead and keeps the prompt.
    func explainMissingRexIfNeeded() -> Bool {
        // With several Macs the session may run on another one, which has its own Rex.
        // A daemon address from the environment is a mock or staging server, not this Mac.
        guard usesManagedHostEndpoint, state.hosts.count <= 1, !hasDaemonURLEnvOverride else { return false }
        refreshRexInstalled()
        guard rexAppURL == nil else { return false }
        recorder.record(level: .warn, event: "dispatch_blocked", detail: "rex_missing")
        showNotice(VaporNotice(
            tone: .warning,
            message: "Vapor opens each session in a Rex pane, and Rex isn’t installed yet. Your prompt is kept.",
            primaryAction: VaporNoticeAction(label: "Install Rex") { [weak self] in
                self?.dismissNotice()
                self?.installRex()
            },
            secondaryAction: VaporNoticeAction(label: "Download Page") { [weak self] in
                self?.openRexDownloadPage()
            }
        ))
        return true
    }
}
