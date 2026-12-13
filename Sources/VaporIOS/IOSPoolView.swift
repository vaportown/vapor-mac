// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UIKit
import VaporMacCore
import VaporUI

struct IOSPoolView: View {
    let store: IOSPoolStore

    var body: some View {
        let accounts = store.state.filteredAccounts
        let canProbe = CompanionListPlaceholder.hasOnlineMac(state: store.state, selectedHostId: store.state.selectedHostId)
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
                if store.state.hosts.count > 1 {
                    VaporHostFilterBar(hosts: store.state.hosts, selectedHostId: store.state.selectedHostId) {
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
    }

    private func accountRow(_ account: AccountRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                VaporProviderBadge(provider: account.provider)

                VStack(alignment: .leading, spacing: 2) {
                    Text(account.label)
                        .font(IOSType.headline)
                        .foregroundStyle(VaporTheme.ink)
                        .lineLimit(1)

                    HStack(spacing: 8) {
                        VaporReadinessBadge(readiness: account.readiness)
                        if account.activeSessions > 0 {
                            Text("· \(account.activeSessions) active")
                                .font(IOSType.meta)
                                .monospacedDigit()
                                .foregroundStyle(VaporTheme.inkMuted)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if account.usage?.earnedResetAvailable == true {
                    Button("Claim Reset") {
                        Task {
                            if let url = await store.claimReset(accountId: account.id, hostId: account.hostId ?? account.pinnedHost) {
                                await UIApplication.shared.open(url)
                            }
                        }
                    }
                    .buttonStyle(IOSButtonStyle(variant: .primary, compact: true))
                    .disabled(store.isBusy)
                }

                Button(account.readiness.isHeld ? "Unhold" : "Hold") {
                    Task {
                        if account.readiness.isHeld {
                            await store.unholdAccount(id: account.id, hostId: account.hostId ?? account.pinnedHost)
                        } else {
                            await store.holdAccount(id: account.id, hostId: account.hostId ?? account.pinnedHost)
                        }
                    }
                }
                .buttonStyle(.ios(.ghost, compact: true))
                .disabled(store.isBusy)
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
