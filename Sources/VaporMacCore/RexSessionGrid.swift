// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The desktop supplies the reading order. The host verifies every wrapper
/// and resolves its own labels. No card text or topic data crosses the pipe.
// spec[impl session.grid.private] spec[impl session.grid.identity]
package struct RexSessionGrid: Equatable, Encodable, Sendable {
    package static let feature = "rex-session-grid-v1"
    package static let moveFeature = "rex-session-move-v1"

    /// The first or last cell of the old interval crosses the other cells.
    /// Rows are in the new order. The host can reconstruct the old order.
    private enum Move: String, Encodable, Sendable {
        case earlier, later
    }

    private struct Cell: Equatable, Encodable {
        let taskID: String
        let sessionID: String
        let blockID: String
        let pid: UInt32

        enum CodingKeys: String, CodingKey {
            case taskID = "task_id"
            case sessionID = "session_id"
            case blockID = "block_id"
            case pid
        }
    }

    private let host: String
    private let rows: [Cell]
    private let move: Move?

    enum CodingKeys: String, CodingKey {
        case host = "host_id"
        case rows
        case move
    }

    private init(host: String, rows: [Cell], move: Move) {
        self.host = host
        self.rows = rows
        self.move = move
    }

    /// Only a permutation of a single known subject is a gesture. A registration,
    /// a Mission transition or a concurrent reattachment cannot qualify.
    // spec[impl session.grid.stable-order] spec[impl session.grid.identity]
    package func movement(of subject: String, from old: Self) -> Self? {
        guard move == nil, old.move == nil, host == old.host, rows.count == old.rows.count,
              let first = old.rows.firstIndex(where: {
                  SessionIdentity.key(host: host, id: $0.taskID) == subject
              }),
              let last = rows.firstIndex(of: old.rows[first]), first != last else { return nil }
        var rest = old.rows
        let target = rest.remove(at: first)
        rest.insert(target, at: last)
        guard rows == rest else { return nil }
        let interval = min(first, last)...max(first, last)
        return Self(host: host, rows: Array(rows[interval]), move: first > last ? .earlier : .later)
    }

    package init?(features: DaemonFeatures, ordered: [TaskRecord]) {
        guard features.features.contains(Self.feature),
              let host = features.host, SessionSummaryRequest.validID(host) else { return nil }
        var tasks = Set<String>(), blocks = Set<String>(), cells = [Cell]()
        for task in ordered {
            guard task.state.isActive, task.hostId == host,
                  let block = task.rexBlock, let wrapper = task.sessionId, let pid = task.pid, pid != 0,
                  !wrapper.hasPrefix("mission-"), SessionSummaryRequest.validID(task.id),
                  SessionSummaryRequest.validID(block), SessionSummaryRequest.validID(wrapper) else { continue }
            guard tasks.insert(task.id).inserted, blocks.insert(block).inserted,
                  cells.count < 512 else { return nil }
            cells.append(Cell(taskID: task.id, sessionID: wrapper, blockID: block, pid: pid))
        }
        guard !cells.isEmpty else { return nil }
        self.host = host
        rows = cells
        move = nil
    }
}
