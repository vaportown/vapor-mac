// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UIKit
import VaporMacCore
import VaporUI

struct IOSPoolView: View {
    let store: IOSPoolStore
    private struct AccountNotice: Identifiable {
        let id = UUID()
        let target: CompanionAccountTarget
        let outcome: IOSPoolStore.AccountOutcome
    }
    @State private var notice: AccountNotice?

    var body: some View {
        let accounts = store.state.filteredAccounts
        let choices = store.macChoices
        let canProbe = choices.permits(store.state.selectedHostId)
        VStack(spacing: 0) {
            IOSHeader("Pool") {
                if canProbe {
                    let refresh = VaporActionLabel(.refresh, at: .compactToolbar, target: "quotas",
                                                   disabledReason: store.isBusy ? "Wait for the current request to finish." : nil)
                    if let glyph = refresh.glyph {
                        IOSIconButton(glyph: glyph, label: refresh.name) { Task { await store.probeNow() } }
                            .disabled(!refresh.isEnabled)
                            .accessibilityHint(refresh.hint)
                    } else {
                        refresh.button { Task { await store.probeNow() } }.buttonStyle(.ios(.ghost))
                    }
                }
            }
            VStack(spacing: 0) {
                if store.state.hosts.count > 1 && !choices.hosts.isEmpty {
                    VaporHostFilterBar(hosts: choices.hosts, selectedHostId: store.state.selectedHostId,
                                       showsAvailability: choices.isCurrent) {
                        store.selectHost($0)
                    }
                }
                if store.state.subscriptionRequired && !accounts.isEmpty {
                    IOSAccessBanner()
                    .padding(.horizontal, IOSMetric.gutter)
                    .padding(.vertical, 8)
                }

                if accounts.isEmpty {
                    IOSListPlaceholder(store: store, state: .init(state: store.state, list: .pool))
                } else {
                    VaporSmoothScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(accounts, id: \.hostIdentity) { account in
                                accountRow(account)
                            }
                        }.padding(IOSMetric.gutter)
                    }
                    .background(VaporTheme.panelBg)
                    .refreshable {
                        if canProbe { await store.probeNow() }
                        else { store.refreshAll() }
                    }
                }
            }
            .background(VaporTheme.panelBg)
        }
        .background(VaporTheme.panelBg)
        .onChange(of: store.accountVisit) { notice = nil }
        .alert(item: $notice) { item in
            switch item.outcome {
            case .unavailable:
                Alert(title: Text("Couldn’t confirm the change"),
                      message: Text("Refresh usage on this Mac before trying again."))
            case .review(let page):
                Alert(title: Text("Open usage page?"), message: Text(verbatim: page.absoluteString),
                      primaryButton: .default(Text("Open in browser")) {
                          guard !store.isPreview, item.target.current(in: store.state, visit: store.accountVisit) != nil else { return }
                          UIApplication.shared.open(page)
                      }, secondaryButton: .cancel())
            }
        }
    }

    private func request(_ action: CompanionAccountTarget.Action, for target: CompanionAccountTarget) {
        Task {
            if let outcome = await store.performAccount(action, target: target),
               target.current(in: store.state, visit: store.accountVisit) != nil {
                notice = AccountNotice(target: target, outcome: outcome)
            }
        }
    }

    private func accountRow(_ account: AccountRecord) -> some View {
        let target = CompanionAccountTarget(account, state: store.state, visit: store.accountVisit)
        let owner = store.macChoices.host(account.hostId ?? account.pinnedHost)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                VaporProviderBadge(provider: account.provider)

                VStack(alignment: .leading, spacing: 2) {
                    Text(account.label)
                        .font(IOSType.headline)
                        .foregroundStyle(VaporTheme.ink)
                        .lineLimit(1)

                    if store.state.selectedHostId == nil {
                        Text(owner?.name ?? "Mac unavailable")
                            .font(IOSType.meta)
                            .foregroundStyle(VaporTheme.inkMuted)
                    }
                    HStack(spacing: 8) {
                        if target != nil {
                            VaporReadinessBadge(readiness: account.readiness)
                        } else if store.state.hasCurrentHosts && owner?.online == false {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Offline")
                                Text("Reconnect this Mac to make changes.")
                            }
                            .font(IOSType.meta)
                            .foregroundStyle(VaporTheme.inkMuted)
                        } else {
                            Text("Unavailable")
                                .font(IOSType.meta)
                                .foregroundStyle(VaporTheme.inkMuted)
                        }
                        if target != nil && account.activeSessions > 0 {
                            Text("· \(account.activeSessions) active")
                                .font(IOSType.meta)
                                .monospacedDigit()
                                .foregroundStyle(VaporTheme.inkMuted)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let target {
                    if account.usage?.earnedResetAvailable == true {
                        Button("Claim reset") { request(.claimReset, for: target) }
                            .buttonStyle(IOSButtonStyle(variant: .primary, compact: true))
                            .disabled(store.isBusy)
                    }

                    Button(account.readiness.isHeld ? "Unhold" : "Hold") {
                        request(account.readiness.isHeld ? .unhold : .hold, for: target)
                    }
                    .buttonStyle(.ios(.ghost, compact: true))
                    .disabled(store.isBusy)
                    .accessibilityIdentifier("ios.harness." + account.hostIdentity)
                }
            }

            if let usage = account.usage, (usage.fiveHour != nil || usage.weekly != nil) {
                VStack(spacing: 6) {
                    if let fiveHour = usage.fiveHour {
                        VaporQuotaBar(title: "5h", window: fiveHour, nowSecs: store.nowSecs)
                    }
                    if let weekly = usage.weekly {
                        VaporQuotaBar(title: "7d", window: weekly, nowSecs: store.nowSecs)
                    }
                }
                .padding(.leading, 38)
            }
        }
        .padding(.vertical, 6)
    }
}
