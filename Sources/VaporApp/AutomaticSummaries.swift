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
        var hostID: String?
        var revision: UInt64?
        var model: String?
        var effort: String?
        var reserved: Int64?
        var lastGenerated: UInt64?
        var lastIssue: String?
        var fallbacks: [Backup]?
        var supportedFallbacks: [Backup]?
        var subscriptionEstimates: Bool?
        var overTurnLimit: Bool?

        var undecided: Bool { !enabled && since == 0 && (revision ?? 0) == 0 }
        var remaining: Int64 { max(0, daily - used) }
        var selection: String { model ?? "sonnet" }
        var reasoning: String { effort ?? "low" }

        var valid: Bool {
            guard validDestinations, since <= 253_402_300_799, used >= 0, (0...used).contains(reserved ?? 0),
                  (hostID == nil) == (revision == nil) else { return false }
            if let revision {
                guard let hostID, !hostID.isEmpty, hostID.utf8.count <= 256,
                      (revision == 0) == (since == 0), !enabled || revision > 0,
                      let model, model == "sonnet" || Catalog.release(model),
                      let effort, Catalog.levels.contains(effort),
                      let lastGenerated, lastGenerated <= 253_402_300_799,
                      let lastIssue, ["", "model", "capacity", "unavailable"].contains(lastIssue),
                      reserved != nil else { return false }
            }
            return validChoice
        }

        var validChoice: Bool {
            if !enabled { return source == "off" && daily == 0 && perTurn == 0 && backups.isEmpty }
            guard backups.isEmpty || (source == "all" && selection == "sonnet" && reasoning == "low") else { return false }
            return ["claude", "all"].contains(source) && (1...100_000_000).contains(perTurn)
                && (perTurn...10_000_000_000).contains(daily)
                && daily.isMultiple(of: 1_000_000) && perTurn.isMultiple(of: 1_000_000)
        }

        func matches(_ other: Policy) -> Bool {
            enabled == other.enabled && source == other.source && daily == other.daily && perTurn == other.perTurn
                && selection == other.selection && reasoning == other.reasoning && backups == other.backups
        }

        func sameDecision(as other: Policy) -> Bool {
            matches(other) && since == other.since && revision == other.revision && supportedFallbacks == other.supportedFallbacks
                && SessionIdentity.same(hostID, other.hostID)
        }

        // The host reserves a whole turn before it starts. A positive
        // balance can be too small for another reservation.
        var hasRoomForTurn: Bool { enabled && overTurnLimit != true && daily >= perTurn && used <= daily - perTurn }

        /// A host-wide check can't identify which session is waiting.
        func sourceNotice(for provider: ProviderKind) -> String? {
            guard enabled else { return "Off on this Mac. After turning summaries on, wait one second and start a new conversation." }
            if source == "claude" && provider != .claude {
                return "Claude Code only. To include \(provider.displayName), choose Change settings and review the sources."
            }
            return nil
        }

        var pauseNotice: String? {
            guard enabled else { return nil }
            if overTurnLimit == true { return Self.overLimitNotice }
            guard !hasRoomForTurn else { return nil }
            return "Another turn needs more fuel. A measured charge replaces the reservation when a call settles."
        }

        var lastCheckNotice: String? {
            guard hasRoomForTurn else { return nil }
            switch lastIssue {
            case "unavailable": return Self.unavailableNotice
            case "model", "capacity":
                if !backups.isEmpty { return "No selected helper was available at the last check. Vapor will check again." }
                return lastIssue == "model"
                    ? "The last check couldn’t find the selected model and effort. Vapor will check again."
                    : "The last check found too little available capacity. Vapor will check again."
            default: return nil
            }
        }

        func firstTurnTip(for provider: ProviderKind?) -> String? {
            guard hasRoomForTurn, lastIssue == "", lastGenerated == 0, reserved == 0 else { return nil }
            if let provider, sourceNotice(for: provider) != nil { return nil }
            return source == "claude"
                ? "Wait one second after saving. Start a new Claude Code conversation and finish a turn."
                : "Wait one second after saving. Start a new conversation and finish a turn."
        }
        var fraction: Double { daily > 0 ? min(1, Double(used) / Double(daily)) : 0 }

        enum CodingKeys: String, CodingKey {
            case enabled, source, since, daily = "daily_microfuel", perTurn = "per_turn_microfuel", used = "used_microfuel"
            case hostID = "host_id", revision, model, effort, reserved = "reserved_microfuel"
            case lastGenerated = "last_generated_at_secs", lastIssue = "last_issue"
            case fallbacks, supportedFallbacks = "supported_fallbacks"
            case subscriptionEstimates = "subscription_estimates", overTurnLimit = "over_turn_limit"
        }
    }

    struct Catalog: Decodable {
        struct Model: Decodable {
            let model: String
            let efforts: [String]
        }
        let host_id: String
        let availability: String
        let models: [Model]

        static let levels = ["low", "medium", "high", "xhigh", "max"]
        static func release(_ id: String) -> Bool {
            let prefix = "claude-sonnet-"
            guard id.hasPrefix(prefix), id.utf8.count <= 100 else { return false }
            let version = id.utf8.dropFirst(prefix.count)
            guard let first = version.first, let last = version.last,
                  (48...57).contains(first), (48...57).contains(last) else { return false }
            return version.allSatisfy { (48...57).contains($0) || $0 == 45 || $0 == 46 }
        }

        func valid(on host: String) -> Bool {
            SessionIdentity.same(host_id, host) && models.count <= 512
                && ["ready", "limited", "sign_in", "unavailable"].contains(availability)
                && (availability == "ready") == !models.isEmpty
                && Set(models.map(\.model)).count == models.count
                && models.allSatisfy { entry in
                    Self.release(entry.model) && !entry.efforts.isEmpty
                        && entry.efforts.count <= Self.levels.count
                        && Set(entry.efforts).count == entry.efforts.count
                        && entry.efforts.allSatisfy(Self.levels.contains)
                }
        }

        func levels(for model: String) -> [String] {
            Self.levels.filter { level in
                models.contains { (model == "sonnet" || $0.model == model) && $0.efforts.contains(level) }
            }
        }
    }

    // Compare the decision the person saw, then check the current balance and
    // catalog. A reservation can consume the allowance without a policy change.
    func canOpenPrompt(_ reviewed: Policy, for provider: ProviderKind) -> Bool {
        if case .unknown = provider { return false }
        guard !busy, !checkingModels, !changedElsewhere, !saveUnconfirmed,
              let policy, policy.revision != nil, policy.sameDecision(as: reviewed), policy.hasRoomForTurn,
              policy.sourceNotice(for: provider) == nil, policy.lastIssue == "",
              let catalog else { return false }
        return catalog.levels(for: policy.selection).contains(policy.reasoning)
    }

    private let expectedHost: String?
    private let requiresCatalog: Bool
    private(set) var catalog: Catalog?
    private(set) var checkingModels = false
    private(set) var checkedModels = false
    var selection = "sonnet"
    var effort = "low"
    var backups: Set<Backup> = []
    var supportsSelection: Bool { policy?.revision != nil }
    var choices: [String] { catalog?.levels(for: selection) ?? [] }
    var canSend: Bool {
        guard backups.isEmpty || (allowsBackups && backups.isSubset(of: offeredBackups)) else { return false }
        return !supportsSelection || (!checkingModels && (choices.contains(effort) || canEditWithoutClaude))
    }

    init(expectedHost: String? = nil, requiresCatalog: Bool = false) {
        self.expectedHost = expectedHost
        self.requiresCatalog = requiresCatalog
    }

    func readModels(run: Run) async {
        guard !checkingModels, let policy, let host = policy.hostID else { return }
        checkingModels = true
        defer { checkingModels = false; checkedModels = true }
        do {
            let data = try await run(["history", "auto-summaries", "models"])
            try Task.checkCancellation()
            let result = try JSONDecoder().decode(Catalog.self, from: data)
            guard result.valid(on: host), self.policy?.sameDecision(as: policy) == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            catalog = result
        } catch {
            catalog = nil
        }
    }

    private(set) var policy: Policy?
    private(set) var failed = false
    private(set) var busy = false
    private(set) var saving = false
    private(set) var changedElsewhere = false
    private(set) var saveUnconfirmed = false

    var needsClientHelp: Bool {
        supportsSelection && (saveUnconfirmed || (checkedModels && !checkingModels && catalog == nil && !canEditWithoutClaude))
    }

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
            var args = target.enabled
                ? ["on", "--source", target.source, "--daily-fuel", String(target.daily / 1_000_000),
                   "--turn-fuel", String(target.perTurn / 1_000_000)]
                : ["off"]
            if let revision = reviewed.revision, let host = reviewed.hostID {
                if target.enabled { args += ["--model", target.selection, "--effort", target.reasoning] }
                args += ["--if-host", host, "--if-revision", String(revision)]
                if target.enabled, reviewed.supportedFallbacks != nil {
                    args += ["--fallbacks", target.backups.isEmpty ? "none" : target.backups.map(\.rawValue).joined(separator: ",")]
                }
            }
            return args
        }
    }

    func change(enabled: Bool, decline: Bool = false) -> Change? {
        guard let policy, !busy, !failed else { return nil }
        var target: Policy
        if !enabled {
            guard policy.enabled || (decline && policy.undecided) else { return nil }
            target = Policy(enabled: false, source: "off", daily: 0, perTurn: 0, used: 0, since: 0)
        } else if let allowance, canSend {
            target = Policy(enabled: true, source: includeOthers ? "all" : "claude",
                            daily: allowance.daily * 1_000_000, perTurn: allowance.perTurn * 1_000_000, used: 0, since: 0)
            if supportsSelection {
                target.model = selection
                target.effort = effort
                if policy.supportedFallbacks != nil { target.fallbacks = selectedBackups }
            }
            guard !target.matches(policy) else { return nil }
        } else { return nil }
        return Change(reviewed: policy, target: target)
    }

    @discardableResult
    func apply(_ change: Change, run: Run) async -> Bool {
        guard !busy, let policy, policy.sameDecision(as: change.reviewed), change.target.validChoice,
              offeredBackups.filter(change.target.backups.contains) == change.target.backups else { return false }
        await request(change, run: run)
        return !failed && !changedElsewhere && !saveUnconfirmed && self.policy?.matches(change.target) == true
    }

    func resetDraft() {
        guard let policy else { return }
        includeOthers = policy.source == "all"
        daily = policy.enabled ? String(policy.daily / 1_000_000) : "20"
        perTurn = policy.enabled ? String(policy.perTurn / 1_000_000) : "2"
        selection = policy.selection
        effort = policy.reasoning
        backups = Set(policy.backups)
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
            guard value.valid, !requiresCatalog || value.revision != nil,
                  value.hostID == nil || expectedHost == nil || SessionIdentity.same(value.hostID, expectedHost)
            else { throw CocoaError(.fileReadCorruptFile) }
            return value
        }

        // Recheck the reviewed policy before a change. A timeout can
        // follow a committed save, so only the read can be retried.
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
            var attempted = false
            if let change, value.sameDecision(as: change.reviewed) {
                attempted = true
                do { value = try await call(change.arguments) }
                catch {
                    if Task.isCancelled || (!refreshPending && change.reviewed.revision == nil) { throw error }
                }
                // A timeout can follow a committed save. Re-read once, never
                // resend it. The numbered policy also fences a same-second edit.
                if refreshPending || change.reviewed.revision != nil { value = try await current() }
            }
            let reset = policy?.sameDecision(as: value) != true
            // An older CLI can read the numbered policy but reject the new
            // commands. Never retry a change without its host and revision.
            saveUnconfirmed = attempted && change?.reviewed.revision != nil
                && change?.reviewed.sameDecision(as: value) == true
            changedElsewhere = !saveUnconfirmed && (change.map {
                !attempted || !value.matches($0.target) ||
                    ($0.reviewed.revision != nil && value.revision != $0.reviewed.revision.map { $0 &+ 1 })
            } ?? false)
            policy = value
            if reset { resetDraft() }
            failed = false
        } catch {
            failed = true
            saveUnconfirmed = false
            policy = nil
            catalog = nil
            refreshPending = false
        }
    }
}

struct AutomaticSummarySettings: View {
    let store: PoolStore
    var sessionProvider: ProviderKind?
    var advance: (() -> Void)?
    /// A person who chose Check summaries already opened the disclosure.
    /// Check the original conversation again before each host operation.
    var reviewingSession: (@MainActor () -> Bool)?
    var sessionContext: SessionSummaryContext?
    var sessionCheck: SessionSummaryCache.ReaderCheck?
    var openPrompt: (@MainActor () -> Void)?

    /// Remount on a reconnect, even if the host has the same name. The local
    /// client must see a single online host before or after a settings call.
    struct Connection: Hashable {
        let host: [UInt8]
        let generation: UInt64
        var name: String { String(decoding: host, as: UTF8.self) }

        @MainActor static func current(_ store: PoolStore, onboarding: Bool = false) -> Connection? {
            guard onboarding ? store.isOnboardingOpen : store.isMainWindowOpen,
                  let host = store.confirmedApprovalHost else { return nil }
            return Connection(host: Array(host.utf8), generation: store.connectionGeneration)
        }

        @MainActor func run(_ arguments: [String], input: Data = Data(), on store: PoolStore,
                            onboarding: Bool = false) async throws -> Data {
            try Task.checkCancellation()
            try CloudHostLinker.requirePerson()
            guard self == Self.current(store, onboarding: onboarding) else { throw CancellationError() }
            // Allow the 20-second catalog discovery and the CLI's 25-second
            // timeout to finish. The status and routing reads stay short.
            let discovery = arguments.starts(with: ["history", "auto-summaries", "models"]) ||
                arguments.starts(with: ["history", "auto-summaries", "on"])
            let data = try await CloudHostLinker.runInstalledCLI(arguments: arguments, input: input, endpoint: .defaultLocal,
                                                                  timeout: discovery ? .seconds(30) : .seconds(20))
            try Task.checkCancellation()
            guard self == Self.current(store, onboarding: onboarding) else { throw CancellationError() }
            return data
        }
    }

    var body: some View {
        if let connection = Connection.current(store, onboarding: advance != nil), reviewingSession?() != false {
            if let sessionProvider, reviewingSession == nil {
                SessionSummarySetup(provider: sessionProvider, supported: supported, capabilities: store.daemonCapabilities,
                                    host: connection.name, catalog: catalog, openLogins: logins) { arguments in
                    try await call(arguments, on: connection)
                }
                .id(connection)
            } else if supported {
                AutomaticSummaryForm(sessionProvider: sessionProvider, sessionContext: sessionContext,
                                     sessionCheck: sessionCheck, host: connection.name, catalog: catalog,
                                     openPrompt: catalog ? openPrompt : nil,
                                     advance: advance, openLogins: logins) { arguments in
                    try await call(arguments, on: connection)
                }
                .id(connection)
            } else {
                SummaryHostNotice(capabilities: store.daemonCapabilities)
                if let advance {
                    Button("Continue with original replies", action: advance)
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                }
            }
        } else if sessionProvider == nil {
            if advance != nil {
                SummaryExample()
                Text("We recommend summaries for session titles and shorter replies.")
                    .font(VaporFont.regular(13)).foregroundStyle(VaporTheme.ink)
            }
            Text("Connect to this Mac’s host to review summary settings. You can read original replies when the host allows them.")
                .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
            if let advance {
                Button("Continue without changes", action: advance)
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                    .accessibilityIdentifier("vapor.summaries.skip")
            }
        }
    }

    private func logins() { store.openMainWindow(pane: .pool) }

    private func call(_ arguments: [String], on connection: Connection) async throws -> Data {
        guard supported, reviewingSession?() != false else { throw CancellationError() }
        let data = try await connection.run(arguments, on: store, onboarding: advance != nil)
        guard supported, reviewingSession?() != false else { throw CancellationError() }
        return data
    }

    private var supported: Bool {
        store.daemonFeatures?.features.contains(DaemonCapabilitySet.automaticSummaries) == true
    }
    private var catalog: Bool {
        store.daemonFeatures?.features.contains(DaemonCapabilitySet.summarySelection) == true
    }
}

/// Opening a session does not start a policy read. Expand this row to check
/// the host and use the same consent controls as Intelligence settings.
struct SessionSummarySetup: View {
    let provider: ProviderKind
    let supported: Bool
    let capabilities: DaemonCapabilitySet
    var host: String?
    var catalog = false
    var openLogins: () -> Void = {}
    let run: AutomaticSummaries.Run
    @State private var expanded = false

    // spec[impl summary.turn.automatic] spec[impl summary.final.fallback]
    static func offered(provider: ProviderKind, host: String?, localHost: String?, summary: SessionSummary?) -> Bool {
        guard let host, let localHost, !localHost.isEmpty, SessionIdentity.same(host, localHost),
              summary?.pendingTurn == nil else { return false }
        if case .unknown = provider { return false }
        // A chapter can end before the latest reply or record an excerpt
        // or status in place of a generated result.
        guard let summary, summary.hasDigest else { return true }
        return summary.pendingFrom != nil || !SessionChapters.isGenerated(summary.latest.summary)
    }

    var body: some View {
        VaporDisclosure("Automatic summaries on this Mac", expanded: $expanded,
                        identifier: "vapor.session.summaries.setup") {
            if supported {
                AutomaticSummaryForm(sessionProvider: provider, host: host, catalog: catalog, openLogins: openLogins, run: run)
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
            if let reserved = policy.reserved {
                Text("\(MissionFuel.format(policy.used - reserved)) measured · \(MissionFuel.format(reserved)) reserved · \(MissionFuel.format(policy.remaining)) left")
                    .monospacedDigit().fixedSize(horizontal: false, vertical: true)
            }
            Text("\(MissionFuel.format(policy.perTurn)) fuel reserved per turn. Resets at midnight UTC.")
            if let pause = policy.pauseNotice {
                Text(pause).font(VaporFont.reading(12)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("vapor.settings.summaries.fuel")
    }
}
