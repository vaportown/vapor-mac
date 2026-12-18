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
    let managerStatus: String?
    let manager: (task: TaskRecord, display: SessionDisplay)?
    let openSession: (() -> Void)?
    let open: () -> Void

    public init(_ mission: VaporMission, host: String?, density: GridDensity,
                selected: Bool, pinned: Bool = false, managerModel: String? = nil, needsYou: Bool,
                managerStatus: String? = nil, manager: (task: TaskRecord, display: SessionDisplay)? = nil,
                openSession: (() -> Void)? = nil, open: @escaping () -> Void) {
        self.mission = mission
        self.host = host
        self.density = density
        self.pinned = pinned
        self.selected = selected
        self.managerModel = managerModel
        self.needsYou = needsYou
        self.managerStatus = managerStatus
        self.manager = manager
        self.openSession = openSession
        self.open = open
    }

    public var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    VaporEntityAvatar(.mission, id: mission.id, size: 18)
                    VaporMarkdownPreview(mission.brief.title, size: 13, role: .heading).lineLimit(1)
                    if pinned {
                        VaporGlyphIcon(glyph: .pin, size: 10).foregroundStyle(VaporTheme.inkSubtle).accessibilityLabel("Pinned")
                    }
                    Spacer(minLength: 0)
                }
                .padding(.trailing, openSession == nil ? 0 : 62)
                Text([status, mission.brief.project, host]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(VaporFont.regular(11)).foregroundStyle(needsYou ? VaporTheme.warn : VaporTheme.inkMuted).lineLimit(1)
                if density == .standard || density == .large {
                    if let managerModel {
                        Text(managerModel).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted).lineLimit(1)
                    }
                    summary.lineLimit(density == .large ? 5 : 2).privacySensitive()
                    Spacer(minLength: 0)
                }
                if showsFuel {
                    HStack(spacing: 5) {
                        MissionFuelMeter(mission: mission)
                        Text(MissionWorkspaceModel.fuelBalance(mission.balanceMicrofuel) + " · Daily " + MissionFuel.format(mission.brief.dailyMicrofuel))
                            .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted).lineLimit(1)
                    }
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
        .markdownRowActions()
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("vapor.grid.mission." + mission.host + "." + mission.id)
        .overlay(alignment: .topTrailing) {
            if let openSession {
                Button(action: openSession) {
                    Text("Session")
                        .font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.accent)
                        .frame(width: 60, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 3)
                .accessibilityLabel("Open session for " + mission.brief.title)
                .accessibilityIdentifier("vapor.grid.mission.session." + mission.host + "." + mission.id)
            }
        }
    }

    private var showsFuel: Bool {
        #if os(iOS)
        if density == .compact { return true }
        #endif
        return density == .standard || density == .large
    }

    // spec[impl markdown.rich.shared]
    @ViewBuilder private var summary: some View {
        if let manager, manager.display.showingPreview, case .turn(let turn) = manager.display.supplement {
            let display = SessionDisplay.Prose.turn(turn)
            VaporMarkdownPreview(display.source, size: 11, prefix: display.prefix)
        } else if let manager, let text = manager.display.status {
            manager.display.rowText(text, task: manager.task)
        } else if let summary = mission.lastSummary {
            VaporSummaryPreview(text: summary, size: 11)
        } else if let result = mission.lastResult, !result.isEmpty {
            VaporMarkdownPreview(result, size: 11, prefix: MissionResult.folds(result) ? SessionChapters.excerptPrefix : "")
        }
    }

    private var status: String {
        if needsYou { return mission.status == .paused ? "Paused · Needs you" : "Needs you" }
        if mission.status == .active, mission.activeRunId != nil { return managerStatus ?? "Active" }
        return MissionWorkspaceModel.state(mission)
    }
}

struct MissionFuelMeter: View {
    let mission: VaporMission

    static func fraction(for mission: VaporMission) -> Double? {
        let cap = Double(mission.brief.capacityMicrofuel)
        guard cap > 0 else { return nil }
        return min(1, max(0, Double(mission.balanceMicrofuel) / cap))
    }

    var body: some View {
        let fraction = Self.fraction(for: mission)
        Capsule().fill(VaporTheme.meterTrack)
            .frame(width: 32, height: 5)
            .overlay(alignment: .leading) {
                if let fraction, fraction > 0 {
                    Capsule().fill(fraction < 0.2 ? VaporTheme.warn : VaporTheme.accent)
                        .frame(width: max(2, fraction * 32))
                }
            }
            .accessibilityElement()
            .accessibilityLabel("Fuel remaining")
            .accessibilityValue(fraction?.formatted(.percent) ?? "Capacity unavailable")
    }
}
