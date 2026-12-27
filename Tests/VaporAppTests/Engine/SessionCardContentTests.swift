// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import VaporMacCore
import XCTest
@testable import VaporApp

@MainActor
final class SessionCardContentTests: XCTestCase {
    private func draw(_ card: VaporScene.Card, _ size: GridDensity, hovered: Bool = false) -> [VaporScene.Node] {
        let bounds = CGRect(x: 0, y: 0, width: size.cellWidth ?? 168, height: size.cellHeight)
        var nodes = [VaporScene.Node]()
        card.place(bounds, clip: bounds, selected: true, hovered: hovered, into: &nodes)
        return nodes
    }

    // spec[verify session.grid.zoom] spec[verify summary.pending.original] spec[verify session.grid.activity]
    func testEverySizeReservesTitleLightForSelectionAndUnderlinesOnlyThePendingTurn() throws {
        let task = TaskRecord(id: "book", prompt: "Review", title: "Estimates", provider: .codex,
                              cwd: "/fixture", project: "Books", rexSession: "shell", state: .working,
                              headline: "Thinking", createdAtSecs: 1, updatedAtSecs: 2, hostId: "studio")
        let motion = VaporScene.Motion.activity(.init(task: task, active: true), epoch: 1)
        var card = VaporScene.Card(id: "book", epoch: 1, title: "Estimates", status: "Thinking",
                                   detail: "First turn", latestResult: "First turn", hasProgress: true,
                                   titleMotion: motion, state: "working")
        for density in GridDensity.allCases {
            let nodes = draw(card, density)
            let lit = nodes.filter { $0.motion != nil }
            XCTAssertEqual(lit.map(\.style), [.title])
            XCTAssertEqual(lit.first?.motion, motion)
            let bounds = try XCTUnwrap(nodes.first?.rect)
            var unselected = [VaporScene.Node]()
            card.place(bounds, clip: bounds, selected: false, hovered: false, into: &unselected)
            XCTAssertTrue(unselected.allSatisfy { $0.motion == nil })
            XCTAssertEqual(nodes.map(\.rect), unselected.map(\.rect))
            XCTAssertEqual(nodes.map(\.target), unselected.map(\.target))
            var switching = card
            switching.isSwitching = true
            switching.status = "Looking for a login with room"
            let lookup = draw(switching, density)
            XCTAssertEqual(lookup.filter { $0.motion != nil }.map(\.text), [switching.status])
            XCTAssertEqual(lookup.first { $0.motion != nil }?.motion, .switching)
            XCTAssertEqual(lookup.map(\.target), nodes.map(\.target))
            var pending = card
            pending.showingPreview = true
            pending.summaryStatus = true
            pending.detail = "Original second turn"
            pending.status = "Summarizing"
            let preview = draw(pending, density)
            let marking = preview.filter { $0.motion != nil }
            XCTAssertEqual(marking.map(\.motion), [.summarizing])
            XCTAssertEqual(marking.first?.text, density == .standard || density == .large ? pending.detail : pending.status)
            XCTAssertTrue(preview.contains { $0.text == pending.latestResult && $0.motion == nil })
        }
        card.needsYou = true
        XCTAssertTrue(draw(card, .list).allSatisfy { $0.motion == nil })
    }

    // spec[verify session.grid.zoom] spec[verify session.grid.activity]
    func testResultAndActivityStaySeparateDuringHoverAtEveryZoom() throws {
        let card = VaporScene.Card(id: "press", epoch: 1, title: "Check the proof",
                                   project: "a-long-print-project", status: "Reading files",
                                   detail: "The cover fits.", latestResult: "The cover fits.", hasProgress: true,
                                   visual: .mark("working"), state: "working", provider: "codex", model: "GPT-5",
                                   supplement: "Checking #42")
        for density in GridDensity.allCases {
            for hovered in [false, true] {
                let nodes = draw(card, density, hovered: hovered)
                let title = try XCTUnwrap(nodes.first { $0.text == card.title })
                let activity = try XCTUnwrap(nodes.first { $0.text.hasPrefix(card.status) })
                let answer = try XCTUnwrap(nodes.first { $0.text == card.latestResult })
                XCTAssertEqual(nodes.filter { $0.text == card.latestResult }.count, 1)
                XCTAssertLessThanOrEqual(activity.rect.maxY, answer.rect.minY)
                XCTAssertLessThanOrEqual(title.rect.maxY, answer.rect.minY)
                XCTAssertFalse(title.rect.intersects(activity.rect))
                for line in [title, activity, answer] {
                    XCTAssertEqual(line.visibleRect.width, line.rect.width, accuracy: 0.001)
                    XCTAssertEqual(line.visibleRect.height, line.rect.height, accuracy: 0.001)
                    XCTAssertGreaterThan(line.rect.width, 0)
                    if hovered {
                        let menu = try XCTUnwrap(nodes.first { $0.target?.intent == .action("menu") })
                        XCTAssertFalse(line.rect.intersects(menu.rect), "\(density): \(line.id)")
                    }
                }
                XCTAssertEqual(nodes.contains { $0.text == card.supplement }, density == .standard || density == .large)
            }
        }
    }

    // spec[verify session.grid.cell-content+3] spec[verify summary.final.fallback]
    func testQuestionKeepsAReplyExcerptAndWithdrawalRestoresTheTitleSpace() throws {
        let reply = SessionDisplay.Supplement.reply("Proof is ready.").text
        var card = VaporScene.Card(id: "book", epoch: 2, title: "Review the cover",
                                   status: "Needs you", detail: "Print today?", latestResult: reply,
                                   needsYou: true, visual: .mark("needsYou"), supplement: reply)
        for density in GridDensity.allCases {
            let nodes = draw(card, density)
            XCTAssertEqual(nodes.filter { $0.text == reply }.count, 1)
            let label = try XCTUnwrap(nodes.first?.label)
            XCTAssertEqual(label.components(separatedBy: reply).count, 2)
        }
        let title = try XCTUnwrap(draw(card, .overview).first { $0.text == card.title })
        XCTAssertEqual(title.maxLines, 1)
        card.latestResult = ""
        card.supplement = ""
        let cleared = draw(card, .overview)
        XCTAssertFalse(cleared.contains { $0.text.contains(reply) || $0.label.contains(reply) })
        XCTAssertEqual(cleared.first { $0.text == card.title }?.maxLines, 2)
    }

    func testOverviewTracksTheCurrentBoundTurn() async throws {
        let fixture = try SnapshotRenderer.SceneFixture(count: 1)
        defer { fixture.close() }
        let bindings = SessionBindings(store: fixture.store, model: MainWindowModel(defaults: nil))
        defer { bindings.detach() }
        for turn in [0, 1] {
            try fixture.reply(turn)
            await fixture.store.summaries.refresh?.value
            let card = try XCTUnwrap(bindings.card(fixture.task))
            XCTAssertEqual(card.latestResult, fixture.latest)
            XCTAssertEqual(draw(card, .overview).filter { $0.text == fixture.latest }.count, 1)
        }
    }
}
