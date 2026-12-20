// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporUI

extension AutomaticSummaries {
    // Display and submit in the same order as the host. A provider of
    // conversations does not become a recipient by being in the source list.
    enum Backup: String, Decodable, CaseIterable {
        case codex, agy, opencode

        var title: String {
            switch self {
            case .codex: "Codex · Terra"
            case .agy: "Antigravity · Hydrogen"
            case .opencode: "OpenCode · Local Ollama"
            }
        }
        var usesSubscription: Bool { self != .opencode }
    }

    var offeredBackups: [Backup] { policy?.supportedFallbacks ?? [] }
    var selectedBackups: [Backup] { offeredBackups.filter(backups.contains) }
    var allowsBackups: Bool { includeOthers && selection == "sonnet" && effort == "low" }

    // A Claude capacity outage must not prevent granting a backup or
    // withdrawing the last grant. Other choices still need a live catalog.
    var canEditWithoutClaude: Bool {
        !offeredBackups.isEmpty && selection == "sonnet" && effort == "low"
            && (!backups.isEmpty || policy?.backups.isEmpty == false)
    }
}

extension AutomaticSummaries.Policy {
    static let overLimitNotice = "A summary used more fuel than the per-turn limit. Summaries pause until midnight UTC."
    var backups: [AutomaticSummaries.Backup] { fallbacks ?? [] }

    var validDestinations: Bool {
        guard let supportedFallbacks else {
            return fallbacks == nil && subscriptionEstimates == nil && overTurnLimit == nil
        }
        guard revision != nil, let fallbacks, overTurnLimit != nil,
              subscriptionEstimates == fallbacks.contains(where: \.usesSubscription) else { return false }
        return AutomaticSummaries.Backup.allCases.filter(supportedFallbacks.contains) == supportedFallbacks
            && supportedFallbacks.filter(fallbacks.contains) == fallbacks
    }
}

private struct BackupNotice: View {
    let backups: [AutomaticSummaries.Backup]

    var body: some View {
        if backups.contains(where: \.usesSubscription) {
            Text("Vapor skips subscriptions it can’t verify. It estimates fuel before sending and records actual usage afterward. A turn over its limit pauses summaries until midnight UTC.")
        }
        if backups.contains(.opencode) {
            Text("The OpenCode option uses an installed Ollama model on this Mac. It never calls OpenRouter.")
        }
    }
}

struct SummaryBackupOrder: View {
    let backups: [AutomaticSummaries.Backup]

    var body: some View {
        if !backups.isEmpty {
            Text("If Sonnet is unavailable, in order")
            ForEach(Array(backups.enumerated()), id: \.element) { i, entry in
                Text("\(i + 1). \(entry.title)").foregroundStyle(VaporTheme.ink)
            }
            BackupNotice(backups: backups)
        }
    }
}

struct SummaryBackupPicker: View {
    @Bindable var model: AutomaticSummaries

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("If Sonnet is unavailable").font(VaporFont.regular(12)).foregroundStyle(VaporTheme.ink)
            if !model.allowsBackups {
                Text("Backups require all three conversation sources, Sonnet following available releases, and low effort.")
            } else {
                Text("Allow the selected helpers to receive the same text, in this order. Vapor chooses one available helper before sending.")
            }
            ForEach(model.offeredBackups, id: \.self) { helper in
                let binding = Binding(get: {
                    model.backups.contains(helper)
                }, set: { selected in
                    if selected { model.backups.insert(helper) }
                    else { model.backups.remove(helper) }
                })
                let unavailable = !model.allowsBackups && !model.backups.contains(helper)
                Toggle(helper.title, isOn: binding)
                    .toggleStyle(VaporToggleStyle())
                    .accessibilityRepresentation {
                        Toggle(helper.title, isOn: binding)
                            .accessibilityIdentifier("vapor.summaries.backup." + helper.rawValue)
                            .disabled(unavailable)
                    }
                    .disabled(unavailable)
            }
            if !model.backups.isEmpty && !model.allowsBackups {
                Text("Turn off the backups or restore the compatible sources, model and effort before saving.")
                    .foregroundStyle(VaporTheme.ink)
            }
            BackupNotice(backups: model.selectedBackups)
        }
    }
}
