// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore
import XCTest
@testable import VaporUI

@MainActor
final class SessionSlotScopeTests: XCTestCase {
    private func task(_ host: String?, id: String = "same", session: String = "wrapper",
                      account: String = "account", native: String? = "conversation") -> VaporTask {
        var task = VaporTask(id: id, prompt: "Read this", title: "Review", provider: .codex, cwd: "/work",
                             project: "app", rexSession: "app", accountId: account, sessionId: session, state: .working,
                             headline: "Reading files", createdAtSecs: 1, updatedAtSecs: 2, hostId: host)
        if let native {
            task.facets["vapor.native_session"] = .object(["provider": .string("codex"), "id": .string(native)])
        }
        return task
    }

    private func read(_ tasks: [VaporTask], host: String?) async -> VaporSessionSlotProjection {
        await VaporSessionSlotProjection.resolve(tasks: tasks, hostId: host, remote: false, runtime: VaporAppCoreBridge()) {
            _, _, target in
            let label = target == nil ? "Local" : (SessionIdentity.same(target, "café") ? "First" : "Second")
            let node = JSONValue.object(["kind": .string("badge_pill"), "label": .string(label)])
            return ["same": ["session.row.badges": node], "café": ["session.row.badges": node],
                    "": ["composer.chips": node]]
        }
    }

    // spec[verify sync.compat.released-apps+2]
    func testTwoMacsWithTheSameSessionIDKeepTheirOwnRows() async {
        let first = task("café")
        let second = task("cafe\u{301}")
        let both = await read([first, second], host: nil)
        XCTAssertEqual(both.node(.sessionRowBadges, task: first), .badgePill(text: "First"))
        XCTAssertEqual(both.node(.sessionRowBadges, task: second), .badgePill(text: "Second"))
        let selected = await read([first, second], host: first.hostId)
        XCTAssertEqual(selected.node(.sessionRowBadges, task: first), .badgePill(text: "First"))
        XCTAssertEqual(selected.node(.sessionRowBadges, task: second), .defaultSlot)
        XCTAssertEqual(selected.node(.composerChips, task: nil), .badgePill(text: "First"))
        let local = await read([task(nil)], host: nil)
        XCTAssertEqual(local.node(.sessionRowBadges, task: task(nil)), .badgePill(text: "Local"))
        let empty = await read([], host: nil)
        XCTAssertEqual(empty.node(.composerChips, task: nil), .badgePill(text: "Local"))
    }

    func testAStoredRowCannotFollowTheSameWrapperToAnotherConversation() async {
        let current = task("café", session: "café", account: "café", native: "café")
        let value = await read([current], host: current.hostId)
        XCTAssertEqual(value.node(.sessionRowBadges, task: current), .badgePill(text: "First"))
        for next in [
            task("café", session: "cafe\u{301}", account: "café", native: "café"),
            task("café", session: "café", account: "cafe\u{301}", native: "café"),
            task("café", session: "café", account: "café", native: "cafe\u{301}"),
            task("café", session: "café", account: "café", native: nil),
        ] {
            XCTAssertEqual(value.node(.sessionRowBadges, task: next), .defaultSlot)
        }
        let other = task("café", id: "cafe\u{301}")
        let mismatched = await read([other], host: other.hostId)
        XCTAssertNotEqual(mismatched.node(.sessionRowBadges, task: other), .badgePill(text: "First"))
    }

    func testASecondSpellingRetiresThePublishedControlBeforeTheNextRead() async {
        let original = task("studio", id: "café")
        let duplicate = task("studio", id: "cafe\u{301}")
        let value = await read([original], host: "studio")
        func request(_ rows: [VaporTask]) -> SessionSlotLoader.Request {
            .init(input: .init(records: rows, mode: nil, host: "studio"), grants: 0)
        }
        var publication = SessionSlotLoader.Publication()
        let first = request([original])
        let ticket = publication.begin(first)
        publication.publish(value, ticket: ticket)
        XCTAssertEqual(publication.visible(first).node(.sessionRowBadges, task: original), .badgePill(text: "Second"))
        let changed = request([original, duplicate])
        XCTAssertEqual(publication.visible(changed).node(.sessionRowBadges, task: original), .defaultSlot)
        _ = publication.begin(changed)
        XCTAssertEqual(publication.visible(changed).node(.sessionRowBadges, task: original), .defaultSlot)
        XCTAssertEqual(publication.visible(changed).node(.sessionRowBadges, task: duplicate), .defaultSlot)
    }

    func testObserverRestartsOnAnExactHostOrSessionChange() {
        func input(_ host: String?, task: VaporTask) -> SessionSlotLoader.Input {
            .init(records: [task], mode: nil, host: host)
        }
        XCTAssertNotEqual(input("café", task: task(nil)), input("cafe\u{301}", task: task(nil)))
        XCTAssertNotEqual(input(nil, task: task("café")), input(nil, task: task("cafe\u{301}")))
        XCTAssertNotEqual(input(nil, task: task(nil, session: "café")), input(nil, task: task(nil, session: "cafe\u{301}")))
        XCTAssertNotEqual(input(nil, task: task(nil, native: "café")), input(nil, task: task(nil, native: "cafe\u{301}")))
        let hash = String(repeating: "a", count: 64)
        let first = VaporIconTileView.ImageRequest(hash: hash, mode: nil, host: "café")
        let second = VaporIconTileView.ImageRequest(hash: hash, mode: nil, host: "cafe\u{301}")
        XCTAssertEqual(Set([first, second]).count, 2)
    }

    func testImplicitHostCannotLendTheNextMacItsComposerActions() async {
        let first = task("café")
        let second = task("cafe\u{301}")
        func request(_ rows: [VaporTask]) -> SessionSlotLoader.Request {
            .init(input: .init(records: rows, mode: nil, host: nil), grants: 0)
        }
        var publication = SessionSlotLoader.Publication()
        let selected = request([first])
        let ticket = publication.begin(selected)
        publication.publish(await read([first], host: nil), ticket: ticket)
        XCTAssertEqual(publication.visible(selected).node(.composerChips, task: nil), .badgePill(text: "First"))
        for changed in [request([second]), request([first, second]), request([])] {
            XCTAssertEqual(publication.visible(changed).node(.composerChips, task: nil), .defaultSlot)
        }
        let duplicate = await read([first, task(nil)], host: nil)
        XCTAssertEqual(duplicate.node(.sessionRowBadges, task: task(nil)), .defaultSlot)
    }

    func testOneMacBatchesItsIDsAndOnlyTheFirstPageSuppliesDraftActions() async {
        let rows = (0..<129).map { task("studio", id: "s\($0)") }
        let result = await VaporSessionSlotProjection.resolve(
            tasks: rows, hostId: "studio", remote: false, runtime: VaporAppCoreBridge()
        ) { ids, _, host in
            XCTAssertEqual(host, "studio")
            let node = JSONValue.object(["kind": .string("badge_pill"), "label": .string("Batch \(ids.count)")])
            var reply = Dictionary(uniqueKeysWithValues: ids.map { ($0, ["session.row.badges": node]) })
            reply[""] = ["composer.chips": node]
            return reply
        }
        XCTAssertEqual(result.node(.sessionRowBadges, task: rows[0]), .badgePill(text: "Batch 128"))
        XCTAssertEqual(result.node(.sessionRowBadges, task: rows[128]), .badgePill(text: "Batch 1"))
        XCTAssertEqual(result.node(.composerChips, task: nil), .badgePill(text: "Batch 128"))
        let ambiguous = [task(nil, id: "café"), task(nil, id: "cafe\u{301}")]
        let unavailable = await read(ambiguous, host: nil)
        for row in ambiguous { XCTAssertEqual(unavailable.node(.sessionRowBadges, task: row), .defaultSlot) }
    }

    func testLateReplyCannotRestoreWithdrawnControlsEvenAfterTheOriginalHostReturns() async {
        let first = task("café")
        let value = await read([first], host: first.hostId)
        func request(_ rows: [VaporTask], host: String? = "café", grants: Int = 0) -> SessionSlotLoader.Request {
            .init(input: .init(records: rows, mode: nil, host: host), grants: grants)
        }
        let original = request([first])
        for changed in [request([], host: "cafe\u{301}"), request([task("café", native: nil)]),
                        request([]), request([first], grants: 1)] {
            var publication = SessionSlotLoader.Publication()
            let stale = publication.begin(original)
            publication.publish(value, ticket: stale)
            XCTAssertEqual(publication.visible(original).node(.sessionRowBadges, task: first), .badgePill(text: "First"))
            let other = publication.begin(changed)
            publication.publish(value, ticket: stale)
            XCTAssertEqual(publication.visible(changed).node(.sessionRowBadges, task: first), .defaultSlot)
            let current = publication.begin(original)
            publication.publish(value, ticket: stale)
            publication.publish(value, ticket: other)
            XCTAssertEqual(publication.visible(original).node(.sessionRowBadges, task: first), .defaultSlot)
            publication.publish(value, ticket: current)
            XCTAssertEqual(publication.visible(original).node(.sessionRowBadges, task: first), .badgePill(text: "First"))
        }
    }
}
