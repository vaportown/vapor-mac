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
