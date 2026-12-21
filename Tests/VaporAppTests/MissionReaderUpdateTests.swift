// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import os
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporUI
#if DEBUG
@testable import VaporApp
#endif

@MainActor
final class MissionReaderUpdateTests: XCTestCase {
    #if DEBUG
    // spec[verify ui.stats.compact]
    func testMissionGaugesKeepTheirAmountAndRankAtBothWindowWidths() throws {
        _ = NSApplication.shared
        MarkdownLinkTests.registerCaptureFonts()
        for width in [320, 420] {
            let frame = NSRect(x: 0, y: 0, width: CGFloat(width), height: 680)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: MissionJourneyView(.passFuel)
                .environment(\.accessibilityEnabled, true))
            host.sizingOptions = []
            window.contentView = host
            host.frame = frame
            _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.pass-amount.fuel-7",
                                             text: "Estimated fuel  2")
            _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.pass-amount.fuel-8",
                                             text: "Reserved fuel  2")
            let ranks = [5: (6, 100), 2: (2, 30), 0: (1, 0)]
            var previous: NSRect?
            for index in [5, 2, 0, 6, 7, 8] {
                let id = "vapor.mission.pass-fuel.fuel-\(index)"
                let gauge = try SnapshotRenderer.element(in: host, id: id)
                let rect = try XCTUnwrap(gauge.accessibilityFrame?())
                // The accessibility frame may include both edges of the 2.5 pt stroke.
                XCTAssertGreaterThanOrEqual(rect.width, 18 - 0.5)
                XCTAssertLessThanOrEqual(rect.width, 18 + 2.5 + 0.5)
                XCTAssertEqual(rect.height, 18, accuracy: 1)
                if let previous {
                    XCTAssertEqual(rect.midX, previous.midX, accuracy: 1)
                    XCTAssertLessThan(rect.maxY, previous.minY)
                }
                previous = rect
                let label = try XCTUnwrap(gauge.accessibilityLabel?())
                if let (amount, rank) = ranks[index] {
                    XCTAssertTrue(label.hasPrefix("\(amount) Fuel. Percentile \(rank) among 5 "), label)
                    XCTAssertTrue(label.contains("price basis journey-v1"), label)
                } else if index == 6 {
                    XCTAssertEqual(label, "5 Fuel. Price basis unavailable for this pass.")
                } else {
                    XCTAssertEqual(label, "Measured Fuel unavailable for this pass.")
                }
            }
        }
    }

    // spec[verify mission.reader.latest]
    func testFuelStopHistoryShowsTheCurrentStateAndOneRecoveryAtBothWidths() throws {
        _ = NSApplication.shared
        MarkdownLinkTests.registerCaptureFonts()
        for width in [320, 420] {
            let frame = NSRect(x: 0, y: 0, width: CGFloat(width), height: 680)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: MissionJourneyView(.passStops)
                .environment(\.accessibilityEnabled, true))
            host.sizingOptions = []
            window.contentView = host
            host.frame = frame
            _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.pass-state.running",
                                             text: "Running · Fuel stop requested")
            _ = try SnapshotRenderer.element(in: host, text: "No checkpoint yet. Check the session and fuel balance before waking this Mission.")
            _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.pass-state.saved",
                                             text: "Measured · Fuel stop requested")
            _ = try SnapshotRenderer.element(in: host, text: "Read Forum question")
            _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.pass-state.recovered",
                                             text: "Estimated · Fuel stop requested")
            _ = try SnapshotRenderer.element(in: host, text: "Next return  When you wake it")
            _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.pass-amount.running",
                                             text: "Initially reserved  2 Fuel")
            _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.pass-amount.saved",
                                             text: "Measured fuel  4.8")
            _ = try SnapshotRenderer.element(in: host, id: "vapor.mission.pass-amount.recovered",
                                             text: "Initially reserved  2 Fuel")
            _ = try SnapshotRenderer.element(in: host, text: "The host may hold more until the price is final.")
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
        }
    }
    #endif

    private func withReader(_ run: (MissionWorkspaceModel, MissionTestProtocol.Host) async throws -> Void) async throws {
        let host = MissionTestProtocol.host
        host.reset()
        defer { host.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session, useNativeTransport: false)
        let model = MissionWorkspaceModel(client: client, host: "studio")
        try await run(model, host)
        XCTAssertTrue(host.evidence().0.isEmpty)
        XCTAssertNil(model.alert)
    }

    // spec[verify mission.reader.latest]
    func testAQuietReadKeepsTheHistoryUntilAPassChanges() async throws {
        try await withReader { model, host in
            func history(_ result: String, amount: Int = 40, observed: String = "first", cursor: Bool = true,
                         stop: Bool? = nil) throws {
                let route = ["provider": "codex", "requested_model": "test", "requested_effort": "low", "observed_model": observed]
                var passes: [[String: Any]] = (0..<6).map { index in
                    ["id": "run-\(index)", "mission_id": "welcome", "started_at_secs": 30 - index, "reserved_microfuel": 50,
                     "launch_claimed": true, "estimated_settlement": false, "price_basis": "fixture", "routes": [route],
                     "actual_microfuel": index == 1 ? amount : 30 - index,
                     "checkpoint": ["next_wake": ["kind": "manual"], "result": result]]
                }
                if let stop { passes[0]["fuel_stop_requested"] = stop }
                var page: [String: Any] = ["host": "studio", "passes": passes, "next_cursor": NSNull()]
                if cursor { page["next_cursor"] = "run-5" }
                host.history(try JSONSerialization.data(withJSONObject: page))
            }
            try history("Checked")
            try await model.open("welcome")
            let first = try XCTUnwrap(model.passes.first)
            let position = model.navigationRevision
            XCTAssertEqual(model.recentPassFuel.comparison(for: first).percentile, 0.8)
            nonisolated(unsafe) var changed = false
            withObservationTracking {
                _ = model.passes
                _ = model.recentPassFuel
            } onChange: { changed = true }
            host.revise()
            await model.refreshWhileReading()
            XCTAssertEqual(model.current?.revision, 3)
            XCTAssertEqual(model.nextPass, "run-5")
            XCTAssertFalse(changed)
            try history("Checked", cursor: false)
            await model.refreshWhileReading()
            XCTAssertNil(model.nextPass)
            XCTAssertFalse(changed)
            try history("Corrected")
            await model.refreshWhileReading()
            XCTAssertTrue(changed)
            XCTAssertEqual(model.passes.first?.checkpoint?.result, "Corrected")
            try history("Corrected", amount: 1)
            await model.refreshWhileReading()
            XCTAssertEqual(model.recentPassFuel.comparison(for: first).percentile, 1)
            try history("Corrected", amount: 1, observed: "updated")
            model.chatDraft = "Keep my question"
            await model.refreshWhileReading()
            XCTAssertEqual(model.passes.first?.routes.first?.observedModel, "first")
            XCTAssertEqual(model.chatDraft, "Keep my question")
            model.chatDraft = ""
            await model.refreshWhileReading()
            XCTAssertEqual(model.passes.first?.routes.first?.observedModel, "updated")
            XCTAssertEqual(host.passReadCount(), 6)
            // Change only the request marker. Each refresh reads the pass list once.
            let balance = model.current?.balanceMicrofuel
            for stop: Bool? in [true, false, true, nil] {
                let reads = host.passReadCount()
                try history("Corrected", amount: 1, observed: "updated", stop: stop)
                await model.refreshWhileReading()
                XCTAssertEqual(host.passReadCount(), reads + 1)
                let replacement = try XCTUnwrap(model.passes.first)
                XCTAssertEqual(replacement.id, first.id)
                XCTAssertEqual(replacement.fuelStopRequested, stop)
                XCTAssertEqual(replacement.historyStatus, stop == true ? "Launch claimed · Fuel stop requested" : "Launch claimed")
                XCTAssertNil(replacement.fuelStopReview)
                XCTAssertEqual(replacement.checkpoint?.result, "Corrected")
                XCTAssertEqual(model.current?.balanceMicrofuel, balance)
                XCTAssertEqual(model.recentPassFuel.comparison(for: replacement).percentile, 1)
                XCTAssertEqual(model.navigationRevision, position)
            }
            // The checkpoint can carry a literal link. Preserve the spelling the host sent.
            for result in ["café", "cafe\u{301}"] {
                try history(result)
                await model.refreshWhileReading()
                let received = try XCTUnwrap(model.passes.first?.checkpoint?.result)
                XCTAssertEqual(Array(received.utf8), Array(result.utf8))
            }
            XCTAssertEqual(model.navigationRevision, position)
        }
    }

    // spec[verify mission.reader.latest]
    func testForumRepliesStayWithTheExactPassProjectAndQuestion() async throws {
        try await withReader { model, host in
            let first = "café"
            let other = "cafe\u{301}"
            XCTAssertEqual(first, other)
            XCTAssertNotEqual(Data(first.utf8), Data(other.utf8))
            let reply: [String: Any] = [
                "id": first, "project": first, "audience": "owner", "author": "mission",
                "question": "Which guide?", "answer": "The first one", "created_at_secs": 12, "updated_at_secs": 23
            ]
            func page(project: String, question: String) throws {
                let pass: [String: Any] = [
                    "id": "run-1", "mission_id": "welcome", "project": project, "started_at_secs": 30,
                    "reserved_microfuel": 50, "launch_claimed": true, "estimated_settlement": false, "routes": [],
                    "checkpoint": ["result": "Checked", "next_wake": ["kind": "question", "question_id": question]]
                ]
                host.history(try JSONSerialization.data(withJSONObject: ["host": "studio", "passes": [pass]]))
            }
            try page(project: first, question: first)
            try await model.open("welcome")
            model.historicQuestion = try JSONDecoder().decode(ForumQuestion.self, from: JSONSerialization.data(withJSONObject: reply))
            @MainActor func answer() throws -> String? {
                let pass = try XCTUnwrap(model.passes.first)
                let project = try XCTUnwrap(pass.project)
                let id = try XCTUnwrap(pass.checkpoint?.nextWake.questionId)
                return model.pastQuestion(id, project: project)?.answer
            }
            XCTAssertEqual(try answer(), "The first one")
            for (project, question) in [(other, first), (first, first), (first, other)] {
                let before = try XCTUnwrap(model.passes.first)
                let changed = OSAllocatedUnfairLock(initialState: false)
                withObservationTracking { _ = model.passes } onChange: { changed.withLock { $0 = true } }
                try page(project: project, question: question)
                await model.refreshWhileReading()
                XCTAssertTrue(changed.withLock { $0 })
                let after = try XCTUnwrap(model.passes.first)
                XCTAssertEqual(before.id, after.id)
                XCTAssertNotEqual(before, after)
                let matches = SessionIdentity.same(project, first) && SessionIdentity.same(question, first)
                XCTAssertEqual(try answer(), matches ? "The first one" : nil)
            }
        }
    }

    #if DEBUG
    // spec[verify mission.reader.composer] spec[verify mission.reader.latest]
    func testChatTypingProtectsDraftsWithoutRebuildingThePage() async throws {
        try await withReader { model, server in
            try await model.open("welcome")
            let input = OSAllocatedUnfairLock(initialState: false)
            // The page checks phone access when building the footer. Decline it
            // here and count visits without adding a measurement to the view.
            let visits = OSAllocatedUnfairLock(initialState: 0)
            let view = MissionPageView(journey: model, fromGrid: true)
                .environment(\.phoneMissionAccess, PhoneMissionAccess(readHere: { _ in
                    XCTFail("Declined access must never open a session")
                }) { _ in
                    visits.withLock { $0 += 1 }
                    return false
                })
                .onPreferenceChange(VaporMissionHasInput.self) { value in input.withLock { $0 = value } }
            let frame = NSRect(x: 0, y: 0, width: 480, height: 560)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            window.contentView = host
            host.frame = frame
            @MainActor func settle() async {
                for _ in 0..<8 {
                    host.layoutSubtreeIfNeeded()
                    await Task.yield()
                }
            }
            await settle()
            XCTAssertGreaterThan(visits.withLock { $0 }, 0)
            model.chatDraft = "A"
            await settle()
            XCTAssertTrue(input.withLock { $0 })
            let count = visits.withLock { $0 }
            for text in ["AB", "ABC", "A"] {
                model.chatDraft = text
                await settle()
                XCTAssertEqual(visits.withLock { $0 }, count)
                XCTAssertFalse(model.canRefresh)
            }
            model.chatUnconfirmed = true
            model.chatDraft = ""
            await settle()
            XCTAssertTrue(input.withLock { $0 })
            model.chatUnconfirmed = false
            await settle()
            XCTAssertFalse(input.withLock { $0 })
            let before = visits.withLock { $0 }
            server.revise()
            await model.refreshWhileReading()
            await settle()
            XCTAssertGreaterThan(visits.withLock { $0 }, before)
            XCTAssertEqual(model.current?.revision, 3)
            XCTAssertFalse(window.isVisible)
        }
    }
    #endif
}
