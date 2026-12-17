// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import Foundation
import SwiftUI
import VaporMacCore
import VaporML
import VaporUI
import XCTest
@testable import VaporApp

/// Supply a learned order to the same hidden window as the model-free sweep.
/// The client, the foreground visibility gate, and the live reader stay off.
@MainActor
final class SessionWindowModelTests: XCTestCase {
    private typealias Frame = SessionWindowReplayTests.Observation
    private typealias Matches = [String: [String]]

    private struct Measurement: Encodable {
        let count, columns, summaries: Int
        var nearest = 0
        var top3 = 0
        var project = 0
    }

    /// Rank once for all layouts. Equal scores use identity, never the candidate
    /// layout's order. The provider has already normalized the vectors.
    private func ranking(_ ids: [String], vectors: [String: [Float]]) throws -> Matches {
        var matches: Matches = [:]
        for id in ids {
            let anchor = try XCTUnwrap(vectors[id])
            var scores: [(id: String, score: Float)] = []
            for other in ids where other != id {
                let candidate = try XCTUnwrap(vectors[other])
                guard candidate.count == anchor.count else { throw CocoaError(.fileReadCorruptFile) }
                var score: Float = 0
                for i in anchor.indices { score += anchor[i] * candidate[i] }
                scores.append((other, score))
            }
            scores.sort { $0.score == $1.score ? $0.id < $1.id : $0.score > $1.score }
            matches[id] = scores.prefix(3).map(\.id)
        }
        return matches
    }

    private func measure(_ rows: [TaskRecord], width: Int, summaries: Int, matches: Matches) throws -> Measurement {
        guard width > 0 else { throw CocoaError(.fileReadCorruptFile) }
        var result = Measurement(count: rows.count, columns: width, summaries: summaries)
        for (i, row) in rows.enumerated() {
            let near = try XCTUnwrap(matches[row.hostIdentity])
            let sides = [i - width, i + width, i % width == 0 ? -1 : i - 1, (i + 1) % width == 0 ? -1 : i + 1]
            let neighbors = sides.filter { rows.indices.contains($0) }
            if neighbors.contains(where: { rows[$0].hostIdentity == near.first }) { result.nearest += 1 }
            if neighbors.contains(where: { near.contains(rows[$0].hostIdentity) }) { result.top3 += 1 }
            if neighbors.contains(where: { rows[$0].project == row.project }) { result.project += 1 }
        }
        return result
    }

    func testTiesUseTheSameIdentitiesAndAdjacentRowsDoNotWrap() throws {
        let ids = ["a", "b", "c", "d", "e"]
        let vectors = Dictionary(uniqueKeysWithValues: ids.map { ($0, [Float(1)]) })
        let matches = try ranking(ids, vectors: vectors)
        XCTAssertEqual(matches, try ranking(ids.reversed(), vectors: vectors))
        XCTAssertEqual(matches["c"], ["a", "b", "d"])
        let rows = ids.map { id in
            TaskRecord(id: id, prompt: "OK", title: id, provider: .codex, cwd: "",
                       project: ["b", "c"].contains(id) ? "common" : id, rexSession: "",
                       state: .idle, headline: "", createdAtSecs: 1, updatedAtSecs: 2)
        }
        let pairs: Matches = ["a": ["c"], "b": ["c"], "c": ["b", "e"], "d": ["b"], "e": ["a"]]
        let result = try measure(rows, width: 2, summaries: 0, matches: pairs)
        XCTAssertEqual(result.nearest, 2)
        XCTAssertEqual(result.top3, 3)
        XCTAssertEqual(result.project, 0)
        XCTAssertEqual(try measure(rows, width: 1, summaries: 0, matches: pairs).project, 2)
    }

    // spec[verify session.grid.compare] spec[verify session.grid.semantic]
    func testCompareGeneratedWindowsWithInstalledModel() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["VAPOR_REPLAY_EMBEDDINGS"] == "1" else {
            throw XCTSkip("Run scripts/replay-session-windows.sh --model with a designated local model store.")
        }
        let input = URL(fileURLWithPath: try XCTUnwrap(env["VAPOR_WINDOW_FIXTURES"]), isDirectory: true)
        let output = URL(fileURLWithPath: try XCTUnwrap(env["VLINT_WALK_DIR"]), isDirectory: true)
        let path = try XCTUnwrap(env["VAPOR_MODELS_DIR"])
        guard path.hasPrefix("/"), ModelArtifactStore.shared.modelsRootURL.standardizedFileURL ==
                URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL else {
            throw CocoaError(.fileReadNoPermission)
        }
        _ = NSApplication.shared
        VaporFonts.register()
        var report: [String: Measurement] = [:]
        var lookups = SessionWindowLookups()
        for count in [12, 75, 158] {
            let frame = try Frame.read(Data(contentsOf: input.appendingPathComponent("\(count).json")))
            guard frame.tasks.count == count, frame.tasks.allSatisfy(\.state.isActive) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let store = SnapshotRenderer.makeStore(nowSecs: frame.now_secs, tasks: [])
            frame.install(in: store)
            let rows = MainWindowModel(defaults: nil).layout(store).sessions
            let newest = SessionGrid.personOrder(rows, marks: SessionMarks())
            let features = DaemonFeatures(version: nil, features: ["history-session-summaries-v2"], host: "demo")
            let vectors = try await encoder(frame, store: store).vectors(for: newest, features: features)
            let ids = newest.map(\.hostIdentity)
            XCTAssertEqual(vectors.count, count, "The designated store needs an installed EmbeddingGemma 2 model.")
            let map = try XCTUnwrap(SessionMap.semanticOrder(ids, vectors: vectors))
            let matches = try ranking(ids, vectors: vectors)
            for width in [1180, 390] {
                for name in ["model", "project", "latest"] {
                    let key = "\(count)-\(width)-\(name)"
                    report[key] = try autoreleasepool {
                        try render(frame, width: width, name: name, map: map, matches: matches, lookups: &lookups,
                                   to: output.appendingPathComponent(key + ".png"))
                    }
                }
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(report).write(to: output.appendingPathComponent("neighbors.json"), options: .atomic)
        try lookups.write(to: output.appendingPathComponent("lookup.html"))
    }

    /// Only the encoder may use a local installation. No model download, live
    /// endpoint or external reader is involved in the comparison.
    private func encoder(_ frame: Frame, store: PoolStore) -> SessionMapEmbeddings {
        let chapters = frame.summaries.mapValues { [$0.title, $0.chapter, $0.latest] }
        return SessionMapEmbeddings(authorize: {
            guard !store.allowConnections else { throw CocoaError(.fileReadNoPermission) }
        }, read: { batch in
            guard batch.hostID == "demo", batch.replyIDs.isEmpty else { throw CocoaError(.fileReadNoPermission) }
            let records = batch.tasks.compactMap { task -> [String: Any]? in
                guard let text = chapters[task.taskID] else { return nil }
                var item: [String: Any] = [
                    "task_id": task.taskID, "source": "supplied_digests",
                    "chapter": ["first_turn": 1, "last_turn": 3, "title": text[0], "summary": text[1]],
                    "latest_turn": ["turn": 3, "exchange_id": "turn3", "summary": text[2]]
                ]
                item["session_id"] = task.sessionID
                item["trail_session_id"] = task.trailID
                return item
            }
            return try JSONSerialization.data(withJSONObject: ["host_id": "demo", "sessions": records])
        })
    }

    private func render(_ frame: Frame, width: Int, name: String, map: SessionMap, matches: Matches,
                        lookups: inout SessionWindowLookups,
                        to file: URL) throws -> Measurement {
        let store = SnapshotRenderer.makeStore(nowSecs: frame.now_secs, tasks: [])
        frame.install(in: store)
        store.marks.noteProjects(in: store.state.filteredTasks)
        var model: MainWindowModel!
        var expected: [String] = []
        let view = SnapshotRenderer.makeMainWindow(store: store) { current, _ in
            model = current
            let base = current.gridDocument(store)
            var layout = base.layout
            if name == "latest" {
                current.chooseOrder(.latest)
                layout.sessions = SessionMap.latest(layout.sessions).applying(to: layout.sessions)
            } else if name == "model" {
                // A hidden window never starts the live map worker. Supply
                // only the computed permutation, without changing any marks.
                layout.sessions = map.applying(to: layout.sessions)
                store.sessionArrangement = MainWindowModel.GridArrangement(
                    inputs: base.inputs, layout: layout, openCount: base.openCount,
                    unplaced: base.unplaced, groupsBySubject: base.groupsBySubject)
            }
            expected = layout.sessions.map(\.hostIdentity)
        }
        var measurement: Measurement?
        var cells: [SessionWindowLookups.Cell] = []
        try SnapshotRenderer.renderPNG(view: view.environment(\.accessibilityEnabled, true), to: file,
                                       size: CGSize(width: width, height: 780)) { host in
            XCTAssertFalse(host.window?.isVisible ?? true)
            XCTAssertFalse(store.allowConnections)
            let shown = model.layout(store).sessions
            XCTAssertEqual(shown.map(\.hostIdentity), expected)
            let frames = try SessionWindowReplayTests.visibleCells(host)
            cells = shown.compactMap { task in
                guard let rect = frames[task.hostIdentity] else { return nil }
                return .init(id: task.hostIdentity, title: store.display(task).title, rect: rect)
            }
            measurement = try self.measure(shown, width: model.gridColumns, summaries: frame.summaries.count, matches: matches)
        }
        try lookups.add(cells, count: frame.tasks.count, width: width, order: name)
        return try XCTUnwrap(measurement)
    }
}
#endif
