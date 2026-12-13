// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

struct SessionCompletionBell: View {
    let task: TaskRecord
    @Bindable var store: PoolStore
    let coordinator: VaporOverlayCoordinator
    @State private var hovering = false

    var body: some View {
        let scope = store.completionScope(for: task)
        let enabled = scope.map(store.completionAlerts.enabled) == true
        let checking = scope.flatMap { store.completionAlerts.arming[$0] } != nil
        let explanation: String = {
            guard let scope else { return "Turn alerts need a supported local host and a connected session." }
            if store.completionAlerts.writeFailed { return "Vapor couldn’t save this Mac’s turn alert setting. Try again." }
            if checking { return "Checking this session’s turn history. Click to cancel." }
            if store.completionAlerts.unavailable.contains(scope) {
                return enabled ? "Turn history is unavailable. Alerts will resume when this session’s history is readable."
                               : "Turn history is unavailable. Click to check again."
            }
            if !store.notificationsEnabled { return "Notifications are muted in Vapor Settings. This bell controls just this session." }
            return enabled ? "Vapor notifies you when the agent finishes a turn in this session. Click to turn alerts off."
                           : "Turn on a notification when the agent finishes a turn in this session. Turn alerts start off for every session."
        }()

        Button {
            if let scope { Task { await store.toggleCompletion(scope) } }
        } label: {
            Image(systemName: enabled ? "bell.fill" : "bell")
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(scope == nil ? VaporTheme.inactiveInk : (enabled ? VaporTheme.ink : VaporTheme.inkMuted))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(VaporToolButtonStyle())
        .disabled(scope == nil)
        .onHover { hovering = $0 }
        .accessibilityLabel("Session turn alerts")
        .accessibilityValue(scope == nil ? "Unavailable" : (checking ? "Checking" : (enabled ? "On" : "Off")))
        .accessibilityHint(explanation)
        .accessibilityIdentifier("vapor.panel.completion-bell")
        .vaporHoverCard(id: "session.turn-bell." + task.hostIdentity, coordinator: coordinator, isPresented: hovering) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Session turn alerts").foregroundStyle(VaporTheme.ink)
                Text(explanation).foregroundStyle(VaporTheme.inkMuted)
            }
            .font(VaporFont.regular(11))
            .padding(10)
            .frame(width: 246, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(RoundedRectangle(cornerRadius: 7).fill(VaporTheme.fieldBg))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(VaporTheme.rule, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.35), radius: 9, y: 3)
        }
    }
}
