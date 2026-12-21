// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

/// Capture both sides of one gesture. A render, reconnect or registration
/// never requests a pane move. A client without scoped moves stays local.
@MainActor
enum RexGridRefresh {
    struct Request: Equatable {
        let generation: UInt64
        let revision: UUID
        let grid: RexSessionGrid
    }

    static func snapshot(_ store: PoolStore, model: MainWindowModel) -> Request? {
        guard store.allowConnections, store.usesManagedHostEndpoint, store.isMainWindowOpen,
              model.workspaceConnected(store), store.sessionsLoaded, let features = store.daemonFeatures,
              features.features.contains(RexSessionGrid.moveFeature),
              let grid = model.rexGrid(store, rows: model.arrangement(store), features: features) else { return nil }
        return Request(generation: store.connectionGeneration, revision: store.marks.revision, grid: grid)
    }

    static func send(_ subject: String, from before: Request, to after: Request,
                     current: () -> Request?, write: (RexSessionGrid) async throws -> Void) async {
        guard !Task.isCancelled, before.generation == after.generation, before.revision != after.revision,
              let move = after.grid.movement(of: subject, from: before.grid), current() == after else { return }
        // A lost receipt can mean the swap succeeded. Only a new gesture may try again.
        try? await write(move)
    }

    @concurrent static func write(_ grid: RexSessionGrid) async throws {
        try await CloudHostLinker.requirePerson()
        let input = try JSONEncoder().encode(grid)
        try Task.checkCancellation()
        _ = try await CloudHostLinker.runInstalledCLI(arguments: ["rex", "arrange", "--stdin"],
            input: input, endpoint: .defaultLocal, timeout: .seconds(8))
    }
}

extension MainWindowModel {
    // spec[impl session.grid.semantic] spec[impl session.grid.pin] spec[impl session.grid.recent]
    func rexGrid(_ store: PoolStore, rows: GridArrangement, features: DaemonFeatures) -> RexSessionGrid? {
        guard sessionMap.choice == .projects, !sessionsCovered, !showsArchive,
              filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let ordered = drawn(gridMembers(store, rows: rows))
        return RexSessionGrid(features: features, ordered: ordered)
    }
}
