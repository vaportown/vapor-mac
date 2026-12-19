// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import VaporMacCore

/// First-run setup on this Mac: the Vapor service, Rex, and a first harness.
extension PoolStore {
    /// Setup describes this Mac, so it applies only when Vapor talks to its own service.
    var setupChecklist: SetupChecklist? { setupChecklist(at: nil) }

    func setupChecklist(at time: UInt64?) -> SetupChecklist? {
        guard usesManagedHostEndpoint else { return nil }
        let state = accountPresentation
        let inventory: HarnessSetupInventory
        if !state.hasInitialSnapshot {
            inventory = .awaitingSnapshot
        } else if state.hosts.count > 1 || (state.hosts.isEmpty && state.accounts.contains { $0.hostId != nil || $0.pinnedHost != nil }) {
            inventory = .hostUncertain
        } else {
            let local = state.accounts.filter { canManageLocalAccount(hostId: $0.hostId ?? $0.pinnedHost) }
            return SetupChecklist(serviceReady: isConnected, rexInstalled: rexAppURL != nil, accounts: local, now: time ?? nowSecs)
        }
        return SetupChecklist(serviceReady: isConnected, rexInstalled: rexAppURL != nil, harnesses: inventory)
    }

    var showsSetup: Bool {
        guard let checklist = setupChecklist else { return false }
        return showsSetup(checklist)
    }

    func showsSetup(_ checklist: SetupChecklist) -> Bool {
        guard !checklist.isComplete else { return false }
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
    var findLoginsLabel: String { accountSyncOperation == nil ? findLoginsAction : "Looking…" }
    var canFindLogins: Bool { accountSyncOperation == nil && verifyingAccount == nil }

    func findSetupHarnesses() async {
        guard setupChecklist?.harnesses == .observed(enrolled: 0, ready: 0) else { return }
        await importLocalAccounts()
    }

    func installRex() {
        guard usesManagedHostEndpoint, !rexInstallPhase.isRunning else { return }
        refreshRexInstalled()
        if let rexAppURL {
            RexInstaller.open(rexAppURL)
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
