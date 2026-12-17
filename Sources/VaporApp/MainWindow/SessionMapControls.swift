// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// One choice for what belongs together. Keep zoom levels inside one menu.
struct SessionMapControls: View {
    let store: PoolStore
    let model: MainWindowModel
    let overlay: VaporOverlayCoordinator
    let width: CGFloat
    let canOrder: Bool
    let rows: MainWindowModel.GridArrangement
    let sessions: [TaskRecord]

    var body: some View {
        // One direct action in a crowded grid. It never changes the filter.
        if width >= 364, sessions.count > 12, !rows.requests.isEmpty {
            let requests = rows.requests
            let count = sessions.lazy.filter { requests.contains($0.hostIdentity) }.count
            if count > 0 {
                Button {
                    model.openNextRequest(store)
                } label: {
                    HStack(spacing: 4) {
                        VaporGlyphIcon(glyph: .warning, size: 12)
                        Text(count == 1 ? "1 needs you" : "\(count) need you")
                            .font(VaporFont.regular(10.5)).lineLimit(1)
                    }
                    .foregroundStyle(VaporTheme.warn)
                    .padding(.horizontal, 5).frame(minHeight: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Open the next session that needs you")
                .accessibilityIdentifier("vapor.grid.next-request")
                .vaporActionHint("Open the next session that needs you", id: "grid-request.hint", in: overlay)
            }
        }
        if canOrder {
            VaporMiniSegmented(
                selection: Binding(get: { model.sessionMap.order }, set: { model.chooseOrder($0) }),
                options: [
                    .init(id: .map, label: "Map", accessibilityId: "vapor.grid.order.map"),
                    .init(id: .latest, label: "Latest", accessibilityId: "vapor.grid.order.latest")
                ]
            )
            .vaporActionHint("Group by subject or last activity. Pins and manual positions stay in place.",
                             id: "session-grid-order.hint", in: overlay)
        }
        VaporMenuTrigger(id: "session-grid-size", coordinator: overlay, minWidth: 162, alignment: .trailing,
                         accessibilityId: "vapor.grid.size", items: sizes) { open, hover in
            HStack(spacing: 3) {
                if width > 328 { Text("Size").font(VaporFont.regular(11)) }
                VaporGlyphIcon(glyph: .chevronDown, size: 13)
            }
            .padding(.horizontal, 5)
            .frame(minWidth: 24, minHeight: 24)
            .foregroundStyle(hover || open ? VaporTheme.ink : VaporTheme.inkMuted)
            .background(hover || open ? VaporTheme.rowHover : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Session size")
        .vaporActionHint("Choose session size", id: "session-grid-size.hint", in: overlay)
    }

    private func sizes() -> [VaporMenuItem] {
        var options: [(GridDensity?, String)] = [(nil, "Fit to window")]
        if width >= GridDensity.listBelowWidth { options.append((.tile, "Tiles")) }
        if !model.compactLayout {
            options += [(.compact, "Compact cards"), (.standard, "Cards"), (.large, "Large cards")]
        }
        options.append((.list, "List"))
        return options.map { size, title in
            let key = size?.rawValue ?? "fit"
            return VaporMenuItem(id: key, title: title, isSelected: model.chosenDensity == size,
                                 accessibilityId: "vapor.grid.size." + key) {
                model.chooseDensity(size)
            }
        }
    }
}
