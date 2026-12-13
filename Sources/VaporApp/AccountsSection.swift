// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

// spec[impl ui.action.primary]
struct AccountActionTarget {
    let row: AccountRecord
    let origin: RelayConnectionMode
    private let destination: Destination?

    // A direct daemon may omit host IDs on all accounts. Its snapshot
    // identifies the Mac even if the endpoint is reused on another Mac.
    private struct Destination: Equatable {
        let id: String?
        let observed: Bool

        init?(_ row: AccountRecord, mode: RelayConnectionMode, hosts: [HostSummary]) {
            let explicit = row.hostId ?? row.pinnedHost
            guard explicit?.isEmpty != true, !mode.isCloudRelay || explicit != nil else { return nil }
            if !mode.isCloudRelay && hosts.count > 1 { return nil }
            // Older local enrollments carry the daemon's hostname or a
            // "local" pin. Only a direct snapshot can resolve either alias.
            if mode.isLocalLoopback, let host = hosts.first {
                func local(_ value: String?) -> Bool {
                    guard let value else { return true }
                    return !value.isEmpty && (SessionIdentity.same(value, host.hostId)
                        || SessionIdentity.same(value, host.name))
                }
                guard !host.hostId.isEmpty, local(row.hostId),
                      local(row.pinnedHost) || row.pinnedHost == "local" else { return nil }
                id = host.hostId
                observed = true
                return
            }
            let resolved = explicit ?? hosts.first?.hostId
            if !hosts.isEmpty {
                guard let resolved, !resolved.isEmpty,
                      hosts.filter({ SessionIdentity.same($0.hostId, resolved) }).count == 1 else { return nil }
            }
            id = resolved
            observed = !hosts.isEmpty
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.observed == rhs.observed && SessionIdentity.same(lhs.id, rhs.id)
        }
    }

    init(row: AccountRecord, origin: RelayConnectionMode, hosts: [HostSummary]) {
        self.row = row
        self.origin = origin
        destination = Destination(row, mode: origin, hosts: hosts)
    }

    var hostID: String? { destination?.id }

    var isLocal: Bool {
        guard origin.isLocalLoopback, let destination else { return false }
        return destination.observed || destination.id == nil
    }

    func matches(_ account: AccountRecord) -> Bool {
        SessionIdentity.same(account.id, row.id) && account.provider == row.provider
            && SessionIdentity.same(account.hostId, row.hostId)
            && SessionIdentity.same(account.pinnedHost, row.pinnedHost)
            && SessionIdentity.same(account.configDir, row.configDir)
    }

    /// A refresh can change usage while the confirmation is open. The Mac,
    /// subscription, and profile that the person selected must stay the same.
    func current(in state: PoolState, mode: RelayConnectionMode, sibling: Bool = false) -> AccountRecord? {
        guard mode == origin, let destination,
              Destination(row, mode: mode, hosts: state.hosts) == destination,
              sibling || state.selectedHostId == nil || SessionIdentity.same(state.selectedHostId, destination.id)
        else { return nil }
        let candidates = state.accounts.filter {
            SessionIdentity.same($0.id, row.id) && Destination($0, mode: mode, hosts: state.hosts) == destination
        }
        guard candidates.count == 1, let account = candidates.first, matches(account) else { return nil }
        return account
    }
}

extension PoolState {
    /// Another online Mac can check its own Claude profile for an earned reset.
    func resetSibling(for account: AccountRecord) -> (account: AccountRecord, host: HostSummary)? {
        guard account.provider == .claude, let owner = account.hostId ?? account.pinnedHost, !owner.isEmpty else { return nil }
        var fallback: (AccountRecord, HostSummary)?
        for candidate in accounts where candidate.provider == .claude && SessionIdentity.same(candidate.id, account.id) {
            guard let id = candidate.hostId, !id.isEmpty, !SessionIdentity.same(id, owner) else { continue }
            let matches = hosts.filter { SessionIdentity.same($0.hostId, id) }
            guard matches.count == 1, let host = matches.first, host.online,
                  accounts.filter({ SessionIdentity.same($0.hostId ?? $0.pinnedHost, id)
                      && SessionIdentity.same($0.id, account.id) }).count == 1 else { continue }
            if candidate.usage?.earnedResetAvailable == true { return (candidate, host) }
            if fallback == nil { fallback = (candidate, host) }
        }
        return fallback
    }
}

/// The accounts in the pool with their usage, the per-account menu and Add account.
/// Shown in Settings in the main window and, folded to one line, in the menu bar panel.
struct AccountsSection: View {
    @Bindable var store: PoolStore
    let overlayCoordinator: VaporOverlayCoordinator
    /// With room to spare (Settings in the main window) each account shows full-width
    /// meters with the time until each window resets, instead of the inline pair.
    var detailed = false
    var openBrowserSettings: (() -> Void)?
    private struct RunwayRead: Equatable {
        let endpoint: DaemonEndpoint
        let meters: Set<TrailRunways.Meter>
        let discovery: Int
        let refresh: Int
    }
    @State private var refresh = 0
    @State private var pendingForceRemove: (target: AccountActionTarget, activeSessions: UInt32,
                                            isCurrent: @MainActor () -> Bool)?
    @State private var hoveredAccount: String?
    @State private var shownDetail: String?

    var setupOffersFirstHarness: Bool {
        guard !detailed, !store.isInlineAddExpanded, store.showsSetup,
              let checklist = store.setupChecklist else { return false }
        return checklist.next == .harness && checklist.harnesses == .observed(enrolled: 0, ready: 0)
    }

    var body: some View {
        if setupOffersFirstHarness && store.state.filteredAccounts.isEmpty {
            // Setup owns discovery and enrollment. Keep its result, recovery
            // instructions, and any daemon update visible below it.
            discoveryStatus.padding(.horizontal, VaporTheme.horizontalMargin)
        } else {
            harnesses
        }
    }

    @ViewBuilder
    private var harnesses: some View {
        let accounts = store.state.filteredAccounts
        let read: RunwayRead? = if (detailed || accounts.contains(where: { $0.provider == .antigravity || $0.provider == .codex })), case .local(let endpoint) = store.connectionMode, endpoint.isLocalLoopback {
            RunwayRead(endpoint: endpoint, meters: TrailRunways.meters(in: accounts), discovery: store.accountDiscoveryRevision, refresh: refresh)
        } else { nil }
        let readyCount = accounts.filter { AccountAvailability.isReady($0, now: store.nowSecs) }.count

        VStack(alignment: .leading, spacing: 0) {
            VaporSectionHeader("Harnesses") {
                if !accounts.isEmpty {
                    HStack(spacing: 5) {
                        Text("\(readyCount) ready")
                            .font(VaporFont.regular(10.5))
                            .monospacedDigit()
                            .foregroundStyle(VaporTheme.inkSubtle)

                        LiveClock(store: store) { now in
                            if let freshness = UsageFreshnessFormatter.formatFreshness(
                                accounts: accounts,
                                lastSnapshotAtSecs: store.state.lastSnapshotAtSecs,
                                nowSecs: now,
                                isSyncing: store.isSyncingUsage
                            ) {
                                Text("·")
                                    .font(VaporFont.regular(10.5))
                                    .foregroundStyle(VaporTheme.inkSubtle)

                                Button {
                                    Task {
                                        await store.syncUsage(userInitiated: true)
                                        if detailed { refresh &+= 1 }
                                    }
                                } label: {
                                    Text(freshness)
                                        .font(VaporFont.regular(10.5))
                                        .monospacedDigit()
                                        .foregroundStyle(
                                            store.isSyncingUsage ? VaporTheme.inkMuted : VaporTheme.inkSubtle
                                        )
                                }
                                .buttonStyle(.plain)
                                .disabled(store.isSyncingUsage)
                                .help("Usage syncs automatically · Click to sync now")
                                .accessibilityIdentifier("vapor.accounts.freshness")
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, VaporTheme.horizontalMargin)

            if store.connectionMode.isLocalLoopback {
                discoveryStatus
                    .padding(.horizontal, VaporTheme.horizontalMargin)
            }
            if accounts.isEmpty {
                emptyPoolView
                    .padding(.horizontal, VaporTheme.horizontalMargin)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(accounts.enumerated()), id: \.element.hostIdentity) { index, account in
                        // The last rows prefer to open their card upwards; the overlay layer
                        // flips it if it would not fit.
                        accountRow(account, detailAbove: index >= 3 && index >= accounts.count - 3)
                    }
                    InlineAddAccountSection(store: store, isExpanded: $store.isInlineAddExpanded)
                }
                .padding(.horizontal, VaporTheme.horizontalMargin)
            }
        }
        .task(id: accounts.map(\.hostIdentity)) { await store.loadClaudeEmails() }
        .task(id: hoveredAccount) {
            guard let hoveredAccount else { return shownDetail = nil }
            // A short rest before the first card; moving between rows then follows at once.
            if shownDetail == nil {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            shownDetail = hoveredAccount
        }
        .task(id: read) {
            if let read { await store.refreshTrailRunways(for: read.meters) }
        }
    }

    private func accountRow(_ account: AccountRecord, detailAbove: Bool) -> some View {
        let target = AccountActionTarget(row: account, origin: store.connectionMode, hosts: store.state.hosts)
        let hasUsage = account.usage?.fiveHour != nil || account.usage?.weekly != nil
        let login = store.connectionMode.isLocalLoopback ? store.trailRunways.nativeLogin(for: account, at: store.nowSecs) : nil
        let title = store.accountTitle(account)
        let usedUp = AccountPresentation.isUsedUp(account, now: store.nowSecs)
        let isSystemSource = AccountDisplayFormatter.isSystemLogin(account.label)

        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 7) {
                VaporProviderIcon(
                    provider: account.provider,
                    size: 12.5,
                    tint: VaporTheme.providerColor(account.provider)
                )
                .frame(width: 14, alignment: .center)

                HStack(spacing: 6) {
                    Text(title)
                        .font(VaporFont.regular(12))
                        .foregroundStyle(usedUp ? VaporTheme.inkMuted : VaporTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    readinessLabel(account.readiness, usedUp: usedUp, showsText: !hasUsage)

                    if account.activeSessions > 0 {
                        Text("\(account.activeSessions) active")
                            .font(VaporFont.regular(10.5))
                            .monospacedDigit()
                            .foregroundStyle(VaporTheme.inkSubtle)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if store.canQualifyAccount(account) {
                    Button(store.verifyingAccount == account.id ? "Verifying…" : "Verify harness") {
                        Task {
                            guard let current = target.current(in: store.state, mode: store.connectionMode) else { return }
                            await store.qualifyAccount(current)
                        }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
                    .disabled(store.verifyingAccount != nil || store.accountSyncOperation != nil)
                    .accessibilityIdentifier("vapor.account.verify.\(account.hostIdentity)")
                } else if account.usage?.earnedResetAvailable == true {
                    HStack(spacing: 6) {
                        if !detailed, let usage = account.usage, let window = usage.weekly ?? usage.fiveHour {
                            LiveClock(store: store) { now in
                                VaporMiniMeter(title: usage.weekly != nil ? "7d" : "5h", window: window, nowSecs: now)
                            }
                            .fixedSize()
                        }
                        Button("Claim reset") {
                            Task { await store.claimReset(target) }
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
                        .disabled(store.isBusy)
                        .fixedSize()
                    }
                } else if detailed, hasUsage {
                    EmptyView()
                } else if let usage = account.usage, hasUsage {
                    LiveClock(store: store) { now in
                        HStack(spacing: 9) {
                            if let fiveHour = usage.fiveHour {
                                VaporMiniMeter(title: "5h", window: fiveHour, nowSecs: now)
                            }
                            if let weekly = usage.weekly {
                                VaporMiniMeter(title: "7d", window: weekly, nowSecs: now)
                            }
                        }
                        .fixedSize()
                    }
                } else {
                    Button(store.isSyncingUsage ? "Syncing…" : "Sync usage") {
                        Task {
                            guard target.current(in: store.state, mode: store.connectionMode) != nil else { return }
                            await store.syncUsage(userInitiated: true, hostId: target.hostID)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(VaporFont.regular(10.5))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .disabled(store.isSyncingUsage)
                }

                VaporMenuTrigger(
                    id: "account.\(account.hostIdentity)",
                    coordinator: overlayCoordinator,
                    minWidth: 184,
                    maxWidth: 280,
                    alignment: .trailing,
                    accessibilityId: "vapor.account.menu.\(account.hostIdentity)",
                    items: {
                        var menuItems: [VaporMenuItem] = []
                        if account.readiness.isReady, !AccountAvailability.ordinaryQuotaExhausted(account, now: store.nowSecs),
                           DispatchBar.providers.contains(account.provider) {
                            menuItems.append(VaporMenuItem(id: "compose.\(account.hostIdentity)",
                                title: "New \(account.provider.displayName) session", subtitle: "Vapor picks an eligible harness.",
                                glyph: .play, action: {
                                    guard let current = target.current(in: store.state, mode: store.connectionMode),
                                          current.readiness.isReady else { return }
                                    store.selectedProvider = current.provider
                                    if store.connectionMode.isCloudRelay, let host = target.hostID { store.selectHost(host) }
                                    store.openMainWindow(pane: .newSession)
                                }))
                        }
                        let isWeeklyExhausted = (account.usage?.weekly?.used ?? 0) >= 9_800
                        if account.provider == .claude
                            && (store.localBrowserPath != nil || store.localClaudeResetPath != nil),
                           target.isLocal {
                            if store.localBrowserPath != nil && store.offersBrowserSetup(for: account) && (!detailed || openBrowserSettings == nil) {
                                menuItems.append(
                                    VaporMenuItem(
                                        id: "signin-reset.\(account.id)",
                                        title: "Sign in to claude.ai…",
                                        glyph: .key,
                                        action: {
                                            guard let current = target.current(in: store.state, mode: store.connectionMode) else { return }
                                            store.openBrowserSignIn(for: current, hostId: target.hostID)
                                        }
                                    )
                                )
                            }
                            if isWeeklyExhausted && account.usage?.earnedResetAvailable != true {
                                menuItems.append(
                                    VaporMenuItem(
                                        id: "check-reset.\(account.id)",
                                        title: "Check for reset",
                                        glyph: .refresh,
                                        action: {
                                            Task { await store.claimReset(target) }
                                        }
                                    )
                                )
                            }
                        } else if account.provider == .claude,
                                  isWeeklyExhausted,
                                  account.usage?.earnedResetAvailable != true {
                            if let (sibling, host) = store.state.resetSibling(for: account) {
                                let peer = AccountActionTarget(row: sibling, origin: store.connectionMode, hosts: store.state.hosts)
                                let hostName = host.name
                                let title = sibling.usage?.earnedResetAvailable == true
                                    ? "Claim reset via \(hostName)"
                                    : "Check reset via \(hostName)"
                                menuItems.append(
                                    VaporMenuItem(
                                        id: "sibling-reset.\(sibling.hostIdentity)",
                                        title: title,
                                        glyph: .refresh,
                                        action: {
                                            Task { await store.claimReset(target, via: peer) }
                                        }
                                    )
                                )
                            }
                        }
                        let pauseItem: VaporMenuItem = account.readiness.isHeld
                            ? VaporMenuItem(
                                id: "unhold.\(account.id)",
                                title: "Resume routing",
                                glyph: .play,
                                action: { Task { await store.updateRouting(target, hold: false) } }
                            )
                            : VaporMenuItem(
                                id: "hold.\(account.id)",
                                title: "Pause routing",
                                glyph: .pause,
                                action: { Task { await store.updateRouting(target, hold: true) } }
                            )
                        let removeItem = VaporMenuItem(
                            id: "remove.\(account.id)",
                            title: "Remove harness",
                            subtitle: isSystemSource ? "CLI" : nil,
                            glyph: .trash,
                            isDestructive: true,
                            isDividerBefore: true,
                            action: {
                                let isCurrent = store.harnessReplyCheck(.init(target: target, peer: nil))
                                Task {
                                    guard isCurrent(), let active = await store.removeAccount(target), isCurrent() else { return }
                                    pendingForceRemove = (target, active, isCurrent)
                                }
                            }
                        )
                        menuItems.append(pauseItem)
                        menuItems.append(removeItem)
                        return menuItems
                    }
                ) { isOpen, isHovered in
                    VaporGlyphIcon(glyph: .ellipsis, size: 14.5)
                        .foregroundStyle(isOpen || isHovered ? VaporTheme.ink : VaporTheme.inkMuted)
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                .fill(isOpen ? VaporTheme.tabActiveBg : (isHovered ? VaporTheme.rowHover : Color.clear))
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                }
                .fixedSize()
            }
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { hoveredAccount = account.hostIdentity }
                else if hoveredAccount == account.hostIdentity { hoveredAccount = nil }
            }
            // Drawn on the root overlay layer so no scroll view clips it and no pane covers it.
            .vaporHoverCard(
                id: "account.\(account.hostIdentity)",
                coordinator: overlayCoordinator,
                isPresented: !detailed && shownDetail == account.hostIdentity,
                prefersAbove: detailAbove
            ) {
                AccountHoverCard(account: account, title: title, plan: login?.plan, now: store.nowSecs)
            }

            if detailed {
                let groups = account.usage?.groups.count ?? 0
                let notes = [
                    login?.plan,
                    account.provider == .antigravity && groups > 0
                        ? (groups == 1 ? "1 quota group" : "\(groups) quota groups") : nil,
                    store.canQualifyAccount(account) ? "Verify this harness to allow new sessions."
                        : AccountAvailability.recovery(for: account, now: store.nowSecs)
                ].compactMap { $0 }
                if !notes.isEmpty {
                    Text(notes.joined(separator: " · "))
                        .font(VaporFont.regular(10.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 21)
                }
            }

            if detailed, let openBrowserSettings, store.offersBrowserSetup(for: account) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if case .running = store.browserStatus, store.localBrowserPath != nil {
                        Button("Sign in to claude.ai") {
                            guard let current = target.current(in: store.state, mode: store.connectionMode) else { return }
                            store.openBrowserSignIn(for: current, hostId: target.hostID)
                        }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                            .accessibilityIdentifier("vapor.account.webSignIn." + account.id)
                    } else {
                        Button("Set up Vapor Browser", action: openBrowserSettings)
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                            .accessibilityIdentifier("vapor.account.browserSetup." + account.id)
                    }
                    Text("Optional for Claude reset checks.")
                        .font(VaporFont.regular(10.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, 21)
            }

            if detailed, let usage = account.usage, hasUsage {
                LiveClock(store: store) { now in
                    VStack(alignment: .leading, spacing: 6) {
                        if let fiveHour = usage.fiveHour {
                            VaporPrecisionMeter(title: "5h", window: fiveHour, nowSecs: now)
                        }
                        if let weekly = usage.weekly {
                            VaporPrecisionMeter(title: "7d", window: weekly, nowSecs: now)
                        }
                        if store.connectionMode.isLocalLoopback {
                            let estimate = store.trailRunways.description(for: account, at: now)
                            Text(estimate.map { "Trail · " + $0 } ?? "Trail estimate unavailable")
                                .font(VaporFont.regular(10.5))
                                .foregroundStyle(VaporTheme.inkMuted)
                                .fixedSize(horizontal: false, vertical: true)
                                .help("Trail uses recent local meter readings. The estimate refreshes when usage changes while Harnesses is open.")
                        }
                    }
                    .padding(.leading, 21)
                    .padding(.trailing, 34)
                    .padding(.top, 1)
                    .padding(.bottom, 6)
                }
            }

            if let pending = pendingForceRemove, pending.target.matches(account), pending.isCurrent() {
                HStack(spacing: 8) {
                    Text("\(pending.activeSessions) active lease\(pending.activeSessions == 1 ? "" : "s"). Force remove?")
                        .font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.err)
                    Spacer()
                    Button("Cancel") {
                        pendingForceRemove = nil
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    Button("Force remove") {
                        pendingForceRemove = nil
                        Task {
                            guard pending.isCurrent() else { return }
                            _ = await store.removeAccount(pending.target, force: true)
                        }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .destructive, compact: true))
                }
                .padding(.leading, 21)
                .padding(.vertical, 2)
            }
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.account.row.\(account.id)")
    }

    /// Status dot, plus a word when the row has no usage meters to say the same thing.
    private func readinessLabel(_ readiness: AccountReadiness, usedUp: Bool, showsText: Bool = true) -> some View {
        var color: Color = switch readiness {
        case .ready: VaporTheme.ok
        case .limited: VaporTheme.warn
        case .held: VaporTheme.inkSubtle
        case .signedOut: VaporTheme.err
        case .unknown: VaporTheme.inkSubtle
        }
        if usedUp, !readiness.isHeld, readiness != .signedOut { color = VaporTheme.err }
        let dot = color

        func labelText(_ now: UInt64) -> String? {
            switch readiness {
            case .ready:
                return nil
            case .limited(let resetsAtSecs, _):
                if let resetsAtSecs {
                    return DurationFormatter.formatResetCountdown(resetsAtSecs: resetsAtSecs, nowSecs: now)
                }
                return "limited"
            case .held:
                return "paused"
            case .signedOut:
                return "signed out"
            case .unknown:
                return "unverified"
            }
        }

        return HStack(spacing: 4) {
            Circle()
                .fill(dot)
                .frame(width: 5, height: 5)
            if showsText || readiness.isHeld || readiness == .signedOut {
                LiveClock(store: store) { now in
                    if let text = labelText(now) {
                        Text(text)
                            .font(VaporFont.regular(10.5))
                            .monospacedDigit()
                            .foregroundStyle(dot)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var discoveryStatus: some View {
        if let update = store.daemonUpdateMessage {
            HStack(alignment: .top, spacing: 8) {
                Text(update)
                    .font(VaporFont.regular(11))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                if let version = store.daemonVersion, store.daemonCapabilities.needsUpdate {
                    Button("Update daemon") { store.installLocalDaemon(updating: version) }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
            }
            .padding(.bottom, 5)
        }
        if let receipt = store.accountInventory {
            VStack(alignment: .leading, spacing: 3) {
                Text(receipt.summary)
                ForEach(receipt.recoveryNotes, id: \.self) { note in Text(note) }
            }
            .font(VaporFont.regular(10.5))
            .foregroundStyle(VaporTheme.inkMuted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
            .accessibilityIdentifier("vapor.accounts.discoveryResult")
        }
    }

    private var emptyPoolView: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !store.isInlineAddExpanded {
                Text(store.connectionMode.isLocalLoopback
                     ? "Find Claude Code, Codex, and Antigravity logins on this Mac."
                     : "Add harnesses on the Mac that owns them. Copy a setup command to run there.")
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    if store.connectionMode.isLocalLoopback {
                        Button(store.accountSyncOperation == nil ? "Sync harnesses" : "Syncing harnesses…") {
                            Task { await store.importLocalAccounts() }
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .disabled(store.accountSyncOperation != nil || store.verifyingAccount != nil)
                        .accessibilityIdentifier("vapor.accounts.syncLocal")
                    }

                    Button("Add harness") {
                        store.isInlineAddExpanded = true
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
            } else {
                InlineAddAccountSection(store: store, isExpanded: $store.isInlineAddExpanded)
            }
        }
        .padding(.vertical, 6)
    }
}

/// Compact card shown while the pointer rests on an account: who it is, every quota
/// window in words, and why it is or is not taking work.
struct AccountHoverCard: View {
    let account: AccountRecord
    let title: String
    let plan: String?
    let now: UInt64

    var body: some View {
        let nickname = AccountDisplayFormatter.cleanLabel(account.label)
        let repeats = nickname == title || nickname == account.provider.displayName
        let heading = [account.provider.displayName, repeats ? nil : nickname, plan]
            .compactMap { $0 }.joined(separator: " · ")
        let status: String = if account.readiness.isReady {
            AccountPresentation.isUsedUp(account, now: now) ? "No new sessions until it resets." : "Ready for new sessions."
        } else {
            AccountAvailability.recovery(for: account, now: now) ?? "Not taking new sessions."
        }

        VStack(alignment: .leading, spacing: 4) {
            Text(title).foregroundStyle(VaporTheme.ink)
            Text(heading).foregroundStyle(VaporTheme.inkSubtle)
            if let usage = account.usage {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                    ForEach(AccountPresentation.lines(for: usage, now: now)) { line in
                        GridRow {
                            Text(line.label).foregroundStyle(VaporTheme.inkMuted)
                            Text(line.value).foregroundStyle(line.exhausted ? VaporTheme.err : VaporTheme.ink)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            Text(status).foregroundStyle(VaporTheme.inkMuted)
        }
        .font(VaporFont.regular(10.5))
        .monospacedDigit()
        .lineLimit(2)
        .padding(9)
        .frame(width: 270, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(VaporTheme.fieldBg))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(VaporTheme.rule, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
    }
}
