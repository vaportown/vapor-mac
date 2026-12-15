// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

public struct VaporMissionCell: View {
    let mission: VaporMission
    let host: String?
    let density: GridDensity
    let selected: Bool
    let pinned: Bool
    let managerModel: String?
    let needsYou: Bool
    let open: () -> Void

    public init(_ mission: VaporMission, host: String?, density: GridDensity,
                selected: Bool, pinned: Bool = false, managerModel: String? = nil, needsYou: Bool, open: @escaping () -> Void) {
        self.mission = mission
        self.host = host
        self.density = density
        self.pinned = pinned
        self.selected = selected
        self.managerModel = managerModel
        self.needsYou = needsYou
        self.open = open
    }

    public var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    VaporEntityAvatar(.mission, id: mission.id, size: 18)
                    Text(mission.brief.title).font(VaporFont.bold(13)).lineLimit(1)
                    if pinned {
                        VaporGlyphIcon(glyph: .pin, size: 10).foregroundStyle(VaporTheme.inkSubtle).accessibilityLabel("Pinned")
                    }
                    Spacer(minLength: 0)
                }
                Text([mission.brief.project, host, MissionWorkspaceModel.state(mission), needsYou ? "Needs you" : nil]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(VaporFont.regular(11)).foregroundStyle(needsYou ? VaporTheme.warn : VaporTheme.inkMuted).lineLimit(1)
                if density == .standard || density == .large {
                    if let managerModel {
                        Text(managerModel).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted).lineLimit(1)
                    }
                    if let result = mission.lastResult, !result.isEmpty {
                        // spec[impl markdown.rich.shared]
                        VaporMarkdownPreview(result).font(VaporFont.regular(11)).lineLimit(density == .large ? 5 : 2)
                    }
                    Spacer(minLength: 0)
                    Text(MissionWorkspaceModel.fuelBalance(mission.balanceMicrofuel) + " · Daily " + MissionFuel.format(mission.brief.dailyMicrofuel))
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted).lineLimit(1)
                }
            }
            .padding(7)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? VaporTheme.accent : VaporTheme.ruleSubtle) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(height: density.cellHeight)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("vapor.grid.mission." + mission.host + "." + mission.id)
    }
}
