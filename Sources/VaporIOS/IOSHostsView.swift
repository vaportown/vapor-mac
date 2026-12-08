import SwiftUI
import VaporMacCore
import VaporUI

struct IOSHostsView: View {
    let store: IOSPoolStore

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if store.state.hosts.isEmpty {
                    VaporSmoothScrollView {
                        VaporStatusCard(
                            title: "No Macs connected",
                            message: "On your Mac, run `vapor login`, then `vapor daemon install` and `vapor daemon restart` to connect your workstation.",
                            dotColor: VaporTheme.inkSubtle
                        )
                        .padding(16)
                    }
                    .refreshable {
                        store.refreshAll()
                    }
                } else {
                    VaporSmoothScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(store.state.hosts) { host in
                                Button {
                                    store.selectHost(host.hostId)
                                    store.selectedTab = .tasks
                                } label: {
                                    hostRow(host)
                                }
                                .buttonStyle(.plain)

                            }
                        }.padding(14)
                    }
                    .background(VaporTheme.panelBg)
                    .refreshable {
                        store.refreshAll()
                    }
                }
            }
            .background(VaporTheme.panelBg)
            .navigationTitle("Hosts")
            .navigationBarTitleDisplayMode(.inline)
        }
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
                        .font(VaporFont.bold(14))
                        .foregroundStyle(VaporTheme.ink)
                }

                Text("\(host.projectCount) project\(host.projectCount == 1 ? "" : "s") · \(host.activeTasks) active session\(host.activeTasks == 1 ? "" : "s")")
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.inkMuted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(host.online ? "Online" : VaporTheme.relativeTime(since: host.lastSeenSecs, nowSecs: store.nowSecs))
                .font(VaporFont.regular(12))
                .monospacedDigit()
                .foregroundStyle(host.online ? VaporTheme.ok : VaporTheme.inkMuted)
        }
        .padding(.vertical, 6)
    }
}
