// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// spec[impl session.grid.basis]
/// Name the source of the order people see, including during a model pass.
struct SessionMapLegend {
    let label: String
    let hint: String

    init(_ basis: SessionMapController.Basis, map: SessionMap?, count: Int, relay: Bool = false) {
        if basis == .latest {
            label = "Latest"
            hint = "Latest shows the most recent activity first. It leaves your panes in Rex in place."
        } else if basis == .learned, let map, map.embeddingCount > 0 {
            label = "Topics"
            hint = "EmbeddingGemma 2 grouped \(map.embeddingCount) sessions on this Mac. Outlines match the topics below. Choose a name to find its sessions."
        } else if count < 3 {
            label = "Projects"
            hint = "Projects keeps sessions in place. Latest shows the most recent activity first."
        } else {
            label = "Projects"
            let base = "Projects keeps related sessions together as names and activity change."
            switch basis {
            case .loading: hint = "Showing Projects while this Mac groups sessions by topic."
            case .busy: hint = "Showing Projects while the local model is busy. Choose Topics to retry."
            case .unavailable: hint = "Showing Projects. This Mac couldn’t group sessions by topic. Choose Topics to retry."
            case .local where relay: hint = base + " Topics needs a Local Daemon connection."
            default:
                hint = count > SessionMap.embeddingLimit
                    ? base + " Topics covers up to \(SessionMap.embeddingLimit) movable sessions."
                    : base + " Choose Topics to group them with the local model."
            }
        }
    }
}

/// A question can arrive or clear while the grid is scrolling. Observe
/// the count here so the order and size controls keep their current views.
private struct SessionRequestButton: View {
    let store: PoolStore
    let model: MainWindowModel
    let overlay: VaporOverlayCoordinator
    let width: CGFloat
    let rows: MainWindowModel.GridArrangement
    let sessions: [TaskRecord]

    private static func title(_ count: Int) -> String {
        count == 1 ? "1 needs you" : "\(count) need you"
    }

    static func label(count: Int, width: CGFloat) -> some View {
        HStack(spacing: 4) {
            VaporGlyphIcon(glyph: .warning, size: 12)
            Text(width >= 520 ? title(count) : "\(count)")
                .font(VaporFont.regular(10.5)).lineLimit(1)
        }
        .foregroundStyle(VaporTheme.warn)
        .padding(.horizontal, 5).frame(minHeight: 24).contentShape(Rectangle())
    }

    var body: some View {
        let requests = rows.requests
        if !requests.isEmpty {
            let count = sessions.lazy.filter { requests.contains($0.hostIdentity) }.count
            if count > 0 {
                Button {
                    model.openNextRequest(store)
                } label: {
                    Self.label(count: count, width: width)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Self.title(count))
                .accessibilityHint("Open the next session that needs you")
                .accessibilityIdentifier("vapor.grid.next-request")
                .vaporActionHint("Open the next session that needs you", id: "grid-request.hint", in: overlay)
            }
        }
    }
}

struct SessionMapControls: View {
    let store: PoolStore
    let model: MainWindowModel
    let overlay: VaporOverlayCoordinator
    let width: CGFloat
    let movable: Int
    let rows: MainWindowModel.GridArrangement
    let sessions: [TaskRecord]
    let map: SessionMap?

    var body: some View {
#if DEBUG
        let _ = SessionGridMeasurement.active?.recordMapControls()
#endif
        // Match the widest count in this section. A question arriving or
        // clearing must not shift the controls or remeasure the grid.
        if width >= 364, sessions.count > 12 {
            SessionRequestButton.label(count: sessions.count, width: width)
                .hidden().allowsHitTesting(false).accessibilityHidden(true)
                .overlay(alignment: .trailing) {
                    SessionRequestButton(store: store, model: model, overlay: overlay,
                                         width: width, rows: rows, sessions: sessions)
                }
        }
        if movable > 1 {
            orderControls
        }
        if width >= GridDensity.listBelowWidth || model.chosenDensity != nil {
            HStack(spacing: 0) {
                if width >= 350 { zoomButton(-1) }
                sizeMenu
                if width >= 350 { zoomButton(1) }
            }
            .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private typealias Choice = SessionMapController.Choice

    // The selection describes the order on screen, including during a
    // model pass. Compact windows use the same choices and keyboard actions.
    @ViewBuilder private var orderControls: some View {
        let basis = map == nil ? model.sessionMap.basis(store: store, rows: rows) : .learned
        let legend = SessionMapLegend(basis, map: map, count: movable, relay: store.connectionMode.isCloudRelay)
        let selected: Choice = basis == .latest ? .latest : map != nil ? .topics : .projects
        let options = orderOptions(basis, mapped: map != nil)
        Group {
            if width >= 480 {
                VaporMiniSegmented(
                    selection: Binding(get: { selected }, set: { model.chooseGrouping($0) }),
                    options: options.map { .init(id: $0.id, label: $0.label, accessibilityId: "vapor.grid.order." + $0.key) },
                    navigationSelection: model.sessionMap.choice
                )
            } else {
                VaporMenuTrigger(id: "session-grid-order", coordinator: overlay, minWidth: 156, alignment: .trailing,
                                 accessibilityId: "vapor.grid.order", items: {
                    options.map { item in
                        VaporMenuItem(id: item.key, title: item.label, isSelected: selected == item.id,
                                       accessibilityId: "vapor.grid.order." + item.key) {
                            model.chooseGrouping(item.id)
                        }
                    }
                }) { open, hover in
                    HStack(spacing: 3) {
                        Text(legend.label).font(VaporFont.regular(11))
                        VaporGlyphIcon(glyph: .chevronDown, size: 13)
                    }
                    .padding(.horizontal, 5)
                    .frame(minHeight: 24)
                    .foregroundStyle(hover || open ? VaporTheme.ink : VaporTheme.inkMuted)
                    .background(hover || open ? VaporTheme.rowHover : VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Session order, " + legend.label)
            }
        }
        .accessibilityHint(legend.hint)
        .vaporActionHint(legend.hint, id: "session-grid-order.hint", in: overlay)
    }

    private func orderOptions(_ basis: SessionMapController.Basis, mapped: Bool) -> [(id: Choice, label: String, key: String)] {
        var options: [(Choice, String, String)] = [(.projects, "Projects", "map")]
        if mapped || ((3...SessionMap.embeddingLimit).contains(movable) && !store.connectionMode.isCloudRelay) {
            options.append((.topics, basis == .loading ? "Topics…" : "Topics", "topics"))
        }
        options.append((.latest, "Latest", "latest"))
        return options
    }

    private func zoomButton(_ step: Int) -> some View {
        let larger = step > 0
        let shortcut = larger ? VaporShortcut.zoomIn : VaporShortcut.zoomOut
        let title = larger ? "Zoom in" : "Zoom out"
        let id = larger ? "vapor.grid.zoom.in" : "vapor.grid.zoom.out"
        let enabled = model.zoomTarget(step) != model.zoomDensity
        return Button {
            model.zoom(step)
        } label: {
            Text(verbatim: shortcut.key).font(VaporFont.regular(15))
                .foregroundStyle(enabled ? VaporTheme.ink : VaporTheme.inkSubtle)
                .frame(width: 25, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityIdentifier(id)
        .accessibilityLabel(shortcut.labelling(title))
        .vaporActionHint(title + " " + shortcut.symbols, id: id + ".hint", in: overlay)
    }

    private var sizeMenu: some View {
        VaporMenuTrigger(id: "session-grid-size", coordinator: overlay, minWidth: 190, alignment: .trailing,
                         accessibilityId: "vapor.grid.size", items: sizes) { open, hover in
            HStack(spacing: 3) {
                if width >= 440 {
                    Text(model.chosenDensity == nil ? "Fit" : "Size").font(VaporFont.regular(11))
                }
                VaporGlyphIcon(glyph: .chevronDown, size: 13)
            }
            .padding(.horizontal, 5)
            .frame(minWidth: 24, minHeight: 24)
            .foregroundStyle(hover || open ? VaporTheme.ink : VaporTheme.inkMuted)
            .background(hover || open ? VaporTheme.rowHover : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Session size")
        .vaporActionHint("Choose session size or fit to window " + VaporShortcut.fitSessions.symbols,
                         id: "session-grid-size.hint", in: overlay)
    }

    private func sizes() -> [VaporMenuItem] {
        var options: [(GridDensity?, String)] = [(nil, "Fit to window")]
        let choices: [(GridDensity, String)] = [(.overview, "Overview"), (.tile, "Tiles"),
            (.compact, "Compact cards"), (.standard, "Cards"), (.large, "Large cards"), (.list, "List")]
        let limit = GridDensity.largestCard(width: width)
        for (size, title) in choices where model.displayedDensity(size, limit: limit) == size {
            options.append((size, title))
        }
        return options.map { size, title in
            let key = size?.rawValue ?? "fit"
            return VaporMenuItem(id: key, title: title, shortcut: size == nil ? VaporShortcut.fitSessions : nil,
                                 isSelected: model.chosenDensity == size,
                                 accessibilityId: "vapor.grid.size." + key) {
                model.chooseDensity(size)
            }
        }
    }
}

/// spec[impl session.grid.zoom]
/// Accumulate motion between steps. A resting trackpad should never oscillate
/// between two levels as the document reflows underneath it.
struct SessionGridZoom: ViewModifier {
    let model: MainWindowModel
    let width: CGFloat
    @GestureState private var pinching = false
    @State private var origin: CGFloat = 1

    static func step(_ scale: CGFloat, from origin: CGFloat) -> Int {
        guard scale.isFinite, scale > 0, origin > 0 else { return 0 }
        if scale >= origin * 1.22 { return 1 }
        if scale <= origin / 1.22 { return -1 }
        return 0
    }

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(MagnifyGesture().updating($pinching) { _, active, _ in
                active = true
            }.onChanged { value in
                guard width >= GridDensity.listBelowWidth, !model.showsArchive else { return }
                let delta = Self.step(value.magnification, from: origin)
                if delta != 0 {
                    origin = value.magnification
                    model.zoom(delta)
                }
            })
            .onChange(of: pinching) { _, active in if !active { origin = 1 } }
    }
}
