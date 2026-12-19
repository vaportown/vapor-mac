// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// Only Projects arranges the desktop. Browsing local topics or sorting by
/// the latest activity must not move panes in another app.
struct RexGridRefresh: View {
    let store: PoolStore
    let model: MainWindowModel
    let rows: MainWindowModel.GridArrangement

    struct Request: Equatable {
        let generation: UInt64
        let grid: RexSessionGrid
    }

    var request: Request? {
        guard store.allowConnections, store.usesManagedHostEndpoint, store.isMainWindowOpen,
              store.isConnected, store.sessionsLoaded, let features = store.daemonFeatures,
              features.features.contains(RexSessionGrid.feature),
              let grid = model.rexGrid(store, rows: rows, features: features) else { return nil }
        return Request(generation: store.connectionGeneration, grid: grid)
    }

    var body: some View {
        let selected = request
        Color.clear.allowsHitTesting(false)
            .task(id: selected) {
                guard let selected else { return }
                await Self.send(selected, current: { request }, write: Self.write)
            }
    }

    // Settle a burst of drags or new registrations before touching Rex. A newer
    // projection, a reconnect or a search withdraws the old request.
    @MainActor static func send(_ selected: Request, current: () -> Request?,
                                wait: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                                write: (RexSessionGrid) async throws -> Void) async {
        for delay: Duration in [.milliseconds(600), .seconds(2), .seconds(6)] {
            do { try await wait(delay) } catch { return }
            guard !Task.isCancelled, selected == current() else { return }
            do {
                try await write(selected.grid)
                return
            } catch is CancellationError { return }
            catch { continue }
        }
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
        _ = rows.rexRevision
        let ordered = drawn(gridMembers(store, rows: rows))
        return RexSessionGrid(features: features, ordered: ordered)
    }
}
