// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporTabLink

/// Only display choices live here. Opening a row never sends a reply or changes the Mac.
struct NearbyViewPanel: View {
    typealias Panel = PhoneSessions.Panel
    let panel: Panel
    let offline: Bool
    @State private var expanded = false
    @State private var filter: Bool?
    @State private var byName = false
    @State private var showBars: Bool?

    private var filtered: Bool { filter ?? panel.filtered }
    private var bars: Bool { showBars ?? panel.bars }
    private var comparison: Bool { panel.unit != nil }
    private var maximum: Double {
        Double(max(1, panel.rows.compactMap(\.current).max() ?? 0))
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                controls
                let rows = panel.display(filtered: filtered, byName: byName)
                if rows.isEmpty {
                    Text(filtered ? "No rows match this filter." : "No rows in this result.")
                        .foregroundStyle(.secondary)
                }
                let limit = maximum
                ForEach(rows) { row in
                    Divider()
                    item(row, limit: limit)
                }
                Text("Changes here last until you leave this conversation. Edit the saved view on your Mac.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 8)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    if panel.pinned { Image(systemName: "pin.fill").accessibilityLabel("Pinned") }
                    Text(panel.scope == .mission ? "Mission view" : "Session view")
                }.font(.caption).foregroundStyle(.secondary)
                Text(verbatim: panel.title).font(.headline)
                Text(verbatim: panel.finding).font(.subheadline).monospacedDigit()
                Text(verbatim: panel.result).font(.footnote).foregroundStyle(.secondary)
                if offline { Label("Offline · Last result", systemImage: "wifi.slash").font(.footnote) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityIdentifier("ios.nearby.view.\(panel.scope.rawValue)")
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 0) {
            Toggle(comparison ? "Over limit or missing" : "Kept only",
                   isOn: Binding(get: { filtered }, set: { filter = $0 }))
            Toggle("Sort by name", isOn: $byName)
            if comparison {
                Toggle("Show bars", isOn: Binding(get: { bars }, set: { showBars = $0 }))
            }
        }
        .toggleStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.large)
        .font(.subheadline)
    }

    private func reading(_ row: Panel.Item, unit: String) -> String {
        let before = row.previous.map { "\($0) → " } ?? ""
        guard let value = row.current else { return before + "Missing" }
        let flag = panel.highlighted(row) ? " · Over" : ""
        return "\(before)\(value) \(unit)\(flag)"
    }

    private func item(_ row: Panel.Item, limit: Double) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let label = Text(verbatim: row.label).font(.body.weight(.medium))
            if let unit = panel.unit {
                let value = Text(verbatim: reading(row, unit: unit)).monospacedDigit()
                ViewThatFits(in: .horizontal) {
                    HStack { label.fixedSize(); Spacer(minLength: 12); value.fixedSize() }
                    VStack(alignment: .leading, spacing: 3) { label; value }
                }
                if let current = row.current, bars {
                    ProgressView(value: Double(current), total: limit)
                        .accessibilityHidden(true)
                }
            } else {
                label
                if panel.kept.contains(row.id) {
                    Label("Kept", systemImage: "checkmark.circle").font(.subheadline)
                }
            }
            if !row.note.isEmpty {
                Text(verbatim: row.note).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
