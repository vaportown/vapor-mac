// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import Observation
import SwiftUI
import VaporMacCore
import VaporML
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class SessionMapControllerTests: XCTestCase {
    /// The project and title give no clue that the alternating rows belong
    /// together. Only the local chapter reader supplies the two subjects.
    @MainActor private final class Window {
        let store: PoolStore
        let model = MainWindowModel(defaults: nil)
        var controller: SessionMapController { model.sessionMap }
        var rows: MainWindowModel.GridArrangement { model.gridDocument(store) }
        var basis: SessionMapController.Basis { controller.basis(store: store, rows: rows) }
        var map: SessionMap? { controller.projection(store: store, rows: rows) }
        var order: [String] { model.walkOrder(store) }
        var installed = true
        var singleTopic = false
        var modelGeneration: String { singleTopic ? "fixture-2" : "fixture" }
        var busy = 0
        var lookups = 0
        var delays: [Duration] = []
        var statuses: [SessionMapController.Basis] = []
        var reads: [SessionSummaryRequest] = []
        var batches: [[String]] = []
        var invoices: Set<String> = ["a", "c", "e"]
        var withdrawn: Set<String> = []
        var onRead: (() -> Void)?
        var onEmbed: (() -> Void)?
        var errors: [URLError.Code] = []

        init(lowPower: Bool = false, titles: [String: String] = [:], topics: Bool = true) {
            let tasks = ["a", "b", "c", "d", "e", "f"].enumerated().map { i, id in
                let native = String(format: "11111111-1111-1111-1111-%012d", i)
                return TaskRecord(id: id, prompt: "Private prompt", title: titles[id] ?? "Draft \(id)", provider: .codex,
                                  cwd: "", project: "work", rexSession: "", sessionId: "wrapper-\(id)",
                                  state: .working, headline: "", createdAtSecs: UInt64(100 - i), updatedAtSecs: UInt64(110 + i),
                                  facets: ["vapor.native_session": .object(["provider": .string("codex"), "id": .string(native)])])
            }
            store = SnapshotRenderer.makeStore(nowSecs: 200, tasks: tasks)
            store.daemonFeatures = DaemonFeatures(version: nil, features: ["history-session-summaries-v2", "history-reply-excerpt-v1"],
                                                  host: "demo")
            if topics { model.chooseGrouping(.topics) }
            controller.replay = .init(store: ObjectIdentifier(store), lowPower: lowPower, wait: { [unowned self] delay in
                self.delays.append(delay)
                self.statuses.append(self.basis)
            }, makeProvider: { [unowned self] observe in
                SessionMapEmbeddings(authorize: {
                    guard !self.store.allowConnections else { throw CocoaError(.fileReadNoPermission) }
                }, generation: { try await self.generation() }, read: { try await self.read($0) },
                   embed: { await self.embed($0) }, lowPower: { lowPower }, observe: observe)
            })
        }

        func generation() throws -> String? {
            lookups += 1
            if busy > 0 {
                busy -= 1
                throw LocalLLMRouter.BackgroundEmbeddingError.busy
            }
            return installed ? modelGeneration : nil
        }

        func data(_ batch: SessionSummaryRequest) throws -> Data {
            XCTAssertEqual(batch.hostID, "demo")
            XCTAssertTrue(batch.replyIDs.isEmpty)
            let records = batch.tasks.compactMap { task -> [String: Any]? in
                guard !withdrawn.contains(task.taskID) else { return nil }
                let subject = invoices.contains(task.taskID) ? "Export invoices" : "Edit a recording"
                return ["task_id": task.taskID, "session_id": task.sessionID ?? "", "trail_session_id": task.trailID ?? "",
                        "source": "supplied_digests", "chapter": ["first_turn": 1, "last_turn": 1, "summary": subject],
                        "latest_turn": ["turn": 1, "exchange_id": "one", "summary": subject]]
            }
            return try JSONSerialization.data(withJSONObject: ["host_id": "demo", "sessions": records])
        }

        func read(_ batch: SessionSummaryRequest) throws -> Data {
            reads.append(batch)
            if !errors.isEmpty { throw URLError(errors.removeFirst()) }
            let reply = try data(batch)
            onRead?()
            return reply
        }

        func embed(_ request: MLEmbedRequest) -> MLEmbedResponse {
            batches.append(request.inputs)
            let vectors = request.inputs.map { subject in
                var vector = [Int8](repeating: 0, count: 256)
                vector[singleTopic || subject == "Export invoices" ? 0 : 1] = 100
                return MLEmbeddingItem(vecInt8: vector, vecBitsHex: "")
            }
            onEmbed?()
            return MLEmbedResponse(modelId: "embeddinggemma-2", embeddings: vectors, generation: modelGeneration,
                                   purpose: request.purpose)
        }

        var request: SessionMapController.Request? {
            let sections = model.gridSections(store, rows: rows)
            return controller.request(store: store, sessions: sections.layout.sessions, rows: rows, model: model)
        }

        func refresh() async {
            await controller.resolve(request, store: store, model: model)
        }

        func republish() throws {
            let batch = try XCTUnwrap(reads.last)
            store.summaries.observeMapRead(batch, try batch.read(data(batch)))
        }
    }

    // spec[verify session.grid.embeddings] spec[verify session.grid.foreground]
    // spec[verify session.grid.basis]
    func testProjectsDoesNotAskForTopicsOnFirstDisplayOrAfterReactivation() async {
        let window = Window(topics: false)
        for _ in 0..<2 {
            window.controller.setForeground(true)
            await window.refresh()
            XCTAssertNil(window.request)
            XCTAssertNil(window.map)
            XCTAssertEqual(window.order, ["a", "b", "c", "d", "e", "f"])
            window.controller.suspend()
        }
        XCTAssertEqual(window.lookups, 0)
        XCTAssertTrue(window.reads.isEmpty)
    }

    // spec[verify session.grid.embeddings] spec[verify session.grid.foreground]
    // spec[verify session.grid.avatar] spec[verify session.grid.basis]
    func testForegroundMapUsesTheReaderInBothPowerModesAndKeepsSelectionAcrossFocusChanges() async throws {
        for saving in [false, true] {
            let window = Window(lowPower: saving)
            let controller = window.controller
            await window.refresh()
            XCTAssertEqual(window.lookups, 0)
            XCTAssertEqual(window.basis, .local)
            XCTAssertEqual(window.order, ["a", "b", "c", "d", "e", "f"])
            window.model.select("c", store: window.store)
            controller.setForeground(true)
            await window.refresh()
            let map = try XCTUnwrap(window.map)
            XCTAssertEqual(window.basis, .learned)
            XCTAssertEqual(window.statuses, [.loading])
            XCTAssertEqual(window.delays, [saving ? .milliseconds(1_200) : .milliseconds(480)])
            XCTAssertEqual(window.batches.map(\.count), saving ? [2, 2, 2] : [4, 2])
            XCTAssertEqual(window.order, ["a", "c", "e", "b", "d", "f"])
            XCTAssertEqual(window.model.layout(window.store).sessions.map(\.hostIdentity), window.order)
            XCTAssertEqual(window.model.selection, "c")
            XCTAssertEqual(map.embeddingCount, 6)
            XCTAssertEqual(map.topicCount, 2)
            XCTAssertEqual(map.topic(for: "a"), map.topic(for: "c"))
            XCTAssertNotEqual(map.topic(for: "a"), map.topic(for: "b"))

            window.model.revealsSelection = false
            controller.suspend()
            await window.refresh()
            XCTAssertEqual(window.map, map)
            XCTAssertEqual(window.lookups, 1)
            window.busy = 1
            controller.setForeground(true)
            await window.refresh()
            XCTAssertEqual(window.map, map)
            XCTAssertEqual(window.statuses.suffix(2), [.learned, .learned])
            XCTAssertFalse(window.model.revealsSelection)
            XCTAssertEqual(window.reads.count, 2)
            XCTAssertEqual(window.batches.flatMap { $0 }.count, 6)
            window.model.chooseOrder(.latest)
            await window.refresh()
            XCTAssertEqual(window.basis, .latest)
            XCTAssertEqual(window.order.first, "f")
            window.model.chooseGrouping(.topics)
            await window.refresh()
            XCTAssertEqual(window.map, map)
            XCTAssertEqual(window.lookups, 3)
        }
    }

    // spec[verify session.grid.foreground] spec[verify session.grid.embeddings] spec[verify session.grid.private]
    func testReactivationRechecksTheSameRequestAndPublishesOnlyAChangedMap() async throws {
        let window = Window()
        let controller = window.controller
        controller.setForeground(true)
        let request = try XCTUnwrap(window.request)
        await window.refresh()
        let original = try XCTUnwrap(window.map)
        XCTAssertEqual(window.order, ["a", "c", "e", "b", "d", "f"])
        XCTAssertEqual(window.reads.count, 1)

        nonisolated(unsafe) var changes = 0
        withObservationTracking { _ = window.map } onChange: { changes += 1 }
        controller.suspend()
        controller.setForeground(true)
        await window.refresh()
        XCTAssertEqual(window.reads.count, 2)
        XCTAssertEqual(window.map, original)
        XCTAssertEqual(changes, 0)

        // A replacement model can regroup the same six unchanged chapters.
        controller.suspend()
        window.singleTopic = true
        controller.setForeground(true)
        XCTAssertEqual(window.request, request)
        await window.refresh()
        XCTAssertEqual(window.reads.count, 3)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(window.map?.topicCount, 1)
        XCTAssertEqual(window.order, ["a", "b", "c", "d", "e", "f"])

        controller.suspend()
        window.onRead = { [unowned window] in window.store.state.subscriptionRequired = true }
        controller.setForeground(true)
        await window.refresh()
        XCTAssertEqual(window.reads.count, 4)
        XCTAssertNil(window.map)
        XCTAssertNil(window.store.summaries.mapWatch)
    }

    // spec[verify session.grid.private] spec[verify session.grid.avatar]
    func testCorrectedAndWithdrawnDigestsRemoveTheirOldPositionAndColourBeforeRebuilding() async throws {
        let window = Window()
        window.controller.setForeground(true)
        await window.refresh()
        let original = try XCTUnwrap(window.map)
        window.invoices.insert("b")
        try window.republish()
        XCTAssertNil(window.map)
        XCTAssertEqual(window.basis, .local)
        await window.refresh()
        let revised = try XCTUnwrap(window.map)
        XCTAssertNotEqual(original.topic(for: "b"), revised.topic(for: "b"))
        XCTAssertEqual(revised.topic(for: "a"), revised.topic(for: "b"))
        XCTAssertEqual(window.batches.last, ["Export invoices"])
        window.withdrawn.insert("b")
        try window.republish()
        XCTAssertNil(window.map)
        await window.refresh()
        XCTAssertEqual(window.batches.last, ["Draft b work"])
        XCTAssertEqual(window.map, original)
    }

    // spec[verify session.grid.private] spec[verify session.grid.foreground]
    func testLosingAccessDuringAReadOrInferenceRejectsTheLateResult() async {
        for duringRead in [true, false] {
            let window = Window()
            window.controller.setForeground(true)
            let revoke = { [unowned window] in window.store.state.subscriptionRequired = true }
            if duringRead { window.onRead = revoke } else { window.onEmbed = revoke }
            await window.refresh()
            XCTAssertEqual(window.reads.count, 1)
            XCTAssertEqual(window.batches.count, duringRead ? 0 : 1)
            XCTAssertNil(window.map)
            XCTAssertEqual(window.basis, .local)
        }
        let window = Window(lowPower: true)
        window.controller.setForeground(true)
        window.onEmbed = { [unowned window] in window.controller.suspend() }
        await window.refresh()
        XCTAssertEqual(window.batches.count, 1)
        XCTAssertNil(window.map)
        window.onEmbed = nil
        window.controller.setForeground(true)
        await window.refresh()
        XCTAssertEqual(window.basis, .learned)
    }

    // spec[verify session.grid.private]
    func testAGrantLostAndRestoredBetweenDrawsForgetsBothTheMapAndItsVectors() async throws {
        for paused in ["filter", "inactive", "latest"] {
            let window = Window()
            let controller = window.controller
            controller.setForeground(true)
            await window.refresh()
            let allowed = try XCTUnwrap(controller.accessToken(store: window.store))
            XCTAssertEqual(window.map?.embeddingCount, 6)
            switch paused {
            case "filter": window.model.filter = "Draft a"
            case "inactive": controller.suspend()
            default: window.model.chooseOrder(.latest)
            }
            await window.refresh()
            // No drawing, task restart or projection lookup between these updates.
            window.store.state.subscriptionRequired = true
            window.store.state.subscriptionRequired = false
            XCTAssertNotEqual(controller.accessToken(store: window.store), allowed)
            window.model.filter = ""
            window.model.chooseGrouping(.topics)
            controller.setForeground(true)
            XCTAssertNil(window.map, paused)
            XCTAssertNil(window.store.summaries.mapWatch, paused)
            await window.refresh()
            XCTAssertEqual(window.map?.embeddingCount, 6)
            XCTAssertEqual(window.batches.flatMap { $0 }.count, 12, paused)
        }
    }

    // spec[verify session.grid.private]
    func testAWithdrawalDuringInferencePreventsPublishingTheOldTopic() async throws {
        let window = Window()
        window.controller.setForeground(true)
        window.onEmbed = { [unowned window] in
            window.withdrawn.insert("c")
            do { try window.republish() } catch { XCTFail("The synthetic withdrawal failed: \(error)") }
        }
        await window.refresh()
        XCTAssertEqual(window.batches.count, 1)
        XCTAssertNil(window.map)
        XCTAssertEqual(window.basis, .local)
        window.onEmbed = nil
        await window.refresh()
        let map = try XCTUnwrap(window.map)
        XCTAssertNotEqual(map.topic(for: "a"), map.topic(for: "c"))
        XCTAssertEqual(map.topic(for: "c"), map.topic(for: "b"))
        XCTAssertTrue(window.batches.dropFirst().joined().contains("Draft c work"))
    }

    // spec[verify session.grid.private]
    func testForeignRowsStayOutOfTheReaderAndDoNotCountTowardTheMinimum() async throws {
        let window = Window()
        window.store.state.tasks[0].hostId = "another"
        window.controller.setForeground(true)
        await window.refresh()
        let map = try XCTUnwrap(window.map)
        let foreign = window.store.state.tasks[0].hostIdentity
        XCTAssertNil(map.topic(for: foreign))
        XCTAssertEqual(window.order.first, foreign)
        XCTAssertEqual(window.reads.last?.tasks.map(\.taskID), ["b", "c", "d", "e", "f"])
        window.store.state.tasks = Array(window.store.state.tasks.prefix(3))
        await window.refresh()
        XCTAssertEqual(window.basis, .local)
        XCTAssertNil(window.map)
        XCTAssertEqual(window.reads.count, 1)
    }

    // spec[verify session.grid.private]
    func testHiddenConversationReplacementAndHostOrMembershipChangesInvalidateTheProjection() async throws {
        let window = Window()
        window.controller.setForeground(true)
        await window.refresh()
        let first = try XCTUnwrap(window.map)
        let task = window.store.state.tasks[0]
        func readerTopic() -> Int? {
            window.controller.topic(for: task, store: window.store, model: window.model)
        }
        XCTAssertNotNil(readerTopic())
        XCTAssertEqual(readerTopic(), first.topic(for: task.hostIdentity))
        window.model.chooseOrder(.latest)
        XCTAssertNil(readerTopic())
        window.model.chooseGrouping(.topics)
        window.model.filter = "Draft a"
        XCTAssertEqual(window.map, first)
        window.store.state.tasks[1].facets["vapor.native_session"] = nil
        XCTAssertNil(window.map)
        XCTAssertNil(readerTopic())
        window.model.filter = ""
        await window.refresh()
        XCTAssertNotNil(window.map)
        window.store.state.tasks.removeLast()
        XCTAssertNil(window.map)
        await window.refresh()
        XCTAssertEqual(window.map?.embeddingCount, 5)
        window.store.state.selectedHostId = "elsewhere"
        XCTAssertNil(window.map)
        await window.refresh()
        XCTAssertEqual(window.basis, .local)
    }

    // spec[verify session.grid.topics] spec[verify session.grid.private]
    func testKeyCountsDisplayedMembersAndRejectsCommandsFromAnOldTopic() async throws {
        let window = Window(titles: ["c": "Draft currency"])
        let model = window.model, store = window.store, controller = window.controller
        func key() -> SessionMapController.Key? { controller.key(store: store, model: model) }
        XCTAssertNil(key())
        controller.setForeground(true)
        await window.refresh()
        let first = try XCTUnwrap(key())
        XCTAssertEqual(first.entries.map(\.first), ["a", "b"])
        XCTAssertEqual(first.entries.map(\.count), [3, 3])
        XCTAssertTrue(first.entries[0].topic.name.lowercased().contains("invoices"))
        XCTAssertFalse(first.entries.contains { $0.topic.name.lowercased().contains("private") })
        controller.point(at: "a", topic: first.entries[0].id)
        controller.point(at: "b", topic: first.entries[1].id)
        controller.clearPointer(leaving: "a")
        XCTAssertEqual(controller.pointedTopic, first.entries[1].id)
        controller.clearPointer(leaving: "b")
        XCTAssertNil(controller.pointedTopic)
        model.select("c", store: store)
        controller.show(first.entries[1], in: first, store: store, model: model)
        let jumped = try XCTUnwrap(controller.spotlight)
        XCTAssertEqual(jumped.first, "b")
        XCTAssertEqual(model.selection, "c")
        XCTAssertTrue(model.filter.isEmpty)
        controller.show(first.entries[0], in: first, store: store, model: model)
        let second = try XCTUnwrap(controller.spotlight)
        controller.endSpotlight(jumped)
        XCTAssertEqual(controller.spotlight, second)
        controller.endSpotlight(second)
        model.filter = "currency"
        let found = try XCTUnwrap(key())
        XCTAssertEqual(found.entries.count, 1)
        XCTAssertEqual(found.entries.first?.topic, first.entries.first?.topic)
        XCTAssertEqual(found.entries.first?.count, 1)
        controller.show(first.entries[0], in: first, store: store, model: model)
        XCTAssertNil(controller.spotlight)
        model.filter = ""
        model.chooseOrder(.latest)
        XCTAssertNil(key())
        model.chooseGrouping(.topics)
        XCTAssertEqual(key(), first)
        model.showForum()
        XCTAssertEqual(key(), first, "The grid stays beside Forum in a wide window")
        model.showsArchive = true
        XCTAssertNil(key())
        model.showsArchive = false
        XCTAssertEqual(key(), first)
        window.withdrawn.insert("a")
        try window.republish()
        XCTAssertNil(key())
        controller.show(first.entries[0], in: first, store: store, model: model)
        XCTAssertNil(controller.spotlight)
    }

    // spec[verify session.grid.embeddings] spec[verify session.grid.basis] spec[verify session.grid.avatar]
    func testHiddenGridRetriesTheSameMapAndPublishesItsOwnOrderAndTopicLabels() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let window = Window(lowPower: true)
        window.installed = false
        window.controller.replay?.visible = true
        let view = SessionGridView(store: window.store, model: window.model, overlayCoordinator: VaporOverlayCoordinator())
            .environment(\.accessibilityEnabled, true)
            .transaction { $0.disablesAnimations = true }
        let url = temporarySnapshotURL()
        try SnapshotRenderer.renderPNG(view: view, to: url, size: CGSize(width: 980, height: 460)) { host in
            @MainActor func settle(_ basis: SessionMapController.Basis) {
                let limit = ContinuousClock.now + .seconds(4)
                while window.basis != basis && ContinuousClock.now < limit {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                }
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(window.basis, basis)
            }
            settle(.unavailable)
            XCTAssertTrue(window.batches.isEmpty)
            let fallback = window.order
            let button = try SnapshotRenderer.element(in: host, id: "vapor.grid.order.topics", enabled: true)
            XCTAssertTrue(button.accessibilityLabel?()?.contains("Topics") == true)
            window.installed = true
            window.busy = 1
            XCTAssertEqual(button.accessibilityPerformPress?(), true)
            settle(.learned)
            let refreshed = try SnapshotRenderer.element(in: host, id: "vapor.grid.order.topics")
            XCTAssertTrue(refreshed.accessibilityLabel?()?.contains("Topics") == true)
            XCTAssertNotEqual(window.order, fallback)
            let map = try XCTUnwrap(window.map)
            // A controller can publish before the scroll document finishes
            // placing its subviews. Wait for the actual buttons in the window.
            @MainActor func positions() throws -> [String] {
                host.layoutSubtreeIfNeeded()
                return try SessionWindowReplayTests.visibleCells(host).sorted {
                    $0.value.minY == $1.value.minY ? $0.value.minX < $1.value.minX : $0.value.minY < $1.value.minY
                }.map(\.key)
            }
            let layoutDeadline = ContinuousClock.now + .seconds(3)
            var displayed = try positions()
            while displayed != window.order && ContinuousClock.now < layoutDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                displayed = try positions()
            }
            XCTAssertEqual(displayed, window.order)
            for id in window.order {
                let cell = try SnapshotRenderer.element(in: host, id: "vapor.grid.cell." + id)
                let subject = try XCTUnwrap(map.subject(for: id))
                XCTAssertTrue(cell.accessibilityLabel?()?.contains("topic \(subject.name)") == true)
            }
            XCTAssertFalse(window.store.allowConnections)
            XCTAssertFalse(host.window?.isVisible ?? true)
        }
    }

    func testOneTimeoutRetriesWhileOtherFailuresNeedAnExplicitRetry() async {
        for (errors, expected) in [([URLError.Code.timedOut], 2), ([.timedOut, .timedOut], 2),
                                   ([.noPermissionsToReadFile], 1), ([.cannotDecodeContentData], 1)] {
            let window = Window()
            window.controller.setForeground(true)
            window.errors = errors
            await window.refresh()
            XCTAssertEqual(window.reads.count, expected)
            if errors.count == 1 && errors[0] == .timedOut {
                XCTAssertEqual(window.basis, .learned)
            } else {
                XCTAssertEqual(window.basis, .unavailable)
                XCTAssertTrue(window.batches.isEmpty)
                XCTAssertNil(window.map)
            }
        }
    }

    func testMissionManagersDoNotConsumeTheEmbeddingAllowance() throws {
        let window = Window()
        let managers = (0..<SessionMap.embeddingLimit).map {
            TaskRecord(id: "manager-\($0)", prompt: "", title: "Manage a mission", provider: .codex,
                       cwd: "", project: "", rexSession: "", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 1)
        }
        let sessions = window.store.state.tasks
        window.store.state.tasks += managers
        let rows = window.rows
        XCTAssertNil(SessionMapController.Request(window.store, sessions: rows.layout.sessions, rows: rows, replay: true))
        let request = try XCTUnwrap(SessionMapController.Request(window.store, sessions: sessions, rows: rows, replay: true))
        XCTAssertEqual(request.members.count, 6)
        let revision = rows.bindingRevision
        window.store.state.tasks[0].facets["vapor.native_session"] = nil
        let refreshed = window.rows
        XCTAssertTrue(rows !== refreshed || refreshed.bindingRevision != revision)
        let visible = refreshed.layout.sessions.filter { request.members[$0.hostIdentity] != nil }
        let next = try XCTUnwrap(SessionMapController.Request(window.store, sessions: visible, rows: refreshed, replay: true))
        XCTAssertNotEqual(next.members["a"], request.members["a"])
    }

    // spec[verify session.grid.fallback] spec[verify session.grid.basis]
    func testBusyRetriesAreBoundedAndAMissingInstallationWaitsForAnotherVisit() async {
        let window = Window()
        window.controller.setForeground(true)
        window.busy = 2
        await window.refresh()
        XCTAssertEqual(window.statuses, [.loading, .busy, .busy])
        XCTAssertEqual(window.reads.count, 1)
        XCTAssertEqual(window.basis, .learned)

        let unavailable = Window()
        unavailable.controller.setForeground(true)
        unavailable.installed = false
        await unavailable.refresh()
        XCTAssertEqual(unavailable.basis, .unavailable)
        XCTAssertEqual(unavailable.lookups, 1)
        XCTAssertTrue(unavailable.reads.isEmpty)
        unavailable.model.chooseOrder(.latest)
        await unavailable.refresh()
        unavailable.installed = true
        unavailable.busy = 100
        unavailable.model.chooseGrouping(.topics)
        await unavailable.refresh()
        XCTAssertEqual(unavailable.basis, .busy)
        XCTAssertEqual(unavailable.lookups, 7)
        XCTAssertTrue(unavailable.reads.isEmpty)
        unavailable.controller.suspend()
        unavailable.busy = 0
        unavailable.controller.setForeground(true)
        await unavailable.refresh()
        XCTAssertEqual(unavailable.basis, .learned)
    }
}
#endif
