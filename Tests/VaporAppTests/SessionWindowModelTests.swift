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

/// Exercise the foreground controller with an offline reader and the installed
/// encoder. The hidden window, keyboard and colour measurements share its map.
@MainActor
final class SessionWindowModelTests: XCTestCase {
    private typealias Frame = SessionWindowReplayTests.Observation
    private typealias Matches = [String: [String]]
    private struct Scene {
        let store: PoolStore
        let model: MainWindowModel
        let view: AnyView
    }

    /// Ordinals are offsets into the generated frame. No session identifier,
    /// text, vector or individual pair score is part of this report.
    private struct Topics: Encodable {
        let topics: [Int?]
        let p10, p50, p75, p90, p95, p99: Float
    }

    private struct Measurement: Encodable {
        let count, columns, summaries: Int
        var nearest = 0
        var top3 = 0
        var project = 0
    }

    /// Rank once for all layouts. Equal scores use identity, never the candidate
    /// layout's order. The provider has already normalized the vectors.
    private func ranking(_ ids: [String], vectors: [String: [Float]]) throws -> (matches: Matches, pairs: [Float]) {
        var matches: Matches = [:]
        var pairs: [Float] = []
        for id in ids {
            let anchor = try XCTUnwrap(vectors[id])
            var scores: [(id: String, score: Float)] = []
            for other in ids where other != id {
                let candidate = try XCTUnwrap(vectors[other])
                guard candidate.count == anchor.count else { throw CocoaError(.fileReadCorruptFile) }
                var score: Float = 0
                for i in anchor.indices { score += anchor[i] * candidate[i] }
                scores.append((other, score))
                if id < other { pairs.append(score) }
            }
            scores.sort { $0.score == $1.score ? $0.id < $1.id : $0.score > $1.score }
            matches[id] = scores.prefix(3).map(\.id)
        }
        return (matches, pairs.sorted())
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
        let ranked = try ranking(ids, vectors: vectors)
        let matches = ranked.matches
        XCTAssertEqual(ranked.pairs, Array(repeating: Float(1), count: 10))
        XCTAssertEqual(matches, try ranking(ids.reversed(), vectors: vectors).matches)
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

    // spec[verify session.grid.compare] spec[verify session.grid.semantic] spec[verify session.grid.embeddings]
    // spec[verify session.grid.foreground] spec[verify session.grid.avatar] spec[verify session.grid.basis]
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
        var topics: [String: Topics] = [:]
        var lookups = SessionWindowLookups()
        for count in [12, 75, 158] {
            let frame = try Frame.read(Data(contentsOf: input.appendingPathComponent("\(count).json")))
            guard frame.tasks.count == count, frame.tasks.allSatisfy(\.state.isActive) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let learned = try scene(frame)
            let store = learned.store
            let model = learned.model
            let controller = model.sessionMap
            let lowPower = count != 75
            var vectors: [String: [Float]] = [:]
            controller.replay = .init(store: ObjectIdentifier(store), lowPower: lowPower, wait: {
                try await Task.sleep(for: $0)
            }, makeProvider: { observe in
                self.encoder(frame, store: store, lowPower: lowPower, observe: observe)
            }, measure: { vectors = $0 })
            controller.setForeground(true)
            let rows = model.gridDocument(store)
            let initial = model.gridSections(store, rows: rows).layout.sessions
            let request = try XCTUnwrap(controller.request(store: store, sessions: initial, rows: rows, model: model))
            await controller.resolve(request, store: store, model: model)
            XCTAssertEqual(controller.basis(store: store, rows: rows), .learned)
            let map = try XCTUnwrap(controller.projection(store: store, rows: rows),
                                    "The designated store needs an installed EmbeddingGemma 2 model.")
            let ids = frame.tasks.map(\.hostIdentity)
            XCTAssertEqual(map.embeddingCount, count)
            XCTAssertEqual(vectors.count, count)
            XCTAssertNotEqual(model.walkOrder(store), initial.map(\.hostIdentity))
            let ranked = try ranking(ids, vectors: vectors)
            vectors.removeAll()
            let pairs = ranked.pairs
            XCTAssertEqual(pairs.count, count * (count - 1) / 2)
            func p(_ percent: Int) -> Float { pairs[(pairs.count * percent - 1) / 100] }
            topics[String(count)] = Topics(topics: ids.map { map.topic(for: $0) },
                                           p10: p(10), p50: p(50), p75: p(75), p90: p(90), p95: p(95), p99: p(99))
            print("Map \(count) dot products p10=\(p(10)) p50=\(p(50)) p75=\(p(75)) p90=\(p(90)) p95=\(p(95)) p99=\(p(99))")
            for width in [1180, 390] {
                for name in ["model", "project", "latest"] {
                    let key = "\(count)-\(width)-\(name)"
                    report[key] = try autoreleasepool {
                        let sample = try (name == "model" ? learned : scene(frame, latest: name == "latest"))
                        let basis: SessionMapController.Basis = name == "model" ? .learned : name == "latest" ? .latest : .local
                        return try render(sample, width: width, name: name, basis: basis, summaries: frame.summaries.count,
                                          matches: ranked.matches, lookups: &lookups, to: output.appendingPathComponent(key + ".png"))
                    }
                }
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(report).write(to: output.appendingPathComponent("neighbors.json"), options: .atomic)
        try encoder.encode(topics).write(to: output.appendingPathComponent("topics.json"), options: .atomic)
        try lookups.write(to: output.appendingPathComponent("lookup.html"))
    }

    /// Only the encoder may use a local installation. No model download, live
    /// endpoint or external reader is involved in the comparison.
    private func encoder(_ frame: Frame, store: PoolStore, lowPower: Bool,
                         observe: @escaping SessionMapEmbeddings.Observe) -> SessionMapEmbeddings {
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
        }, lowPower: { lowPower }, observe: observe)
    }

    private func scene(_ frame: Frame, latest: Bool = false) throws -> Scene {
        let store = SnapshotRenderer.makeStore(nowSecs: frame.now_secs, tasks: [])
        store.daemonFeatures = DaemonFeatures(version: nil, features: ["history-session-summaries-v2"], host: "demo")
        frame.install(in: store)
        store.marks.noteProjects(in: store.state.filteredTasks)
        var model: MainWindowModel?
        let view = SnapshotRenderer.makeMainWindow(store: store) { current, _ in
            model = current
            if latest { current.chooseOrder(.latest) }
        }
        return Scene(store: store, model: try XCTUnwrap(model), view: view)
    }

    private func render(_ scene: Scene, width: Int, name: String, basis: SessionMapController.Basis,
                        summaries: Int, matches: Matches, lookups: inout SessionWindowLookups,
                        to file: URL) throws -> Measurement {
        let store = scene.store, model = scene.model
        let expected = model.walkOrder(store)
        var measurement: Measurement?
        var cells: [SessionWindowLookups.Cell] = []
        try SnapshotRenderer.renderPNG(view: scene.view.environment(\.accessibilityEnabled, true), to: file,
                                       size: CGSize(width: width, height: 780)) { host in
            XCTAssertFalse(host.window?.isVisible ?? true)
            XCTAssertFalse(store.allowConnections)
            XCTAssertEqual(model.sessionMap.basis(store: store, rows: model.gridDocument(store)), basis)
            let shown = model.layout(store).sessions
            XCTAssertEqual(shown.map(\.hostIdentity), expected)
            let frames = try SessionWindowReplayTests.visibleCells(host)
            let visibleOrder = frames.sorted {
                $0.value.minY == $1.value.minY ? $0.value.minX < $1.value.minX : $0.value.minY < $1.value.minY
            }.map(\.key)
            XCTAssertFalse(visibleOrder.isEmpty)
            XCTAssertEqual(visibleOrder, Array(expected.prefix(visibleOrder.count)))
            cells = shown.compactMap { task in
                guard let rect = frames[task.hostIdentity] else { return nil }
                return .init(id: task.hostIdentity, title: store.display(task).title, rect: rect)
            }
            measurement = try self.measure(shown, width: model.gridColumns, summaries: summaries, matches: matches)
        }
        if basis == .learned {
            let projection = try XCTUnwrap(model.sessionMap.projection(store: store, rows: model.gridDocument(store)))
            try verifyAvatars(cells, map: projection, file: file, width: width)
        }
        try lookups.add(cells, count: expected.count, width: width, order: name)
        return try XCTUnwrap(measurement)
    }

    // spec[verify session.grid.avatar]
    /// Test the rendered picture as well as the projection. A recycled cell
    /// can have the right label while its first-party avatar is still stale.
    private func verifyAvatars(_ cells: [SessionWindowLookups.Cell], map: SessionMap, file: URL, width: Int) throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)))
        let scale = max(1, bitmap.pixelsWide / width)
        guard bitmap.bitsPerSample == 8, (3...4).contains(bitmap.samplesPerPixel) else {
            return XCTFail("Expected an 8-bit RGB or RGBA snapshot")
        }
        // The snapshot already contains sRGB channels. Reading an NSColor
        // can reinterpret them as calibrated RGB before conversion.
        var pixel = Array(repeating: 0, count: bitmap.samplesPerPixel)
        for cell in cells {
            let topic = try XCTUnwrap(map.topic(for: cell.id))
            let accent = try XCTUnwrap(EntityAvatar.topicAccent(topic))
            let red = Int(accent >> 16), green = Int((accent >> 8) & 255), blue = Int(accent & 255)
            let x = max(0, Int(cell.rect.minX) * scale)
            let y = max(0, Int(cell.rect.minY) * scale)
            var pixels = 0
            icon: for j in stride(from: y, to: min(bitmap.pixelsHigh, y + 40 * scale), by: scale) {
                for i in stride(from: x, to: min(bitmap.pixelsWide, x + 40 * scale), by: scale) {
                    bitmap.getPixel(&pixel, atX: i, y: j)
                    guard abs(pixel[0] - red) <= 2, abs(pixel[1] - green) <= 2, abs(pixel[2] - blue) <= 2 else { continue }
                    pixels += 1
                    if pixels >= 6 { break icon }
                }
            }
            XCTAssertGreaterThanOrEqual(pixels, 6, "Missing avatar colour in \(file.lastPathComponent) for \(cell.id)")
        }
    }
}
#endif
