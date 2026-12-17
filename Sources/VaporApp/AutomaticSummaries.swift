// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Presence of the feature only permits a read. Consent requires a separate
/// action after the local policy and provider disclosure have been displayed.
@MainActor @Observable
final class AutomaticSummaries {
    struct Policy: Decodable {
        let enabled: Bool
        let source: String
        let daily: Int64
        let perTurn: Int64
        let used: Int64
        let since: UInt64

        var valid: Bool {
            guard used >= 0 else { return false }
            if !enabled { return source == "off" && daily == 0 && perTurn == 0 }
            return ["claude", "all"].contains(source) && (1...100_000_000).contains(perTurn)
                && (perTurn...10_000_000_000).contains(daily)
                && daily.isMultiple(of: 1_000_000) && perTurn.isMultiple(of: 1_000_000)
        }

        func matches(_ other: Policy) -> Bool {
            enabled == other.enabled && source == other.source && daily == other.daily && perTurn == other.perTurn
        }

        // The host reserves a whole turn before it starts. A positive
        // balance can be too small for another reservation.
        var hasRoomForTurn: Bool { enabled && daily >= perTurn && used <= daily - perTurn }

        /// Policy explains eligibility, not the state of a particular model call.
        func guidance(for provider: ProviderKind) -> String {
            guard enabled else { return "Off on this Mac. Start a new conversation after turning summaries on." }
            if source == "claude" && provider != .claude {
                return "Claude Code only. To include \(provider.displayName), turn summaries off and review the new scope."
            }
            guard hasRoomForTurn else { return "Waiting for fuel. The remaining daily allowance won’t cover a turn." }
            return "On for new conversations. Earlier conversations keep their original activity."
        }
        var fraction: Double { daily > 0 ? min(1, Double(used) / Double(daily)) : 0 }

        enum CodingKeys: String, CodingKey {
            case enabled, source, since, daily = "daily_microfuel", perTurn = "per_turn_microfuel", used = "used_microfuel"
        }
    }

    private(set) var policy: Policy?
    private(set) var failed = false
    private(set) var busy = false
    private(set) var saving = false
    private(set) var changedElsewhere = false
    @ObservationIgnored private var refreshPending = false
    var includeOthers = false
    var daily = "20"
    var perTurn = "2"
    typealias Run = ([String]) async throws -> Data

    var allowance: (daily: Int64, perTurn: Int64)? {
        guard let daily = Int64(daily), let perTurn = Int64(perTurn), (1...100).contains(perTurn),
              daily >= perTurn, daily <= 10_000 else { return nil }
        return (daily, perTurn)
    }

    // A return from another app can overlap a read or an explicit change.
    // Combine those refreshes into one status call on this same connection.
    func read(run: Run) async {
        guard !busy else { refreshPending = true; return }
        await request(nil, run: run)
    }

    struct Change {
        let reviewed: Policy
        let target: Policy

        var arguments: [String] {
            guard target.enabled else { return ["off"] }
            return ["on", "--source", target.source, "--daily-fuel", String(target.daily / 1_000_000),
                    "--turn-fuel", String(target.perTurn / 1_000_000)]
        }
    }

    func change(enabled: Bool) -> Change? {
        guard let policy, !busy, !failed, policy.enabled != enabled else { return nil }
        let target: Policy
        if !enabled {
            target = Policy(enabled: false, source: "off", daily: 0, perTurn: 0, used: 0, since: 0)
        } else if let allowance {
            target = Policy(enabled: true, source: includeOthers ? "all" : "claude",
                            daily: allowance.daily * 1_000_000, perTurn: allowance.perTurn * 1_000_000, used: 0, since: 0)
        } else { return nil }
        return Change(reviewed: policy, target: target)
    }

    func apply(_ change: Change, run: Run) async {
        guard !busy, let policy, policy.matches(change.reviewed), policy.since == change.reviewed.since,
              policy.enabled != change.target.enabled, change.target.valid else { return }
        await request(change, run: run)
    }

    private func request(_ change: Change?, run: Run) async {
        busy = true
        saving = change != nil
        defer { busy = false; saving = false }

        func call(_ command: [String]) async throws -> Policy {
            try Task.checkCancellation()
            let data = try await run(["history", "auto-summaries"] + command)
            try Task.checkCancellation()
            let value = try JSONDecoder().decode(Policy.self, from: data)
            guard value.valid else { throw CocoaError(.fileReadCorruptFile) }
            return value
        }

        // Enabling twice resets eligibility for new turns. Recheck the reviewed
        // policy before a change and never repeat a write after a timeout.
        func current() async throws -> Policy {
            while true {
                refreshPending = false
                do {
                    let status = try await call(["status"])
                    if !refreshPending { return status }
                } catch {
                    if !refreshPending || Task.isCancelled { throw error }
                }
            }
        }

        do {
            var value = try await current()
            if let change, value.matches(change.reviewed), value.since == change.reviewed.since {
                do { value = try await call(change.arguments) }
                catch { if !refreshPending || Task.isCancelled { throw error } }
                if refreshPending { value = try await current() }
            }
            if change != nil || policy?.enabled != false || value.enabled || policy?.since != value.since {
                includeOthers = false
            }
            changedElsewhere = change.map { !value.matches($0.target) } ?? false
            policy = value
            failed = false
        } catch {
            failed = true
            policy = nil
            refreshPending = false
        }
    }
}

struct AutomaticSummarySettings: View {
    let store: PoolStore
    var sessionProvider: ProviderKind?

    /// Remount the form on every host change, including a reconnect to
    /// the same name. A reply can arrive after the old view disappears.
    struct Connection: Hashable {
        let host: [UInt8]
        let generation: UInt64
    }

    private var localConnection: Connection? {
        guard store.allowConnections, store.isMainWindowOpen,
              store.connectionMode == .local(.defaultLocal),
              let host = store.confirmedApprovalHost else { return nil }
        return Connection(host: Array(host.utf8), generation: store.connectionGeneration)
    }

    var body: some View {
        if let connection = localConnection {
            if let sessionProvider {
                SessionSummarySetup(provider: sessionProvider, supported: supported, capabilities: store.daemonCapabilities) { arguments in
                    try await call(arguments, on: connection)
                }
                .id(connection)
            } else if supported {
                AutomaticSummaryForm { arguments in
                    try await call(arguments, on: connection)
                }
                .id(connection)
            } else {
                SummaryHostNotice(capabilities: store.daemonCapabilities)
            }
            if sessionProvider == nil { VaporHairline() }
        }
    }

    private func call(_ arguments: [String], on connection: Connection) async throws -> Data {
        guard connection == localConnection, supported else { throw CancellationError() }
        let data = try await CloudHostLinker.runInstalledCLI(arguments: arguments, input: Data(), endpoint: .defaultLocal)
        guard connection == localConnection, supported else { throw CancellationError() }
        return data
    }

    private var supported: Bool {
        store.daemonFeatures?.features.contains(DaemonCapabilitySet.automaticSummaries) == true
    }
}

/// Opening a session does not start a policy read. Expand this row to check
/// the host and use the same consent controls as General settings.
struct SessionSummarySetup: View {
    let provider: ProviderKind
    let supported: Bool
    let capabilities: DaemonCapabilitySet
    let run: AutomaticSummaries.Run
    @State private var expanded = false

    static func offered(provider: ProviderKind, host: String?, localHost: String?, summary: SessionSummary?) -> Bool {
        guard let host, let localHost, !localHost.isEmpty, SessionIdentity.same(host, localHost),
              summary?.hasDigest != true, summary?.pendingTurn == nil else { return false }
        if case .unknown = provider { return false }
        return true
    }

    var body: some View {
        VaporDisclosure("Automatic summaries on this Mac", expanded: $expanded,
                        identifier: "vapor.session.summaries.setup") {
            if supported {
                AutomaticSummaryForm(sessionProvider: provider, run: run)
            } else {
                SummaryHostNotice(capabilities: capabilities, showTitle: false)
            }
        }
    }
}

struct SummaryHostNotice: View {
    let capabilities: DaemonCapabilitySet
    var showTitle = true
    @State private var copied = false

    var message: String {
        if capabilities.pendingVersion != nil, let pending = capabilities.updateMessage {
            return "The running host doesn’t support automatic summaries. " + pending
        }
        if capabilities.needsUpdate {
            return "Finish active sessions and jobs, then stop the local host before running the update command."
        }
        return "The connected host doesn’t support automatic summaries."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showTitle {
                Text("Automatic summaries on this Mac").font(VaporFont.regular(14)).foregroundStyle(VaporTheme.ink)
            }
            Text(message).font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
            if capabilities.needsUpdate {
                Button(copied ? "Copied" : "Copy host update command") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(LocalDaemonDiscovery.updateCommand, forType: .string)
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.settings.summaries.unavailable")
    }
}

struct AutomaticSummaryForm: View {
    var sessionProvider: ProviderKind?
    let run: AutomaticSummaries.Run
    @State private var model = AutomaticSummaries()
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let policy = model.policy {
                let state = policy.enabled ? (policy.hasRoomForTurn ? "On" : "On · Waiting for fuel") : "Off"
                let detail = model.saving ? "Saving…" : (model.busy ? "Checking…" : state)
                if let sessionProvider {
                    Text(model.busy ? detail : policy.guidance(for: sessionProvider))
                        .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    form(policy)
                } else {
                    VaporDisclosure("Automatic summaries on this Mac", detail: detail,
                                    expanded: $expanded, stacked: true, identifier: "vapor.settings.summaries") {
                        form(policy)
                    }
                }
                if model.changedElsewhere {
                    Text("The host returned different settings. Review them before trying again.")
                        .font(VaporFont.reading(12))
                }
            } else if model.failed {
                Text("Couldn’t check automatic summaries on this Mac.").font(VaporFont.reading(12))
                Button("Check again") { Task { await model.read(run: run) } }.disabled(model.busy)
            } else {
                Text("Checking automatic summaries on this Mac…")
            }
        }
        .font(VaporFont.regular(12))
        .foregroundStyle(VaporTheme.inkMuted)
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .disabled(model.saving)
        .task { await model.read(run: run) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.read(run: run) }
        }
    }

    @ViewBuilder private func form(_ policy: AutomaticSummaries.Policy) -> some View {
        Text("For new conversations on this Mac, Vapor sends scrubbed requests and replies, attachment labels, the turn number, and recent chapter summaries to Claude Sonnet. Files and older conversations stay out of this process.").font(VaporFont.reading(12))
            .fixedSize(horizontal: false, vertical: true)
        if policy.enabled {
            Text(policy.source == "all" ? "Claude Code, Codex, and Antigravity" : "Claude Code only")
            SummaryFuelUsage(policy: policy)
            Button("Turn off summaries") {
                guard let change = model.change(enabled: false) else { return }
                Task { await model.apply(change, run: run) }
            }
            .disabled(model.busy)
        } else {
            Toggle("Include Codex and Antigravity", isOn: $model.includeOthers)
                .toggleStyle(VaporToggleStyle())
                .accessibilityHint("Adds these two agents to Claude Code for new conversations on this Mac.")
            VStack(alignment: .leading, spacing: 6) {
                limit("Fuel per day (UTC)", value: $model.daily)
                limit("Fuel per turn", value: $model.perTurn)
            }
            if model.allowance == nil {
                Text("Use whole numbers. Allow 1 to 100 fuel per turn, up to 10,000 a day. The daily limit must cover a turn.").font(VaporFont.reading(12))
            }
            Button(model.includeOthers ? "Send all three to Claude Sonnet" : "Send Claude Code to Claude Sonnet") {
                guard let change = model.change(enabled: true) else { return }
                Task { await model.apply(change, run: run) }
            }
            .disabled(model.busy || model.allowance == nil)
        }
    }

    private func limit(_ label: String, value: Binding<String>) -> some View {
        HStack(spacing: 6) {
            Text(label)
            TextField(label, text: value)
                .textFieldStyle(.plain).padding(6).frame(width: 60)
                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
        }
    }
}

struct SummaryFuelUsage: View {
    let policy: AutomaticSummaries.Policy

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Capsule().fill(VaporTheme.meterTrack)
                    .frame(width: 54, height: 5)
                    .overlay(alignment: .leading) {
                        if policy.fraction > 0 {
                            Capsule().fill(VaporTheme.quotaColor(for: policy.fraction))
                                .frame(width: max(2, 54 * policy.fraction))
                        }
                    }
                    .accessibilityHidden(true)
                Text("\(MissionFuel.format(policy.used)) of \(MissionFuel.format(policy.daily)) fuel used or reserved today")
                    .monospacedDigit().fixedSize(horizontal: false, vertical: true)
            }
            Text("Up to \(MissionFuel.format(policy.perTurn)) fuel per turn")
            if !policy.hasRoomForTurn {
                Text("Another turn needs more fuel. Unused reservations return when a summary finishes. The daily limit resets at midnight UTC.")
                    .font(VaporFont.reading(12)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("vapor.settings.summaries.fuel")
    }
}
