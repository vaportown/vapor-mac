// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import VaporMacCore
import VaporUI

/// A row can inspect a launch or recover a draft. Only the detail panel
/// has room to name the destination and explain another send.
/// spec[impl ui.action.primary] spec[impl ui.action.check-before-repeat]
struct PendingDispatchActions {
    enum Step: Hashable {
        case editDraft
        case recover(PendingDispatch.Recovery)
    }

    let destination: String?
    let recovery: PendingDispatch.Recovery?
    let canEdit: Bool
    let primary: VaporAction?
    var inline: VaporAction { primary ?? .details }
    /// Keep the first visual and keyboard choice safe when a reply may arrive late.
    var detailOrder: [Step] {
        guard let recovery else { return [.editDraft] }
        return recovery == .checkLaunch
            ? [.recover(recovery), .editDraft]
            : [.editDraft, .recover(recovery)]
    }
    var repeatWarning: String? {
        guard recovery == .sendAgain, let destination else { return nil }
        return "Sending to \(destination) can start a second session and spend more fuel."
    }

    init(_ row: PendingDispatch, connection: RelayConnectionMode, state: PoolState, canEdit: Bool) {
        let sameConnection = row.connection == connection.connectionKey
        self.canEdit = row.isFailed && canEdit && (row.connection == nil || sameConnection)
        destination = {
            guard row.isFailed, sameConnection else { return nil }
            if let receipt = row.launchID {
                guard connection == .local(.defaultLocal), !receipt.isEmpty, row.hostId?.isEmpty == false,
                      row.route != nil, row.provider == nil else { return nil }
            }
            if connection.isCloudRelay {
                guard let id = row.hostId, !id.isEmpty, state.hasInitialSnapshot, !state.subscriptionRequired,
                      let host = state.hosts.first(where: { $0.hostId == id && $0.online }) else { return nil }
                return host.name.isEmpty || host.name == id ? id : "\(host.name) (\(id))"
            }
            return connection.isLocalLoopback ? "this Mac" : connection.httpBaseURL?.host
        }()
        recovery = destination == nil ? nil : row.recovery
        primary = VaporAction.primary([(.checkLaunch, recovery == .checkLaunch), (.editDraft, self.canEdit)])
    }
}
