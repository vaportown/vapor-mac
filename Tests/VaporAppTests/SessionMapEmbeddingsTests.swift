// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import MLX
import VaporMacCore
import VaporML
import XCTest
@testable import VaporApp

@MainActor
final class SessionMapEmbeddingsTests: XCTestCase {
    private let features = DaemonFeatures(version: nil, features: ["history-session-summaries-v2", "history-reply-excerpt-v1"],
                                          host: "studio")

    @MainActor
    private final class Model {
        enum Fault: Equatable { case generation, zero, cancel, revoke, refuseRead }
        var authorized = true
        var installed: String? = "one"
        var fault: Fault?
        var reply = Data(#"{"host_id":"studio","sessions":[]}"#.utf8)
        var reads: [SessionSummaryRequest] = []
        var requests: [MLEmbedRequest] = []

        func provider() -> SessionMapEmbeddings {
            SessionMapEmbeddings(authorize: {
                guard self.authorized else { throw CocoaError(.fileReadNoPermission) }
            }, generation: { await self.installed }, read: { try await self.read($0) }, embed: { await self.embed($0) })
        }

        func read(_ request: SessionSummaryRequest) throws -> Data {
            reads.append(request)
            if fault == .refuseRead { throw CocoaError(.fileReadNoPermission) }
            if fault == .revoke { authorized = false }
            return reply
        }

        func embed(_ request: MLEmbedRequest) -> MLEmbedResponse {
            requests.append(request)
            let items = request.inputs.map { text in
                var vector = [Int8](repeating: 0, count: 256)
                if fault != .zero {
                    if text == "Turn" { vector[1] = 2 } else { vector[0] = 100 }
                }
                return MLEmbeddingItem(vecInt8: vector, vecBitsHex: "")
            }
            if fault == .cancel { withUnsafeCurrentTask { $0?.cancel() } }
            return MLEmbedResponse(modelId: "embeddinggemma-2", embeddings: items,
                                   generation: fault == .generation ? "other" : installed, purpose: request.purpose)
        }
    }

    private func task(_ id: String, host: String? = "studio", title: String = "Automatic\n title",
                      project: String = "/example/editor", session: String = "wrapper") -> TaskRecord {
        TaskRecord(id: id, prompt: "Original prompt", title: title, provider: .codex,
                   cwd: "/example/hidden", project: project, rexSession: "example", sessionId: session,
                   state: .working, headline: "Live activity", createdAtSecs: 1, updatedAtSecs: 2, hostId: host,
                   facets: ["vapor.native_session": .object(["provider": .string("codex"),
                                                            "id": .string("11111111-1111-1111-1111-111111111111")])])
    }

    private func row(_ id: String, chapter: String = "Chapter", turn: String = "Turn",
                     source: String = "supplied_digests") -> [String: Any] {
        ["task_id": id, "session_id": "wrapper", "source": source, "trail_session_id": "codex:22635b11502532f4bbc60355",
         "chapter": ["first_turn": 1, "last_turn": 2, "summary": chapter],
         "latest_turn": ["turn": 2, "exchange_id": "e2", "summary": turn],
         "pending_from": 3, "pending_turn": ["turn": 3, "exchange_id": "e3", "request": "Original request", "response": "Original response"]]
    }

    private func reply(_ rows: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["host_id": "studio", "sessions": rows])
    }

    // spec[verify search.vector.local] spec[verify summary.pending.original]
    func testOnlyGeneratedContextAndAutomaticLabelsReachTheModel() async throws {
        let model = Model()
        var current = row("current")
        current["chapter"] = ["first_turn": 1, "last_turn": 2, "title": "Editor", "summary": "Chapter"]
        var overLimit = row("empty", turn: "Summary unavailable. This turn exceeds the helper fuel limit.")
        overLimit["chapter"] = ["first_turn": 1, "last_turn": 2, "title": " Summary unavailable\n",
                                "summary": "The first turn has no generated summary."]
        model.reply = try reply([overLimit, row("activity", source: "indexed_activity"),
                                 row("missing", chapter: "Excerpt · Original", turn: "Summary unavailable. Turn failed."), current])
        let tasks = [task("current"), task("missing"), task("activity", title: ""), task("empty", title: "", project: ""),
                     task("foreign", host: "another")]
        let result = try await model.provider().vectors(for: tasks, features: features)
        XCTAssertEqual(model.reads.count, 1)
        XCTAssertEqual(model.reads.first?.replyIDs, [])
        XCTAssertEqual(model.reads.first?.tasks.map(\.taskID), ["current", "missing", "activity", "empty"])
        XCTAssertEqual(model.requests.count, 1)
        let request = try XCTUnwrap(model.requests.first)
        XCTAssertEqual(request.purpose, .document)
        XCTAssertNil(request.attachments)
        XCTAssertEqual(request.inputs, ["Editor Chapter", "Turn", "Automatic title editor", "editor"])
        XCTAssertEqual(Set(result.keys), Set(tasks.prefix(3).map(\.hostIdentity)))
        let vector = try XCTUnwrap(result[tasks[0].hostIdentity])
        XCTAssertEqual(vector.count, 256)
        XCTAssertEqual(vector[0], 3 / Float(10).squareRoot(), accuracy: 0.0001)
        XCTAssertEqual(vector[1], 1 / Float(10).squareRoot(), accuracy: 0.0001)
    }

    // spec[verify session.grid.private] spec[verify session.grid.topics]
    func testDisplayNamesNeverReuseAPathOrAddressFromTheEmbeddingFallback() async throws {
        let model = Model()
        let provider = model.provider()
        let tasks = [task("path", title: "", project: "/demo/private-roadmap"),
                     task("url", title: "", project: "https://example.invalid/private-roadmap"),
                     task("named", title: "", project: "Orchestra")]
        for _ in 0..<2 {
            let snapshot = try await provider.snapshot(for: tasks, features: features, isCurrent: { true })
            XCTAssertEqual(snapshot.vectors.count, 3)
            let ids = tasks.map(\.hostIdentity)
            let names = SessionTopicNames.names(for: [ids[0]: 0, ids[1]: 0, ids[2]: 1], documents: snapshot.documents)
            XCTAssertEqual(names, [0: "Other", 1: "Orchestra"])
        }
        XCTAssertEqual(model.requests.count, 1)
    }

    // spec[verify summary.reader.recovery]
    func testCorrectionsWithdrawalsAndWrapperChangesInvalidateTheVector() async throws {
        let model = Model()
        let provider = model.provider()
        let tasks = [task("current")]
        model.reply = try reply([row("current")])
        _ = try await provider.vectors(for: tasks, features: features)
        _ = try await provider.vectors(for: tasks, features: features)
        XCTAssertEqual(model.reads.count, 2)
        XCTAssertEqual(model.requests.count, 1)
        model.reply = try reply([row("current", chapter: "Correction")])
        _ = try await provider.vectors(for: tasks, features: features)
        XCTAssertEqual(model.requests.last?.inputs, ["Correction", "Turn"])
        model.reply = try reply([])
        _ = try await provider.vectors(for: tasks, features: features)
        XCTAssertEqual(model.requests.last?.inputs, ["Automatic title editor"])
        let rebound = [task("current", session: "replacement")]
        _ = try await provider.vectors(for: rebound, features: features)
        model.installed = "two"
        _ = try await provider.vectors(for: rebound, features: features)
        XCTAssertEqual(model.requests.count, 5)
    }

    func testUnavailableModelAndRefusedAccessSkipHistoryAndDiscardCachedVectors() async throws {
        let model = Model()
        let provider = model.provider()
        let tasks = [task("current")]
        _ = try await provider.vectors(for: tasks, features: features)
        model.installed = nil
        let unavailable = try await provider.vectors(for: tasks, features: features)
        XCTAssertTrue(unavailable.isEmpty)
        model.installed = "one"
        _ = try await provider.vectors(for: tasks, features: features)
        model.authorized = false
        do {
            _ = try await provider.vectors(for: tasks, features: features)
            XCTFail("Read history without local access")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadNoPermission) }
        model.authorized = true
        _ = try await provider.vectors(for: tasks, features: features)
        XCTAssertEqual(model.reads.count, 3)
        XCTAssertEqual(model.requests.count, 3)
    }

    func testMismatchedGenerationZeroVectorAndCancelledInferenceCannotPopulateTheCache() async throws {
        let model = Model()
        let provider = model.provider()
        let tasks = [task("local", host: nil)]
        for fault in [Model.Fault.generation, .zero, .cancel] {
            model.fault = fault
            let operation = Task { try await provider.vectors(for: tasks, features: nil) }
            do {
                _ = try await operation.value
                XCTFail("Accepted an unusable vector")
            } catch is CancellationError {
                XCTAssertEqual(fault, .cancel)
            } catch let error as URLError {
                XCTAssertNotEqual(fault, .cancel)
                XCTAssertEqual(error.code, .cannotDecodeContentData)
            }
        }
        model.fault = nil
        let result = try await provider.vectors(for: tasks, features: nil)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(model.requests.count, 4)
        XCTAssertTrue(model.reads.isEmpty)
    }

    func testARefusalDuringAReadAlsoPreventsInferenceOnFallbackLabels() async throws {
        for fault in [Model.Fault.revoke, .refuseRead] {
            let model = Model()
            model.fault = fault
            model.reply = try reply([row("current")])
            do {
                _ = try await model.provider().vectors(for: [task("current")], features: features)
                XCTFail("Used a reply after access ended")
            } catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadNoPermission) }
            XCTAssertEqual(model.reads.count, 1)
            XCTAssertTrue(model.requests.isEmpty)
        }
    }

    func testObsoleteRequestStopsBetweenBatchesAndKeepsOnlyCompletedCache() async throws {
        let model = Model()
        let provider = model.provider()
        let tasks = (0..<9).map { task("session-\($0)", title: "Session \($0)") }
        _ = try await provider.vectors(for: [tasks[0]], features: features)
        do {
            _ = try await provider.vectors(for: tasks, features: features) { model.requests.count < 2 }
            XCTFail("Published a superseded request")
        } catch is CancellationError {}
        XCTAssertEqual(model.requests.count, 2)
        _ = try await provider.vectors(for: [tasks[0], tasks[1]], features: features)
        XCTAssertEqual(model.requests.count, 3)
        XCTAssertEqual(model.requests.last?.inputs, ["Session 1 editor"])
    }

    func testBoundsHistoryBatchesAndDropsSessionsThatLeftTheGrid() async throws {
        let model = Model()
        let provider = model.provider()
        let tasks = (0..<161).map { task("session-\($0)") }
        let result = try await provider.vectors(for: tasks, features: features)
        XCTAssertEqual(result.count, 160)
        XCTAssertEqual(model.reads.map { $0.tasks.count }, [32, 32, 32, 32, 32])
        XCTAssertTrue(model.requests.allSatisfy { $0.inputs.count <= 8 })
        let count = model.requests.count
        _ = try await provider.vectors(for: [tasks[0]], features: features)
        _ = try await provider.vectors(for: [tasks[1]], features: features)
        XCTAssertEqual(model.requests.count, count + 1)
    }

    // spec[verify session.grid.semantic] spec[verify search.vector.local]
    func testInstalledModelQualification() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["VAPOR_QUALIFY_MODEL"] == "embeddinggemma-2", let root = env["VAPOR_MODELS_DIR"],
              !root.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw XCTSkip("Requires a designated EmbeddingGemma 2 store")
        }
        guard ModelArtifactStore.shared.modelsRootURL.standardizedFileURL == URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL
        else { throw CocoaError(.fileReadNoPermission) }
        if let library = env["VAPOR_QUALIFY_METALLIB"] { GPU.metallib = URL(fileURLWithPath: library) }

        // Only the native encoder reads the designated model. All history comes from this fixture.
        let tasks = [task("kitten", title: "Check cargo", project: "maple"),
                     task("train", title: "Diesel freight locomotive carries coal", project: "maple"),
                     task("cat", title: "Compare invoices", project: "quartz"),
                     task("feline", title: "Review shortcuts", project: "reef")]
        let data = try reply([row("kitten", chapter: "A kitten sleeps on the sofa.", turn: "Kitten curls up peacefully."),
                              row("cat", chapter: "Young cat naps atop couch.", turn: "Cat enjoys quiet nap."),
                              row("feline", chapter: "Tired feline rests upon cushions.", turn: "Feline settles for slumber.")])
        let provider = SessionMapEmbeddings(authorize: {}, read: { _ in data })
        let vectors = try await provider.vectors(for: tasks, features: features)
        let ids = tasks.map(\.hostIdentity)
        XCTAssertEqual(SessionMap.localOrder(tasks), ids)
        let first = try XCTUnwrap(vectors[ids[0]])
        func similarity(_ id: String) throws -> Float {
            let other = try XCTUnwrap(vectors[id])
            return zip(first, other).reduce(Float.zero) { $0 + $1.0 * $1.1 }
        }
        XCTAssertEqual(try similarity(ids[0]), 1, accuracy: 0.0001)
        let unrelated = try similarity(ids[1])
        XCTAssertGreaterThan(try similarity(ids[2]), unrelated)
        XCTAssertGreaterThan(try similarity(ids[3]), unrelated)
        let map = try XCTUnwrap(SessionMap.semanticOrder(ids, vectors: vectors))
        XCTAssertEqual(map.topic(for: ids[0]), map.topic(for: ids[2]))
        XCTAssertEqual(map.topic(for: ids[0]), map.topic(for: ids[3]))
        XCTAssertNotEqual(map.topic(for: ids[0]), map.topic(for: ids[1]))
        let layout = SessionGridLayout(sessions: map.applying(to: tasks))
        let arrows = SessionGrid.walkOrder(layout, archived: false, recentShown: 0, pending: [], hidden: [])
        XCTAssertEqual(arrows.first, ids[0])
        XCTAssertEqual(Set(arrows.dropFirst().dropLast()), Set(ids.suffix(2)))
        XCTAssertEqual(arrows.last, ids[1])
    }
}
