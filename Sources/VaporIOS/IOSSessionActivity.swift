// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import VaporMacCore

/// Show the activity and request the paired host reports for this session.
/// spec[impl session.grid.activity] spec[impl approval-request.left-needs-you]
struct IOSSessionActivity {
    let heading: String
    let message: String
    let guidance: String?
    let location: String?
    let stateLabel: String?
    let updatedAtSecs: UInt64?

    init(_ task: TaskRecord, display: SessionDisplay, current: Bool, mac: String) {
        guard current else {
            heading = "Updates paused"
            message = "Waiting for an update from \(mac)."
            guidance = nil
            location = nil
            stateLabel = nil
            updatedAtSecs = nil
            return
        }
        updatedAtSecs = task.updatedAtSecs > 0 ? task.updatedAtSecs : nil
        if task.needsYou, let request = task.attention {
            heading = request.kind.label
            let text = TaskPresentation.oneLine(request.message)
            message = text.isEmpty ? "This session needs you." : text
            stateLabel = nil
        } else if let activity = display.activity {
            heading = "Current turn"
            message = activity
            stateLabel = nil
        } else {
            heading = "Status"
            let state = task.state.displayLabel
            let status = display.status ?? state
            message = status
            stateLabel = status == state ? nil : state
        }

        // The attention message alone cannot authorize an answer.
        if task.needsYou || task.state == .waiting || task.state == .idle {
            location = nil
            if SessionFacts.hasRex(task) {
                guidance = "To respond, open this session in Rex on \(mac)."
            } else if task.isTerminalSession {
                guidance = "To respond, use the session’s terminal on \(mac)."
            } else {
                guidance = "Open this session on \(mac) to respond."
            }
        } else {
            guidance = display.activity == nil ? nil : TaskPresentation.landingStatus(task)
            if SessionFacts.hasRex(task) {
                location = "In Rex, connect to \(mac) and select this session."
            } else if task.isTerminalSession {
                location = "This session runs in a terminal on \(mac)."
            } else {
                location = nil
            }
        }
    }
}
