// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import VaporMacCore

/// Show the activity and request the paired host reports for this session.
/// spec[impl session.live.freshness]
/// spec[impl session.grid.activity] spec[impl approval-request.left-needs-you]
struct IOSSessionActivity {
    let heading: String
    let message: String
    private(set) var isQuestion = false
    let isSwitching: Bool
    let guidance: String?
    let needsYou: Bool
    let rexPath: String?
    let location: String?
    let stateLabel: String?
    let updatedAtSecs: UInt64?

    init(_ task: TaskRecord, display: SessionDisplay, current: Bool, mac: String, historyShowsHeadline: Bool) {
        isSwitching = current && display.isSwitching
        guard current else {
            heading = "Updates paused"
            message = "Waiting for an update from \(mac)."
            guidance = nil
            needsYou = false
            rexPath = nil
            location = nil
            stateLabel = nil
            updatedAtSecs = nil
            return
        }
        needsYou = task.needsYou
        // A Browser request can share a row with a terminal permission. Keep
        // the permission and its own response instructions first in that case.
        if let need = task.browserNeed, need.primary, task.attention?.kind == .question {
            heading = "Vapor Browser"
            if need.kind == "pick" {
                message = "Point to an element in Vapor Browser on \(mac)."
            } else if need.shared {
                message = "\(mac) is sharing a tab with your paired iPhone."
            } else {
                message = "Continue in Vapor Browser on \(mac)."
            }
            guidance = nil
            rexPath = nil
            location = nil
            stateLabel = nil
            updatedAtSecs = task.attention?.sinceSecs
            return
        }
        updatedAtSecs = task.updatedAtSecs > 0 ? task.updatedAtSecs : nil
        if needsYou, let request = task.attention {
            heading = request.kind.label
            let blank = request.message.allSatisfy(\.isWhitespace)
            message = blank ? "This session needs you." : request.message
            isQuestion = !blank && request.kind == .question
            stateLabel = nil
        } else if let activity = display.activity {
            heading = "Current turn"
            message = activity
            stateLabel = nil
        } else {
            heading = "Status"
            let state = task.state.displayLabel
            // Only a finished result can move into the summary reader. Keep
            // requests, tool activity, landing progress and failures intact.
            let shared = historyShowsHeadline && (task.state == .idle || task.state == .exited)
                && display.statusIsProse && SessionIdentity.same(task.headline, display.status)
            let status = shared ? state : display.status ?? state
            message = status
            stateLabel = status == state ? nil : state
        }

        // The attention message alone cannot authorize an answer.
        rexPath = SessionFacts.rexPath(task)
        if needsYou {
            location = nil
            if rexPath != nil {
                guidance = "To respond, open this session in Rex on \(mac)."
            } else if task.isTerminalSession {
                guidance = "To respond, use the session’s terminal on \(mac)."
            } else {
                guidance = "Open this session on \(mac) to respond."
            }
        } else {
            guidance = display.activity == nil ? nil : TaskPresentation.landingStatus(task)
            location = rexPath == nil && task.isTerminalSession ? "This session runs in a terminal on \(mac)." : nil
        }
    }
}
