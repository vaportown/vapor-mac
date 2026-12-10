// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

struct IOSHostsView: View {
    let store: IOSPoolStore

    var body: some View {
        VStack(spacing: 0) {
            IOSSheetHeader(title: "Connected Macs", cancelTitle: "Back", onCancel: { store.selectedTab = .settings }) { EmptyView() }
            VStack(spacing: 0) {
                if store.state.hosts.isEmpty {
                    VaporSmoothScrollView {
                        VaporStatusCard(
                            title: CompanionStorePolicy.noMacsTitle,
                            message: CompanionStorePolicy.noMacsMessage,
                            dotColor: VaporTheme.inkSubtle
                        )
                        .padding(IOSMetric.gutter)
                    }
                    .refreshable {
                        store.refreshAll()
                    }
                } else {
                    VaporSmoothScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(store.state.hosts) { host in
                                Button {
                                    store.selectHost(host.hostId)
                                    store.selectedTab = .tasks
                                } label: {
                                    hostRow(host)
                                }
                                .buttonStyle(.plain)
                                VaporHairline(subtle: true)
                            }
                        }.padding(IOSMetric.gutter)
                    }
                    .background(VaporTheme.panelBg)
                    .refreshable {
                        store.refreshAll()
                    }
                }
            }
            .background(VaporTheme.panelBg)
        }
        .background(VaporTheme.panelBg)
    }

    private func hostRow(_ host: HostSummary) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(VaporTheme.fieldBg)
                    .frame(width: 34, height: 34)
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(host.online ? VaporTheme.ink : VaporTheme.inkSubtle)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(host.online ? VaporTheme.ok : VaporTheme.inkSubtle)
                        .frame(width: 7, height: 7)
                    Text(host.name)
                        .font(IOSType.headline)
                        .foregroundStyle(VaporTheme.ink)
                }

                Text("\(host.projectCount) project\(host.projectCount == 1 ? "" : "s") · \(host.activeTasks) active session\(host.activeTasks == 1 ? "" : "s")")
                    .font(IOSType.meta)
                    .foregroundStyle(VaporTheme.inkMuted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(host.online ? "Online" : VaporTheme.relativeTime(since: host.lastSeenSecs, nowSecs: store.nowSecs))
                .font(IOSType.meta)
                .monospacedDigit()
                .foregroundStyle(host.online ? VaporTheme.ok : VaporTheme.inkMuted)
        }
        .padding(.vertical, 10)
        .frame(minHeight: IOSMetric.touch)
        .contentShape(Rectangle())
    }
}
