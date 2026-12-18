// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

struct IOSHostsView: View {
    let store: IOSPoolStore

    var body: some View {
        let choices = store.macChoices
        VStack(spacing: 0) {
            IOSSheetHeader(title: "Computers", cancelTitle: "Back", onCancel: { store.navigate(.tab(.settings)) }) { EmptyView() }
            VStack(spacing: 0) {
                if choices.hosts.isEmpty {
                    IOSListPlaceholder(store: store, state: .init(state: store.state, list: .hosts))
                } else {
                    VaporSmoothScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(choices.hosts, id: \.identityKey) { host in
                                let selected = SessionIdentity.same(host.hostId, store.state.selectedHostId)
                                Button {
                                    store.showSessions(on: host)
                                } label: {
                                    hostRow(host, current: choices.isCurrent, selected: selected)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("ios.host." + host.identityKey)
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                .accessibilityHint("Show sessions on this computer.")
                                IOSPairedInput(store: store, host: host).id(store.accountVisit)
                                if #available(iOS 26, *), !store.isPreview {
                                    IOSTabLauncher(store: store, host: host)
                                }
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

    private func hostRow(_ host: HostSummary, current: Bool, selected: Bool) -> some View {
        let online = current && host.online
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(VaporTheme.fieldBg)
                    .frame(width: 34, height: 34)
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(online ? VaporTheme.ink : VaporTheme.inkSubtle)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if current {
                        Circle()
                            .fill(online ? VaporTheme.ok : VaporTheme.inactiveInk)
                            .frame(width: 7, height: 7)
                    }
                    Text(host.name)
                        .font(IOSType.headline)
                        .foregroundStyle(VaporTheme.ink)
                }

                Text("\(host.projectCount) project\(host.projectCount == 1 ? "" : "s") · \(host.activeTasks) active session\(host.activeTasks == 1 ? "" : "s")")
                    .font(IOSType.meta)
                    .foregroundStyle(VaporTheme.inkMuted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if selected {
                VaporGlyphIcon(glyph: .check, size: 12).foregroundStyle(VaporTheme.accent).accessibilityHidden(true)
            }
            VStack(alignment: .trailing, spacing: 3) {
                Text(!current ? "Saved" : (online ? "Online" : "Offline"))
                if current && !online && host.lastSeenSecs > 0 {
                    Text(VaporTheme.relativeTime(since: host.lastSeenSecs, nowSecs: store.nowSecs)).monospacedDigit()
                }
            }
            .font(IOSType.meta)
            .foregroundStyle(online ? VaporTheme.ok : VaporTheme.inkMuted)
        }
        .padding(.vertical, 10)
        .frame(minHeight: IOSMetric.touch)
        .contentShape(Rectangle())
    }
}
