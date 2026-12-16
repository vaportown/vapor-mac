// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Presence of the feature only permits a read. Consent requires a separate
/// action after the local policy and provider disclosure have been displayed.
@MainActor @Observable
final class AutomaticSummaries {
    static let feature = "history-auto-summaries-v1"

    struct Policy: Decodable {
        let enabled: Bool
        let source: String
        let daily: Int64
        let perTurn: Int64
        let used: Int64

        enum CodingKeys: String, CodingKey {
            case enabled, source, daily = "daily_microfuel", perTurn = "per_turn_microfuel", used = "used_microfuel"
        }
    }

    private(set) var policy: Policy?
    private(set) var failed = false
    private(set) var busy = false
    var includeOthers = false
    var daily = "20"
    var perTurn = "2"
    typealias Run = ([String]) async throws -> Data

    var allowance: (daily: Int64, perTurn: Int64)? {
        guard let daily = Int64(daily), let perTurn = Int64(perTurn), (1...100).contains(perTurn),
              daily >= perTurn, daily <= 10_000 else { return nil }
        return (daily, perTurn)
    }

    func read(run: Run) async { await request(["status"], run: run) }

    func update(enabled: Bool, run: Run) async {
        guard let policy, !failed, policy.enabled != enabled else { return }
        if !enabled {
            await request(["off"], run: run)
        } else if let allowance {
            await request(["on", "--source", includeOthers ? "all" : "claude",
                           "--daily-fuel", String(allowance.daily), "--turn-fuel", String(allowance.perTurn)], run: run)
        }
    }

    private func request(_ arguments: [String], run: Run) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let data = try await run(["history", "auto-summaries"] + arguments)
            try Task.checkCancellation()
            let value = try JSONDecoder().decode(Policy.self, from: data)
            guard value.used >= 0, !value.enabled || (
                ["claude", "all"].contains(value.source) && value.perTurn > 0 && value.daily >= value.perTurn
            ) else { throw CocoaError(.fileReadCorruptFile) }
            policy = value
            failed = false
            includeOthers = false
        } catch {
            // A write timeout leaves the actual policy unknown. Read before
            // offering a second write, even if the previous value was off.
            failed = true
            policy = nil
        }
    }
}

struct AutomaticSummarySettings: View {
    let store: PoolStore
    @State private var model = AutomaticSummaries()
    @State private var expanded = false

    private var localHost: String? {
        guard store.allowConnections, store.isMainWindowOpen,
              store.connectionMode == .local(.defaultLocal),
              store.daemonFeatures?.features.contains(AutomaticSummaries.feature) == true,
              let host = store.confirmedApprovalHost else { return nil }
        return host
    }

    var body: some View {
        if let host = localHost {
            VStack(alignment: .leading, spacing: 8) {
                if let policy = model.policy {
                    VaporDisclosure("Automatic summaries on this Mac", detail: policy.enabled ? "On" : "Off",
                                    expanded: $expanded, stacked: true, identifier: "vapor.settings.summaries") {
                        form(policy, host: host)
                    }
                    VaporHairline()
                } else if model.failed {
                    Text("Couldn’t check automatic summaries on this Mac.").font(VaporFont.reading(12))
                    Button("Check again") { Task { await model.read { try await run($0, host: host) } } }
                }
            }
            .font(VaporFont.regular(12))
            .foregroundStyle(VaporTheme.inkMuted)
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .disabled(model.busy)
            .task(id: host) { await model.read { try await run($0, host: host) } }
        }
    }

    @ViewBuilder private func form(_ policy: AutomaticSummaries.Policy, host: String) -> some View {
        Text("For new conversations on this Mac, Vapor sends scrubbed requests and replies, attachment labels, the turn number, and recent chapter summaries to Claude Sonnet. Files and older conversations stay out of this process.").font(VaporFont.reading(12))
            .fixedSize(horizontal: false, vertical: true)
        if policy.enabled {
            Text(policy.source == "all" ? "Claude Code, Codex, and Antigravity" : "Claude Code only")
            Text("\(MissionFuel.format(policy.used)) of \(MissionFuel.format(policy.daily)) fuel used today (UTC) · \(MissionFuel.format(policy.perTurn)) per turn")
            Button("Turn off summaries") {
                Task { await model.update(enabled: false) { try await run($0, host: host) } }
            }
        } else {
            Toggle("Include Codex and Antigravity alongside Claude Code", isOn: $model.includeOthers)
                .toggleStyle(VaporToggleStyle())
            VStack(alignment: .leading, spacing: 6) {
                limit("Fuel per day (UTC)", value: $model.daily)
                limit("Fuel per turn", value: $model.perTurn)
            }
            if model.allowance == nil {
                Text("Use whole numbers. Allow 1 to 100 fuel per turn, up to 10,000 a day. The daily limit must cover a turn.").font(VaporFont.reading(12))
            }
            Button(model.includeOthers ? "Send all three to Claude Sonnet" : "Send Claude Code to Claude Sonnet") {
                Task { await model.update(enabled: true) { try await run($0, host: host) } }
            }
            .disabled(model.allowance == nil)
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

    private func run(_ arguments: [String], host: String) async throws -> Data {
        guard host == localHost else { throw CancellationError() }
        let response = try await CloudHostLinker.runInstalledCLI(arguments: arguments, input: Data(), endpoint: .defaultLocal)
        guard host == localHost else { throw CancellationError() }
        return response
    }
}
