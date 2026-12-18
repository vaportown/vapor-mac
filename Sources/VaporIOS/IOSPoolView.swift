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
        let accounts = AccountReading.grouped(store.state.filteredAccounts)
        let choices = store.macChoices
        let canProbe = choices.permits(store.state.selectedHostId)
        VStack(spacing: 0) {
            IOSHeader(VaporSurfaceTab.pool.title) {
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
                      message: Text("Refresh usage on this computer before trying again."))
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
        let offline = store.state.hasCurrentHosts && owner?.online == false
        let reading = AccountReading(account, now: store.nowSecs,
                                     unavailable: target == nil ? (offline ? "Offline" : "Unavailable") : nil)
        let provider = account.provider.displayName
        let title = account.label.isEmpty || account.label == provider ? provider : provider + " · " + account.label
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                VaporProviderBadge(provider: account.provider)

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(IOSType.headline)
                        .foregroundStyle(VaporTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)

                    if store.state.selectedHostId == nil {
                        Text(owner?.name ?? "Computer unavailable")
                            .font(IOSType.meta)
                            .foregroundStyle(VaporTheme.inkMuted)
                    }
                    Text(verbatim: reading.status)
                        .font(IOSType.meta)
                        .foregroundStyle(VaporTheme.inkMuted)
                    if offline {
                        Text("Reconnect this computer to make changes.")
                            .font(IOSType.meta)
                            .foregroundStyle(VaporTheme.inkMuted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let target, !account.isPreviousLogin {
                    if account.usage?.earnedResetAvailable == true {
                        Button("Claim reset") { request(.claimReset, for: target) }
                            .buttonStyle(IOSButtonStyle(variant: .primary, compact: true))
                            .disabled(store.isBusy)
                    }

                    Button(account.readiness.isHeld ? "Resume routing" : "Pause routing") {
                        request(account.readiness.isHeld ? .unhold : .hold, for: target)
                    }
                    .buttonStyle(.ios(.ghost, compact: true))
                    .disabled(store.isBusy)
                    .accessibilityIdentifier("ios.harness." + account.hostIdentity)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                if let age = reading.age {
                    Text(age).font(IOSType.meta).foregroundStyle(VaporTheme.inkMuted)
                }
                AccountMeters(reading, detailed: true)
            }
            .padding(.leading, 38)
        }
        .padding(.vertical, 6)
    }
}
