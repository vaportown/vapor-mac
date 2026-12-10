// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// How the connection reads on screen, shared by every surface.
extension PoolStore {
    var isConnected: Bool {
        if case .connected = state.connection { return true }
        return false
    }

    /// An unanswered prompt whose session may yet appear, or may be one that is listed.
    /// Reads the clock only for such a prompt, so other rows do not follow the
    /// one-second tick.
    func awaitsSession(_ pending: PendingDispatch) -> Bool {
        guard pending.mayStillStart else { return false }
        return pending.awaitsSession(nowSecs: nowSecs, sessionsListed: sessionsCurrent,
                                     candidateListed: candidateListed(pending))
    }

    /// A listed session may be this unanswered prompt's, and Vapor could not tell.
    func candidateListed(_ pending: PendingDispatch) -> Bool {
        guard pending.mayStillStart else { return false }
        return pendingDispatches.candidateListed(for: pending.id, tasks: state.tasks, scope: dispatchScope)
    }

    /// Connected, but the last requests that ask the daemon to do work went unanswered.
    /// Reads keep working, so this is a slow daemon and never an offline one.
    var isDaemonAnsweringSlowly: Bool {
        isConnected && daemonTimeouts >= UsageFreshnessFormatter.slowAfterTimeouts
    }

    /// What answers this connection's requests, as interface text names it.
    var daemonServiceName: String { connectionMode.isCloudRelay ? "Cloud Relay" : "vapord" }

    /// "vapord is answering slowly", while it is.
    var slowDaemonNote: String? {
        isDaemonAnsweringSlowly ? "\(daemonServiceName) is answering slowly" : nil
    }

    var statusDotColor: Color {
        switch state.connection {
        case .connected: return isDaemonAnsweringSlowly ? VaporTheme.warn : VaporTheme.ok
        case .connecting, .reconnecting: return VaporTheme.warn
        case .disconnected: return VaporTheme.err
        }
    }

    var connectionSubtitle: String {
        let service = daemonServiceName
        switch state.connection {
        case .connected:
            if let slowDaemonNote { return slowDaemonNote }
            let readyCount = state.accounts.filter { $0.readiness.isReady }.count
            if state.accounts.isEmpty {
                return "\(service) online"
            }
            return "\(readyCount) ready · \(service) online"
        case .connecting:
            return "connecting..."
        case .reconnecting(let attempt, _):
            return "reconnecting (#\(attempt))..."
        case .disconnected:
            return "\(service) offline"
        }
    }
}
