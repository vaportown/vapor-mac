// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// spec[impl session.grid.topics]
/// Use the footer's spare width so the key never covers a card or costs a
/// row of sessions. The compact menu uses the same entries in reading order.
struct SessionTopicKey: View {
    typealias Key = SessionMapController.Key
    let store: PoolStore
    let model: MainWindowModel
    let overlay: VaporOverlayCoordinator
    @Environment(\.colorScheme) private var scheme
    private let menuID = "session-topics"

    var body: some View {
        let key = model.sessionMap.key(store: store, model: model)
        Group {
            if let key {
                GeometryReader { proxy in
                    ViewThatFits(in: .horizontal) {
                        row(key, counts: true)
                        row(key, counts: false)
                        menu(key, width: proxy.size.width)
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .trailing)
                }
                .privacySensitive()
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Session topics")
                .accessibilityIdentifier("vapor.grid.topics")
            } else {
                Spacer(minLength: 0)
            }
        }
        .onChange(of: key) { _, _ in dismiss() }
        .onDisappear { dismiss() }
    }

    private func dismiss() {
        // A root overlay can outlive the grid which supplied its names.
        if overlay.isOpen(id: menuID) { overlay.dismiss() }
        model.sessionMap.clearPointer()
        if let active = model.sessionMap.spotlight { model.sessionMap.endSpotlight(active) }
    }

    private var highlighted: Int? {
        model.sessionMap.spotlight?.topic ?? model.sessionMap.pointedTopic
    }

    private func row(_ key: Key, counts: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(key.entries) { entry in
                Button {
                    model.sessionMap.show(entry, in: key, store: store, model: model)
                } label: {
                    HStack(spacing: 4) {
                        dot(entry)
                        Text(verbatim: entry.topic.name).foregroundStyle(VaporTheme.ink)
                        if counts {
                            Text(verbatim: String(entry.count)).foregroundStyle(VaporTheme.inkMuted)
                        }
                    }
                    .font(VaporFont.regular(10.5))
                    .padding(.horizontal, 5)
                    .frame(minHeight: 26)
                    .background {
                        if highlighted == entry.id {
                            RoundedRectangle(cornerRadius: 5).fill(VaporTheme.tabActiveBg)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show \(entry.topic.name) · \(count(entry))")
                .accessibilityLabel("Show \(entry.topic.name), \(count(entry))")
                .accessibilityIdentifier("vapor.grid.topic.\(entry.id)")
            }
        }
        .fixedSize()
    }

    private func dot(_ entry: Key.Entry, size: CGFloat = 8) -> some View {
        Circle().fill(EntityAvatar.topicInk(entry.id, on: scheme)).frame(width: size, height: size)
    }

    private func count(_ entry: Key.Entry) -> String {
        entry.count == 1 ? "1 session" : "\(entry.count) sessions"
    }

    private func menu(_ key: Key, width: CGFloat) -> some View {
        let size = key.entries.count
        let label = size == 1 ? "1 topic" : "\(size) topics"
        return VaporMenuTrigger(id: menuID, coordinator: overlay, minWidth: 194, alignment: .trailing,
                                accessibilityId: "vapor.grid.topics.menu", items: {
            key.entries.map { entry in
                VaporMenuItem(id: "topic-\(entry.id)", title: entry.topic.name, detail: String(entry.count),
                              dotColor: EntityAvatar.topicInk(entry.id, on: scheme),
                              accessibilityId: "vapor.grid.topic.\(entry.id)") {
                    model.sessionMap.show(entry, in: key, store: store, model: model)
                }
            }
        }) { open, hover in
            HStack(spacing: 5) {
                if let active = key.entries.first(where: { $0.id == highlighted }), width >= 100 {
                    dot(active)
                    Text(verbatim: active.topic.name).font(VaporFont.regular(11)).lineLimit(1)
                        .foregroundStyle(VaporTheme.ink)
                } else {
                    if width >= 84 + CGFloat(size * 8) {
                        let roomy = width >= 90 + CGFloat(size * 11)
                        HStack(spacing: roomy ? 3 : 2) {
                            ForEach(key.entries) { entry in dot(entry, size: roomy ? 8 : 6) }
                        }
                    }
                    Text(verbatim: width >= 80 ? label : String(size)).font(VaporFont.regular(11)).lineLimit(1)
                }
                VaporGlyphIcon(glyph: .chevronDown, size: 12)
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 26)
            .foregroundStyle(hover || open ? VaporTheme.ink : VaporTheme.inkMuted)
            .background(hover || open ? VaporTheme.rowHover : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Show \(label)")
        .vaporActionHint("Show session topics", id: "session-topics.hint", in: overlay)
    }
}

/// Only the outline observes a jump. The title, markdown links, and avatar
/// stay mounted while the matching group stands out by weight and shape.
struct SessionTopicOutline: View {
    let topic: Int
    let controller: SessionMapController
    let inset: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let focus = controller.spotlight?.topic
        let emphasized = focus == topic
        let tint = EntityAvatar.topicInk(topic, on: scheme)
        let normal = scheme == .light || contrast == .increased ? 1.0 : 0.72
        let opacity = focus == nil ? normal : emphasized ? 1.0 : 0.18
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .inset(by: inset)
            .strokeBorder(tint.opacity(opacity), lineWidth: emphasized ? 3 : contrast == .increased ? 1.5 : 1)
            .allowsHitTesting(false)
    }
}

/// Reveal a group without opening a reader or changing the selection. Use
/// the document's existing frames even when a distant cell isn't mounted.
struct SessionTopicJump: View {
    let controller: SessionMapController
    let activity: SessionScrollActivity
    let frames: [String: CGRect]

    var body: some View {
        let target = controller.spotlight
        let ready = target.flatMap { frames[$0.first] == nil ? nil : $0 }
        Color.clear
            .allowsHitTesting(false)
            .onChange(of: ready, initial: true) { _, jump in
                guard let jump, let frame = frames[jump.first], controller.spotlight == jump else { return }
                activity.controller.scrollTo(y: max(0, frame.minY - 6), animated: false)
            }
            .task(id: target) {
                guard let target else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                controller.endSpotlight(target)
            }
    }
}
