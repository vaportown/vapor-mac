// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import VaporMacCore

/// Welcome, Settings, and the menu share one install per client. Navigating
/// between them must not start a second download or lose an error.
@MainActor @Observable
final class ClientSetup {
    enum State: Equatable {
        case checking, missing, installed, installing(ClientInstaller.Step), stopping, failed(ClientInstallError)

        var needsInstall: Bool {
            switch self {
            case .checking, .installed: false
            default: true
            }
        }
    }

    struct Operations: Sendable {
        let installed: @Sendable (ProviderClient) -> Bool
        let install: @Sendable (ProviderClient, @escaping ClientInstaller.Progress) async throws -> Void
        var antigravitySignedIn: @Sendable () async -> Bool = { false }

        static func local(_ installer: ClientInstaller = ClientInstaller()) -> Self {
            Self(installed: installer.installed, install: installer.install,
                 antigravitySignedIn: installer.antigravitySignedIn)
        }
    }

    private(set) var states: [ProviderClient: State] = [:] {
        didSet {
            if oldValue[.agy] == .installed && states[.agy] != .installed { setGoogleCheck(nil) }
        }
    }
    @ObservationIgnored private var checkRevision: UInt64 = 0

    /// This is evidence of sign-in only. The host remains the sole source of
    /// the Google address and plan. Forget the result on disconnect or removal.
    private(set) var googleCheck: UInt64?

    func setGoogleCheck(_ time: UInt64?) {
        checkRevision &+= 1
        googleCheck = states[.agy] == .installed ? time : nil
    }

    func checkGoogleLogin() async -> Bool {
        guard let operations, states[.agy] == .installed else { return false }
        let revision = checkRevision
        let success = await operations.antigravitySignedIn()
        return success && revision == checkRevision
    }

    @ObservationIgnored private var operations: Operations?
    @ObservationIgnored private var scan: Task<Void, Never>?
    @ObservationIgnored private var jobs: [ProviderClient: (id: UUID, task: Task<Void, Never>)] = [:]

    func start(_ operations: Operations) {
        guard self.operations == nil else { return }
        self.operations = operations
        for client in ProviderClient.allCases { states[client] = .checking }
        refresh()
    }

    func showExample(_ examples: [ProviderClient: State] = [:]) {
        guard operations == nil else { return }
        for client in ProviderClient.allCases { states[client] = examples[client] ?? .installed }
    }

    @discardableResult
    func refresh() -> Task<Void, Never>? {
        guard let operations else { return nil }
        scan?.cancel()
        scan = Task {
            let result = await Task.detached(priority: .utility) {
                ProviderClient.allCases.filter(operations.installed)
            }.value
            guard !Task.isCancelled else { return }
            for client in ProviderClient.allCases where jobs[client] == nil {
                if result.contains(client) {
                    states[client] = .installed
                } else if case .failed = states[client] {
                    continue
                } else {
                    states[client] = .missing
                }
            }
        }
        return scan
    }

    /// Repeat the file check before the login runner creates a profile directory.
    func canSignIn(_ client: ProviderClient) -> Bool {
        guard jobs[client] == nil, let operations else { return false }
        // Do not let an older directory scan undo this synchronous recheck.
        scan?.cancel()
        defer { refresh() }
        guard operations.installed(client) else {
            states[client] = .missing
            return false
        }
        states[client] = .installed
        return true
    }

    @discardableResult
    func install(_ client: ProviderClient) -> Task<Void, Never>? {
        guard let operations, jobs[client] == nil, states[client]?.needsInstall == true else { return nil }
        let id = UUID()
        states[client] = .installing(.checking)
        let report: ClientInstaller.Progress = { [weak self] step in
            Task { @MainActor in
                guard let self, self.jobs[client]?.id == id, case .installing(let current) = self.states[client],
                      current != .verifying else { return }
                if case .downloading(let previous?) = current, case .downloading(let next) = step,
                   (next ?? 0) <= previous { return }
                self.states[client] = .installing(step)
            }
        }
        let work = Task { [weak self] in
            var failure: ClientInstallError?
            do {
                try Task.checkCancellation()
                try await operations.install(client, report)
            } catch {
                if let error = error as? ClientInstallError { failure = error }
                else if error is DecodingError { failure = .release }
                else if error is URLError { failure = .connection }
                else { failure = .storage }
            }
            guard let self, self.jobs[client]?.id == id else { return }
            scan?.cancel()
            jobs[client] = nil
            // A second installer may have finished even after a failure or Stop.
            if operations.installed(client) {
                states[client] = .installed
            } else if Task.isCancelled {
                states[client] = .missing
            } else {
                states[client] = .failed(failure ?? .storage)
            }
            refresh()
        }
        jobs[client] = (id, work)
        return work
    }

    func cancel(_ client: ProviderClient) {
        guard let job = jobs[client] else { return }
        states[client] = .stopping
        job.task.cancel()
    }
}

extension PoolStore {
    struct GoogleLoginConfirmation: Equatable {
        let host: ClosedRange<UInt64>?
        let checked: UInt64?

        func contains(_ now: UInt64) -> Bool {
            if host?.contains(now) == true { return true }
            guard let checked, now >= checked else { return false }
            return now - checked <= 900
        }
    }

    func googleLoginConfirmation(for row: AccountRecord) -> GoogleLoginConfirmation? {
        guard row.provider == .antigravity, row.id == "antigravity:local" else { return nil }
        return GoogleLoginConfirmation(host: trailRunways.nativeLoginValidity(for: row), checked: clientSetup.googleCheck)
    }

    func isLocalSetupAccount(_ account: AccountRecord) -> Bool {
        AccountActionTarget(row: account, origin: connectionMode, hosts: accountPresentation.hosts).isLocal
    }

    var setupHostKnown: Bool {
        let state = accountPresentation
        guard state.hosts.count <= 1 else { return false }
        if state.hosts.isEmpty { return !state.accounts.contains { $0.hostId != nil || $0.pinnedHost != nil } }
        return state.accounts.isEmpty || state.accounts.contains(where: isLocalSetupAccount)
    }

    /// A custom loopback port can forward to another Mac. Never use this Mac's
    /// commands as evidence about a remote host or an ambiguous host list.
    var managesProviderClients: Bool {
        usesManagedHostEndpoint && !useCloudRelay && (!allowConnections || SetupService.isLocalTarget(self))
            && setupHostKnown && !accountPresentation.subscriptionRequired
    }

    /// While signed out the relay setting falls back to the local connection.
    /// Only the person can switch the selected mode back to local setup.
    var needsLocalSetupMode: Bool { useCloudRelay && !isSignedInToCloud && usesManagedHostEndpoint }

    func clientState(_ provider: ProviderKind) -> ClientSetup.State? {
        guard managesProviderClients, let client = ProviderClient(provider) else { return nil }
        return clientSetup.states[client]
    }

    func installClient(_ client: ProviderClient) {
        guard managesProviderClients, allowConnections, !hasDaemonURLEnvOverride else { return }
        clientSetup.install(client)
    }
}
