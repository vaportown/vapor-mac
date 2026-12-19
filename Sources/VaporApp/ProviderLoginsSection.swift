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

    /// A direct connection can manage legacy local profiles without a host list.
    /// An offline owner may use a verified peer, never its own cached availability.
    func canUseHost(in state: PoolState) -> Bool {
        guard !state.subscriptionRequired, destination != nil else { return false }
        if !origin.isCloudRelay, state.hosts.isEmpty { return true }
        return state.uniqueHost(hostID)?.online == true
    }

    func unavailableReason(in state: PoolState) -> String? {
        guard state.hasCurrentHosts else { return "Awaiting connection" }
        guard current(in: state, mode: origin) != nil else { return "Login unavailable" }
        if canUseHost(in: state) { return nil }
        return state.uniqueHost(hostID)?.online == false ? "Mac offline" : "Mac unavailable"
    }

    func matches(_ account: AccountRecord) -> Bool {
        SessionIdentity.same(account.id, row.id) && account.provider == row.provider
            && SessionIdentity.same(account.hostId, row.hostId)
            && SessionIdentity.same(account.pinnedHost, row.pinnedHost)
            && SessionIdentity.same(account.configDir, row.configDir)
            && account.isPreviousLogin == row.isPreviousLogin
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
            guard let host = uniqueHost(id), host.online,
                  accounts.filter({ SessionIdentity.same($0.hostId ?? $0.pinnedHost, id)
                      && SessionIdentity.same($0.id, account.id) }).count == 1 else { continue }
            if candidate.usage?.earnedResetAvailable == true { return (candidate, host) }
            if fallback == nil { fallback = (candidate, host) }
        }
        return fallback
    }
}

/// The panel, Settings, and snapshots use the same menu. Only live views run commands.
@MainActor
enum HarnessMenu {
    enum Action {
        case compose
        case signIn
        case browserSettings
        case activateSlot
        case renewSignIn
        case reset(via: AccountActionTarget?)
        case routing(hold: Bool)
        case remove
    }

    static func hasCommands(_ target: AccountActionTarget, in state: PoolState) -> Bool {
        guard !target.row.isPreviousLogin else { return false }
        return target.canUseHost(in: state) || (needsResetCheck(target.row) && state.resetSibling(for: target.row) != nil)
    }

    static func browserRunning(_ store: PoolStore) -> Bool {
        if case .running = store.browserStatus { return store.localBrowserPath != nil }
        return false
    }

    private static func needsResetCheck(_ account: AccountRecord) -> Bool {
        account.provider == .claude && (account.usage?.weekly?.used ?? 0) >= 9_800 && account.usage?.earnedResetAvailable != true
    }

    static func items(
        for target: AccountActionTarget, in store: PoolStore, showsBrowserSettings: Bool = false,
        showsResetButton: Bool = false, perform: @escaping @MainActor (Action) -> Void
    ) -> [VaporMenuItem] {
        guard let account = target.current(in: store.state, mode: store.connectionMode),
              !account.isPreviousLogin else { return [] }
        let available = target.canUseHost(in: store.state)
        var items: [VaporMenuItem] = []
        if available, AccountAvailability.isReady(account, now: store.nowSecs), DispatchBar.providers.contains(account.provider) {
            items.append(VaporMenuItem(
                id: "compose.\(account.hostIdentity)", title: "Use any \(account.provider.displayName) login",
                glyph: .edit, action: { perform(.compose) }
            ))
        }

        if available, !showsBrowserSettings, !showsResetButton,
           account.usage?.earnedResetAvailable == true, !store.isBusy {
            items.append(VaporMenuItem(id: "claim-reset.\(account.id)", title: "Claim reset", glyph: .refresh,
                action: {
                    guard !store.isBusy, let current = target.current(in: store.state, mode: store.connectionMode),
                          current.usage?.earnedResetAvailable == true else { return }
                    perform(.reset(via: nil))
                }))
        }
        if available, account.provider == .antigravity, target.isLocal,
           account.exclusiveSlot?.state == .parked, !store.isBusy {
            items.append(VaporMenuItem(
                id: "activate.\(account.id)", title: "Switch active login",
                glyph: .play, action: { perform(.activateSlot) }
            ))
        }
        // With no reading, Settings keeps the setup step in the row.
        let isAntigravity = account.provider == .antigravity
        if available, store.offersBrowserSetup(for: account), !showsBrowserSettings || account.usage != nil {
            if showsBrowserSettings && !browserRunning(store) {
                items.append(VaporMenuItem(
                    id: "browser-reset.\(account.id)", title: "Set up Vapor Browser",
                    detail: isAntigravity ? "For Antigravity switching" : "For Claude resets and renewals",
                    glyph: .gear, action: { perform(.browserSettings) }
                ))
            } else if store.localBrowserPath != nil {
                items.append(VaporMenuItem(
                    id: "signin-reset.\(account.id)", title: isAntigravity ? "Sign in to Google…" : "Sign in to claude.ai…", glyph: .key, action: { perform(.signIn) }
                ))
            }
        }
        if available, target.isLocal, account.needsClaudeRenewal(at: store.nowSecs), !store.isBusy {
            items.append(VaporMenuItem(
                id: "renew.\(account.id)", title: "Renew sign-in",
                glyph: .refresh, action: { perform(.renewSignIn) }
            ))
        }

        let checkReset = needsResetCheck(account)
        if available, account.provider == .claude, target.isLocal, store.localBrowserPath != nil || store.localClaudeResetPath != nil {
            if checkReset {
                items.append(VaporMenuItem(
                    id: "check-reset.\(account.id)", title: "Check for reset", glyph: .refresh,
                    action: { perform(.reset(via: nil)) }
                ))
            }
        } else if checkReset, let (sibling, host) = store.state.resetSibling(for: account) {
            let peer = AccountActionTarget(row: sibling, origin: store.connectionMode, hosts: store.state.hosts)
            let title = sibling.usage?.earnedResetAvailable == true ? "Claim reset via \(host.name)" : "Check reset via \(host.name)"
            items.append(VaporMenuItem(
                id: "sibling-reset.\(sibling.hostIdentity)", title: title, glyph: .refresh,
                action: { perform(.reset(via: peer)) }
            ))
        }

        guard available else { return items }
        let held = account.readiness.isHeld
        items.append(VaporMenuItem(
            id: held ? "unhold.\(account.id)" : "hold.\(account.id)", title: held ? "Resume routing" : "Pause routing",
            glyph: held ? .play : .pause, action: { perform(.routing(hold: !held)) }
        ))
        items.append(VaporMenuItem(
            id: "remove.\(account.id)", title: "Remove login",
            subtitle: AccountDisplayFormatter.isSystemLogin(account.label) ? "CLI" : nil,
            glyph: .trash, isDestructive: true, isDividerBefore: true, action: { perform(.remove) }
        ))
        return items
    }
}

/// Provider logins in Settings and the menu bar.
struct ProviderLoginsSection: View {
    let store: PoolStore
    let overlayCoordinator: VaporOverlayCoordinator
    /// Settings includes reset dates and local estimates. The menu shows dates on hover.
    var detailed = false
    var openBrowserSettings: (() -> Void)?

    var setupOffersFirstHarness: Bool {
        guard !detailed, !store.isInlineAddExpanded, store.accountPresentation.filteredAccounts.isEmpty,
              let checklist = store.setupChecklist, store.showsSetup(checklist) else { return false }
        return checklist.next == .harness && checklist.harnesses == .observed(enrolled: 0, ready: 0)
    }

    var body: some View {
        ProviderLoginRows(store: store, overlayCoordinator: overlayCoordinator, detailed: detailed,
                          openBrowserSettings: openBrowserSettings, setupOffersFirstHarness: setupOffersFirstHarness)
    }
}

/// Compute the time-dependent text and meters before building the login's
/// controls. Fresh, compact rows omit reading age. A reset, loss of freshness
/// or expiring sign-in can still change the row at the exact second.
struct LoginReading: Equatable {
    let reading: AccountReading
    let title: String
    let plan: String?
    let expiryLabel: String?
    let detailTime: UInt64?

    @MainActor init(_ account: AccountRecord, store: PoolStore, detailed: Bool, now: UInt64) {
        let state = store.accountPresentation
        let target = AccountActionTarget(row: account, origin: store.connectionMode, hosts: state.hosts)
        reading = AccountReading(account, now: now, unavailable: target.unavailableReason(in: state))
        title = store.accountTitle(account, at: now)
        plan = target.isLocal ? store.trailRunways.nativeLogin(for: account, at: now)?.plan : nil
        detailTime = detailed ? now : nil
        expiryLabel = {
            guard account.provider == .claude, let expires = account.claudeLoginExpiresAtSecs else { return nil }
            if expires <= now { return "Sign-in expired" }
            let remaining = expires - now
            guard account.needsClaudeRenewal(at: now) else { return nil }
            let days = 1 + (remaining - 1) / 86_400
            return "Sign-in expires in \(days)d"
        }()
    }

    var age: String? { detailTime != nil || !reading.fresh ? reading.age : nil }

    static func == (left: Self, right: Self) -> Bool {
        left.reading.status == right.reading.status && left.reading.fresh == right.reading.fresh
            && left.age == right.age && left.reading.meters == right.reading.meters
            && left.title == right.title && left.plan == right.plan && left.expiryLabel == right.expiryLabel
            && left.detailTime == right.detailTime
    }
}

private struct LoginClock<Content: View>: View {
    let account: AccountRecord
    let store: PoolStore
    let detailed: Bool
    let render: (LoginReading) -> Content

    private struct Row: View {
        let value: LoginReading
        let render: (LoginReading) -> Content

        var body: some View { render(value) }
    }

    var body: some View {
        LiveClock(store: store) { now in
            Row(value: LoginReading(account, store: store, detailed: detailed, now: now), render: render)
        }
    }
}

/// Setup watches the clock and the whole pool. Only changes to the resulting
/// setup step should rebuild every login in the menu.
private struct ProviderLoginRows: View {
    @Bindable var store: PoolStore
    let overlayCoordinator: VaporOverlayCoordinator
    let detailed: Bool
    let openBrowserSettings: (() -> Void)?
    let setupOffersFirstHarness: Bool

    private struct RunwayRead: Equatable {
        let endpoint: DaemonEndpoint
        let meters: Set<TrailRunways.Meter>
        let discovery: Int
    }
    @State private var pendingForceRemove: (target: AccountActionTarget, activeSessions: UInt32,
                                            isCurrent: @MainActor () -> Bool)?
    @State private var hoveredAccount: String?
    @State private var shownDetail: String?

    var body: some View {
        if setupOffersFirstHarness && store.accountPresentation.filteredAccounts.isEmpty {
            // Setup owns discovery and enrollment. Keep its result, recovery
            // instructions, and any daemon update visible below it.
            discoveryStatus.padding(.horizontal, VaporTheme.horizontalMargin)
        } else {
            harnesses
        }
    }

    @ViewBuilder
    private var harnesses: some View {
        let accounts = AccountReading.grouped(store.accountPresentation.filteredAccounts)
        let read: RunwayRead? = if (detailed || accounts.contains(where: { $0.provider == .antigravity || $0.provider == .codex })), case .local(let endpoint) = store.connectionMode, endpoint.isLocalLoopback {
            RunwayRead(endpoint: endpoint, meters: TrailRunways.meters(in: accounts), discovery: store.accountDiscoveryRevision)
        } else { nil }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Provider logins")
                    .font(VaporFont.bold(13))
                    .foregroundStyle(VaporTheme.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, VaporTheme.horizontalMargin)
            .padding(.vertical, 6)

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
                        VaporHairline()
                        LoginClock(account: account, store: store, detailed: detailed) { timed in
                            accountRow(account, timed: timed, detailAbove: index >= 3 && index >= accounts.count - 3)
                        }
                    }
                    if !setupOffersFirstHarness {
                        VaporHairline()
                        InlineAddAccountSection(store: store, isExpanded: $store.isInlineAddExpanded)
                    }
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
        .onChange(of: MacHostFilter(store.accountPresentation)) { _, _ in
            if overlayCoordinator.activeMenu?.id.hasPrefix("account.") == true { overlayCoordinator.dismiss() }
        }
        .task(id: read) {
            if let read { await store.refreshTrailRunways(for: read.meters) }
        }
    }

    private func perform(_ action: HarnessMenu.Action, on target: AccountActionTarget) {
        switch action {
        case .compose:
            store.onNavigate?(.compose(target))
        case .signIn:
            guard let current = target.current(in: store.state, mode: store.connectionMode) else { return }
            store.openBrowserSignIn(for: current, hostId: target.hostID)
        case .browserSettings:
            openBrowserSettings?()
        case .activateSlot:
            Task { await store.activateAccountSlot(target) }
        case .renewSignIn:
            Task { await store.renewClaudeSignIn(target) }
        case .reset(let peer):
            Task { await store.claimReset(target, via: peer) }
        case .routing(let hold):
            Task { await store.updateRouting(target, hold: hold) }
        case .remove:
            let isCurrent = store.harnessReplyCheck(.init(target: target, peer: nil))
            Task {
                guard isCurrent(), let active = await store.removeAccount(target), isCurrent() else { return }
                pendingForceRemove = (target, active, isCurrent)
            }
        }
    }

    private func accountRow(_ account: AccountRecord, timed: LoginReading, detailAbove: Bool) -> some View {
        let state = store.accountPresentation
        let target = AccountActionTarget(row: account, origin: store.connectionMode, hosts: state.hosts)
        let host = target.isLocal ? "This Mac" : state.uniqueHost(target.hostID)?.name ?? "Remote Mac"
        let unavailable = target.unavailableReason(in: state)
        let available = unavailable == nil && !account.isPreviousLogin
        let reading = timed.reading
        let title = timed.title
        let displayTitle = title != account.provider.displayName && !title.isEmpty ? title : nil
        let verify = available && store.canQualifyAccount(account)

        return VStack(alignment: .leading, spacing: detailed ? 6 : 4) {
            HStack(spacing: 8) {
                let name = HStack(spacing: 6) {
                    VaporProviderIcon(provider: account.provider, size: 15, tint: VaporTheme.providerColor(account.provider))
                        .accessibilityHidden(true)
                    Text(account.provider.displayName).font(VaporFont.bold(13))
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        name
                        if let displayTitle { Text(displayTitle) }
                    }
                    .fixedSize()
                    VStack(alignment: .leading, spacing: 3) {
                        name
                        if let displayTitle { Text(displayTitle) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .font(VaporFont.regular(12.5))
                .foregroundStyle(VaporTheme.ink)
                Spacer(minLength: 0)
                if !account.isPreviousLogin {
                    manage(target, title: title, enabled: available || (state.uniqueHost(target.hostID)?.online == false
                        && HarnessMenu.hasCommands(target, in: state) && target.current(in: state, mode: store.connectionMode) != nil))
                }
            }

            let groups = account.isPreviousLogin ? 0 : account.usage?.groups.count ?? 0
            let groupLabel = detailed && groups > 0 ? "\(groups) quota group\(groups == 1 ? "" : "s")" : nil
            let slotLabel: String? = switch account.exclusiveSlot?.state {
            case .active: "Active slot"
            case .parked: "Parked"
            case .switching: "Switching"
            case nil: nil
            }
            let origin = [slotLabel, timed.expiryLabel, timed.plan, groupLabel, target.isLocal ? nil : host,
                          timed.age].compactMap { $0 }.joined(separator: " · ")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text(reading.status).foregroundStyle(VaporTheme.ink).fixedSize()
                    Spacer(minLength: 0)
                    Text(origin).fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(reading.status).foregroundStyle(VaporTheme.ink)
                    if !origin.isEmpty { Text(origin) }
                }
            }
            .font(VaporFont.regular(11.5))
            .fixedSize(horizontal: false, vertical: true)
            .help("Usage comes from \(account.provider.displayName) on \(host). Reset times use your Mac’s time zone.")

            AccountMeters(reading, detailed: detailed)
                .equatable()
                .contentShape(Rectangle())
                .onHover { inside in
                    guard !detailed else { return }
                    if inside { hoveredAccount = account.hostIdentity }
                    else if hoveredAccount == account.hostIdentity { hoveredAccount = nil }
                }
                .vaporHoverCard(
                    id: "account.\(account.hostIdentity)", coordinator: overlayCoordinator,
                    isPresented: !detailed && shownDetail == account.hostIdentity, prefersAbove: detailAbove
                ) {
                    // The overlay can outlive the pointer entering a row. Recheck its
                    // login and availability when the host publishes a new snapshot.
                    LiveClock(store: store) { tick in
                        if let row = target.current(in: store.state, mode: store.connectionMode) {
                            AccountHoverCard(account: row, title: store.accountTitle(row, at: tick), plan: timed.plan, now: tick,
                                             unavailable: target.unavailableReason(in: store.state))
                        }
                    }
                }

            if let now = timed.detailTime, target.isLocal, reading.fresh,
               let estimate = store.trailRunways.description(for: account, at: now) {
                Text("Trail estimate · \(estimate)")
                    .help("Trail estimates time left from recent usage readings on this Mac.")
            }
            if let now = timed.detailTime, available, !verify, !account.readiness.isReady, !account.readiness.isHeld,
               !AccountAvailability.ordinaryQuotaExhausted(account, now: now),
               let guidance = AccountAvailability.recovery(for: account, now: now) {
                Text(guidance).font(VaporFont.reading(11.5))
            }
            if verify {
                Button(store.verifyingAccount == account.id ? "Verifying…" : "Verify login") {
                    Task {
                        guard let current = target.current(in: store.state, mode: store.connectionMode) else { return }
                        await store.qualifyAccount(current)
                    }
                }
                .buttonStyle(VaporActionButtonStyle(variant: .accent))
                .help("Verify this work login before starting another session.")
                .disabled(store.verifyingAccount != nil || store.accountSyncOperation != nil)
                .accessibilityIdentifier("vapor.account.verify.\(account.hostIdentity)")
            } else if detailed, available, account.usage?.earnedResetAvailable == true {
                Button("Claim reset") {
                    Task { await store.claimReset(target) }
                }
                    .buttonStyle(VaporActionButtonStyle(variant: .accent))
                    .disabled(store.isBusy)
                    .help("Ask \(account.provider.displayName) to apply the earned reset for this login.")
            }
            if detailed, !account.isPreviousLogin {
                Text(account.id)
                    .font(VaporFont.code(10.5))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .textSelection(.enabled)
            }
            if available, detailed, account.usage == nil, let openBrowserSettings, store.offersBrowserSetup(for: account) {
                let isAntigravity = account.provider == .antigravity
                VStack(alignment: .leading, spacing: 4) {
                    if HarnessMenu.browserRunning(store) {
                        Button(isAntigravity ? "Sign in to Google" : "Sign in to claude.ai") {
                            guard let current = target.current(in: store.state, mode: store.connectionMode) else { return }
                            store.openBrowserSignIn(for: current, hostId: target.hostID)
                        }
                        .accessibilityIdentifier("vapor.account.webSignIn." + account.id)
                    } else {
                        Button("Set up Vapor Browser", action: openBrowserSettings)
                            .accessibilityIdentifier("vapor.account.browserSetup." + account.id)
                    }
                    Text(isAntigravity ? "Required for switching Antigravity logins." : "Optional for Claude reset checks and sign-in renewal.")
                        .font(VaporFont.reading(11.5))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(VaporActionButtonStyle())
            }
            if let pending = pendingForceRemove, pending.target.matches(account), pending.isCurrent() {
                Text("\(pending.activeSessions) active session\(pending.activeSessions == 1 ? "" : "s"). Force remove?").font(VaporFont.reading(11.5))
                    .foregroundStyle(VaporTheme.err)
                HStack(spacing: 8) {
                    Button("Cancel") { pendingForceRemove = nil }
                        .buttonStyle(VaporActionButtonStyle())
                    Button("Force remove") {
                        pendingForceRemove = nil
                        Task {
                            guard pending.isCurrent() else { return }
                            _ = await store.removeAccount(pending.target, force: true)
                        }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .destructive))
                }
            }
        }
        .font(VaporFont.regular(11.5))
        .foregroundStyle(VaporTheme.inkMuted)
        .padding(.vertical, detailed ? 12 : 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.account.row.\(account.id)")
    }

    private func manage(_ target: AccountActionTarget, title: String, enabled: Bool) -> some View {
        let key = target.row.hostIdentity
        return VaporMenuTrigger(
            id: "account.\(key)", coordinator: overlayCoordinator,
            minWidth: 184, maxWidth: 280, alignment: .trailing,
            accessibilityId: "vapor.account.menu.\(key)",
            items: {
                guard store.state.hasCurrentHosts else { return [] }
                let generation = store.connectionGeneration
                return HarnessMenu.items(for: target, in: store, showsBrowserSettings: detailed && openBrowserSettings != nil,
                                         showsResetButton: detailed) {
                    guard store.connectionGeneration == generation else { return }
                    perform($0, on: target)
                }
            }
        ) { isOpen, isHovered in
            HStack(spacing: 4) {
                Text("Manage").font(VaporFont.regular(12))
                VaporGlyphIcon(glyph: .chevronDown, size: 14)
            }
            .foregroundStyle(enabled ? VaporTheme.ink : VaporTheme.inactiveInk)
            .padding(.horizontal, 8)
            .frame(minHeight: 28)
            .background(isOpen || isHovered ? VaporTheme.rowHover : VaporTheme.calloutBg, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .fixedSize()
        .accessibilityLabel("Manage \(title)")
        .help(enabled ? "Show actions for \(title)." : "Connect to this Mac to manage the login.")
        .disabled(!enabled)
    }

    @ViewBuilder
    private var discoveryStatus: some View {
        if let update = store.daemonUpdateMessage {
            HStack(alignment: .top, spacing: 8) {
                Text(update)
                    .font(VaporFont.reading(11))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                if let version = store.daemonVersion, store.daemonCapabilities.needsUpdate {
                    Button("Update daemon") { store.installLocalDaemon(updating: version) }
                        .buttonStyle(VaporActionButtonStyle())
                }
            }
            .padding(.bottom, 5)
        }
        if let receipt = store.accountInventory {
            VStack(alignment: .leading, spacing: 3) {
                Text(receipt.summary)
                ForEach(receipt.recoveryNotes, id: \.self) { note in Text(note) }
            }
            .font(VaporFont.reading(10.5))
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
                     ? store.loginDiscoveryDetail
                     : "Copy a setup command to run on the Mac that owns these logins.")
                    .font(VaporFont.reading(12))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    if store.connectionMode.isLocalLoopback {
                        Button(store.findLoginsLabel) {
                            Task { await store.importLocalAccounts() }
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                        .disabled(!store.canFindLogins)
                        .accessibilityIdentifier("vapor.accounts.syncLocal")
                    }

                    Button(HarnessSetupInventory.addAction) {
                        store.isInlineAddExpanded = true
                    }
                    .buttonStyle(VaporActionButtonStyle())
                    .accessibilityIdentifier("vapor.accounts.inlineAdd")
                }
            } else {
                InlineAddAccountSection(store: store, isExpanded: $store.isInlineAddExpanded)
            }
        }
        .padding(.vertical, 6)
    }
}

struct AccountHoverCard: View {
    let account: AccountRecord
    let title: String
    let plan: String?
    let now: UInt64

    var unavailable: String?

    var body: some View {
        let reading = AccountReading(account, now: now, unavailable: unavailable)
        let heading = [account.provider.displayName, plan].compactMap { $0 }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: 6) {
            Text(heading).font(VaporFont.bold(12))
            if title != account.provider.displayName { Text(title) }
            Text(reading.status).foregroundStyle(VaporTheme.inkMuted)
            AccountMeters(reading, detailed: true)
            if let age = reading.age { Text(age).foregroundStyle(VaporTheme.inkMuted) }
        }
        .font(VaporFont.regular(11.5))
        .foregroundStyle(VaporTheme.ink)
        .padding(10)
        .frame(width: 270, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(VaporTheme.fieldBg))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(VaporTheme.rule, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
    }
}
